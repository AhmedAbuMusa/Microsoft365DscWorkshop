function Get-M365DscDevelopmentConfiguration
{
    param([Parameter(Mandatory)][string]$Root)
    $azure = Get-Content -LiteralPath (Join-Path $Root 'source\Global\Azure.yml') -Raw -ErrorAction Stop |
        ConvertFrom-Yaml -Ordered -ErrorAction Stop
    $settings = Get-Content -LiteralPath (Join-Path $Root 'source\Global\ProjectSettings.yml') -Raw -ErrorAction Stop |
        ConvertFrom-Yaml -Ordered -ErrorAction Stop
    $environmentName = @($azure.Environments.Keys)[0]
    if (-not $environmentName -or -not $azure.Environments[$environmentName].AzTenantName)
    {
        throw 'Configure at least one tenant in Azure.yml. The first entry is the development VM target.'
    }
    $project = [string]$settings.ProjectName
    if ($project -notmatch '^[A-Za-z][A-Za-z0-9-]{0,30}$')
    {
        throw 'Development VM provisioning requires a ProjectName of 1-31 letters, digits or hyphens, starting with a letter.'
    }
    $options = $settings.DevelopmentVm
    $location = if ($options.Location) { [string]$options.Location } else { [string]$settings.BuildAgents.AzureLocation }
    if (-not $location) { throw 'Set DevelopmentVm.Location or BuildAgents.AzureLocation in ProjectSettings.yml.' }
    $vnetPrefix = if ($options.VnetAddressPrefix) { [string]$options.VnetAddressPrefix } else { '10.250.0.0/16' }
    $vpnPrefix = if ($options.VpnClientAddressPrefix) { [string]$options.VpnClientAddressPrefix } else { '172.29.240.0/24' }
    foreach ($prefix in $vnetPrefix, $vpnPrefix)
    {
        $parts = $prefix -split '/'
        $ip = $null
        if ($parts.Count -ne 2 -or -not [Net.IPAddress]::TryParse($parts[0], [ref]$ip) -or
            $ip.AddressFamily -ne [Net.Sockets.AddressFamily]::InterNetwork -or $parts[0] -cne $ip.ToString())
        {
            throw "Invalid private IPv4 network '$prefix'."
        }
        $bytes = $ip.GetAddressBytes()
        if (-not ($bytes[0] -eq 10 -or ($bytes[0] -eq 172 -and $bytes[1] -ge 16 -and $bytes[1] -le 31) -or
            ($bytes[0] -eq 192 -and $bytes[1] -eq 168)))
        {
            throw "Network '$prefix' must be an RFC1918 private IPv4 range."
        }
        if (($prefix -eq $vnetPrefix -and ($parts[1] -ne '16' -or $bytes[2] -ne 0 -or $bytes[3] -ne 0)) -or
            ($prefix -eq $vpnPrefix -and ($parts[1] -ne '24' -or $bytes[3] -ne 0)))
        {
            throw 'VnetAddressPrefix must be an aligned /16; VpnClientAddressPrefix must be an aligned /24.'
        }
    }
    $vnetOctets = ($vnetPrefix -split '/')[0] -split '\.'
    $vpnOctets = ($vpnPrefix -split '/')[0] -split '\.'
    if (($vnetOctets[0..1] -join '.') -eq ($vpnOctets[0..1] -join '.') -or
        ($vnetOctets[0..1] -join '.') -eq '10.40')
    {
        throw 'Development VNet, VPN client pool and the worker VNet (10.40.0.0/16) must not overlap.'
    }
    if (($vpnOctets[0..1] -join '.') -eq '10.40')
    {
        throw 'The VPN client pool must not overlap the worker VNet (10.40.0.0/16).'
    }
    [pscustomobject]@{
        Project = $project
        Environment = [string]$environmentName
        TenantName = [string]$azure.Environments[$environmentName].AzTenantName
        Location = $location
        VmSize = $(if ($options.VmSize) { [string]$options.VmSize } else { 'Standard_D4s_v5' })
        VnetAddressPrefix = $vnetPrefix
        VpnClientAddressPrefix = $vpnPrefix
        PrivateIp = "$($vnetOctets[0]).$($vnetOctets[1]).0.4"
        Prefix = "$($project.ToLowerInvariant())-development"
        Group = "$project-development-rg"
        DiskGroup = "$project-development-disks-rg"
    }
}

