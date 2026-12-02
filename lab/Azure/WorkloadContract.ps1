function Get-M365DscWorkloadContract
{
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$RepositoryRoot,
        [string]$Revision
    )

    $repository = [IO.Path]::GetFullPath($RepositoryRoot).TrimEnd('\')
    $manifestName = 'M365Dsc.Workload.json'
    $manifestPath = Join-Path $repository $manifestName
    $content = $null
    if ($Revision)
    {
        $paths = @(git -C $repository ls-tree --name-only $Revision -- $manifestName)
        if ($LASTEXITCODE -ne 0) { throw "Could not inspect workload contract at revision '$Revision'." }
        if ($paths.Count)
        {
            $content = git -C $repository show "${Revision}:$manifestName"
            if ($LASTEXITCODE -ne 0) { throw "Could not read workload contract at revision '$Revision'." }
            $content = $content -join "`n"
        }
    }
    elseif (Test-Path -LiteralPath $manifestPath)
    {
        $item = Get-Item -LiteralPath $manifestPath -Force -ErrorAction Stop
        if ($item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint))
        {
            throw "Workload contract '$manifestPath' must be a regular JSON file."
        }
        $content = Get-Content -LiteralPath $manifestPath -Raw -ErrorAction Stop
        if ([string]::IsNullOrWhiteSpace($content)) { throw "Workload contract '$manifestPath' is empty." }
    }

    $legacy = $null -eq $content
    $relativeRoot = '.'
    $delivery = @('KeyVault', 'AzureDevOps')
    if (-not $legacy)
    {
        $manifest = $content | ConvertFrom-Json -AsHashtable -ErrorAction Stop
        if ($manifest -isnot [Collections.IDictionary] -or
            @($manifest.Keys | Where-Object { $_ -notin 'contractVersion', 'workloadRoot', 'credentialDelivery' }).Count -or
            ($manifest.contractVersion -isnot [long] -and $manifest.contractVersion -isnot [int]) -or
            $manifest.contractVersion -ne 1)
        {
            throw "Unsupported workload contract in '$manifestName'. Expected contractVersion 1 and only contractVersion, workloadRoot, credentialDelivery."
        }
        if ($manifest.workloadRoot -isnot [string] -or
            ($manifest.workloadRoot -ne '.' -and
                ($manifest.workloadRoot -notmatch '^[A-Za-z0-9_-][A-Za-z0-9._-]*(/[A-Za-z0-9_-][A-Za-z0-9._-]*)*$')))
        {
            throw 'workloadRoot must be . or a repository-relative directory using forward slashes, without traversal or rooted paths.'
        }
        if ($manifest.credentialDelivery -isnot [array] -or -not $manifest.credentialDelivery.Count -or
            @($manifest.credentialDelivery | Where-Object { $_ -cnotin 'KeyVault', 'AzureDevOps' }).Count -or
            @($manifest.credentialDelivery | Select-Object -Unique).Count -ne $manifest.credentialDelivery.Count)
        {
            throw 'credentialDelivery must be a nonempty array containing KeyVault and/or AzureDevOps without duplicates.'
        }
        $relativeRoot = $manifest.workloadRoot
        $delivery = @($manifest.credentialDelivery)
    }
    $root = if ($relativeRoot -eq '.') { $repository } else { Join-Path $repository ($relativeRoot.Replace('/', '\')) }
    if (-not $Revision -and $relativeRoot -ne '.')
    {
        $current = $repository
        foreach ($segment in $relativeRoot.Split('/'))
        {
            $current = Join-Path $current $segment
            $item = Get-Item -LiteralPath $current -Force -ErrorAction Stop
            if (-not $item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint))
            {
                throw "Workload root '$root' must stay inside the checkout without symbolic links or junctions."
            }
        }
    }
    [pscustomobject]@{
        IsLegacy = $legacy
        ContractVersion = if ($legacy) { $null } else { 1 }
        RepositoryRoot = $repository
        Root = $root
        Prefix = if ($relativeRoot -eq '.') { '' } else { "$relativeRoot/" }
        CredentialDelivery = $delivery
    }
}

function Get-M365DscWorkloadConfigurationPaths
{
    param([Parameter(Mandatory)]$Contract)

    foreach ($path in 'source/Global/ProjectSettings.yml', 'source/Global/Azure.yml')
    {
        "$($Contract.Prefix)$path"
    }
}

function Get-M365DscWorkloadPipelinePath
{
    param(
        [Parameter(Mandatory)]$Contract,
        [Parameter(Mandatory)][ValidateSet('build', 'export', 'push', 'reapply', 'test', 'deltaReport', 'winrmDiagnostics')][string]$Name
    )

    $path = if ($Name -eq 'winrmDiagnostics') { 'pipelines/Troubleshooting/winrmDiagnostics.yml' }
        else { "pipelines/$Name.yml" }
    "$($Contract.Prefix)$path"
}
