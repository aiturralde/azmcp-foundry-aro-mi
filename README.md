# Azure MCP Server - ARO or ACA with Managed Identity

This document explains how to deploy the [Azure MCP Server 2.0-beta](https://mcr.microsoft.com/product/azure-sdk/azure-mcp) as a remote MCP server accessible over HTTPS. This enables AI agents from [Microsoft Foundry](https://azure.microsoft.com/products/ai-foundry) and [Microsoft Copilot Studio](https://www.microsoft.com/microsoft-copilot/microsoft-copilot-studio) to securely invoke MCP tool calls that perform Azure operations on your behalf.

This repository supports two deployment targets: an **existing Azure Red Hat OpenShift (ARO) cluster**, using Workload Identity, or **Azure Container Apps (ACA)**, using the original Azure Developer CLI (`azd`) template. Both enable read-only Storage tools and require Entra authentication for incoming requests.

## Deploy to an existing ARO cluster

The ARO flow does **not** create or modify the cluster configuration and does **not** deploy ACA. It targets Azure public cloud. Run the following commands from the repository root in **PowerShell 7+** (Windows, Linux, or macOS).

### ARO prerequisites

- Azure CLI (`az`), its Bicep compiler (`az bicep install`, or `az bicep upgrade` for an existing installation), and the OpenShift CLI (`oc`) on `PATH`. `azd` is not required for ARO.
- An existing ARO **managed identity cluster** with a public HTTPS OIDC issuer and a working `pod-identity-webhook` in `openshift-cloud-credential-operator`. See [Microsoft's ARO Workload Identity setup](https://learn.microsoft.com/azure/openshift/howto-deploy-configure-application). Older service-principal clusters without these capabilities are **not supported by this flow**; configure a supported cluster first. Merely assigning a managed identity to ARO nodes is not sufficient.
- An Azure resource group for the MCP identity and deployment, an existing Storage Account, and an existing Microsoft Foundry project with its managed identity enabled. All must be in the same Entra tenant. The ARO cluster and MCP resource group must be in the selected Azure subscription; Storage and Foundry may be in other subscriptions where you have permissions.
- Azure permissions to create user-assigned managed identities and deployments in the MCP resource group, and to assign **Reader** and **Storage Blob Data Reader** at the target Storage Account (for example, Contributor plus Role Based Access Control Administrator at the appropriate scopes).
- Entra permissions to create applications/service principals and grant the app role to the Foundry project identity. Azure subscription Owner alone does **not** grant Microsoft Graph permissions; the reused Graph Bicep modules require suitable tenant permissions/admin consent.
- An `oc login` session with permissions to create namespaces and manage Deployments, ServiceAccounts, Services and Routes, and to read `authentication/cluster` and the webhook Deployment. No `anyuid` or privileged SCC is required: OpenShift selects the pod UID under its restricted SCC.
- Network access from your workstation to the ARO API and from the pods to Microsoft Entra, Azure Resource Manager, Storage and the image registry. Entra must reach the cluster's public OIDC discovery/JWKS endpoints. Private Storage requires working DNS/private endpoint access from ARO.
- A default OpenShift ingress domain with a trusted TLS certificate. Foundry must be able to resolve and reach the Route over HTTPS; a private ARO ingress is not automatically reachable from Foundry.

### Commands to deploy

Replace the example IDs and names. Create a **dedicated** MCP resource group, not the ARO-managed infrastructure resource group:

```powershell
az login
az account set --subscription "<subscription-id>"
az bicep install
az group create --name "rg-azure-mcp" --location "eastus"

# Retrieve the API URL, then authenticate using your OpenShift credentials/SSO.
az aro show --resource-group "<aro-resource-group>" --name "<aro-cluster>" --query apiserverProfile.url -o tsv
oc login "https://api.<cluster-domain>:6443"

$deployment = .\scripts\deploy-aro.ps1 `
  -ResourceGroup "rg-azure-mcp" `
  -AroResourceGroup "<aro-resource-group>" `
  -AroClusterName "<aro-cluster>" `
  -StorageResourceId "/subscriptions/<subscription-id>/resourceGroups/<storage-rg>/providers/Microsoft.Storage/storageAccounts/<storage-name>" `
  -FoundryProjectResourceId "/subscriptions/<subscription-id>/resourceGroups/<foundry-rg>/providers/Microsoft.CognitiveServices/accounts/<account>/projects/<project>"

$deployment | Format-List
```

The script checks that the current `oc` context matches the requested ARO cluster before changing resources. It uses that captured context and the selected subscription throughout without switching either. Then it:

1. Deploys `infra/aro.bicep`: user-assigned managed identity, federated credential bound to `system:serviceaccount:azure-mcp:azure-mcp`, Storage RBAC, Entra API registration, and the Foundry project app-role assignment.
2. Processes and applies `openshift/azure-mcp.yaml`: namespace, annotated ServiceAccount, Deployment, Service and HTTPS Route.
3. Restarts the Deployment to refresh identity annotations/image tags, waits for rollout and checks Route admission. TCP probes check process availability, not successful Azure authentication; validate a Storage tool call through your agent afterward.

No client secret is generated or stored in Kubernetes. The ARO webhook injects `AZURE_CLIENT_ID`, `AZURE_TENANT_ID` and `AZURE_FEDERATED_TOKEN_FILE`; Azure MCP explicitly uses `WorkloadIdentityCredential` for outgoing calls. The **incoming** Entra API client ID is separate from the **outgoing** managed identity client ID.

Optional script parameters:

| Parameter | Default / purpose |
| --- | --- |
| `-Namespace` | `azure-mcp`; also used in the federated credential subject |
| `-IdentityName` | `azure-mcp-<namespace>`; use a distinct identity per cluster/namespace deployment |
| `-Image` | `mcr.microsoft.com/azure-sdk/azure-mcp:latest`; use a tested immutable tag or digest for repeatable deployments |
| `-ServiceManagementReference` | Empty; pass the Service Tree GUID if your tenant requires it |

Rerun the same command with the same resource group, namespace and identity name to update the deployment. The ARO flow disables MCP telemetry and does not create Application Insights. Storage tools remain `--read-only`; the Entra role name `Mcp.Tools.ReadWrite.All` does not override that server restriction or Storage RBAC.

The Route terminates TLS at the OpenShift router and redirects external HTTP to HTTPS. Router-to-pod traffic is HTTP on port 8080, **not end-to-end TLS**. The template enables forwarded headers for OAuth metadata behind that proxy; only trusted ingress should reach the backend. Apply cluster-specific NetworkPolicies as needed to prevent direct untrusted pod access.

### Connect and verify

Use `$deployment.MCP_SERVER_URL` as the Remote MCP Server endpoint and `$deployment.ENTRA_APP_CLIENT_ID` as the audience in the [Foundry connection steps below](#using-azure-mcp-server-from-microsoft-foundry-agent). Select **Microsoft Entra > Project Managed Identity**. Do not use the outgoing managed identity client ID as the audience.

```powershell
oc -n azure-mcp get pods,service,route
oc -n azure-mcp logs deployment/azure-mcp --tail=100
# Inspect webhook-injected environment variables and projected token volume.
oc -n azure-mcp describe pod -l app=azure-mcp
# Without a bearer token, the protected endpoint should reject the request (401).
curl.exe -i -H "Accept: application/json, text/event-stream" "$($deployment.MCP_SERVER_URL)"
```

On Linux/macOS, use `curl` instead of `curl.exe`. Verify that a Foundry agent can list/read blobs on the specified Storage Account. RBAC and federation can take several minutes to propagate; if needed, wait and rerun. TCP readiness alone is not proof of working authentication.

### ARO troubleshooting and cleanup

- **Missing issuer or webhook:** follow the linked ARO Workload Identity guide; this script does not install cluster-wide identity components or migrate a service-principal cluster.
- **Federation/token errors:** compare `oc get authentication cluster -o jsonpath='{.spec.serviceAccountIssuer}'` with the identity's federated credential issuer. The subject must exactly match your namespace and `azure-mcp` ServiceAccount, and the audience must be `api://AzureADTokenExchange`. Confirm the pod has the injected variables and token volume.
- **Storage 403:** check identity RBAC, propagation, Storage firewall and private DNS/network reachability. The roles do not bypass Storage network restrictions.
- **Pending pods or failed rollout:** inspect `oc -n azure-mcp describe pod -l app=azure-mcp` and logs. Verify registry egress, image compatibility with arbitrary OpenShift UIDs, SCC and available resources. Do not solve this by granting privileged/`anyuid` access.
- **Route/certificate/connectivity errors:** inspect `oc -n azure-mcp describe route azure-mcp`, router admission, ingress certificate trust, DNS and connectivity from the actual client.

Remove only the MCP workload (substitute your namespace and identity name if customized):

```powershell
oc -n azure-mcp delete route,service,deployment,serviceaccount azure-mcp
az identity delete --resource-group "rg-azure-mcp" --name "azure-mcp-azure-mcp"
az ad app delete --id "<ENTRA_APP_OBJECT_ID from deployment output>"
```

Also delete the two Storage RBAC assignments for the deleted identity from **Storage Account > Access control (IAM)**. Deleting the Entra application removes its associated service principal/app-role grants; deleting the managed identity removes its federated credential. Delete the namespace only if it was dedicated to MCP and contains nothing else. ARM deployment-history deletion does not delete deployed resources. Do **not** delete the ARO cluster, Storage Account or Foundry project, and do not use `azd down` for the ARO flow.

> If you have feedback for this template, please open an issue in the [microsoft/mcp](https://github.com/microsoft/mcp) repo.

## ACA prerequisites

- Azure subscription with **Owner** or **User Access Administrator** permissions
- [Azure Developer CLI (azd)](https://learn.microsoft.com/azure/developer/azure-developer-cli/install-azd)
- The list of Azure MCP Server tool areas (namespaces) you wish to enable (see [azmcp-commands.md](https://github.com/microsoft/mcp/blob/main/servers/Azure.Mcp.Server/docs/azmcp-commands.md)). This reference template uses the `storage` namespace

## ACA quick start (original flow)

This reference template deploys the Azure MCP Server with **read-only** Azure Storage tools enabled, accessible over HTTPS transport. For details on customizing server startup flags and configuration, see [Azure MCP Server documentation](https://github.com/microsoft/mcp/blob/main/servers/Azure.Mcp.Server/docs/azmcp-commands.md).

```bash
azd up
```

You'll be prompted for:
- **Storage Account Resource ID** - The Azure resource ID of the storage account the MCP server will access
- **Microsoft Foundry Project Resource ID** - The Azure resource ID of the Microsoft Foundry project for agent integration

## What Gets Deployed on ACA

- **Container App** - Runs Azure MCP Server with storage namespace
- **Role Assignments** - Container App managed identity granted roles for outbound authentication to the storage account specified by the input storage resource ID:
  - Reader (read-only access to storage account properties)
  - Storage Blob Data Reader (read-only access to blob data)
- **Entra App Registration** - For incoming OAuth 2.0 authentication from clients (e.g., agents) with `Mcp.Tools.ReadWrite.All` role. This role is assigned to the managed identity of the Microsoft Foundry project specified by the input Microsoft Foundry resource ID
- **Application Insights** - Telemetry and monitoring

### Deployment Outputs

After deployment, retrieve `azd` outputs:

```bash
azd env get-values
```

Among the output there are useful values for the subsequent steps. Here is an example of these values.

```
CONTAINER_APP_URL="https://azure-mcp-storage-server.wonderfulazmcp-a9561afd.eastus2.azurecontainerapps.io"
ENTRA_APP_CLIENT_ID="c3248eaf-3bdd-4ca7-9483-4fcf213e4d4d"
ENTRA_APP_IDENTIFIER_URI="api://c3248eaf-3bdd-4ca7-9483-4fcf213e4d4d"
ENTRA_APP_OBJECT_ID="a89055df-ccfc-4aef-a7c6-9561bc4c5386"
ENTRA_APP_ROLE_ID="3e60879b-a1bd-5faf-bb8c-cb55e3bfeeb8"
ENTRA_APP_SERVICE_PRINCIPAL_ID="31b42369-583b-40b7-a535-ad343f75e463"
```

## Using Azure MCP Server from Microsoft Foundry Agent

Once deployed, connect your Microsoft Foundry agent to the Azure MCP Server running on ARO or Azure Container Apps. The agent will authenticate using its managed identity and gain access to the configured Azure Storage tools.

1. Get the server URL: `MCP_SERVER_URL` from the ARO script, or `CONTAINER_APP_URL` from `azd` for ACA.
2. Get `ENTRA_APP_CLIENT_ID` from the same deployment output.
3. Navigate to your Foundry project: https://ai.azure.com/nextgen
4. Go to **Build** → **Create agent**
5. Select the **+ Add** in the tools section
6. Select the **Custom** tab
7. Choose **Model Context Protocol** as the tool and click **Create** ![Find MCP](images/azure__create-aif-agent-mcp-tool.png)
8. Configure the MCP connection ![Create MCP Connection](images/azure__add_aif_mcp_connection.png)
   - Enter the server URL as the Remote MCP Server endpoint.
   - Select **Microsoft Entra** → **Project Managed Identity**  as the authentication method
   - Enter your `ENTRA_APP_CLIENT_ID` as the audience.
   - Click **Connect** to associate this connection to the agent

Your agent is now ready to assist you! It can answer your questions and leverage tools from the Azure MCP Server to perform Azure operations on your behalf.

## ACA clean up

```bash
azd down
```

## Template Structure

The separate ARO entry points are **`scripts/deploy-aro.ps1`**, **`infra/aro.bicep`** and **`openshift/azure-mcp.yaml`**. They reuse the existing Entra, Foundry app-role and Storage RBAC modules; `azure.yaml` and the ACA deployment remain unchanged.

The `azd` template consists of the following Bicep modules:

- **`main.bicep`** - Orchestrates the deployment of all resources
- **`aca-infrastructure.bicep`** - Deploys Container App hosting the Azure MCP Server
- **`aca-role-assignment-resource-storage.bicep`** - Assigns Azure storage RBAC roles to the Container App managed identity on the storage account specified by the input storage resource ID
- **`entra-app.bicep`** - Creates Entra App registration with custom app role for OAuth 2.0 authentication
- **`foundry-role-assignment-entraapp.bicep`** - Assigns Entra App role to the managed identity of the Microsoft Foundry project specified by the input Microsoft Foundry resource ID for the Azure MCP Server access
- **`application-insights.bicep`** - Deploys Application Insights for telemetry and monitoring (conditional deployment)

## Common Errors

### ServiceManagementReference field is required

```json
{ 
  "error": { 
    "code":"BadRequest",
    "target":"/resources/entraApp",
    "message":"ServiceManagementReference field is required for ..."
  }
}
```

This occurs when deploying (`azd up`) an Entra app registration without a `serviceManagementReference`. The Microsoft Graph API requires this field if your organization requires a Service Tree ID that the app should be attributed to.

**Fix:** Pass the GUID via the `serviceManagementReference` parameter. Add it to [infra/main.parameters.json](infra/main.parameters.json):

```json
{
  "parameters": {
    "serviceManagementReference": {
      "value": "<your-guid>"
    }
  }
}
```

Then re-run `azd up`.

