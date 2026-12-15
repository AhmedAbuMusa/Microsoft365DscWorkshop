[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidGlobalVars', '',
    Justification = 'Provisioning in the [Orchestrator/Bootstrapper](../../../docs/Glossary.md#orchestrator-bootstrapper) uses one explicitly closed operator session.')]
param()
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\..\..\InteractiveInput.ps1"
$script:RepositoryRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..\..'))

function ConvertTo-M365DscKdbxSecureString
{
    param([Parameter(Mandatory)][string]$Value)
    $result = [securestring]::new()
    foreach ($character in $Value.ToCharArray()) { $result.AppendChar($character) }
    $result.MakeReadOnly()
    return $result
}

function Import-KdbxLibrary
{
    $manifest = Import-PowerShellDataFile $PSScriptRoot\Dependencies.psd1
    $root = Join-Path $PSScriptRoot '..\..\..\output\Tools\Kdbx'
    $library = Join-Path $root "$($manifest.Package).$($manifest.Version)\lib\netstandard2.0\KeePassLib.dll"
    if (-not (Test-Path -LiteralPath $library)) { throw 'Restore KDBX dependencies before opening the store.' }
    if ((Get-FileHash -LiteralPath $library -Algorithm SHA256).Hash -ne $manifest.LibrarySha256)
    {
        throw 'The KDBX library failed its integrity check.'
    }
    $loaded = 'KeePassLib.PwDatabase' -as [type]
    if ($loaded)
    {
        if ((Get-FileHash -LiteralPath $loaded.Assembly.Location -Algorithm SHA256).Hash -ne $manifest.LibrarySha256)
        {
            throw 'Another KeePass library is already loaded. Start a fresh PowerShell session.'
        }
        return
    }
    $assemblies = [Collections.Generic.List[string]]::new()
    foreach ($package in Get-ChildItem -LiteralPath $root -Directory)
    {
        foreach ($framework in 'net10.0','net9.0','net8.0','net6.0','netstandard2.1','netstandard2.0','net462')
        {
            $folder = Join-Path $package.FullName "lib\$framework"
            if (-not (Test-Path -LiteralPath $folder)) { continue }
            foreach ($dll in Get-ChildItem -LiteralPath $folder -Filter '*.dll' -File) { $assemblies.Add($dll.FullName) }
            break
        }
    }
    if (-not ('Microsoft365DscWorkshop.KdbxAssemblyLoader' -as [type]))
    {
        Add-Type -Path $PSScriptRoot\AssemblyLoader.cs -ErrorAction Stop
    }
    [Microsoft365DscWorkshop.KdbxAssemblyLoader]::new($assemblies.ToArray()).LoadLibrary($library)
}

function Import-KdbxYamlCommands
{
    if (@(Get-Command -Name ConvertFrom-Yaml,ConvertTo-Yaml -ListImported -ErrorAction SilentlyContinue).Count -eq 2)
    {
        return
    }
    $loadedModule = Get-Module -Name powershell-yaml -All | Select-Object -First 1
    if ($loadedModule)
    {
        Import-Module -ModuleInfo $loadedModule -Function ConvertFrom-Yaml,ConvertTo-Yaml -NoClobber -ErrorAction Stop
    }
    else
    {
        Import-Module powershell-yaml -Function ConvertFrom-Yaml,ConvertTo-Yaml -NoClobber -ErrorAction Stop
    }
}

function Resolve-M365DscKdbxPath
{
    param([string]$Path = $env:M365DSC_SECRET_STORE)
    if ([string]::IsNullOrWhiteSpace($Path))
    {
        $settingsPath = Join-Path $script:RepositoryRoot 'source\Global\ProjectSettings.yml'
        if (Test-Path -LiteralPath $settingsPath -PathType Leaf)
        {
            Import-KdbxYamlCommands
            $configuration = Get-Content -LiteralPath $settingsPath -Raw -ErrorAction Stop | ConvertFrom-Yaml -ErrorAction Stop
            if ($configuration -isnot [Collections.IDictionary]) { throw 'ProjectSettings.yml must contain a settings mapping.' }
            $Path = [string]$configuration.SecretStorePath
        }
    }
    if ([string]::IsNullOrWhiteSpace($Path)) { $Path = '.local\Secrets\operator.kdbx' }
    return [IO.Path]::GetFullPath($Path, $script:RepositoryRoot)
}

