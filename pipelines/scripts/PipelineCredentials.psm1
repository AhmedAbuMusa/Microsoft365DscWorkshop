function ConvertTo-M365DscPipelineSecureString
{
    [CmdletBinding()]
    [OutputType([securestring])]
    param([Parameter(Mandatory)][string]$Value)

    $secureValue = [securestring]::new()
    foreach ($character in $Value.ToCharArray())
    {
        $secureValue.AppendChar($character)
    }
    $secureValue.MakeReadOnly()
    return $secureValue
}

function ConvertFrom-M365DscPipelineMetadata
{
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([Parameter(Mandatory)][string]$Path)

    $metadata = Get-Content -LiteralPath $Path -Raw -ErrorAction Stop | ConvertFrom-Json -AsHashtable -ErrorAction Stop
    if ($metadata -isnot [System.Collections.IDictionary] -or
        @($metadata.Keys | Where-Object { $_ -notin 'projectName', 'environments' }).Count -or
        [string]::IsNullOrWhiteSpace($metadata.projectName) -or $metadata.projectName -match '^<.+>$' -or
        $metadata.environments -isnot [System.Collections.IDictionary] -or $metadata.environments.Count -eq 0)
    {
        throw 'Invalid Kdbx pipeline metadata: only projectName and environments are allowed.'
    }
    foreach ($alias in $metadata.environments.Keys)
    {
        if ($alias -notmatch '^[A-Za-z][A-Za-z0-9_]*$')
        {
            throw "Invalid environment alias '$alias'."
        }
        $environment = $metadata.environments[$alias]
        $allowed = 'AzTenantName', 'AzTenantId', 'AzSubscriptionId', 'HasExchangeOnline', 'HasSharePointOnline', 'Identities'
        if ($environment -isnot [System.Collections.IDictionary] -or
            @($environment.Keys | Where-Object { $_ -notin $allowed }).Count -or
            $environment.AzTenantName -notmatch '^[A-Za-z0-9][A-Za-z0-9.-]*[A-Za-z0-9]$' -or
            -not [guid]::TryParse([string]$environment.AzTenantId, [ref]([guid]::Empty)) -or
            ($environment.AzSubscriptionId -and -not [guid]::TryParse([string]$environment.AzSubscriptionId, [ref]([guid]::Empty))) -or
            $environment.HasExchangeOnline -isnot [bool] -or $environment.HasSharePointOnline -isnot [bool])
        {
            throw "Invalid allowlisted tenant metadata for '$alias'."
        }
        foreach ($identity in @($environment.Identities))
        {
            if ($identity -isnot [System.Collections.IDictionary] -or
                @($identity.Keys | Where-Object { $_ -notin 'Name', 'ApplicationId', 'CertificateThumbprint' }).Count -or
                [string]::IsNullOrWhiteSpace($identity.Name) -or
                -not [guid]::TryParse([string]$identity.ApplicationId, [ref]([guid]::Empty)) -or
                $identity.CertificateThumbprint -notmatch '^[A-Fa-f0-9]{40}$')
            {
                throw "Invalid certificate-only identity metadata for '$alias'."
            }
        }
        foreach ($identityName in 'M365DscLcmApplication', 'M365DscExportApplication')
        {
            if (@($environment.Identities | Where-Object Name -EQ $identityName).Count -ne 1)
            {
                throw "Exactly one '$identityName' certificate identity is required for '$alias'."
            }
        }
    }
    return $metadata
}

function Update-M365DscDatumFromPipelineMetadata
{
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Datum,
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$EnvironmentName
    )

    $metadata = ConvertFrom-M365DscPipelineMetadata -Path $Path
    if ($metadata.environments.Count -ne 1 -or -not $metadata.environments.Contains($EnvironmentName))
    {
        throw "Kdbx pipeline metadata must contain only selected environment '$EnvironmentName'."
    }
    if (-not $Datum.Global.Azure.Environments.Contains($EnvironmentName))
    {
        throw "Environment '$EnvironmentName' is not configured in Datum."
    }
    $Datum.Global.ProjectSettings.ProjectName = $metadata.projectName
    $target = $Datum.Global.Azure.Environments[$EnvironmentName]
    foreach ($key in $metadata.environments[$EnvironmentName].Keys)
    {
        $target[$key] = $metadata.environments[$EnvironmentName][$key]
    }
    return $Datum
}

