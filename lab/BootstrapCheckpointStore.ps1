function Get-M365DscBootstrapStoreValue {
    param([System.Collections.IDictionary] $Dictionary, [string] $Name)
    if ($null -ne $Dictionary -and $Dictionary.Contains($Name)) {
        return $Dictionary[$Name]
    }
    return $null
}

function ConvertTo-M365DscBootstrapStoreCanonicalValue {
    param([AllowNull()] $Value)
    if ($null -eq $Value) { return $null }
    if ($Value -is [System.Collections.IDictionary]) {
        $result = [ordered]@{}
        $keys = [string[]]@($Value.Keys)
        [Array]::Sort($keys, [StringComparer]::Ordinal)
        foreach ($key in $keys) {
            $result[$key] = ConvertTo-M365DscBootstrapStoreCanonicalValue $Value[$key]
        }
        return $result
    }
    if ($Value -is [System.Management.Automation.PSCustomObject]) {
        $dictionary = @{}
        foreach ($property in $Value.PSObject.Properties) {
            $dictionary[$property.Name] = $property.Value
        }
        return ConvertTo-M365DscBootstrapStoreCanonicalValue $dictionary
    }
    if ($Value -is [System.Collections.IEnumerable] -and $Value -isnot [string]) {
        $items = [Collections.Generic.List[object]]::new()
        foreach ($item in $Value) {
            $items.Add((ConvertTo-M365DscBootstrapStoreCanonicalValue $item))
        }
        return ,($items.ToArray())
    }
    return $Value
}

function Get-M365DscBootstrapStoreHash {
    param([AllowNull()] $Value, [byte[]] $Bytes)
    if (-not $PSBoundParameters.ContainsKey('Bytes')) {
        $canonical = ConvertTo-M365DscBootstrapStoreCanonicalValue $Value
        $json = ConvertTo-Json -InputObject $canonical -Depth 10 -Compress
        $Bytes = [Text.Encoding]::UTF8.GetBytes($json)
    }
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        return ([BitConverter]::ToString($sha.ComputeHash($Bytes))).Replace('-', '').ToLowerInvariant()
    }
    finally { $sha.Dispose() }
}