function Get-M365DscMacLaunchCommand
{
    param(
        [Parameter(Mandatory)][string]$Root,
        [Parameter(Mandatory)][ValidateSet('Provision','Restore','Repair','Configure')][string]$Action,
        [AllowEmptyString()][string]$SshConnection
    )
    $windowsHost = '<windows-ssh-host>'
    $parts = @($SshConnection -split '\s+' | Where-Object { $_ })
    $address = $null
    if ($parts.Count -eq 4 -and $parts[3] -eq '22' -and [Net.IPAddress]::TryParse($parts[2], [ref]$address) -and
        -not [Net.IPAddress]::IsLoopback($address) -and -not $address.Equals([Net.IPAddress]::Any) -and
        -not $address.Equals([Net.IPAddress]::IPv6Any) -and -not $address.IsIPv6LinkLocal -and
        $address.ToString() -notmatch '%')
    {
        $windowsHost = if ($address.IsIPv4MappedToIPv6) { $address.MapToIPv4().ToString() } else { $address.ToString() }
    }
    $checkout = $Root.Replace("'", "'`"'`"'")
    return @"
windows_ssh_host='$windowsHost'
windows_checkout='$checkout'
windows_scp_checkout=`$(printf '%s' "`$windows_checkout" | tr '\\' '/')
case "`$windows_ssh_host" in
  *@*:*) windows_scp_host="`${windows_ssh_host%%@*}@[`${windows_ssh_host#*@}]" ;;
  *:*) windows_scp_host="[`$windows_ssh_host]" ;;
  *) windows_scp_host="`$windows_ssh_host" ;;
esac
scp "`${windows_scp_host}:`${windows_scp_checkout}/lab/macos/Start-DevelopmentVm.ps1" ~/Start-DevelopmentVm.ps1 &&
pwsh -NoProfile -File ~/Start-DevelopmentVm.ps1 \
  -WindowsSshHost "`$windows_ssh_host" \
  -WindowsCheckoutPath "`$windows_checkout" \
  -Action $Action
"@
}

function ConvertTo-M365DscDevelopmentPublicKey
{
    param([Parameter(Mandatory)][string]$Value)
    $parts = $Value.Trim() -split '\s+'
    if ($parts.Count -lt 2 -or $parts[0] -cnotin 'ssh-ed25519', 'ssh-rsa' -or
        $parts[1] -notmatch '^[A-Za-z0-9+/]+={0,2}$')
    {
        throw 'Paste only an OpenSSH .pub key (ssh-ed25519 or ssh-rsa), never a private key or authorized_keys options.'
    }
    $bytes = [Convert]::FromBase64String($parts[1])
    if ($bytes.Length -lt 8) { throw 'The SSH public key is incomplete.' }
    $length = ([int]$bytes[0] -shl 24) -bor ([int]$bytes[1] -shl 16) -bor ([int]$bytes[2] -shl 8) -bor $bytes[3]
    if ($length -ne $parts[0].Length -or $bytes.Length -le (4 + $length) -or
        [Text.Encoding]::ASCII.GetString($bytes, 4, $length) -cne $parts[0])
    {
        throw 'The SSH public key encoding does not match its key type.'
    }
    $offset = 4 + $length
    $fieldCount = if ($parts[0] -ceq 'ssh-ed25519') { 1 } else { 2 }
    for ($field = 0; $field -lt $fieldCount; $field++)
    {
        if ($offset + 4 -gt $bytes.Length) { throw 'The SSH public key is truncated.' }
        $fieldLength = ([int]$bytes[$offset] -shl 24) -bor ([int]$bytes[$offset + 1] -shl 16) -bor
            ([int]$bytes[$offset + 2] -shl 8) -bor $bytes[$offset + 3]
        $offset += 4
        if ($fieldLength -le 0 -or $fieldLength -gt $bytes.Length - $offset -or
            ($parts[0] -ceq 'ssh-ed25519' -and $fieldLength -ne 32))
        {
            throw 'The SSH public key contains an invalid key field.'
        }
        $offset += $fieldLength
    }
    if ($offset -ne $bytes.Length) { throw 'The SSH public key contains trailing data.' }
    return "$($parts[0]) $($parts[1])"
}

