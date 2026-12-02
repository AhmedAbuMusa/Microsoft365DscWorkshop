. "$PSScriptRoot\..\..\Azure\WorkloadContract.ps1"

function Get-M365DscPublishingEnvironment
{
    param(
        [Parameter(Mandatory)]$Datum,
        [Parameter(Mandatory)][string]$EnvironmentName
    )

    if (-not $Datum.Global.Azure.Environments.Contains($EnvironmentName))
    {
        throw "Environment '$EnvironmentName' is not configured in Azure.yml."
    }
    $environment = $Datum.Global.Azure.Environments[$EnvironmentName]
    foreach ($flag in 'HasExchangeOnline', 'HasSharePointOnline')
    {
        if ($environment[$flag] -isnot [bool])
        {
            throw "Workload flag '$flag' for '$EnvironmentName' must be a Boolean (true or false) in Azure.yml."
        }
    }
    if ($environment.AzTenantName -notmatch '^[A-Za-z0-9][A-Za-z0-9.-]*[A-Za-z0-9]$' -or
        -not [guid]::TryParse([string]$environment.AzTenantId, [ref]([guid]::Empty)) -or
        ($environment.AzSubscriptionId -and -not [guid]::TryParse([string]$environment.AzSubscriptionId, [ref]([guid]::Empty))))
    {
        throw "Invalid tenant identifiers for '$EnvironmentName'; initialize its operator credentials first."
    }
    foreach ($name in 'M365DscLcmApplication', 'M365DscExportApplication')
    {
        $identity = @($environment.Identities | Where-Object Name -EQ $name)
        if ($identity.Count -ne 1 -or
            -not [guid]::TryParse([string]$identity[0].ApplicationId, [ref]([guid]::Empty)) -or
            $identity[0].CertificateThumbprint -notmatch '^[A-Fa-f0-9]{40}$')
        {
            throw "Exactly one valid '$name' certificate identity is required for '$EnvironmentName'."
        }
    }
    return $environment
}