function Get-M365DscBootstrapStoreRoot {
    param([Parameter(Mandatory)][string] $Path)
    $fullPath = [IO.Path]::GetFullPath($Path)
    $root = [IO.Path]::GetPathRoot($fullPath)
    if ($fullPath.Length -gt $root.Length) {
        $fullPath = $fullPath.TrimEnd([char[]]@('\', '/'))
    }
    return $fullPath.ToLowerInvariant()
}

function Assert-M365DscBootstrapStoreId {
    param([Parameter(Mandatory)][string] $Id)
    if ($Id -cnotmatch '^[a-fA-F0-9]{64}$') {
        throw 'Checkpoint identifiers must contain exactly 64 hexadecimal characters.'
    }
}

function Read-M365DscBootstrapStoreJson {
    param([Parameter(Mandatory)][string] $Path)
    try {
        $text = [IO.File]::ReadAllText($Path)
        $parsed = ConvertFrom-Json -InputObject $text -ErrorAction Stop
        if ($null -eq $parsed -or $parsed -isnot [System.Management.Automation.PSCustomObject]) {
            throw 'Expected a JSON object.'
        }
        return ConvertTo-M365DscBootstrapStoreCanonicalValue $parsed
    }
    catch {
        throw "Invalid checkpoint JSON '$Path': $($_.Exception.Message)"
    }
}

function Write-M365DscBootstrapStoreJson {
    param([string] $Path, [System.Collections.IDictionary] $Data)
    $directory = [IO.Path]::GetDirectoryName($Path)
    [void][IO.Directory]::CreateDirectory($directory)
    $temporaryPath = Join-Path $directory ('.checkpoint-' + [guid]::NewGuid().ToString('N') + '.json')
    try {
        $json = ConvertTo-Json -InputObject $Data -Depth 10
        $bytes = [Text.UTF8Encoding]::new($false).GetBytes($json)
        $stream = [IO.File]::Open($temporaryPath, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
        try {
            $stream.Write($bytes, 0, $bytes.Length)
            $stream.Flush($true)
        }
        finally { $stream.Dispose() }
        if ([IO.File]::Exists($Path)) {
            [IO.File]::Replace($temporaryPath, $Path, [System.Management.Automation.Language.NullString]::Value)
        }
        else {
            [IO.File]::Move($temporaryPath, $Path)
        }
    }
    finally {
        if ([IO.File]::Exists($temporaryPath)) { [IO.File]::Delete($temporaryPath) }
    }
}

function Assert-M365DscBootstrapStoreCheckpoint {
    param([System.Collections.IDictionary] $Checkpoint)
    $schema = Get-M365DscBootstrapStoreValue $Checkpoint 'SchemaVersion'
    if ($schema -isnot [int] -and $schema -isnot [long]) {
        throw 'Checkpoint SchemaVersion must be an integer from 1 through 4.'
    }
    if ($schema -lt 1 -or $schema -gt 4) {
        throw 'Unsupported checkpoint SchemaVersion; expected 1 through 4.'
    }
}

function Get-M365DscBootstrapDeploymentId {
    [CmdletBinding()]
    param([Parameter(Mandatory)][System.Collections.IDictionary] $Identity)
    $stable = [ordered]@{}
    foreach ($name in @('SecretBackend', 'SecretStoreIdentity', 'OrganizationName', 'ProjectName', 'RepositoryName')) {
        $stable[$name] = ([string](Get-M365DscBootstrapStoreValue $Identity $name)).Trim().ToLowerInvariant()
    }
    if ($stable.SecretBackend -eq 'keyvault') {
        $environmentName = [string](Get-M365DscBootstrapStoreValue $Identity 'CredentialVaultEnvironment')
        $tenants = @(
            foreach ($environment in (Get-M365DscBootstrapStoreValue $Identity 'Environments')) {
                $entry = ConvertTo-M365DscBootstrapStoreCanonicalValue $environment
                if ($entry -is [System.Collections.IDictionary] -and
                    ([string](Get-M365DscBootstrapStoreValue $entry 'Name')).Trim() -ieq $environmentName.Trim()) {
                    ([string](Get-M365DscBootstrapStoreValue $entry 'TenantName')).Trim().ToLowerInvariant()
                }
            }
        )
        if ($tenants.Count -ne 1 -or [string]::IsNullOrWhiteSpace($tenants[0])) {
            throw 'The KeyVault credential environment must identify exactly one tenant domain.'
        }
        $stable['CredentialVaultTenant'] = $tenants[0]
    }
    return Get-M365DscBootstrapStoreHash $stable
}

function Get-M365DscBootstrapConfigurationHashes {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][System.Collections.IDictionary] $Identity,
        [System.Collections.IDictionary] $IdentityNames = @{}
    )
    $groups = [ordered]@{
        Source = @('RepositoryRoot', 'LocalPath', 'GitHubRepositoryUrl')
        Git = @('GitUserName', 'GitUserEmail')
        Credentials = @('CredentialVaultEnvironment', 'KeyVaultNetworking')
        Tenants = @('Environments')
        Pool = @('AgentPoolName')
        Workers = @('NumberOfBuildAgents', 'BuildAgentUserName', 'BuildAgentLocation', 'BuildAgentVmSize')
    }
    $hashes = [ordered]@{}
    foreach ($group in $groups.Keys) {
        $values = @{}
        foreach ($field in $groups[$group]) {
            $values[$field] = Get-M365DscBootstrapStoreValue $Identity $field
        }
        if ($group -eq 'Tenants') { $values['IdentityNames'] = $IdentityNames }
        $hashes[$group] = Get-M365DscBootstrapStoreHash $values
    }
    return $hashes
}

function Update-M365DscBootstrapCheckpointConfiguration {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][System.Collections.IDictionary] $Checkpoint,
        [Parameter(Mandatory)][System.Collections.IDictionary] $ConfigurationHashes,
        [switch] $InvalidateUnknown
    )
    $stages = [ordered]@{
        Source = @('import-repository', 'verify-import', 'prepare-machine', 'restore-target-dependencies', 'initialize-target-build', 'configure-devops', 'configure-agents')
        Git = @('prepare-machine')
        Credentials = @('bootstrap-project-settings', 'register-applications', 'test-connections', 'configure-devops', 'create-vms', 'configure-agents')
        Tenants = @('register-applications', 'test-connections', 'configure-devops', 'create-vms', 'configure-agents')
        Pool = @('configure-devops', 'create-vms', 'configure-agents')
        Workers = @('create-vms', 'configure-agents')
    }
    $previous = Get-M365DscBootstrapStoreValue $Checkpoint 'ConfigurationHashes'
    $invalid = [Collections.Generic.List[string]]::new()
    foreach ($group in $stages.Keys) {
        $known = $previous -is [System.Collections.IDictionary] -and $previous.Contains($group)
        $changed = $known -and $previous[$group] -cne (Get-M365DscBootstrapStoreValue $ConfigurationHashes $group)
        if ($changed -or (-not $known -and $InvalidateUnknown)) {
            foreach ($stage in $stages[$group]) {
                if (-not $invalid.Contains($stage)) { $invalid.Add($stage) }
            }
        }
    }
    if ($InvalidateUnknown -and $previous -isnot [System.Collections.IDictionary]) {
        foreach ($stage in @((Get-M365DscBootstrapStoreValue $Checkpoint 'CompletedStages'))) {
            if ($null -ne $stage -and -not $invalid.Contains([string]$stage)) { $invalid.Add([string]$stage) }
        }
        $states = Get-M365DscBootstrapStoreValue $Checkpoint 'StageStates'
        if ($states -is [System.Collections.IDictionary]) {
            foreach ($stage in $states.Keys) {
                if (-not $invalid.Contains([string]$stage)) { $invalid.Add([string]$stage) }
            }
        }
        $current = Get-M365DscBootstrapStoreValue $Checkpoint 'CurrentStage'
        if ($current -and -not $invalid.Contains([string]$current)) { $invalid.Add([string]$current) }
    }
    if ($invalid.Count -gt 0) {
        $Checkpoint['CompletedStages'] = @(
            (Get-M365DscBootstrapStoreValue $Checkpoint 'CompletedStages') |
                Where-Object { $null -ne $_ -and -not $invalid.Contains([string]$_) }
        )
        $states = Get-M365DscBootstrapStoreValue $Checkpoint 'StageStates'
        if ($states -is [System.Collections.IDictionary]) {
            foreach ($stage in $invalid) { if ($states.Contains($stage)) { $states.Remove($stage) } }
        }
        if ($invalid.Contains([string](Get-M365DscBootstrapStoreValue $Checkpoint 'CurrentStage'))) {
            $Checkpoint['CurrentStage'] = $null
        }
    }
    $Checkpoint['ConfigurationHashes'] = $ConfigurationHashes
    return $invalid.ToArray()
}