function Invoke-M365DscDevelopmentKeygen
{
    param([Parameter(Mandatory)][string]$Executable, [Parameter(Mandatory)][AllowEmptyString()][string[]]$Arguments, [switch]$Display, [switch]$Interactive)
    $PSNativeCommandUseErrorActionPreference = $false
    if ($Display)
    {
        & $Executable @Arguments | Out-Host
        return [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = $null }
    }
    $output = if ($Interactive) { @(& $Executable @Arguments) } else { @(& $Executable @Arguments 2>$null) }
    return [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = ($output -join "`n") }
}

function Initialize-M365DscWindowsDevelopmentKey
{
    param([Parameter(Mandatory)][string]$KeyPath)
    $command = Get-Command ssh-keygen -CommandType Application -ErrorAction Stop
    $directory = Split-Path -Path $KeyPath -Parent
    if (-not (Test-Path -LiteralPath $directory -PathType Container))
    {
        $null = New-Item -ItemType Directory -Path $directory -ErrorAction Stop
    }
    foreach ($path in $KeyPath, "$KeyPath.pub")
    {
        $item = Get-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
        if ($item -and ($item.Attributes -band [IO.FileAttributes]::ReparsePoint))
        {
            throw "SSH key path '$path' is a link; it will not be used or changed."
        }
    }
    $privateExists = Test-Path -LiteralPath $KeyPath -PathType Leaf
    $publicExists = Test-Path -LiteralPath "$KeyPath.pub" -PathType Leaf
    if ($privateExists -ne $publicExists)
    {
        throw 'Only one SSH key file exists. Neither file was overwritten; resolve the incomplete pair before retrying.'
    }
    if (-not $privateExists)
    {
        Write-Host 'Creating an SSH key on this Windows client. Enter a non-empty passphrase when ssh-keygen prompts.'
        $generated = Invoke-M365DscDevelopmentKeygen -Executable $command.Source `
            -Arguments @('-t','ed25519','-a','100','-f',$KeyPath,'-C','m365dsc-development') -Display
        if ($generated.ExitCode -ne 0) { throw 'SSH key generation failed or was cancelled; no Azure VM was provisioned.' }
    }
    $unprotected = Invoke-M365DscDevelopmentKeygen -Executable $command.Source -Arguments @('-y','-P','','-f',$KeyPath)
    if ($unprotected.ExitCode -eq 0)
    {
        throw "The SSH private key has no passphrase. Protect '$KeyPath' with ssh-keygen -p before retrying."
    }
    Write-Host 'Unlock the Windows SSH key to verify it matches its public key.'
    $derived = Invoke-M365DscDevelopmentKeygen -Executable $command.Source -Arguments @('-y','-f',$KeyPath) -Interactive
    if ($derived.ExitCode -ne 0) { throw 'Unable to unlock or read the Windows SSH key. No Azure VM was provisioned.' }
    $derivedKey = ConvertTo-M365DscDevelopmentPublicKey -Value $derived.Output
    $publicKey = ConvertTo-M365DscDevelopmentPublicKey -Value (Get-Content -LiteralPath "$KeyPath.pub" -Raw -ErrorAction Stop)
    if ($derivedKey -cne $publicKey) { throw 'The Windows public and private keys do not match. Neither key was changed.' }
    return $publicKey
}

function Set-M365DscDevelopmentSshConfig
{
    param(
        [Parameter(Mandatory)][string]$ConfigPath,
        [Parameter(Mandatory)][string]$KeyPath,
        [Parameter(Mandatory)][string]$PrivateIp
    )
    $address = $null
    if (-not [Net.IPAddress]::TryParse($PrivateIp, [ref]$address) -or
        $address.AddressFamily -ne [Net.Sockets.AddressFamily]::InterNetwork -or
        $address.ToString() -cne $PrivateIp)
    {
        throw 'The development VM does not have a valid IPv4 address; SSH config was not changed.'
    }
    if ($KeyPath -match '["\r\n]') { throw 'SSH key path contains unsupported quote or newline characters.' }
    $item = Get-Item -LiteralPath $ConfigPath -Force -ErrorAction SilentlyContinue
    if ($item -and ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) { throw 'SSH config is a link and will not be changed.' }
    $original = if ($item) { [IO.File]::ReadAllText($ConfigPath) } else { '' }
    $begin = '# BEGIN M365DSC DEVELOPMENT'
    $end = '# END M365DSC DEVELOPMENT'
    $pattern = '(?ms)^# BEGIN M365DSC DEVELOPMENT\r?\n.*?^# END M365DSC DEVELOPMENT(?:\r?\n|$)'
    $matches = [regex]::Matches($original, $pattern)
    if ($matches.Count -gt 1 -or ([regex]::Matches($original, [regex]::Escape($begin)).Count -ne $matches.Count) -or
        ([regex]::Matches($original, [regex]::Escape($end)).Count -ne $matches.Count))
    {
        throw 'SSH config has malformed or duplicate development blocks; no changes were made.'
    }
    $remaining = [regex]::Replace($original, $pattern, '')
    if ($remaining -match '(?im)^\s*Host\s*(?:\s|=)\s*[^\r\n]*\bm365dsc-development\b')
    {
        throw 'SSH config already defines m365dsc-development outside the managed block; no changes were made.'
    }
    $keyForConfig = $KeyPath.Replace('\', '/')
    $block = @(
        $begin
        'Host m365dsc-development'
        "    HostName $PrivateIp"
        '    User developer'
        "    IdentityFile `"$keyForConfig`""
        '    IdentitiesOnly yes'
        $end
        ''
    ) -join "`n"
    $temporary = Join-Path (Split-Path $ConfigPath -Parent) ('.m365dsc-config-' + [guid]::NewGuid().ToString('N'))
    try
    {
        [IO.File]::WriteAllText($temporary, $block + $remaining, [Text.UTF8Encoding]::new($false))
        [IO.File]::Move($temporary, $ConfigPath, $true)
    }
    finally
    {
        if (Test-Path -LiteralPath $temporary -PathType Leaf) { Remove-Item -LiteralPath $temporary -ErrorAction Stop }
    }
}

