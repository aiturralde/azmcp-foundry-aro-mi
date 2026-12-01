@description('Location for the user-assigned managed identity')
param location string = resourceGroup().location

param identityName string = 'azure-mcp-aro'
param entraAppDisplayName string = 'Azure MCP Storage Server API ARO'
param serviceManagementReference string = ''

@description('Existing storage account resource ID')
param storageResourceId string

@description('Existing Foundry project resource ID; its managed identity must be enabled')
param foundryProjectResourceId string

@description('Public OIDC issuer of the existing ARO cluster')
@minLength(1)
param oidcIssuer string

param namespace string = 'azure-mcp'
param serviceAccountName string = 'azure-mcp'

var storageParts = split(storageResourceId, '/')
var foundryParts = split(foundryProjectResourceId, '/')

resource identity 'Microsoft.ManagedIdentity/userAssignedIdentities@2023-01-31' = {
  name: identityName
  location: location
}

resource federation 'Microsoft.ManagedIdentity/userAssignedIdentities/federatedIdentityCredentials@2023-01-31' = {
  parent: identity
  name: 'aro-service-account'
  properties: {
    issuer: oidcIssuer
    subject: 'system:serviceaccount:${namespace}:${serviceAccountName}'
    audiences: ['api://AzureADTokenExchange']
  }
}

module entraApp 'modules/entra-app.bicep' = {
  name: 'aro-entra-app'
  params: {
    entraAppDisplayName: entraAppDisplayName
    entraAppUniqueName: 'azure-mcp-aro-${uniqueString(resourceGroup().id, namespace)}'
    serviceManagementReference: serviceManagementReference
  }
}

// Reuse the storage role module; acaPrincipalId also accepts a user-assigned identity.
module storageRoles 'modules/aca-role-assignment-resource-storage.bicep' = [for roleId in [
  'acdd72a7-3385-48ef-bd42-f606fba81ae7'
  '2a2b9908-6ea1-4ae2-8e65-a410df84e7d1'
]: {
  name: 'aro-storage-${roleId}'
  scope: resourceGroup(storageParts[2], storageParts[4])
  params: {
    storageResourceId: storageResourceId
    acaPrincipalId: identity.properties.principalId
    roleDefinitionId: roleId
  }
}]

module foundryRole 'modules/foundry-role-assignment-entraapp.bicep' = {
  name: 'aro-foundry-role'
  scope: resourceGroup(foundryParts[2], foundryParts[4])
  params: {
    foundryProjectResourceId: foundryProjectResourceId
    entraAppServicePrincipalObjectId: entraApp.outputs.entraAppServicePrincipalObjectId
    entraAppRoleId: entraApp.outputs.entraAppRoleId
  }
}

output AZURE_TENANT_ID string = tenant().tenantId
output AZURE_CLIENT_ID string = identity.properties.clientId
output MANAGED_IDENTITY_RESOURCE_ID string = identity.id
output ENTRA_APP_CLIENT_ID string = entraApp.outputs.entraAppClientId
output ENTRA_APP_OBJECT_ID string = entraApp.outputs.entraAppObjectId
output ENTRA_APP_SERVICE_PRINCIPAL_ID string = entraApp.outputs.entraAppServicePrincipalObjectId
output ENTRA_APP_IDENTIFIER_URI string = entraApp.outputs.entraAppIdentifierUri
