# Workload-only Key Vault consumer. Vault naming, discovery and authentication match
# the existing agent bootstrap contract; this module never provisions resources or credentials.
# Azure modules are supplied by the workload's existing RequiredModules.psd1 pins.

function Get-M365DscKeyVaultName
{
    [CmdletBinding()]
    param (
        [Parameter(Mandatory)][string]$ProjectName,
        [Parameter(Mandatory)][string]$EnvironmentName,
        [Parameter(Mandatory)][string]$TenantId,
        [Parameter(Mandatory)][string]$SubscriptionId,
        [ValidateRange(0, 1000)][int]$Generation = 0
    )

    $prefix = "$ProjectName-$EnvironmentName" -replace '[^a-zA-Z0-9-]', '-'
    $prefix = ($prefix -replace '-{2,}', '-').Trim('-').ToLowerInvariant()
    if ([string]::IsNullOrWhiteSpace($prefix))
    {
        throw 'The project and environment names must contain at least one alphanumeric character.'
    }
    if ($prefix.Length -gt 12)
    {
        $prefix = $prefix.Substring(0, 12).TrimEnd('-')
    }

    $hashInput = if ($Generation -eq 0)
    {
        [System.Text.Encoding]::UTF8.GetBytes("$TenantId|$SubscriptionId")
    }
    else
    {
        [System.Text.Encoding]::UTF8.GetBytes("$TenantId|$SubscriptionId|generation:$Generation")
    }
    $hash = [System.Security.Cryptography.SHA256]::Create()
    try
    {
        $suffix = [System.BitConverter]::ToString($hash.ComputeHash($hashInput)).Replace('-', '').Substring(0, 8).ToLowerInvariant()
    }
    finally
    {
        $hash.Dispose()
    }
    return "kv-$prefix-$suffix"
}