function Assert-KdbxPath
{
    param([Parameter(Mandatory)][string]$Path)
    $fullPath = Resolve-M365DscKdbxPath -Path $Path
    $storeDirectory = Split-Path $fullPath -Parent
    $directory = [IO.DirectoryInfo]::new((Split-Path $fullPath -Parent))
    while ($directory)
    {
        if (Test-Path -LiteralPath (Join-Path $directory.FullName '.git'))
        {
            $relativeDirectory = [IO.Path]::GetRelativePath($directory.FullName, $storeDirectory).Replace('\', '/')
            git -C $directory.FullName check-ignore --quiet --no-index -- "$relativeDirectory/"
            if ($LASTEXITCODE -eq 1)
            {
                throw 'Inside a Git checkout, the entire KDBX directory must be ignored. Use the repo-relative .local\Secrets directory.'
            }
            if ($LASTEXITCODE -ne 0) { throw 'Could not verify Git ignore rules for the KDBX directory.' }
            $trackedFiles = @(git -C $directory.FullName --literal-pathspecs ls-files -- "$relativeDirectory/")
            if ($LASTEXITCODE -ne 0) { throw 'Could not verify tracked files in the KDBX directory.' }
            if ($trackedFiles.Count) { throw 'The KDBX directory contains tracked files. Remove them from Git tracking before using it.' }
        }
        if ($directory.Exists -and ($directory.Attributes -band [IO.FileAttributes]::ReparsePoint))
        {
            throw 'KDBX paths cannot traverse symbolic links or junctions.'
        }
        $directory = $directory.Parent
    }
    if ((Test-Path -LiteralPath $fullPath) -and
        ((Get-Item -LiteralPath $fullPath).Attributes -band [IO.FileAttributes]::ReparsePoint))
    {
        throw 'The KDBX database cannot be a symbolic link.'
    }
    return $fullPath
}

function Close-M365DscSecretStore
{
    if ($global:M365DscKdbxStore)
    {
        try { $global:M365DscKdbxStore.Database.Close() }
        finally
        {
            $global:M365DscKdbxStore.Lock.Dispose()
            $global:M365DscKdbxStore = $null
        }
    }
}

function Get-M365DscKdbxProtectedPassword
{
    if (-not $global:M365DscKdbxProtectedPassword)
    {
        throw 'The KDBX passphrase was not retained for this bootstrap session.'
    }
    return $global:M365DscKdbxProtectedPassword
}

function Clear-M365DscKdbxProtectedPassword
{
    $global:M365DscKdbxProtectedPassword = $null
}

function Open-M365DscSecretStore
{
    [CmdletBinding()]
    param(
        [string]$Path = $(Resolve-M365DscKdbxPath),
        [securestring]$Password,
        [switch]$Create,
        [switch]$ExistingOnly,
        [switch]$RetainPasswordForSession
    )
    if ($ExistingOnly -and $Create) { throw 'ExistingOnly cannot be used to create a KDBX database.' }
    $path = Assert-KdbxPath $Path
    $exists = Test-Path -LiteralPath $path
    if ($Create -and $exists) { throw 'The KDBX operator database already exists; refusing to overwrite it.' }
    if ($global:M365DscKdbxStore)
    {
        if ($global:M365DscKdbxStore.Path -ne $path) { throw 'Close the current database before selecting another.' }
        if ($RetainPasswordForSession -and -not $global:M365DscKdbxProtectedPassword)
        {
            throw 'The already-open KDBX database passphrase cannot be retained; reopen the database for this bootstrap session.'
        }
        return
    }
    if (-not $exists -and -not $Create) { throw 'Initialize a fresh KDBX database first; no Key Vault fallback is performed.' }
    Import-KdbxLibrary
    $ownsPassword = -not $Password
    while ($true)
    {
        if ($ownsPassword -and -not $Create -and -not $ExistingOnly)
        {
            $prompt = @(
                'KDBX database:'
                "  Current: $path"
                '  [1] Unlock the existing database'
                '  [2] Create a new database from scratch (keep the existing one)'
                ''
                '  Default: 1 (press Enter)'
                ''
                'Select an option'
            ) -join [Environment]::NewLine
            $choice = Read-M365DscValidatedInput -Prompt $prompt -DefaultValue '1' `
                -Rules 'Choose 1/Unlock or 2/New; Enter unlocks the existing database.' `
                -Validate { param($Value) if ($Value -notin '1','2','Unlock','New') { 'Choose 1/Unlock or 2/New. No database was selected.' } }
            if ($choice -in '2','New')
            {
                $defaultPath = ".local\Secrets-$([Guid]::NewGuid().ToString('N'))\operator.kdbx"
                $newPath = Read-M365DscValidatedInput -Prompt "New KDBX database path (press Enter for '$defaultPath')" -DefaultValue $defaultPath `
                    -Rules 'Use an unused file in a dedicated directory containing no unrelated files. Relative paths start at the [Orchestrator/Bootstrapper](../../../docs/Glossary.md#orchestrator-bootstrapper). In-repo directories must be entirely Git-ignored and untracked; no symbolic links/junctions.' `
                    -Validate {
                        param($Value)
                        try
                        {
                            $candidate = Assert-KdbxPath $Value
                            if (Test-Path -LiteralPath $candidate) { return 'That path already exists. Existing databases are never overwritten.' }
                            $parent = Split-Path $candidate -Parent
                            if ((Test-Path -LiteralPath $parent) -and @(Get-ChildItem -LiteralPath $parent -Force).Count)
                            {
                                return 'Use an empty dedicated directory for the new database.'
                            }
                        }
                        catch [ArgumentException], [IO.IOException], [Management.Automation.RuntimeException]
                        {
                            return $_.Exception.Message
                        }
                    }
                $newPath = Assert-KdbxPath $newPath
                $path = $newPath
                $Create = $true
                Write-Warning 'A new database starts a separate deployment identity with no saved credentials. Existing databases and Azure resources are not deleted.'
            }
        }
        $lock = $null
        $database = $null
        $bytes = $null
        $confirmation = $null
        $passwordValidated = $false
        if ($ownsPassword) { $Password = $null }
        try
        {
            if ($ownsPassword)
            {
                $Password = Read-M365DscValidatedInput -Prompt $(if ($Create) { 'New KDBX passphrase (at least 16 characters)' } else { 'KDBX database passphrase' }) -AsSecureString `
                    -Rules $(if ($Create) { 'At least 16 characters. Use a strong, unique passphrase; confirmation must match exactly.' } else { 'Enter the non-empty passphrase for this database.' }) `
                    -Validate { param($Value) if ($Create -and $Value.Length -lt 16) { 'A new KDBX database requires at least 16 characters.' } }
                if ($Create)
                {
                    $confirmation = Read-M365DscValidatedInput -Prompt 'Confirm KDBX passphrase' -AsSecureString `
                        -Rules 'Enter exactly the same passphrase, including capitalization and spaces.' `
                        -Validate { param($Value) if ([Net.NetworkCredential]::new('', $Password).Password -cne [Net.NetworkCredential]::new('', $Value).Password) { 'The passphrases do not match.' } }
                }
            }
            if ($Password.Length -eq 0 -or ($Create -and $Password.Length -lt 16))
            {
                throw 'A new KDBX database requires a passphrase of at least 16 characters.'
            }
            $passwordValidated = $true
            $directory = Split-Path $path -Parent
            $null = New-Item -Path $directory -ItemType Directory -Force
            $unexpectedFiles = @(Get-ChildItem -LiteralPath $directory -Force | Where-Object {
                    $_.Name -notin @((Split-Path $path -Leaf), ((Split-Path $path -Leaf) + '.bak'), ((Split-Path $path -Leaf) + '.lock'))
                })
            if ($unexpectedFiles.Count) { throw 'Use a dedicated directory containing only this database, its backup and lock.' }
            $acl = [Security.AccessControl.DirectorySecurity]::new()
            $acl.SetAccessRuleProtection($true, $false)
            foreach ($sid in @([Security.Principal.WindowsIdentity]::GetCurrent().User, [Security.Principal.SecurityIdentifier]::new('S-1-5-18')))
            {
                $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new(
                        $sid, 'FullControl', 'ContainerInherit,ObjectInherit', 'None', 'Allow'))
            }
            Set-Acl -LiteralPath $directory -AclObject $acl
            $lock = [IO.File]::Open("$path.lock", [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
            $bytes = [Text.Encoding]::UTF8.GetBytes([Net.NetworkCredential]::new('', $Password).Password)
            $key = [KeePassLib.Keys.CompositeKey]::new()
            $key.AddUserKey([KeePassLib.Keys.KcpPassword]::new($bytes))
            $database = [KeePassLib.PwDatabase]::new()
            $connection = [KeePassLib.Serialization.IOConnectionInfo]::FromPath($path)
            if ($Create)
            {
                $database.New($connection, $key)
                $kdf = [KeePassLib.Cryptography.KeyDerivation.Argon2Kdf]::new([KeePassLib.Cryptography.KeyDerivation.Argon2Type]::ID)
                $database.KdfParameters = $kdf.GetDefaultParameters()
            }
            else { $database.Open($connection, $key, $null) }
            $global:M365DscKdbxStore = @{ Path = $path; Database = $database; Lock = $lock; Creating = [bool]$Create }
            $env:M365DSC_SECRET_STORE = $path
            if ($Create) { Set-M365DscSecretJson -Name '__manifest' -Value @{ SchemaVersion = 1; DeploymentId = [Guid]::NewGuid().ToString('N') } }
            $manifest = Get-KdbxJson '__manifest'
            if ($manifest.SchemaVersion -ne 1 -or -not $manifest.DeploymentId) { throw 'Unsupported or incomplete KDBX operator database manifest.' }
            if ($RetainPasswordForSession)
            {
                $global:M365DscKdbxProtectedPassword = ConvertFrom-SecureString -SecureString $Password
            }
            if ($Create)
            {
                Write-Host "Created KDBX database: $path"
                Write-Host "This session uses the new database. To reuse it in another session, pass -SecretStorePath '$path' to the bootstrap."
            }
            return
        }
        catch
        {
            Close-M365DscSecretStore
            if ($database) { $database.Close() }
            if ($lock) { $lock.Dispose() }
            if ($ownsPassword -and -not $passwordValidated) { throw }
            $exception = $_.Exception
            while ($exception -and $exception -isnot [KeePassLib.Keys.InvalidCompositeKeyException])
            {
                $exception = $exception.InnerException
            }
            if ($ownsPassword -and -not $Create -and $exception)
            {
                Confirm-M365DscInputRetry -Message $(if ($ExistingOnly) { 'The KDBX passphrase was not accepted. Retry to unlock this database.' } else { 'The KDBX passphrase was not accepted. Retry to unlock or create a different database.' })
                continue
            }
            if ($ownsPassword)
            {
                Confirm-M365DscInputRetry -Message 'Could not open/create the KDBX database. Check its path, integrity, permissions and lock before retrying.'
                continue
            }
            throw [InvalidOperationException]::new('Could not open the KDBX database. Check its passphrase, integrity, permissions and lock.', $_.Exception)
        }
        finally
        {
            if ($bytes) { [Array]::Clear($bytes, 0, $bytes.Length) }
            if ($confirmation) { $confirmation.Dispose() }
            if ($ownsPassword -and $Password) { $Password.Dispose() }
        }
    }
}

function Get-KdbxEntry
{
    param([string]$Name)
    if (-not $global:M365DscKdbxStore) { Open-M365DscSecretStore }
    $entries = @($global:M365DscKdbxStore.Database.RootGroup.Entries | Where-Object { $_.Strings.ReadSafe('Title') -ceq $Name })
    if ($entries.Count -gt 1) { throw "Duplicate KDBX operator database records named '$Name'; refusing to select one." }
    return $entries | Select-Object -First 1
}

function Save-KdbxStore
{
    $state = $global:M365DscKdbxStore
    $temporaryPath = "$($state.Path).$([Guid]::NewGuid().ToString('N')).tmp"
    $verify = [KeePassLib.PwDatabase]::new()
    try
    {
        $connection = [KeePassLib.Serialization.IOConnectionInfo]::FromPath($temporaryPath)
        $state.Database.SaveAs($connection, $false, $null)
        $verify.Open($connection, $state.Database.MasterKey, $null)
        $verify.Close()
        if ($state.Creating)
        {
            [IO.File]::Move($temporaryPath, $state.Path)
            $state.Creating = $false
        }
        elseif (Test-Path -LiteralPath $state.Path)
        {
            [IO.File]::Replace($temporaryPath, $state.Path, "$($state.Path).bak")
        }
        else { [IO.File]::Move($temporaryPath, $state.Path) }
    }
    finally
    {
        $verify.Close()
        if (Test-Path -LiteralPath $temporaryPath) { Remove-Item -LiteralPath $temporaryPath -ErrorAction Stop }
    }
}

function Get-M365DscSecretName
{
    [CmdletBinding()]
    [OutputType([string])]
    param()

    if (-not $global:M365DscKdbxStore) { Open-M365DscSecretStore }
    $global:M365DscKdbxStore.Database.RootGroup.Entries |
        ForEach-Object { $_.Strings.ReadSafe('Title') } |
        Where-Object { $_ -and $_ -notlike '__*' } |
        Sort-Object -CaseSensitive
}

function Test-M365DscSecret
{
    param([Parameter(Mandatory)][string]$Name)
    return [bool](Get-KdbxEntry $Name)
}

function Get-M365DscSecret
{
    param([Parameter(Mandatory)][string]$Name)
    $entry = Get-KdbxEntry $Name
    if (-not $entry) { throw "The KDBX operator database is missing record '$Name'." }
    return ConvertTo-M365DscKdbxSecureString $entry.Strings.ReadSafe('Password')
}

function Set-M365DscSecret
{
    param([Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][securestring]$Value, [byte[]]$Attachment)
    $old = Get-KdbxEntry $Name
    $entry = [KeePassLib.PwEntry]::new($true, $true)
    $entry.Strings.Set('Title', [KeePassLib.Security.ProtectedString]::new($false, $Name))
    $entry.Strings.Set('Password', [KeePassLib.Security.ProtectedString]::new($true, [Net.NetworkCredential]::new('', $Value).Password))
    if ($Attachment) { $entry.Binaries.Set('certificate.pfx', [KeePassLib.Security.ProtectedBinary]::new($true, $Attachment)) }
    $entries = $global:M365DscKdbxStore.Database.RootGroup.Entries
    if ($old) { $null = $entries.Remove($old) }
    $entries.Add($entry)
    try { Save-KdbxStore }
    catch
    {
        $null = $entries.Remove($entry)
        if ($old) { $entries.Add($old) }
        throw
    }
}

function Set-M365DscSecretJson
{
    param([Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][object]$Value)
    $secureValue = ConvertTo-M365DscKdbxSecureString (ConvertTo-Json $Value -Depth 20 -Compress)
    try { Set-M365DscSecret -Name $Name -Value $secureValue }
    finally { $secureValue.Dispose() }
}

function Remove-M365DscPendingCertificate
{
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$EnvironmentName, [Parameter(Mandatory)][string]$IdentityName)
    $entry = Get-KdbxEntry "PendingCertificate/$EnvironmentName/$IdentityName"
    if (-not $entry) { throw 'The pending certificate record is missing; active credentials were not removed.' }
    $entries = $global:M365DscKdbxStore.Database.RootGroup.Entries
    $null = $entries.Remove($entry)
    try { Save-KdbxStore }
    catch
    {
        $entries.Add($entry)
        throw
    }
}

function Remove-M365DscApplicationBinding
{
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$EnvironmentName,
        [Parameter(Mandatory)][string]$IdentityName,
        [Parameter(Mandatory)][string]$ApplicationId
    )
    $name = "Application/$EnvironmentName/$IdentityName"
    $entry = Get-KdbxEntry $name
    if (-not $entry) { throw "The KDBX application binding '$name' is missing." }
    if ($entry.Strings.ReadSafe('Password') -ne $ApplicationId)
    {
        throw "The KDBX application binding '$name' changed; it was not removed."
    }
    $entries = $global:M365DscKdbxStore.Database.RootGroup.Entries
    $null = $entries.Remove($entry)
    try { Save-KdbxStore }
    catch
    {
        $entries.Add($entry)
        throw
    }
}