function Get-M365DscDevelopmentSecretJson
{
    param([Parameter(Mandatory)][string]$Name)
    $secret = Get-M365DscSecret -Name $Name
    try { [Net.NetworkCredential]::new('', $secret).Password | ConvertFrom-Json -AsHashtable -ErrorAction Stop }
    finally { $secret.Dispose() }
}

function Assert-M365DscDevelopmentOwnership
{
    param([Parameter(Mandatory)][object]$Resource, [Parameter(Mandatory)][hashtable]$Tags)
    foreach ($key in $Tags.Keys)
    {
        if (-not $Resource.Tags -or $Resource.Tags[$key] -ne $Tags[$key])
        {
            throw "Resource '$($Resource.Name)' has missing or conflicting '$key' ownership. No automatic adoption or deletion is allowed."
        }
    }
}

function Get-M365DscDevelopmentGroup
{
    param([Parameter(Mandatory)][string]$Name)
    # Listing distinguishes an absent group from an authorization or service failure.
    $groups = @(Get-AzResourceGroup -ErrorAction Stop | Where-Object ResourceGroupName -EQ $Name)
    if ($groups.Count -gt 1) { throw "Ambiguous development resource group '$Name'." }
    if ($groups.Count) { return $groups[0] }
}

function New-M365DscDevelopmentSshCommand
{
    param(
        [Parameter(Mandatory)][string]$Root,
        [Parameter(Mandatory)][string]$PublicKey,
        [Parameter(Mandatory)][string]$VpnClientAddressPrefix
    )
    $script = Get-Content -LiteralPath (Join-Path $Root 'lab\templates\Configure Development Ssh.ps1') -Raw -ErrorAction Stop
    $script = $script.Replace('__SSH_PUBLIC_KEY__', $PublicKey).Replace('__VPN_CLIENT_CIDR__', $VpnClientAddressPrefix)
    $bytes = [Text.Encoding]::UTF8.GetBytes($script)
    $stream = [IO.MemoryStream]::new()
    try
    {
        $gzip = [IO.Compression.GZipStream]::new($stream, [IO.Compression.CompressionMode]::Compress, $true)
        try { $gzip.Write($bytes, 0, $bytes.Length) }
        finally { $gzip.Dispose() }
        $encoded = [Convert]::ToBase64String($stream.ToArray())
    }
    finally { $stream.Dispose() }
    $command = 'powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -Command "$ErrorActionPreference=''Stop'';$b=[Convert]::FromBase64String(''{0}'');$m=[IO.MemoryStream]::new($b);$z=[IO.Compression.GZipStream]::new($m,[IO.Compression.CompressionMode]::Decompress);$f=[IO.File]::Create(''C:\Windows\Temp\configure-dev-ssh.ps1'');try{{$z.CopyTo($f)}}finally{{$f.Dispose();$z.Dispose();$m.Dispose()}};& ''C:\Windows\Temp\configure-dev-ssh.ps1''"' -f $encoded
    if ($command.Length -gt 7500)
    {
        throw "The development SSH extension command is too long ($($command.Length) characters; maximum 7500). No deployment was attempted."
    }
    return $command
}