function Set-M365DscPipelineResourceAuthorization
{
    param([string]$BaseUri, [hashtable]$Headers, [string]$ResourceType, [string]$ResourceId, [int[]]$PipelineId)
    $uri = "$BaseUri/_apis/pipelines/pipelinepermissions/$ResourceType/${ResourceId}?api-version=7.1-preview.1"
    $existing = Invoke-RestMethod -Uri $uri -Headers $Headers -Method Get -ErrorAction Stop
    $ids = @(@($existing.pipelines | ForEach-Object { [int]$_.id }) + $PipelineId | Sort-Object -Unique)
    $permissions = @{
        allPipelines = @{ authorized = $false }
        pipelines = @($ids | ForEach-Object { @{ id = $_; authorized = $_ -in $PipelineId } })
    }
    Invoke-RestMethod -Uri $uri -Headers $Headers -Method Patch -ContentType 'application/json' `
        -Body ($permissions | ConvertTo-Json -Depth 10 -Compress) -ErrorAction Stop | Out-Null
}

function Publish-M365DscKdbxPipelineSecrets
{
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)]$Datum,
        [Parameter(Mandatory)][ValidatePattern('^[A-Za-z][A-Za-z0-9_]*$')][string]$EnvironmentName,
        [int[]]$TrustedPipelineId,
        [switch]$IncludeLcmCertificate
    )

    $Datum = Get-M365DscKdbxProjectSettings -Datum $Datum
    $Datum = Update-M365DscDatumFromKdbx -Datum $Datum -EnvironmentName $EnvironmentName
    $settings = $Datum.Global.ProjectSettings
    foreach ($name in 'OrganizationName', 'ProjectName', 'PersonalAccessToken', 'AgentPoolName')
    {
        if ([string]::IsNullOrWhiteSpace([string]$settings[$name]) -or [string]$settings[$name] -match '^<.+>$')
        {
            throw "Project setting '$name' is required: configure non-secret values in ProjectSettings.yml and store the PAT in KDBX."
        }
    }
    $pat = if ($settings.PersonalAccessToken -is [securestring])
    {
        [System.Net.NetworkCredential]::new('', $settings.PersonalAccessToken).Password
    }
    else { [string]$settings.PersonalAccessToken }
    $headers = @{ Authorization = 'Basic ' + [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes(":$pat")) }
    $organizationUri = "https://dev.azure.com/$([uri]::EscapeDataString($settings.OrganizationName))"
    $baseUri = "$organizationUri/$([uri]::EscapeDataString($settings.ProjectName))"
    $project = Invoke-RestMethod -Uri "$organizationUri/_apis/projects/$([uri]::EscapeDataString($settings.ProjectName))?api-version=7.1" -Headers $headers -ErrorAction Stop
    $definitions = @( (Invoke-RestMethod -Uri "$baseUri/_apis/build/definitions?api-version=7.1" -Headers $headers -ErrorAction Stop).value )
    if (-not $TrustedPipelineId)
    {
        $pipelineContract = [pscustomobject]@{ Prefix = '' }
        if ($settings.LocalPath -and [string]$settings.LocalPath -notmatch '^<.+>$')
        {
            $pipelineContract = Get-M365DscWorkloadContract -RepositoryRoot ([string]$settings.LocalPath)
            if ('AzureDevOps' -notin $pipelineContract.CredentialDelivery)
            {
                throw 'Workload contract does not support AzureDevOps credential delivery.'
            }
        }
        $trustedNames = 'M365DSC build', 'M365DSC export', 'M365DSC deltaReport', 'M365DSC push', 'M365DSC reapply', 'M365DSC test'
        $trustedDefinitions = @($definitions | Where-Object { $_.name -in $trustedNames })
        foreach ($definition in $trustedDefinitions)
        {
            $expectedPath = Get-M365DscWorkloadPipelinePath -Contract $pipelineContract -Name $definition.name.Substring('M365DSC '.Length)
            $detail = Invoke-RestMethod -Uri "$baseUri/_apis/build/definitions/$($definition.id)?api-version=7.1" -Headers $headers -ErrorAction Stop
            $path = ([string]$detail.process.yamlFilename).Replace('\', '/').TrimStart('/')
            if ($path -ne $expectedPath)
            {
                throw "Pipeline '$($definition.name)' does not use the expected shared entry point '$expectedPath'."
            }
        }
        $TrustedPipelineId = @($trustedDefinitions | ForEach-Object { [int]$_.id })
    }
    if (-not $TrustedPipelineId -or @($TrustedPipelineId | Where-Object { $_ -le 0 -or $_ -notin $definitions.id }).Count)
    {
        throw 'Supply existing explicit TrustedPipelineId values, or create trusted M365DSC workshop pipelines with shared pipelines entry points first.'
    }
    $TrustedPipelineId = @($TrustedPipelineId | Sort-Object -Unique)
    $publicEnvironment = Get-M365DscPublishingEnvironment -Datum $Datum -EnvironmentName $EnvironmentName
    $prefix = "M365DSC-$EnvironmentName-Secrets"
    $workingDirectory = Join-Path -Path (Get-Location).Path -ChildPath ".kdbx-publish-$([guid]::NewGuid().ToString('N'))"
    New-Item -Path $workingDirectory -ItemType Directory -ErrorAction Stop | Out-Null
    try
    {
        if ($IsWindows)
        {
            $acl = Get-Acl -LiteralPath $workingDirectory
            $acl.SetAccessRuleProtection($true, $false)
            $rule = [System.Security.AccessControl.FileSystemAccessRule]::new(
                [System.Security.Principal.WindowsIdentity]::GetCurrent().User, 'FullControl', 'ContainerInherit,ObjectInherit', 'None', 'Allow')
            $acl.AddAccessRule($rule)
            Set-Acl -LiteralPath $workingDirectory -AclObject $acl -ErrorAction Stop
        }
        $files = @()
        $variables = @{}
        $identifierPrefix = "M365DSC_$($EnvironmentName.ToUpperInvariant())"
        $variables["${identifierPrefix}_TENANT_ID"] = @{ value = $publicEnvironment.AzTenantId; isSecret = $false }
        $variables["${identifierPrefix}_SUBSCRIPTION_ID"] = @{ value = $publicEnvironment.AzSubscriptionId; isSecret = $false }
        foreach ($type in 'Lcm','Export')
        {
            $identity = @($publicEnvironment.Identities | Where-Object Name -EQ "M365Dsc${type}Application")[0]
            $variables["${identifierPrefix}_$($type.ToUpperInvariant())_APPLICATION_ID"] = @{ value = $identity.ApplicationId; isSecret = $false }
            $variables["${identifierPrefix}_$($type.ToUpperInvariant())_CERTIFICATE_THUMBPRINT"] = @{ value = $identity.CertificateThumbprint; isSecret = $false }
        }
        $identityTypes = @('Export')
        if ($IncludeLcmCertificate) { $identityTypes += 'Lcm' }
        foreach ($type in $identityTypes)
        {
            $certificate = Get-M365DscStoredCertificate -EnvironmentName $EnvironmentName -IdentityName "M365Dsc${type}Application"
            $identity = @($publicEnvironment.Identities | Where-Object Name -EQ "M365Dsc${type}Application")[0]
            if (-not $certificate.Pfx -or $certificate.Password -isnot [securestring] -or
                $certificate.Password.Length -eq 0 -or $certificate.Thumbprint -ne $identity.CertificateThumbprint)
            {
                throw "Stored $type certificate does not match metadata for '$EnvironmentName'."
            }
            $fileName = "$prefix.$type.pfx"
            $filePath = Join-Path $workingDirectory $fileName
            [System.IO.File]::WriteAllBytes($filePath, [byte[]]$certificate.Pfx)
            $pfxCertificate = [System.Security.Cryptography.X509Certificates.X509Certificate2]::new(
                [byte[]]$certificate.Pfx, $certificate.Password,
                [System.Security.Cryptography.X509Certificates.X509KeyStorageFlags]::EphemeralKeySet)
            try
            {
                if (-not $pfxCertificate.HasPrivateKey -or $pfxCertificate.Thumbprint -ne $identity.CertificateThumbprint)
                {
                    throw "Stored $type PFX does not contain the matching private key."
                }
            }
            finally { $pfxCertificate.Dispose() }
            $files += @{ Name = $fileName; Path = $filePath }
            $variablePrefix = "M365DSC_$($type.ToUpperInvariant())_PFX"
            $variables["${variablePrefix}_FILE"] = @{ value = $fileName; isSecret = $false }
            $variables["${variablePrefix}_PASSWORD"] = @{
                value = [System.Net.NetworkCredential]::new('', $certificate.Password).Password
                isSecret = $true
            }
        }
        $secureFilesUri = "$baseUri/_apis/distributedtask/securefiles"
        $existingFiles = @((Invoke-RestMethod -Uri "${secureFilesUri}?api-version=7.1-preview.1" -Headers $headers -ErrorAction Stop).value)
        foreach ($file in $files)
        {
            foreach ($existing in @($existingFiles | Where-Object name -EQ $file.Name))
            {
                Invoke-RestMethod -Uri "$secureFilesUri/$($existing.id)?api-version=7.1-preview.1" -Headers $headers -Method Delete -ErrorAction Stop | Out-Null
            }
            $uploaded = Invoke-RestMethod -Uri "${secureFilesUri}?name=$([uri]::EscapeDataString($file.Name))&api-version=7.1-preview.1" `
                -Headers $headers -Method Post -ContentType 'application/octet-stream' -InFile $file.Path -ErrorAction Stop
            Set-M365DscPipelineResourceAuthorization -BaseUri $baseUri -Headers $headers -ResourceType securefile -ResourceId $uploaded.id -PipelineId $TrustedPipelineId
        }
        $groupsUri = "$baseUri/_apis/distributedtask/variablegroups"
        $existingGroups = @((Invoke-RestMethod -Uri "${groupsUri}?groupName=$([uri]::EscapeDataString($prefix))&api-version=7.1" -Headers $headers -ErrorAction Stop).value |
            Where-Object name -EQ $prefix)
        if ($existingGroups.Count -eq 0)
        {
            $legacyPrefix = "M365DSC-$EnvironmentName-Kdbx"
            $existingGroups = @((Invoke-RestMethod -Uri "${groupsUri}?groupName=$([uri]::EscapeDataString($legacyPrefix))&api-version=7.1" -Headers $headers -ErrorAction Stop).value |
                Where-Object name -EQ $legacyPrefix)
        }
        if ($existingGroups.Count -gt 1) { throw "Multiple variable groups named '$prefix'." }
        $body = @{
            name = $prefix; type = 'Vsts'; variables = $variables
            description = 'Native pipeline credential delivery; public configuration stays in YAML. No database or unlock credentials.'
            variableGroupProjectReferences = @(@{ name = $prefix; projectReference = @{ id = $project.id; name = $settings.ProjectName } })
        }
        $group = if ($existingGroups.Count)
        {
            Invoke-RestMethod -Uri "$organizationUri/_apis/distributedtask/variablegroups/$($existingGroups[0].id)?api-version=7.1" `
                -Headers $headers -Method Put -ContentType 'application/json' -Body ($body | ConvertTo-Json -Depth 12 -Compress) -ErrorAction Stop
        }
        else
        {
            Invoke-RestMethod -Uri "${groupsUri}?api-version=7.1" -Headers $headers -Method Post -ContentType 'application/json' `
                -Body ($body | ConvertTo-Json -Depth 12 -Compress) -ErrorAction Stop
        }
        Set-M365DscPipelineResourceAuthorization -BaseUri $baseUri -Headers $headers -ResourceType variablegroup -ResourceId $group.id -PipelineId $TrustedPipelineId
        return @{ VariableGroup = $prefix; SecureFiles = @($files.Name); PipelineIds = $TrustedPipelineId }
    }
    finally
    {
        $headers.Clear()
        $pat = $null
        if ($variables) { $variables.Clear() }
        Remove-Item -LiteralPath $workingDirectory -Recurse -Force -ErrorAction Stop
    }
}

Export-ModuleMember -Function Set-M365DscPipelineResourceAuthorization, Publish-M365DscKdbxPipelineSecrets
