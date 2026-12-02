task PatchLegacyAADGroupsSettings -Before InitializeModuleFolder {
    & (Join-Path $ProjectPath 'pipelines\scripts\PatchMicrosoft365DscAADGroupsSettings.ps1') -RequiredModulesPath $requiredModulesPath
}

task VerifyLegacyAADGroupsSettings -After InitializeModuleFolder {
    $manifest = Import-PowerShellDataFile -Path (Join-Path $ProjectPath 'RequiredModules.psd1') -ErrorAction Stop
    $pin = $manifest['Microsoft365DSC']
    $version = if ($pin -is [hashtable]) { $pin.Version } else { [string]$pin }
    if ([string]::IsNullOrWhiteSpace($version))
    {
        throw 'RequiredModules.psd1 must pin Microsoft365DSC before verifying the worker workaround.'
    }

    $relativePath = "Microsoft365DSC\$version\Classes\Part01.psm1"
    $sourceHash = Get-FileHash -LiteralPath (Join-Path $requiredModulesPath $relativePath) -ErrorAction Stop
    $installedHash = Get-FileHash -LiteralPath (Join-Path 'C:\Program Files\WindowsPowerShell\Modules' $relativePath) -ErrorAction Stop
    if ($sourceHash.Hash -ne $installedHash.Hash)
    {
        throw "The worker's Microsoft365DSC $version class file does not match the patched source. Check module copy errors before deploying."
    }
    Write-Host "[Compatibility] Verified patched Microsoft365DSC $version on the deployment worker."
}
