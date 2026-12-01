# Azure MCP Server on Azure Red Hat OpenShift

**Guía paso a paso en español:** [Ejecutar Azure MCP en ARO](docs/guia-ejecucion.md).

This document explains how to deploy the [Azure MCP Server 2.0-beta](https://mcr.microsoft.com/product/azure-sdk/azure-mcp) as a remote MCP server accessible over HTTPS to authenticated MCP clients.

This repository deploys Azure MCP Server to an **existing Azure Red Hat OpenShift (ARO) cluster** using Workload Identity. It enables read-only Storage tools and requires Entra authentication for incoming requests.

## Deploy to an existing ARO cluster

The deployment does **not** create or modify the cluster configuration. It targets Azure public cloud. Run the following commands from the repository root in **PowerShell 7+** (Windows, Linux, or macOS).

### ARO prerequisites

- Azure CLI (`az`), its Bicep compiler (`az bicep install`, or `az bicep upgrade` for an existing installation), and the OpenShift CLI (`oc`) on `PATH`.
- An existing ARO **managed identity cluster** with a public HTTPS OIDC issuer and a working `pod-identity-webhook` in `openshift-cloud-credential-operator`. See [Microsoft's ARO Workload Identity setup](https://learn.microsoft.com/azure/openshift/howto-deploy-configure-application). Older service-principal clusters without these capabilities are **not supported by this flow**; configure a supported cluster first. Merely assigning a managed identity to ARO nodes is not sufficient.
- An Azure resource group for the MCP identity and deployment and an existing Storage Account in the same Entra tenant. The ARO cluster and MCP resource group must be in the selected Azure subscription; Storage may be in another subscription where you have permissions.
- Azure permissions to create user-assigned managed identities and deployments in the MCP resource group, and to assign **Reader** and **Storage Blob Data Reader** at the target Storage Account (for example, Contributor plus Role Based Access Control Administrator at the appropriate scopes).
- Entra permissions to create applications and service principals. Azure subscription Owner alone does **not** grant Microsoft Graph permissions; the Graph Bicep module requires suitable tenant permissions/admin consent.
- An `oc login` session with permissions to create namespaces and manage Deployments, ServiceAccounts, Services and Routes, and to read `authentication/cluster` and the webhook Deployment. No `anyuid` or privileged SCC is required: OpenShift selects the pod UID under its restricted SCC.
- Network access from your workstation to the ARO API and from the pods to Microsoft Entra, Azure Resource Manager, Storage and the image registry. Entra must reach the cluster's public OIDC discovery/JWKS endpoints. Private Storage requires working DNS/private endpoint access from ARO.
- A default OpenShift ingress domain with a trusted TLS certificate. Clients must be able to resolve and reach the Route over HTTPS; private ingress requires appropriate client network access.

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
  -StorageResourceId "/subscriptions/<subscription-id>/resourceGroups/<storage-rg>/providers/Microsoft.Storage/storageAccounts/<storage-name>"

$deployment | Format-List
```

The script checks that the current `oc` context matches the requested ARO cluster before changing resources. It uses that captured context and the selected subscription throughout without switching either. Then it:

1. Deploys `infra/aro.bicep`: user-assigned managed identity, federated credential bound to `system:serviceaccount:azure-mcp:azure-mcp`, Storage RBAC and Entra API registration.
2. Processes and applies `openshift/azure-mcp.yaml`: namespace, annotated ServiceAccount, Deployment, Service and HTTPS Route.
3. Restarts the Deployment to refresh identity annotations/image tags, waits for rollout and checks Route admission. TCP probes check process availability, not successful Azure authentication; validate a Storage tool call through an authorized client afterward.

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

Use `$deployment.MCP_SERVER_URL` as the Remote MCP Server endpoint and `$deployment.ENTRA_APP_CLIENT_ID` as the API audience. Do not use the outgoing managed identity client ID as the audience.

```powershell
oc -n azure-mcp get pods,service,route
oc -n azure-mcp logs deployment/azure-mcp --tail=100
# Inspect webhook-injected environment variables and projected token volume.
oc -n azure-mcp describe pod -l app=azure-mcp
# Without a bearer token, the protected endpoint should reject the request (401).
curl.exe -i -H "Accept: application/json, text/event-stream" "$($deployment.MCP_SERVER_URL)"
```

On Linux/macOS, use `curl` instead of `curl.exe`. Verify that an authorized MCP client can list/read blobs on the specified Storage Account. RBAC and federation can take several minutes to propagate; if needed, wait and rerun. TCP readiness alone is not proof of working authentication.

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

Also delete the two Storage RBAC assignments for the deleted identity from **Storage Account > Access control (IAM)**. Deleting the Entra application removes its associated service principal/app-role grants; deleting the managed identity removes its federated credential. Delete the namespace only if it was dedicated to MCP and contains nothing else. ARM deployment-history deletion does not delete deployed resources. Do **not** delete the ARO cluster or Storage Account.

> If you have feedback for this template, please open an issue in the [microsoft/mcp](https://github.com/microsoft/mcp) repo.

## Using the server from VS Code

Add the server to `.vscode/mcp.json` in your workspace, replacing the URL with `$deployment.MCP_SERVER_URL`:

```json
{
  "servers": {
    "azure-mcp-aro": {
      "type": "http",
      "url": "https://<your-route-host>"
    }
  }
}
```

Start the server in VS Code and sign in when prompted. The deployment preauthorizes the VS Code client for the delegated `Mcp.Tools.ReadWrite` scope; tenant consent policies may still require administrator approval. See [VS Code MCP documentation](https://code.visualstudio.com/docs/copilot/customization/mcp-servers). Application clients require their own Entra app-role assignment; this deployment does not grant access to any application client automatically.

## Template Structure

The deployment entry points are **`scripts/deploy-aro.ps1`**, **`infra/aro.bicep`** and **`openshift/azure-mcp.yaml`**. The Bicep deployment uses the following modules:

- **`storage-role-assignment.bicep`** - Grants the workload managed identity read-only roles on the specified Storage Account.
- **`entra-app.bicep`** - Creates the Entra application with a custom app role for incoming OAuth 2.0 authentication.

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

This occurs when deploying an Entra app registration without a `serviceManagementReference`. The Microsoft Graph API requires this field if your organization requires a Service Tree ID that the app should be attributed to.

**Fix:** Re-run `scripts/deploy-aro.ps1` with the same parameters and add `-ServiceManagementReference "<your-guid>"`.