function Repair-M365DscDevelopmentSshExtension
{
    param(
        [Parameter(Mandatory)][object]$Configuration,
        [Parameter(Mandatory)][object]$Vm,
        [Parameter(Mandatory)][hashtable]$Tags,
        [Parameter(Mandatory)][string]$PublicKey,
        [Parameter(Mandatory)][string]$Root
    )
    $gateway = Get-AzResource -ResourceGroupName $Configuration.Group -ResourceType 'Microsoft.Network/virtualNetworkGateways' `
        -Name "$($Configuration.Prefix)-vpn" -ExpandProperties -ErrorAction Stop
    if (-not $gateway) { throw 'The development VPN gateway was not found. No repair was attempted.' }
    Assert-M365DscDevelopmentOwnership -Resource $gateway -Tags $Tags
    $prefixes = @($gateway.Properties.vpnClientConfiguration.vpnClientAddressPool.addressPrefixes)
    if ($gateway.Properties.provisioningState -ne 'Succeeded' -or
        $prefixes.Count -ne 1 -or $prefixes[0] -ne $Configuration.VpnClientAddressPrefix)
    {
        throw 'The development VPN gateway is not ready or its client range differs from the configuration. No repair was attempted.'
    }
    $extensionId = "$($Vm.Id)/extensions/ConfigurePrivateSsh"
    $extension = Get-AzResource -ResourceId $extensionId -ExpandProperties -ErrorAction Stop
    if (-not $extension) { throw 'The development SSH extension was not found. No repair was attempted.' }
    Assert-M365DscDevelopmentOwnership -Resource $extension -Tags $Tags
    if ($extension.Properties.publisher -ne 'Microsoft.Compute' -or $extension.Properties.type -ne 'CustomScriptExtension')
    {
        throw 'The existing development SSH extension has an unexpected publisher or type. No repair was attempted.'
    }

    $command = New-M365DscDevelopmentSshCommand -Root $Root -PublicKey $PublicKey -VpnClientAddressPrefix $Configuration.VpnClientAddressPrefix
    $properties = @{
        publisher = 'Microsoft.Compute'
        type = 'CustomScriptExtension'
        typeHandlerVersion = '1.10'
        autoUpgradeMinorVersion = $true
        forceUpdateTag = [guid]::NewGuid().ToString()
        protectedSettings = @{ commandToExecute = $command }
    }
    $extensionTags = @{}
    foreach ($key in $extension.Tags.Keys) { $extensionTags[$key] = $extension.Tags[$key] }
    Write-Host 'Repairing the existing development SSH extension. This can take several minutes.'
    $job = Set-AzResource -ResourceId $extensionId -ApiVersion '2023-09-01' -Properties $properties `
        -Tag $extensionTags -Force -AsJob -ErrorAction Stop
    try
    {
        $timer = [Diagnostics.Stopwatch]::StartNew()
        while (-not (Wait-Job -Job $job -Timeout 15))
        {
            Write-Host "Development SSH extension repair is still running ($([int]$timer.Elapsed.TotalSeconds)s elapsed)."
        }
        try { $null = Receive-Job -Job $job -ErrorAction Stop }
        catch
        {
            $failure = $_
            try
            {
                $status = Get-AzVMExtension -ResourceGroupName $Configuration.Group -VMName $Vm.Name -Name 'ConfigurePrivateSsh' -Status -ErrorAction Stop
                foreach ($entry in @($status.Statuses) + @($status.SubStatuses))
                {
                    if ($entry.Message -and ($entry.Code -match 'failed|StdErr'))
                    {
                        Write-Warning "Development SSH extension $($entry.Code): $($entry.Message)"
                    }
                }
            }
            catch { Write-Warning "Could not retrieve development SSH extension diagnostics: $($_.Exception.Message)" }
            throw $failure
        }
        if ($job.State -ne 'Completed') { throw "Development SSH repair job ended in state '$($job.State)'." }
    }
    finally { Remove-Job -Job $job -Force -ErrorAction Stop }
    $updated = Get-AzResource -ResourceId $extensionId -ExpandProperties -ErrorAction Stop
    if (-not $updated -or $updated.Properties.provisioningState -ne 'Succeeded')
    {
        throw 'The development SSH extension did not reach Succeeded. Inspect its Azure instance view before retrying.'
    }
}