function Get-M365DscBootstrapCheckpointContext {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string] $RepositoryRoot, [string] $SecretBackend)
    $root = Get-M365DscBootstrapStoreRoot $RepositoryRoot
    try {
        $projectBytes = [IO.File]::ReadAllBytes((Join-Path $root 'source\Global\ProjectSettings.yml'))
        $azureBytes = [IO.File]::ReadAllBytes((Join-Path $root 'source\Global\Azure.yml'))
    }
    catch [IO.FileNotFoundException] { return $null }
    catch [IO.DirectoryNotFoundException] { return $null }
    $context = @{
        RepositoryRoot = $root
        ProjectSettingsHash = Get-M365DscBootstrapStoreHash -Bytes $projectBytes
        AzureHash = Get-M365DscBootstrapStoreHash -Bytes $azureBytes
    }
    if ($PSBoundParameters.ContainsKey('SecretBackend')) { $context['SecretBackend'] = $SecretBackend }
    return $context
}

function Get-M365DscBootstrapStoreBindingPath {
    param([string] $RepositoryRoot, [string] $CheckpointDirectory)
    $root = Get-M365DscBootstrapStoreRoot $RepositoryRoot
    $hash = Get-M365DscBootstrapStoreHash -Bytes ([Text.Encoding]::UTF8.GetBytes($root))
    return Join-Path (Join-Path (Get-M365DscBootstrapStoreRoot $CheckpointDirectory) 'bindings') "$hash.json"
}