function Get-KdbxJson
{
    param([string]$Name)
    $value = Get-M365DscSecret $Name
    try { return [Net.NetworkCredential]::new('', $value).Password | ConvertFrom-Json -AsHashtable -ErrorAction Stop }
    finally { $value.Dispose() }
}

function Get-M365DscDeploymentId
{
    return (Get-KdbxJson '__manifest').DeploymentId
}

function Get-M365DscKdbxProjectCredentials
{
    $settings = Get-KdbxJson 'ProjectSettings'
    if ($settings -isnot [Collections.IDictionary] -or
        ($null -ne $settings.BuildAgents -and $settings.BuildAgents -isnot [Collections.IDictionary]))
    {
        throw 'The KDBX project credential record must contain a settings mapping and an optional BuildAgents mapping.'
    }
    $credentials = @{
        PersonalAccessToken = $settings.PersonalAccessToken
        BuildAgents = @{ Password = $settings.BuildAgents.Password }
    }
    if (@($settings.Keys | Where-Object { $_ -notin 'PersonalAccessToken','BuildAgents' }).Count -or
        ($null -ne $settings.BuildAgents -and @($settings.BuildAgents.Keys | Where-Object { $_ -ne 'Password' }).Count))
    {
        Set-M365DscSecretJson -Name ProjectSettings -Value $credentials
        Write-Host 'Removed legacy non-secret project settings from KDBX; ProjectSettings.yml is authoritative.'
    }
    return $credentials
}