function Assert-M365DscDevelopmentGroup
{
    param([Parameter(Mandatory)][object]$Configuration, [Parameter(Mandatory)][hashtable]$Tags)
    $group = Get-M365DscDevelopmentGroup -Name $Configuration.Group
    if (-not $group) { return }
    Assert-M365DscDevelopmentOwnership -Resource $group -Tags $Tags
    $resources = @(Get-AzResource -ResourceGroupName $Configuration.Group -ErrorAction Stop)
    $vmResource = @($resources | Where-Object ResourceType -EQ 'Microsoft.Compute/virtualMachines')
    if ($vmResource.Count -gt 1) { throw 'Multiple VMs exist in the dedicated development group; automatic lifecycle changes are refused.' }
    $osDiskId = $null
    if ($vmResource.Count -eq 1)
    {
        Assert-M365DscDevelopmentOwnership -Resource $vmResource[0] -Tags $Tags
        if ($vmResource[0].Name -ne "$($Configuration.Prefix)-vm") { throw 'An unexpected VM exists in the development group.' }
        $vm = Get-AzVM -ResourceGroupName $Configuration.Group -Name $vmResource[0].Name -ErrorAction Stop
        $osDiskId = $vm.StorageProfile.OsDisk.ManagedDisk.Id
        if ($vm.StorageProfile.DataDisks.Count -gt 0) { throw 'Additional data disks are attached. Back them up and detach them before lifecycle changes.' }
    }
    foreach ($resource in $resources)
    {
        # Azure creates the fresh image OS disk without the VM's tags. Only its explicit attachment is accepted.
        if ($osDiskId -and $resource.ResourceId -eq $osDiskId -and
            $resource.Name -eq "$($Configuration.Prefix)-vm-osdisk" -and -not $resource.Tags.Count) { continue }
        if ($vmResource.Count -eq 1 -and -not $resource.Tags.Count -and
            $resource.ResourceType -eq 'Microsoft.Compute/virtualMachines/extensions' -and
            $resource.ResourceId -eq "$($vmResource[0].ResourceId)/extensions/MDE.Windows")
        {
            $defender = Get-AzResource -ResourceId $resource.ResourceId -ExpandProperties -ErrorAction Stop
            if ($defender -and $defender.Properties.publisher -eq 'Microsoft.Azure.AzureDefenderForServers' -and
                $defender.Properties.type -eq 'MDE.Windows') { continue }
        }
        Assert-M365DscDevelopmentOwnership -Resource $resource -Tags $Tags
    }
}

function Assert-M365DscDevelopmentRecoveryDisk
{
    param(
        [Parameter(Mandatory)][object]$Disk,
        [Parameter(Mandatory)][object]$Configuration,
        [Parameter(Mandatory)][hashtable]$Tags,
        [Parameter(Mandatory)][string]$Location
    )
    Assert-M365DscDevelopmentOwnership -Resource $Disk -Tags $Tags
    if ($Disk.ResourceGroupName -ne $Configuration.DiskGroup -or $Disk.OsType -ne 'Windows' -or
        $Disk.HyperVGeneration -ne 'V2' -or $Disk.ManagedBy -or $Disk.ProvisioningState -ne 'Succeeded' -or
        ($Disk.Location -replace '\s', '') -ne ($Location -replace '\s', '') -or
        $Disk.Tags['RecoveryDisk'] -ne 'true')
    {
        throw 'Recovery requires an unattached, successfully provisioned, owned Gen2 Windows recovery disk in the dedicated disk group and configured region.'
    }
}