function Get-M365DscBootstrapCheckpointBinding {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string] $RepositoryRoot, [Parameter(Mandatory)][string] $CheckpointDirectory)
    $root = Get-M365DscBootstrapStoreRoot $RepositoryRoot
    $directory = Get-M365DscBootstrapStoreRoot $CheckpointDirectory
    $path = Get-M365DscBootstrapStoreBindingPath $root $directory
    try { $null = [IO.File]::GetAttributes($path) }
    catch [IO.FileNotFoundException] { return $null }
    catch [IO.DirectoryNotFoundException] { return $null }
    $data = Read-M365DscBootstrapStoreJson $path
    $schema = Get-M365DscBootstrapStoreValue $data 'SchemaVersion'
    if (($schema -isnot [int] -and $schema -isnot [long]) -or $schema -ne 1 -or
        (Get-M365DscBootstrapStoreValue $data 'RepositoryRoot') -cne $root) {
        throw "Malformed checkpoint binding '$path': expected schema 1 and the same repository root."
    }
    $deploymentId = Get-M365DscBootstrapStoreValue $data 'DeploymentId'
    $legacy = Get-M365DscBootstrapStoreValue $data 'LegacyFingerprint'
    if ($deploymentId -and -not $legacy) {
        Assert-M365DscBootstrapStoreId $deploymentId
        $kind = 'Active'
        $checkpointPath = Join-Path $directory "deployments\$($deploymentId.ToLowerInvariant())\current.json"
    }
    elseif ($legacy -and -not $deploymentId) {
        Assert-M365DscBootstrapStoreId $legacy
        $kind = 'Legacy'
        $checkpointPath = Join-Path $directory "$($legacy.ToLowerInvariant()).json"
    }
    else { throw "Malformed checkpoint binding '$path': expected exactly one deployment or legacy identifier." }
    $fresh = Get-M365DscBootstrapCheckpointContext $root
    $saved = Get-M365DscBootstrapStoreValue $data 'Context'
    $matches = $null -ne $fresh -and $saved -is [System.Collections.IDictionary]
    if ($matches) {
        $savedRoot = [string](Get-M365DscBootstrapStoreValue $saved 'RepositoryRoot')
        $matches = -not [string]::IsNullOrWhiteSpace($savedRoot) -and
            (Get-M365DscBootstrapStoreRoot $savedRoot) -ceq $fresh.RepositoryRoot
        foreach ($field in @('ProjectSettingsHash', 'AzureHash')) {
            if ((Get-M365DscBootstrapStoreValue $saved $field) -ine $fresh[$field]) { $matches = $false }
        }
    }
    return [pscustomobject]@{ Kind = $kind; CheckpointPath = $checkpointPath; Data = $data; ContextMatches = $matches }
}

function Set-M365DscBootstrapCheckpointBinding {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string] $RepositoryRoot,
        [Parameter(Mandatory)][string] $CheckpointDirectory,
        [Parameter(Mandatory)][string] $DeploymentId,
        [System.Collections.IDictionary] $Context
    )
    Assert-M365DscBootstrapStoreId $DeploymentId
    $root = Get-M365DscBootstrapStoreRoot $RepositoryRoot
    if (-not $PSBoundParameters.ContainsKey('Context')) { $Context = Get-M365DscBootstrapCheckpointContext $root }
    Write-M365DscBootstrapStoreJson -Path (Get-M365DscBootstrapStoreBindingPath $root $CheckpointDirectory) -Data @{
        SchemaVersion = 1
        RepositoryRoot = $root
        DeploymentId = $DeploymentId.ToLowerInvariant()
        Context = $Context
    }
}

function Set-M365DscBootstrapLegacyBinding {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string] $RepositoryRoot,
        [Parameter(Mandatory)][string] $CheckpointDirectory,
        [Parameter(Mandatory)][string] $LegacyFingerprint
    )
    Assert-M365DscBootstrapStoreId $LegacyFingerprint
    $root = Get-M365DscBootstrapStoreRoot $RepositoryRoot
    $directory = Get-M365DscBootstrapStoreRoot $CheckpointDirectory
    $existing = Get-M365DscBootstrapCheckpointBinding $root $directory
    if ($null -ne $existing -and $existing.Kind -eq 'Active') {
        throw 'Cannot replace an active deployment binding with a legacy adoption binding.'
    }
    $legacyPath = Join-Path $directory "$($LegacyFingerprint.ToLowerInvariant()).json"
    if (-not [IO.File]::Exists($legacyPath)) { throw "Legacy checkpoint does not exist: '$legacyPath'." }
    Write-M365DscBootstrapStoreJson -Path (Get-M365DscBootstrapStoreBindingPath $root $directory) -Data @{
        SchemaVersion = 1
        RepositoryRoot = $root
        LegacyFingerprint = $LegacyFingerprint.ToLowerInvariant()
        Context = Get-M365DscBootstrapCheckpointContext $root
    }
}