function Get-M365DscKdbxProjectSettings
{
    param(
        [Parameter(Mandatory)][object]$Datum,
        [ValidateSet('personal-access-token','build-agent-password')]
        [string[]]$CredentialType = @('personal-access-token','build-agent-password')
    )
    $settings = Get-M365DscKdbxProjectCredentials
    $target = $Datum.Global.ProjectSettings
    if ($target -isnot [Collections.IDictionary]) { throw 'Project settings must be a writable dictionary.' }
    if ('personal-access-token' -in $CredentialType)
    {
        if ([string]::IsNullOrWhiteSpace($settings.PersonalAccessToken)) { throw 'The KDBX operator database is missing the bootstrap PAT.' }
        $target.PersonalAccessToken = $settings.PersonalAccessToken
    }
    if ('build-agent-password' -in $CredentialType)
    {
        if ([string]::IsNullOrWhiteSpace($settings.BuildAgents.Password)) { throw 'The KDBX operator database is missing the worker password.' }
        if ($target.BuildAgents -isnot [Collections.IDictionary]) { throw 'Configure the BuildAgents mapping in ProjectSettings.yml.' }
        $target.BuildAgents.Password = $settings.BuildAgents.Password
    }
    return $Datum
}

function Save-M365DscKdbxEnvironmentConfiguration
{
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$EnvironmentName,
        [Parameter(Mandatory)][Collections.IDictionary]$Metadata,
        [switch]$PreserveExisting
    )
    Import-KdbxYamlCommands
    $configuration = Get-Content -LiteralPath $Path -Raw -ErrorAction Stop | ConvertFrom-Yaml -ErrorAction Stop
    if ($configuration.Environments -isnot [Collections.IDictionary] -or
        $configuration.Environments[$EnvironmentName] -isnot [Collections.IDictionary])
    {
        throw "Configure environment '$EnvironmentName' in '$Path' before saving its metadata."
    }
    $environment = $configuration.Environments[$EnvironmentName]
    if ($Metadata.AzTenantName -ne $environment.AzTenantName)
    {
        throw "Stored metadata does not match environment '$EnvironmentName' in '$Path'; no configuration was changed."
    }
    if (-not $Metadata.Identities) { throw "Missing identities for environment '$EnvironmentName'." }
    foreach ($field in 'AzTenantId','AzSubscriptionId')
    {
        if ([string]::IsNullOrWhiteSpace($Metadata[$field])) { throw "Missing '$field' for environment '$EnvironmentName'." }
        if ($PreserveExisting -and $environment[$field] -and $environment[$field] -ne $Metadata[$field])
        {
            throw "Legacy KDBX '$field' conflicts with '$EnvironmentName' in '$Path'; resolve the mismatch before migrating."
        }
    }
    $identities = @($environment.Identities)
    $metadataNames = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($identity in $Metadata.Identities)
    {
        if (-not $identity.Name -or -not $identity.ApplicationId -or -not $identity.CertificateThumbprint)
        {
            throw "Incomplete identity metadata for environment '$EnvironmentName'; no configuration was changed."
        }
        if (-not $metadataNames.Add($identity.Name)) { throw "Duplicate identity '$($identity.Name)' in metadata for '$EnvironmentName'." }
        $existing = @($identities | Where-Object { $_.Name -eq $identity.Name })
        if ($existing.Count -gt 1) { throw "Duplicate identity '$($identity.Name)' in '$Path'." }
        if ($existing.Count)
        {
            foreach ($field in 'ApplicationId','CertificateThumbprint')
            {
                if ($PreserveExisting -and $existing[0][$field] -and $existing[0][$field] -ne $identity[$field])
                {
                    throw "Legacy KDBX identity '$($identity.Name)' conflicts with '$EnvironmentName' in '$Path'; no configuration was changed."
                }
            }
        }
        else
        {
            $identities += @{ Name = $identity.Name }
        }
    }
    foreach ($flag in 'HasSharePointOnline','HasExchangeOnline')
    {
        if ($environment[$flag] -isnot [bool]) { throw "Workload flag '$flag' for '$EnvironmentName' must be a Boolean in '$Path'." }
    }
    $recordName = "Environment/$EnvironmentName"
    $stored = if ($PreserveExisting -and (Test-M365DscSecret $recordName)) { Get-KdbxJson $recordName }
    if ($stored)
    {
        foreach ($field in 'AzTenantName','AzTenantId','AzSubscriptionId')
        {
            if ($stored[$field] -ne $Metadata[$field]) { throw "KDBX '$field' conflicts with '$EnvironmentName' in '$Path'; no configuration was changed." }
        }
        foreach ($identity in $Metadata.Identities)
        {
            $existing = @($stored.Identities | Where-Object Name -EQ $identity.Name)
            foreach ($field in 'ApplicationId','CertificateThumbprint')
            {
                if ($existing.Count -and $existing[0][$field] -ne $identity[$field])
                {
                    throw "KDBX identity '$($identity.Name)' conflicts with '$EnvironmentName' in '$Path'; no configuration was changed."
                }
            }
        }
    }
    Set-M365DscSecretJson -Name $recordName -Value @{
        AzTenantName = $Metadata.AzTenantName
        AzTenantId = $Metadata.AzTenantId
        AzSubscriptionId = $Metadata.AzSubscriptionId
        Identities = @($Metadata.Identities | ForEach-Object {
            @{ Name = $_.Name; ApplicationId = $_.ApplicationId; CertificateThumbprint = $_.CertificateThumbprint }
        })
    }
    $configuration.Environments[$EnvironmentName] = [ordered]@{
        AzTenantName = $environment.AzTenantName
        HasSharePointOnline = $environment.HasSharePointOnline
        HasExchangeOnline = $environment.HasExchangeOnline
        Identities = @($identities | Where-Object { $null -ne $_ } | ForEach-Object { [ordered]@{ Name = $_.Name } })
    }
    $configuration | ConvertTo-Yaml | Set-Content -LiteralPath $Path -Encoding utf8 -ErrorAction Stop
}

