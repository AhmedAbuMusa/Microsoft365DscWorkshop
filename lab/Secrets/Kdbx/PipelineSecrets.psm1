# Compatibility facade for callers that previously imported publishing and worker APIs together.
Import-Module "$PSScriptRoot\PipelinePublisher.psm1" -Force -ErrorAction Stop
Import-Module "$PSScriptRoot\..\..\..\pipelines\scripts\PipelineCredentials.psm1" -Force -ErrorAction Stop

Export-ModuleMember -Function ConvertTo-M365DscPipelineSecureString, ConvertFrom-M365DscPipelineMetadata, Update-M365DscDatumFromPipelineMetadata, Get-M365DscPipelineTenantIdentifierMap, Get-M365DscPipelineEnvironment, Import-M365DscPipelineCertificate, Remove-M365DscPipelineCertificate, Set-M365DscPipelineResourceAuthorization, Publish-M365DscKdbxPipelineSecrets