function Get-M365DscBootstrapCheckpointPlan {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][System.Collections.IDictionary] $Identity,
        [Parameter(Mandatory)][string] $LegacyFingerprint,
        [Parameter(Mandatory)][string] $RepositoryRoot,
        [Parameter(Mandatory)][string] $CheckpointDirectory,
        [switch] $Restart
    )
    Assert-M365DscBootstrapStoreId $LegacyFingerprint
    $null = Get-M365DscBootstrapStoreRoot $RepositoryRoot
    $id = Get-M365DscBootstrapDeploymentId $Identity
    $directory = Get-M365DscBootstrapStoreRoot $CheckpointDirectory
    $deploymentDirectory = Join-Path $directory "deployments\$id"
    [void][IO.Directory]::CreateDirectory($deploymentDirectory)
    $lockPath = Join-Path $deploymentDirectory 'bootstrap.lock'
    $lease = $null
    try {
        try {
            $lease = [IO.File]::Open($lockPath, [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
        }
        catch [IO.IOException] {
            throw "Cannot acquire bootstrap checkpoint lease '$lockPath'; another bootstrap writer may be running. $($_.Exception.Message)"
        }
        $path = Join-Path $deploymentDirectory 'current.json'
        $legacyPath = $null
        $oldPath = Join-Path $directory "$($LegacyFingerprint.ToLowerInvariant()).json"
        if (-not $Restart -and [IO.File]::Exists($path)) {
            $checkpoint = Read-M365DscBootstrapStoreJson $path
            Assert-M365DscBootstrapStoreCheckpoint $checkpoint
            if ((Get-M365DscBootstrapStoreValue $checkpoint 'DeploymentId') -cne $id) {
                throw "Checkpoint DeploymentId does not match deployment '$id'."
            }
        }
        elseif (-not $Restart -and [IO.File]::Exists($oldPath)) {
            $checkpoint = Read-M365DscBootstrapStoreJson $oldPath
            Assert-M365DscBootstrapStoreCheckpoint $checkpoint
            if ((Get-M365DscBootstrapStoreValue $checkpoint 'Fingerprint') -cne $LegacyFingerprint) {
                throw 'Legacy checkpoint Fingerprint does not match the exact expected fingerprint.'
            }
            $checkpoint['DeploymentId'] = $id
            $legacyPath = $oldPath
        }
        else {
            if ($Restart -and [IO.File]::Exists($path)) {
                $archive = Join-Path $deploymentDirectory 'archive'
                [void][IO.Directory]::CreateDirectory($archive)
                $name = [DateTime]::UtcNow.ToString('yyyyMMddTHHmmssfffffffZ') + '-' + [guid]::NewGuid().ToString('N') + '.json'
                [IO.File]::Copy($path, (Join-Path $archive $name), $false)
            }
            $checkpoint = @{
                SchemaVersion = 4
                Fingerprint = $LegacyFingerprint
                DeploymentId = $id
                CompletedStages = @()
                CurrentStage = $null
            }
        }
        return [pscustomobject]@{ DeploymentId = $id; Path = $path; Checkpoint = $checkpoint; LegacyPath = $legacyPath; Lease = $lease }
    }
    catch {
        if ($null -ne $lease) { $lease.Dispose() }
        throw
    }
}

function Complete-M365DscBootstrapCheckpointMigration {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string] $CheckpointDirectory,
        [AllowNull()][AllowEmptyString()][string] $LegacyPath,
        [Parameter(Mandatory)][string] $CheckpointPath
    )
    if ([string]::IsNullOrWhiteSpace($LegacyPath)) { return }
    $directory = Get-M365DscBootstrapStoreRoot $CheckpointDirectory
    $legacy = Get-M365DscBootstrapStoreRoot $LegacyPath
    if ([IO.Path]::GetDirectoryName($legacy) -cne $directory -or
        [IO.Path]::GetFileName($legacy) -cnotmatch '^[a-f0-9]{64}\.json$') {
        throw 'Legacy checkpoint migration source must be a direct child named <64hex>.json.'
    }
    $canonical = Get-M365DscBootstrapStoreRoot $CheckpointPath
    $deploymentDirectory = [IO.Path]::GetDirectoryName($canonical)
    $deploymentId = [IO.Path]::GetFileName($deploymentDirectory)
    Assert-M365DscBootstrapStoreId $deploymentId
    if ($canonical -cne (Join-Path $directory "deployments\$deploymentId\current.json")) {
        throw 'Migration destination must be a canonical deployment current.json.'
    }
    try { $null = [IO.File]::GetAttributes($legacy) }
    catch [IO.FileNotFoundException] { return }
    catch [IO.DirectoryNotFoundException] { return }
    $checkpoint = Read-M365DscBootstrapStoreJson $canonical
    Assert-M365DscBootstrapStoreCheckpoint $checkpoint
    if ((Get-M365DscBootstrapStoreValue $checkpoint 'DeploymentId') -cne $deploymentId) {
        throw 'Migration destination DeploymentId does not match its directory.'
    }
    $archive = Join-Path $directory 'archive\legacy'
    [void][IO.Directory]::CreateDirectory($archive)
    $name = [IO.Path]::GetFileNameWithoutExtension($legacy) + '-' + [guid]::NewGuid().ToString('N') + '.json'
    [IO.File]::Move($legacy, (Join-Path $archive $name))
}