function Save-M365DscDevelopmentDisk
{
    param([Parameter(Mandatory)][object]$Configuration, [Parameter(Mandatory)][hashtable]$Tags)
    Assert-M365DscDevelopmentGroup -Configuration $Configuration -Tags $Tags
    $vm = Get-AzVM -ResourceGroupName $Configuration.Group -Name "$($Configuration.Prefix)-vm" -ErrorAction Stop
    if ($vm.StorageProfile.DataDisks.Count -gt 0) { throw 'Preservation supports the OS disk only. Back up attached data disks separately.' }
    $null = Stop-AzVM -ResourceGroupName $Configuration.Group -Name $vm.Name -Force -ErrorAction Stop
    $status = Get-AzVM -ResourceGroupName $Configuration.Group -Name $vm.Name -Status -ErrorAction Stop
    if ('PowerState/deallocated' -notin $status.Statuses.Code) { throw 'The development VM is not deallocated; no disk was copied or resource group deleted.' }
    $source = Get-AzDisk -ResourceGroupName $Configuration.Group -DiskName $vm.StorageProfile.OsDisk.Name -ErrorAction Stop
    $diskGroup = Get-M365DscDevelopmentGroup -Name $Configuration.DiskGroup
    if ($diskGroup) { Assert-M365DscDevelopmentOwnership -Resource $diskGroup -Tags $Tags }
    else { $null = New-AzResourceGroup -Name $Configuration.DiskGroup -Location $source.Location -Tag $Tags -ErrorAction Stop }
    $diskTags = $Tags.Clone()
    $diskTags.RecoveryDisk = 'true'
    $name = "$($Configuration.Prefix)-os-$([datetime]::UtcNow.ToString('yyyyMMddHHmmss'))-$([guid]::NewGuid().ToString('N').Substring(0,6))"
    $copy = New-AzDiskConfig -Location $source.Location -CreateOption Copy -SourceResourceId $source.Id `
        -OsType Windows -HyperVGeneration V2 -SkuName Premium_LRS -Tag $diskTags `
        -NetworkAccessPolicy DenyAll -PublicNetworkAccess Disabled -ErrorAction Stop
    $null = New-AzDisk -ResourceGroupName $Configuration.DiskGroup -DiskName $name -Disk $copy -ErrorAction Stop
    $saved = Get-AzDisk -ResourceGroupName $Configuration.DiskGroup -DiskName $name -ErrorAction Stop
    Assert-M365DscDevelopmentRecoveryDisk -Disk $saved -Configuration $Configuration -Tags $Tags -Location $source.Location
    if ($saved.CreationData.SourceResourceId -ne $source.Id -or $saved.DiskSizeGB -ne $source.DiskSizeGB)
    {
        throw 'Recovery disk copy verification failed. The active resource group was NOT deleted.'
    }
    Write-Host "Verified independent recovery OS disk: $($saved.Id). Its storage remains billable."
    return $saved
}

function Remove-M365DscDevelopmentGroup
{
    param([Parameter(Mandatory)][object]$Configuration, [Parameter(Mandatory)][hashtable]$Tags, [switch]$Preserve)
    Assert-M365DscDevelopmentGroup -Configuration $Configuration -Tags $Tags
    if (-not (Get-M365DscDevelopmentGroup -Name $Configuration.Group))
    {
        if ($Preserve) { throw 'No active development group exists to preserve. Previously saved disks, if any, remain in the recovery group.' }
        Write-Host "Development group '$($Configuration.Group)' is already absent."
        return
    }
    if ($Preserve) { $null = Save-M365DscDevelopmentDisk -Configuration $Configuration -Tags $Tags }
    Assert-M365DscDevelopmentGroup -Configuration $Configuration -Tags $Tags
    $null = Remove-AzResourceGroup -Name $Configuration.Group -Force -ErrorAction Stop
    if (Get-M365DscDevelopmentGroup -Name $Configuration.Group) { throw 'Development resource group deletion has not completed.' }
    Write-Host 'Development VM, active OS disk, VPN gateway, NAT and network resources removed. Independently saved recovery disks were not deleted.'
}