function Get-M365DscPipelineTenantIdentifierMap
{
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory, ParameterSetName = 'LegacyMetadata')][string[]]$Path,
        [Parameter(Mandatory, ParameterSetName = 'Yaml')][object]$Datum,
        [Parameter(ParameterSetName = 'Yaml')][string[]]$TenantName
    )

    $map = [hashtable]::new([System.StringComparer]::OrdinalIgnoreCase)
    if ($PSCmdlet.ParameterSetName -eq 'Yaml')
    {
        foreach ($alias in $Datum.Global.Azure.Environments.Keys)
        {
            if ($TenantName.Count -and $Datum.Global.Azure.Environments[$alias].AzTenantName -notin $TenantName) { continue }
            $environment = Get-M365DscPipelineEnvironment -Datum $Datum -EnvironmentName $alias
            foreach ($identifier in $environment.AzTenantName, $environment.AzTenantId)
            {
                if ($map.Contains($identifier) -and $map[$identifier] -ne $alias)
                {
                    throw 'Tenant identifier maps to more than one environment in Azure.yml.'
                }
                $map[$identifier] = $alias
            }
        }
        return $map
    }
    $aliases = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $projectName = $null
    foreach ($metadataPath in $Path)
    {
        $metadata = ConvertFrom-M365DscPipelineMetadata -Path $metadataPath
        if ($projectName -and $projectName -ne $metadata.projectName)
        {
            throw 'Delta report metadata must belong to one project.'
        }
        $projectName = $metadata.projectName
        foreach ($alias in $metadata.environments.Keys)
        {
            if (-not $aliases.Add($alias))
            {
                throw "Duplicate metadata for environment '$alias'."
            }
            foreach ($identifier in $metadata.environments[$alias].AzTenantName, $metadata.environments[$alias].AzTenantId)
            {
                if ($map.Contains($identifier) -and $map[$identifier] -ne $alias)
                {
                    throw "Tenant identifier maps to more than one environment."
                }
                $map[$identifier] = $alias
            }
        }
    }
    return $map
}

function Get-M365DscPipelineEnvironment
{
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)]$Datum,
        [Parameter(Mandatory)][ValidatePattern('^[A-Za-z][A-Za-z0-9_]*$')][string]$EnvironmentName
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
        throw "Invalid tenant identifiers for '$EnvironmentName' in Azure.yml."
    }
    foreach ($name in 'M365DscLcmApplication', 'M365DscExportApplication')
    {
        $identity = @($environment.Identities | Where-Object Name -EQ $name)
        if ($identity.Count -ne 1 -or
            -not [guid]::TryParse([string]$identity[0].ApplicationId, [ref]([guid]::Empty)) -or
            $identity[0].CertificateThumbprint -notmatch '^[A-Fa-f0-9]{40}$')
        {
            throw "Exactly one valid '$name' certificate identity is required for '$EnvironmentName' in Azure.yml."
        }
    }
    return $environment
}

function Import-M365DscPipelineCertificate
{
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][securestring]$Password,
        [Parameter(Mandatory)][string]$ExpectedThumbprint,
        [ValidateSet('CurrentUser', 'LocalMachine')][string]$StoreLocation = 'CurrentUser'
    )

    $certificate = [System.Security.Cryptography.X509Certificates.X509Certificate2]::new(
        [System.IO.File]::ReadAllBytes($Path), $Password,
        [System.Security.Cryptography.X509Certificates.X509KeyStorageFlags]::EphemeralKeySet)
    try
    {
        if (-not $certificate.HasPrivateKey -or $certificate.Thumbprint -ne $ExpectedThumbprint)
        {
            throw 'The downloaded PFX does not match the selected certificate identity.'
        }
        if ($certificate.NotAfter -le [datetime]::Now -or $certificate.NotBefore -gt [datetime]::Now)
        {
            throw 'The downloaded certificate is not currently valid.'
        }
        $storePath = "Cert:\$StoreLocation\My\$($certificate.Thumbprint)"
        $existing = Test-Path -LiteralPath $storePath
        if ($existing -and -not (Get-Item -LiteralPath $storePath).HasPrivateKey)
        {
            throw 'An existing certificate has no private key; refusing to overwrite it.'
        }
        if (-not $existing)
        {
            Import-PfxCertificate -FilePath $Path -Password $Password -CertStoreLocation "Cert:\$StoreLocation\My" -ErrorAction Stop | Out-Null
        }
        return @{ Path = $storePath; Imported = -not $existing; Thumbprint = $certificate.Thumbprint }
    }
    finally
    {
        $certificate.Dispose()
    }
}

function Remove-M365DscPipelineCertificate
{
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Certificate)
    if ($Certificate.Imported)
    {
        Remove-Item -LiteralPath $Certificate.Path -DeleteKey -ErrorAction Stop
    }
}

Export-ModuleMember -Function ConvertTo-M365DscPipelineSecureString, ConvertFrom-M365DscPipelineMetadata, Update-M365DscDatumFromPipelineMetadata, Get-M365DscPipelineTenantIdentifierMap, Get-M365DscPipelineEnvironment, Import-M365DscPipelineCertificate, Remove-M365DscPipelineCertificate