function Resolve-M365DscKeyVaultName
{
    [CmdletBinding()]
    param (
        [Parameter(Mandatory)][string]$ProjectName,
        [Parameter(Mandatory)][string]$EnvironmentName,
        [Parameter(Mandatory)][string]$TenantId,
        [Parameter(Mandatory)][string]$SubscriptionId
    )

    $context = Get-AzContext -ErrorAction Stop
    if (-not [string]::Equals($context.Subscription.Id, $SubscriptionId, [StringComparison]::OrdinalIgnoreCase))
    {
        throw "The active Azure subscription '$($context.Subscription.Id)' does not match the Key Vault subscription '$SubscriptionId'."
    }

    $resourceGroupName = "$ProjectName-$EnvironmentName-credentials-rg" -replace '[^a-zA-Z0-9_.()-]', '-'
    $resourceGroups = @(Get-AzResourceGroup -Name $resourceGroupName -ErrorAction Stop)
    if ($resourceGroups.Count -gt 1)
    {
        throw "More than one resource group named '$resourceGroupName' was found in the active subscription."
    }
    $taggedVaultName = ''
    if ($resourceGroups.Count -gt 0 -and $resourceGroups[0].Tags)
    {
        $taggedVaultName = [string]$resourceGroups[0].Tags['M365DscKeyVaultName']
    }
    $candidateNames = @(
        for ($generation = 0; $generation -le 1000; $generation++)
        {
            Get-M365DscKeyVaultName -ProjectName $ProjectName -EnvironmentName $EnvironmentName `
                -TenantId $TenantId -SubscriptionId $SubscriptionId -Generation $generation
        }
    )
    if ($taggedVaultName -and $taggedVaultName -notin $candidateNames)
    {
        throw "The Key Vault name recorded on resource group '$resourceGroupName' is invalid."
    }

    $activeVaults = @(Get-AzKeyVault -ResourceGroupName $resourceGroupName -ErrorAction Stop)
    $activeCandidates = @(
        $activeVaults | Where-Object { $_.VaultName -in $candidateNames } | ForEach-Object {
            $vaults = @(Get-AzKeyVault -VaultName $_.VaultName -ResourceGroupName $resourceGroupName -ErrorAction Stop)
            if ($vaults.Count -ne 1)
            {
                throw "Could not uniquely resolve active Key Vault '$($_.VaultName)' in resource group '$resourceGroupName'."
            }
            $vaults[0]
        }
    )
    $taggedVaults = @($activeCandidates | Where-Object VaultName -IEQ $taggedVaultName)
    if ($taggedVaults.Count -gt 1)
    {
        throw "More than one active Key Vault named '$taggedVaultName' was found in resource group '$resourceGroupName'."
    }
    if ($taggedVaults.Count -eq 1 -and $taggedVaults[0].EnableRbacAuthorization -eq $true)
    {
        return $taggedVaultName
    }
    $rbacCandidates = @($activeCandidates | Where-Object EnableRbacAuthorization -EQ $true)
    if ($rbacCandidates.Count -gt 0)
    {
        $vault = $rbacCandidates |
            Sort-Object { [Array]::IndexOf([string[]]$candidateNames, [string]$_.VaultName) } -Descending |
            Select-Object -First 1
        return [string]$vault.VaultName
    }
    throw "No active RBAC Key Vault was found in resource group '$resourceGroupName'. Run the project credential bootstrap first."
}

function Get-M365DscKeyVaultSecretName
{
    [CmdletBinding()]
    param (
        [Parameter(Mandatory)][string]$IdentityName,
        [Parameter(Mandatory)]
        [ValidateSet('secret', 'application-id', 'certificate-thumbprint', 'tenant-id', 'tenant-name', 'subscription-id')]
        [string]$CredentialType
    )

    $identityToken = ($IdentityName -replace '[^a-zA-Z0-9-]', '-').Trim('-').ToLowerInvariant()
    $secretName = "$identityToken-$CredentialType"
    if ($secretName.Length -gt 127)
    {
        throw "The generated Key Vault secret name '$secretName' exceeds the 127-character limit."
    }
    return $secretName
}

function Test-M365DscKeyVaultSecret
{
    [CmdletBinding()]
    param (
        [Parameter(Mandatory)][string]$VaultName,
        [Parameter(Mandatory)][string]$Name
    )

    $secretNames = @(Get-AzKeyVaultSecret -VaultName $VaultName -ErrorAction Stop | Select-Object -ExpandProperty Name)
    return $Name -in $secretNames
}

function Get-M365DscKeyVaultSecret
{
    [CmdletBinding()]
    param (
        [Parameter(Mandatory)][string]$VaultName,
        [Parameter(Mandatory)][string]$Name
    )

    $secret = Get-AzKeyVaultSecret -VaultName $VaultName -Name $Name -ErrorAction Stop
    if ($null -eq $secret.SecretValue)
    {
        throw "Key Vault secret '$Name' in vault '$VaultName' has no value."
    }
    return $secret.SecretValue
}

function ConvertTo-M365DscPlainText
{
    param ([Parameter(Mandatory)][securestring]$Value)
    return [System.Net.NetworkCredential]::new('', $Value).Password
}

function Read-M365DscWorkloadSubscription
{
    param ([Parameter(Mandatory)][int]$Count)

    while ($true)
    {
        Write-Host "Input rules: Choose a whole number from 1 to $Count. Ctrl+C cancels; q/quit/exit also cancels."
        $selection = (Read-Host -Prompt 'Subscription number').Trim()
        if ($selection -in 'q', 'quit', 'exit')
        {
            throw [OperationCanceledException]::new('Input cancelled by the operator.')
        }
        $number = 0
        if ([int]::TryParse($selection, [ref]$number) -and $number -ge 1 -and $number -le $Count)
        {
            return $number
        }
        Write-Warning "Choose a number from 1 to $Count."
        while ($true)
        {
            $choice = (Read-Host -Prompt 'Input retry: [1] Retry (Enter) [2] Cancel; choose 1/Retry or 2/Cancel').Trim()
            if ($choice -in '', '1', 'r', 'retry') { break }
            if ($choice -in '2', 'q', 'quit', 'exit', 'cancel')
            {
                throw [OperationCanceledException]::new('Input cancelled by the operator.')
            }
            Write-Warning 'Choose 1/Retry or 2/Cancel. Ctrl+C also cancels.'
        }
    }
}

function Connect-M365DscEnvironmentContext
{
    [CmdletBinding(DefaultParameterSetName = 'Interactive')]
    param (
        [Parameter(Mandatory)][string]$TenantName,
        [Parameter(ParameterSetName = 'Interactive')][string]$SubscriptionId,
        [Parameter(Mandatory, ParameterSetName = 'ManagedIdentity')][switch]$ManagedIdentity
    )

    if ($ManagedIdentity)
    {
        $managedIdentityClientId = [string]$env:AZURE_CLIENT_ID
        if ([string]::IsNullOrWhiteSpace($managedIdentityClientId))
        {
            throw 'Managed-identity Key Vault access requires AZURE_CLIENT_ID to be configured on the build agent. Run the agent setup script again.'
        }
        Connect-AzAccount -Identity -AccountId $managedIdentityClientId -ErrorAction Stop | Out-Null
    }
    else
    {
        Connect-AzAccount -Tenant $TenantName -ErrorAction Stop | Out-Null
    }
    $context = Get-AzContext -ErrorAction Stop
    if (-not $context.Tenant.Id)
    {
        throw 'Azure sign-in completed without an active tenant context.'
    }
    $subscriptions = @(Get-AzSubscription -TenantId $context.Tenant.Id -ErrorAction Stop | Where-Object { $_.State -eq 'Enabled' })
    if ($SubscriptionId)
    {
        $selectedSubscription = @($subscriptions | Where-Object { $_.Id -eq $SubscriptionId })
        if ($selectedSubscription.Count -ne 1)
        {
            throw "Subscription '$SubscriptionId' is not uniquely available in tenant '$($context.Tenant.Id)'."
        }
    }
    elseif ($subscriptions.Count -eq 1)
    {
        $selectedSubscription = $subscriptions
    }
    elseif ($subscriptions.Count -gt 1 -and -not $ManagedIdentity)
    {
        Write-Host 'Select the Azure subscription for this environment:'
        for ($index = 0; $index -lt $subscriptions.Count; $index++)
        {
            Write-Host ("[{0}] {1} ({2})" -f ($index + 1), $subscriptions[$index].Name, $subscriptions[$index].Id)
        }
        $selectionNumber = Read-M365DscWorkloadSubscription -Count $subscriptions.Count
        $selectedSubscription = @($subscriptions[$selectionNumber - 1])
    }
    elseif ($subscriptions.Count -gt 1)
    {
        $contextSubscription = @($subscriptions | Where-Object { $_.Id -eq $context.Subscription.Id })
        if ($contextSubscription.Count -ne 1)
        {
            throw "The managed identity has access to multiple subscriptions in tenant '$($context.Tenant.Id)'; configure an explicit subscription selection for this agent."
        }
        $selectedSubscription = $contextSubscription
    }
    else
    {
        throw "No enabled Azure subscriptions are available in tenant '$($context.Tenant.Id)'."
    }
    Set-AzContext -TenantId $context.Tenant.Id -SubscriptionId $selectedSubscription[0].Id -ErrorAction Stop | Out-Null
    return Get-AzContext -ErrorAction Stop
}

function Get-M365DscEnvironmentFromKeyVault
{
    [CmdletBinding()]
    param (
        [Parameter(Mandatory)][string]$ProjectName,
        [Parameter(Mandatory)][string]$EnvironmentName,
        [Parameter(Mandatory)][string]$TenantName,
        [bool]$HasExchangeOnline = $false,
        [bool]$HasSharePointOnline = $false,
        [switch]$ManagedIdentity,
        [switch]$IncludeCredentials,
        [string[]]$CredentialIdentityName
    )

    $contextParameters = @{ TenantName = $TenantName }
    if ($ManagedIdentity) { $contextParameters.ManagedIdentity = $true }
    $context = Connect-M365DscEnvironmentContext @contextParameters
    $tenantId = [string]$context.Tenant.Id
    $subscriptionId = [string]$context.Subscription.Id
    $vaultName = Resolve-M365DscKeyVaultName -ProjectName $ProjectName -EnvironmentName $EnvironmentName `
        -TenantId $tenantId -SubscriptionId $subscriptionId

    $metadata = [ordered]@{
        TenantId       = $tenantId
        TenantName     = $TenantName
        SubscriptionId = $subscriptionId
    }
    foreach ($metadataField in 'tenant-id', 'tenant-name', 'subscription-id')
    {
        $secretName = Get-M365DscKeyVaultSecretName -IdentityName '__environment' -CredentialType $metadataField
        if (-not (Test-M365DscKeyVaultSecret -VaultName $vaultName -Name $secretName))
        {
            throw "Key Vault '$vaultName' is missing required environment metadata '$secretName'. Run the tenant bootstrap first."
        }
        $storedValue = ConvertTo-M365DscPlainText -Value (Get-M365DscKeyVaultSecret -VaultName $vaultName -Name $secretName)
        $fieldName = switch ($metadataField)
        {
            'tenant-id' { 'TenantId' }
            'tenant-name' { 'TenantName' }
            'subscription-id' { 'SubscriptionId' }
        }
        if (-not [string]::Equals($storedValue, [string]$metadata[$fieldName], [StringComparison]::OrdinalIgnoreCase))
        {
            throw "The signed-in Azure context does not match '$fieldName' stored in Key Vault '$vaultName'."
        }
    }
    $identities = foreach ($identityName in 'M365DscSetupApplication', 'M365DscLcmApplication', 'M365DscExportApplication')
    {
        $applicationIdSecretName = Get-M365DscKeyVaultSecretName -IdentityName $identityName -CredentialType 'application-id'
        if (-not (Test-M365DscKeyVaultSecret -VaultName $vaultName -Name $applicationIdSecretName))
        {
            throw "Key Vault '$vaultName' is missing application metadata '$applicationIdSecretName'. Run the tenant bootstrap first."
        }
        $identity = [ordered]@{
            Name          = $identityName
            ApplicationId = ConvertTo-M365DscPlainText -Value (Get-M365DscKeyVaultSecret -VaultName $vaultName -Name $applicationIdSecretName)
        }
        $thumbprintSecretName = Get-M365DscKeyVaultSecretName -IdentityName $identityName -CredentialType 'certificate-thumbprint'
        if (Test-M365DscKeyVaultSecret -VaultName $vaultName -Name $thumbprintSecretName)
        {
            $identity.CertificateThumbprint = ConvertTo-M365DscPlainText -Value (Get-M365DscKeyVaultSecret -VaultName $vaultName -Name $thumbprintSecretName)
        }
        if ($IncludeCredentials -and (-not $CredentialIdentityName -or $identityName -in $CredentialIdentityName))
        {
            $applicationSecretName = Get-M365DscKeyVaultSecretName -IdentityName $identityName -CredentialType 'secret'
            if (Test-M365DscKeyVaultSecret -VaultName $vaultName -Name $applicationSecretName)
            {
                $identity.ApplicationSecret = ConvertTo-M365DscPlainText -Value (Get-M365DscKeyVaultSecret -VaultName $vaultName -Name $applicationSecretName)
            }
        }
        [pscustomobject]$identity
    }
    return [pscustomobject][ordered]@{
        AzTenantId          = $tenantId
        AzTenantName        = $TenantName
        AzSubscriptionId    = $subscriptionId
        HasExchangeOnline   = $HasExchangeOnline
        HasSharePointOnline = $HasSharePointOnline
        KeyVaultName        = $vaultName
        Identities          = @($identities)
    }
}

function Update-M365DscDatumFromKeyVault
{
    [CmdletBinding()]
    param (
        [Parameter(Mandatory)][object]$Datum,
        [Parameter(Mandatory)][string]$ProjectName,
        [string[]]$EnvironmentName,
        [switch]$ManagedIdentity,
        [switch]$IncludeCredentials,
        [string[]]$CredentialIdentityName
    )

    $environmentNames = @($Datum.Global.Azure.Environments.Keys)
    if ($EnvironmentName)
    {
        $unknownEnvironments = @($EnvironmentName | Where-Object { $_ -notin $environmentNames })
        if ($unknownEnvironments)
        {
            throw "Unknown environment(s): $($unknownEnvironments -join ', ')."
        }
        $environmentNames = @($environmentNames | Where-Object { $_ -in $EnvironmentName })
    }
    foreach ($selectedEnvironmentName in $environmentNames)
    {
        $manifest = $Datum.Global.Azure.Environments[$selectedEnvironmentName]
        $environmentParameters = @{
            ProjectName         = $ProjectName
            EnvironmentName     = [string]$selectedEnvironmentName
            TenantName          = [string]$manifest.AzTenantName
            HasExchangeOnline   = [bool]$manifest.HasExchangeOnline
            HasSharePointOnline = [bool]$manifest.HasSharePointOnline
        }
        if ($ManagedIdentity) { $environmentParameters.ManagedIdentity = $true }
        if ($IncludeCredentials) { $environmentParameters.IncludeCredentials = $true }
        if ($CredentialIdentityName) { $environmentParameters.CredentialIdentityName = $CredentialIdentityName }
        $Datum.Global.Azure.Environments[$selectedEnvironmentName] = Get-M365DscEnvironmentFromKeyVault @environmentParameters
    }
    return $Datum
}

Export-ModuleMember -Function Update-M365DscDatumFromKeyVault