function Move-M365DscKdbxEnvironmentConfiguration
{
    param([Parameter(Mandatory)][string]$Path)
    if (-not $global:M365DscKdbxStore) { Open-M365DscSecretStore }
    Import-KdbxYamlCommands
    $configuration = Get-Content -LiteralPath $Path -Raw -ErrorAction Stop | ConvertFrom-Yaml -ErrorAction Stop
    foreach ($name in $configuration.Environments.Keys)
    {
        $environment = $configuration.Environments[$name]
        $recordName = "Environment/$name"
        $metadata = if ($environment.AzTenantId -and $environment.AzSubscriptionId) { $environment }
            elseif (Test-M365DscSecret $recordName) { Get-KdbxJson $recordName }
        if ($metadata)
        {
            Save-M365DscKdbxEnvironmentConfiguration -Path $Path -EnvironmentName $name -Metadata $metadata -PreserveExisting
            Write-Host "Retained '$recordName' identifiers in encrypted KDBX; '$Path' contains only tenant names, workload flags and identity names."
        }
    }
}

function Update-M365DscDatumFromKdbx
{
    param([Parameter(Mandatory)][object]$Datum, [string[]]$EnvironmentName, [switch]$IncludeCredentials, [string[]]$CredentialIdentityName)
    $names = @($Datum.Global.Azure.Environments.Keys)
    if ($EnvironmentName)
    {
        if (@($EnvironmentName | Where-Object { $_ -notin $names }).Count) { throw 'An unknown environment was requested.' }
        $names = @($names | Where-Object { $_ -in $EnvironmentName })
    }
    foreach ($name in $names)
    {
        $target = $Datum.Global.Azure.Environments[$name]
        $recordName = "Environment/$name"
        if (-not (Test-M365DscSecret $recordName))
        {
            Write-Host "Recovering '$name' identifiers from Azure context and saved KDBX application/certificate bindings."
            $context = Connect-M365DscEnvironmentContext -TenantName $target.AzTenantName
            $identities = foreach ($identity in $target.Identities)
            {
                $applicationId = Get-M365DscSecret "Application/$name/$($identity.Name)"
                $certificate = $null
                try
                {
                    $certificate = Get-M365DscStoredCertificate -EnvironmentName $name -IdentityName $identity.Name
                    @{
                        Name = $identity.Name
                        ApplicationId = [Net.NetworkCredential]::new('', $applicationId).Password
                        CertificateThumbprint = $certificate.Thumbprint
                    }
                }
                finally
                {
                    $applicationId.Dispose()
                    if ($certificate)
                    {
                        $certificate.Password.Dispose()
                        [Array]::Clear($certificate.Pfx, 0, $certificate.Pfx.Length)
                    }
                }
            }
            Save-M365DscKdbxEnvironmentConfiguration -Path (Join-Path $script:RepositoryRoot 'source\Global\Azure.yml') `
                -EnvironmentName $name -Metadata @{
                    AzTenantName = $target.AzTenantName
                    AzTenantId = [string]$context.Tenant.Id
                    AzSubscriptionId = [string]$context.Subscription.Id
                    Identities = @($identities)
                }
        }
    }
    # YAML writes invalidate Datum's file cache, so hydrate only after all recovery saves.
    foreach ($name in $names)
    {
        $target = $Datum.Global.Azure.Environments[$name]
        $recordName = "Environment/$name"
        $metadata = Get-KdbxJson $recordName
        if ($metadata.AzTenantName -ne $target.AzTenantName -or
            -not $metadata.AzTenantId -or -not $metadata.AzSubscriptionId)
        {
            throw "KDBX metadata does not match environment '$name'. Run Register Applications for the configured tenant."
        }
        $identities = foreach ($identity in $target.Identities)
        {
            $stored = @($metadata.Identities | Where-Object Name -EQ $identity.Name)
            if ($stored.Count -ne 1 -or -not $stored[0].ApplicationId -or -not $stored[0].CertificateThumbprint)
            {
                throw "Missing or ambiguous KDBX identity '$($identity.Name)' for '$name'. Run Register Applications."
            }
            @{ Name = $identity.Name; ApplicationId = $stored[0].ApplicationId; CertificateThumbprint = $stored[0].CertificateThumbprint }
        }
        if (-not $identities) { throw "Configure identity names for '$name' in Azure.yml." }
        $target.AzTenantId = $metadata.AzTenantId
        $target.AzSubscriptionId = $metadata.AzSubscriptionId
        $target.Identities = @($identities)
    }
    return $Datum
}

function Get-M365DscStoredCertificate
{
    param(
        [Parameter(Mandatory)][string]$EnvironmentName,
        [Parameter(Mandatory)][string]$IdentityName,
        [ValidateSet('Certificate','PendingCertificate')][string]$RecordPrefix = 'Certificate',
        [switch]$AllowExpired
    )
    $name = "$RecordPrefix/$EnvironmentName/$IdentityName"
    $entry = Get-KdbxEntry $name
    if (-not $entry -or -not $entry.Binaries.Get('certificate.pfx')) { throw "Missing certificate attachment for '$name'." }
    $password = Get-M365DscSecret $name
    $pfx = $entry.Binaries.Get('certificate.pfx').ReadData()
    $certificate = $null
    try
    {
        $certificate = [Security.Cryptography.X509Certificates.X509Certificate2]::new(
            $pfx, $password, [Security.Cryptography.X509Certificates.X509KeyStorageFlags]::EphemeralKeySet)
        if (-not $certificate.HasPrivateKey -or (-not $AllowExpired -and $certificate.NotAfter -le [DateTime]::Now) -or $certificate.NotBefore -gt [DateTime]::Now)
        {
            throw "The certificate for '$name' is expired, not yet valid or has no private key."
        }
        return @{ Pfx = $pfx; Password = $password; Thumbprint = $certificate.Thumbprint; NotBefore = $certificate.NotBefore; NotAfter = $certificate.NotAfter }
    }
    catch
    {
        $password.Dispose()
        [Array]::Clear($pfx, 0, $pfx.Length)
        throw
    }
    finally { if ($certificate) { $certificate.Dispose() } }
}

Export-ModuleMember -Function Resolve-M365DscKdbxPath,Open-M365DscSecretStore,Close-M365DscSecretStore,Get-M365DscKdbxProtectedPassword,Clear-M365DscKdbxProtectedPassword,Get-M365DscSecretName,Get-M365DscSecret,Set-M365DscSecret,Test-M365DscSecret,Set-M365DscSecretJson,Remove-M365DscPendingCertificate,Remove-M365DscApplicationBinding,Get-M365DscDeploymentId,Get-M365DscKdbxProjectCredentials,Get-M365DscKdbxProjectSettings,Save-M365DscKdbxEnvironmentConfiguration,Move-M365DscKdbxEnvironmentConfiguration,Update-M365DscDatumFromKdbx,Get-M365DscStoredCertificate
