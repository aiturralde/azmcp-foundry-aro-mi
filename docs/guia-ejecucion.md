# Guía de ejecución: Azure MCP Server en ARO

Esta guía despliega el servidor MCP remoto de Azure sobre un clúster **Azure Red Hat OpenShift (ARO) existente**, en Azure público. Los comandos se ejecutan con **PowerShell 7** desde la raíz de este repositorio. Reemplace los valores entre `<...>` antes de ejecutarlos y conserve las variables de la sesión hasta terminar.

> El despliegue modifica Azure, Microsoft Entra y OpenShift. Revise los permisos y los recursos de destino antes de continuarlo. ARO, Storage, el tráfico de red y las operaciones sobre Storage pueden generar costos; el clúster existente sigue generando costos aunque se elimine este despliegue.

## 1. Alcance y arquitectura

El repositorio implementa lo siguiente:

1. [`infra/aro.bicep`](../infra/aro.bicep) crea una identidad administrada asignada por el usuario, una credencial federada para el ServiceAccount de OpenShift, una aplicación/API de Entra con su service principal y las asignaciones **Reader** y **Storage Blob Data Reader** en la cuenta de Storage indicada.
2. [`openshift/azure-mcp.yaml`](../openshift/azure-mcp.yaml) crea el namespace, ServiceAccount, Deployment, Service y Route. Ejecuta una réplica de la imagen `mcr.microsoft.com/azure-sdk/azure-mcp:latest`, habilita las herramientas de `storage` en modo `--read-only` y desactiva la telemetría MCP.
3. [`scripts/deploy-aro.ps1`](../scripts/deploy-aro.ps1) comprueba el contexto del clúster y los prerrequisitos de identidad, despliega Bicep, aplica los recursos de OpenShift y espera el rollout y la admisión de la Route.

Los dos parámetros de grupo tienen funciones distintas: `-AroResourceGroup` localiza el recurso del clúster y `-ResourceGroup` selecciona el grupo para la identidad administrada y el despliegue ARM. **Pueden tener el mismo valor**: no hace falta crear otro grupo para MCP. La aplicación de Entra se crea a nivel de tenant y los roles se asignan sobre la cuenta de Storage.

**No** crea el clúster ARO, la cuenta de Storage, el proyecto o agente de Microsoft Foundry, certificados, políticas de red ni Application Insights. Tampoco asigna automáticamente a Foundry el rol de la API; esa integración es un paso externo opcional descrito más adelante. No se requiere `azd` para este repositorio.

Hay dos identidades distintas: la **aplicación/API de Entra** autentica las llamadas entrantes de los clientes; la **identidad administrada del servidor**, federada con el ServiceAccount, accede a Storage. Aunque el rol de aplicación se llame `Mcp.Tools.ReadWrite.All`, el manifiesto inicia el servidor con `--read-only`; las dos asignaciones de Storage creadas aquí también son de lectura. Revise permisos más amplios preexistentes si reutiliza una identidad.

El README describe el servidor como 2.0-beta, pero la etiqueta `latest` no fija esa versión. Los roles del repositorio cubren lectura de propiedades de la cuenta y de blobs; no garantizan acceso a colas, tablas, archivos ni a otras cuentas de Storage.

La Route termina TLS en el router de OpenShift y redirige HTTP a HTTPS. Entre el router y el pod se usa HTTP por el puerto 8080, **no TLS de extremo a extremo**. El manifiesto confía en cabeceras reenviadas; limite el acceso directo al backend a la infraestructura de confianza, por ejemplo mediante políticas de red adecuadas para su clúster.

## 2. Requisitos

- **Herramientas:** Git, PowerShell 7 o posterior, [Azure CLI](https://learn.microsoft.com/cli/azure/install-azure-cli), su [compilador Bicep](https://learn.microsoft.com/azure/azure-resource-manager/bicep/install) y [`oc`](https://learn.microsoft.com/azure/openshift/tutorial-connect-cluster#install-the-openshift-cli). El despliegue necesita acceso al registro de la extensión Microsoft Graph de Bicep fijada en [`infra/bicepconfig.json`](../infra/bicepconfig.json).
- **ARO:** clúster existente de tipo managed identity, con emisor OIDC HTTPS público y webhook `pod-identity-webhook` operativo. Un clúster antiguo basado en service principal no queda habilitado solo por asignar identidades a sus nodos; siga primero la [guía de Workload Identity para ARO](https://learn.microsoft.com/azure/openshift/howto-deploy-configure-application).
- **Azure:** un clúster ARO y una cuenta de Storage existentes. Esta guía usa una única suscripción para ARO, el despliegue MCP y Storage, y reutiliza el grupo que contiene el recurso del clúster. Este no es el grupo de infraestructura administrado por ARO; consulte la [definición del servicio](https://learn.microsoft.com/azure/openshift/openshift-service-definitions). El código también admite Storage en otra suscripción del mismo tenant con permisos adecuados, pero los ejemplos usan una sola.
- **Permisos Azure:** crear despliegues ARM en el grupo donde se aloja la identidad MCP **y en el grupo de recursos de Storage**, crear la identidad y su credencial federada en el primero, y crear asignaciones de roles sobre la cuenta de Storage. Estos grupos pueden coincidir. Por ejemplo, Contributor en los ámbitos de ambos grupos y Role Based Access Control Administrator en la cuenta de Storage cubren esas operaciones; aplique el mínimo privilegio según su organización.
- **Permisos Entra:** crear y actualizar aplicaciones y service principals mediante Microsoft Graph. Ser Owner de la suscripción no concede por sí solo esos permisos. Consulte [permisos para despliegues Bicep con Graph](https://learn.microsoft.com/graph/templates/bicep/concept-permissions-and-privileges) y las políticas de consentimiento del tenant.
- **Permisos OpenShift:** crear namespaces, gestionar ServiceAccounts, Deployments, Services y Routes, leer `authentication/cluster` y consultar y observar los Deployments, incluido el webhook. No se requiere conceder SCC `anyuid` ni privilegios elevados.
- **Red:** el equipo debe alcanzar las API de Azure y ARO. Los pods necesitan acceso a Microsoft Entra, Azure Resource Manager, Storage y al registro de imágenes; para Storage privado se necesitan DNS y conectividad privada. Entra debe poder alcanzar el descubrimiento y las claves OIDC públicas del clúster. La Route debe tener DNS, conectividad desde el cliente y un certificado de ingress confiable.

No se requiere un grupo dedicado. Si varios clústeres comparten el grupo de despliegue, use una combinación de grupo y namespace distinta para cada clúster y un nombre de identidad exclusivo: la aplicación de Entra y el nombre del despliegue ARM dependen del grupo y namespace. La credencial federada tiene un nombre fijo dentro de la identidad, por lo que reutilizar esa identidad para otro clúster puede reemplazar su emisor.

## 3. Preparar el equipo y obtener el repositorio

Inicie PowerShell 7 (`pwsh`). Si todavía no tiene el repositorio, clónelo; si ya lo tiene, entre en su directorio raíz:

```powershell
git clone "https://github.com/aiturralde/azmcp-foundry-aro-mi.git"
Set-Location ".\azmcp-foundry-aro-mi"
```

Compruebe las herramientas. Si Azure CLI indica que su compilador Bicep no está instalado, ejecute `az bicep install`; si está desactualizado, use `az bicep upgrade`.

```powershell
$PSVersionTable.PSVersion
if ($PSVersionTable.PSVersion.Major -lt 7) { throw "Abra PowerShell 7 (pwsh)." }
git --version
az version
az bicep version
oc version --client
```

Opcionalmente, antes de conectarse a Azure, ejecute las pruebas locales y compile la plantilla. La compilación puede descargar la extensión de Graph si no está en la caché, pero no aprovisiona recursos.

```powershell
pwsh -NoProfile -File .\tests\deploy-aro.Tests.ps1
if ($LASTEXITCODE -ne 0) { throw "Fallaron las pruebas locales." }
az bicep build --file .\infra\aro.bicep --stdout | Out-Null
if ($LASTEXITCODE -ne 0) { throw "Falló la compilación Bicep." }
```

La prueba debe terminar con `PASS`. Simula las llamadas a `az` y `oc`: comprueba la orquestación, **no** el acceso real a Azure, el clúster ni la imagen. La configuración de Bicep activa la característica experimental `assertions`; evalúe esa limitación antes de utilizarla en producción.

## 4. Configurar destinos e iniciar sesión

Defina los datos de recursos **existentes**. `$aroResourceGroup` debe ser el grupo que contiene el recurso de ARO, no el grupo de infraestructura administrado por ARO. No incluya contraseñas ni tokens en estas variables.

```powershell
$tenantId = "<TENANT_ID>"
$subscriptionId = "<SUSCRIPCION_DE_ARO_MCP_Y_STORAGE>"
$aroResourceGroup = "<GRUPO_QUE_CONTIENE_EL_RECURSO_ARO>"
$aroClusterName = "<NOMBRE_DEL_CLUSTER_ARO>"
$storageResourceGroup = "<GRUPO_DE_RECURSOS_STORAGE>"
$storageName = "<NOMBRE_DE_STORAGE>"
$namespace = "azure-mcp"
$identityName = "azure-mcp-$namespace"
$storageResourceId = "/subscriptions/$subscriptionId/resourceGroups/$storageResourceGroup/providers/Microsoft.Storage/storageAccounts/$storageName"
```

El ejemplo pasa `$aroResourceGroup` a ambos parámetros del script y usa `$subscriptionId` para los tres recursos. Puede elegir otro grupo de despliegue existente en la misma suscripción, pero tendría que ajustar también los comandos de recuperación y diagnóstico que consultan ese grupo; no es necesario para este caso.

El namespace puede cambiarse: debe tener de 1 a 63 caracteres, en minúsculas, con letras, números o guiones, y comenzar y terminar con una letra o número. Si se cambia, mantenga el mismo valor en el despliegue, las verificaciones y la limpieza. Use un nombre de identidad distinto por clúster/namespace.

Inicie sesión en el tenant y seleccione la suscripción de ARO, MCP y Storage. Confirme además que la cuenta de Storage consultada coincide con el ID construido:

```powershell
az login --tenant $tenantId
if ($LASTEXITCODE -ne 0) { throw "Falló el inicio de sesión en Azure." }
az account set --subscription $subscriptionId
if ($LASTEXITCODE -ne 0) { throw "No se pudo seleccionar la suscripción." }
$accountJson = az account show -o json
if ($LASTEXITCODE -ne 0) { throw "No se pudo consultar la suscripción activa." }
$account = $accountJson | ConvertFrom-Json -ErrorAction Stop
if ($account.id -ne $subscriptionId -or $account.tenantId -ne $tenantId) {
  throw "La suscripción o el tenant activos no coinciden con los valores indicados."
}
$account | Select-Object id,tenantId,name
$actualStorageId = az storage account show --name $storageName --resource-group $storageResourceGroup `
  --subscription $subscriptionId --query id -o tsv
if ($LASTEXITCODE -ne 0 -or $actualStorageId -ne $storageResourceId) {
  throw "No se pudo confirmar la cuenta de Storage indicada."
}
$storageResourceId
```

Compruebe que el grupo existente es el esperado. Este comando solo lo consulta: no crea ni actualiza ningún grupo.

```powershell
az group show --name $aroResourceGroup --subscription $subscriptionId -o table
if ($LASTEXITCODE -ne 0) { throw "No se encontró el grupo que contiene ARO." }
```

Obtenga la URL de la API de ARO e inicie sesión con el método de autenticación de su organización. No copie tokens en archivos compartidos.

```powershell
$aroApi = az aro show --name $aroClusterName --resource-group $aroResourceGroup `
  --subscription $subscriptionId --query apiserverProfile.url -o tsv
if ($LASTEXITCODE -ne 0 -or -not $aroApi) { throw "No se pudo obtener la API del clúster ARO." }
oc login $aroApi
if ($LASTEXITCODE -ne 0) { throw "No se pudo iniciar sesión en OpenShift." }
$currentApi = oc whoami --show-server
if ($LASTEXITCODE -ne 0 -or -not $currentApi -or $currentApi.TrimEnd('/') -ne $aroApi.TrimEnd('/')) {
  throw "El contexto actual de OpenShift no corresponde al clúster indicado."
}
$currentApi
$issuer = oc get authentication cluster -o jsonpath="{.spec.serviceAccountIssuer}"
if ($LASTEXITCODE -ne 0 -or -not $issuer) { throw "No se pudo obtener el emisor OIDC." }
$issuer
oc -n openshift-cloud-credential-operator rollout status deployment/pod-identity-webhook --timeout=60s
if ($LASTEXITCODE -ne 0) { throw "El webhook de identidad no está disponible." }
```

La URL mostrada por `oc whoami --show-server` debe corresponder a `$aroApi`; el emisor debe ser HTTPS y accesible públicamente por Entra. El script valida el contexto, el formato del emisor y la existencia del webhook, pero eso **no demuestra** por sí solo la accesibilidad pública ni el funcionamiento de la federación.

## 5. Desplegar

El siguiente comando crea o actualiza los recursos descritos en el alcance. Si falla después de iniciar el despliegue, pueden quedar recursos parciales; investigue el error y vuelva a ejecutar con los mismos valores o limpie los recursos identificados.

```powershell
$deployment = $null
$deployment = & .\scripts\deploy-aro.ps1 `
  -ResourceGroup $aroResourceGroup `
  -AroResourceGroup $aroResourceGroup `
  -AroClusterName $aroClusterName `
  -StorageResourceId $storageResourceId `
  -Namespace $namespace `
  -IdentityName $identityName

$deployment | Format-List
```

El resultado contiene `MCP_SERVER_URL`, `ENTRA_APP_CLIENT_ID`, `ENTRA_APP_OBJECT_ID`, `MANAGED_IDENTITY_RESOURCE_ID` y `NAMESPACE`. Guárdelos de forma segura para conectar y limpiar. No son secretos, pero identifican recursos de su entorno.

| Parámetro opcional | Uso |
| --- | --- |
| `-Namespace` | Por defecto `azure-mcp`; forma parte del sujeto federado `system:serviceaccount:<namespace>:azure-mcp`. |
| `-IdentityName` | Por defecto `azure-mcp-<namespace>`; manténgalo exclusivo para este despliegue. |
| `-Image` | Por defecto `mcr.microsoft.com/azure-sdk/azure-mcp:latest`. Para reproducibilidad, utilice una etiqueta inmutable o un digest que su organización haya probado. |
| `-ServiceManagementReference` | Por defecto vacío; indique el GUID de Service Tree si su tenant lo exige. |

Para actualizar, vuelva a ejecutar el comando con el mismo grupo, namespace e identidad. El script reinicia el Deployment para actualizar los pods; no cambia el contexto de `oc` ni la suscripción seleccionada. La etiqueta `latest` es mutable: la compatibilidad de una versión futura de la imagen no queda garantizada por el repositorio.

Si perdió la variable `$deployment`, restablezca primero los valores de la sección 4, vuelva a iniciar sesión y compruebe el contexto de ARO. Luego reconstruya el resultado de un despliegue ARM exitoso:

```powershell
$armJson = az deployment group show --name $namespace --resource-group $aroResourceGroup `
  --subscription $subscriptionId -o json
if ($LASTEXITCODE -ne 0) { throw "No se encontró el despliegue ARM." }
$arm = $armJson | ConvertFrom-Json -ErrorAction Stop
if ($arm.properties.provisioningState -ne 'Succeeded') { throw "El despliegue ARM no terminó correctamente; investigue sus recursos antes de continuar." }
$outputs = $arm.properties.outputs
$routeHost = oc -n $namespace get route azure-mcp -o jsonpath="{.spec.host}"
if ($LASTEXITCODE -ne 0 -or -not $routeHost) { throw "No se encontró la Route MCP." }
if (-not $outputs.ENTRA_APP_CLIENT_ID.value -or -not $outputs.ENTRA_APP_OBJECT_ID.value -or -not $outputs.MANAGED_IDENTITY_RESOURCE_ID.value) {
  throw "Faltan salidas necesarias del despliegue ARM."
}
$deployment = [pscustomobject]@{
  MCP_SERVER_URL = "https://$routeHost"
  ENTRA_APP_CLIENT_ID = $outputs.ENTRA_APP_CLIENT_ID.value
  ENTRA_APP_OBJECT_ID = $outputs.ENTRA_APP_OBJECT_ID.value
  MANAGED_IDENTITY_RESOURCE_ID = $outputs.MANAGED_IDENTITY_RESOURCE_ID.value
  NAMESPACE = $namespace
}
$deployment | Format-List
```

## 6. Verificar el servidor

```powershell
oc -n $namespace rollout status deployment/azure-mcp --timeout=300s
oc -n $namespace get pods,service,route
oc -n $namespace logs deployment/azure-mcp --tail=100
oc -n $namespace describe pod -l app=azure-mcp
```

Compruebe que el pod está listo y que la Route tiene un host admitido. En la descripción del pod deben aparecer las variables inyectadas por el webhook `AZURE_CLIENT_ID`, `AZURE_TENANT_ID` y `AZURE_FEDERATED_TOKEN_FILE`, además del volumen de token proyectado. No lea ni comparta el contenido del token.

Desde Windows, pruebe la Route sin credenciales:

```powershell
curl.exe -i -H "Accept: application/json, text/event-stream" $deployment.MCP_SERVER_URL
```

En Linux o macOS use `curl` en lugar de `curl.exe`. Se espera **HTTP 401** sin bearer token. Esto comprueba el rechazo de una solicitud anónima, no que un cliente autorizado pueda usar Storage. Las sondas TCP del Deployment solo comprueban disponibilidad del proceso; complete una llamada de lectura real con uno de los clientes siguientes. La propagación de roles y federación puede tardar varios minutos.

## 7. Conectar un cliente

### Opción A: VS Code

1. Abra VS Code con Copilot habilitado y una carpeta de trabajo. En **Chat: Open Customizations > MCP Servers**, elija **Add Server** y transporte **HTTP**; también puede usar la paleta **MCP: Add Server**.
2. Introduzca el valor de `$deployment.MCP_SERVER_URL` y guarde la configuración en el ámbito personal o del workspace que corresponda. Use la URL completa devuelta por el script, sin agregar una ruta inventada.
3. Inicie el servidor y complete el inicio de sesión de Entra y cualquier consentimiento que solicite su organización. El módulo preautoriza al cliente de VS Code para el alcance delegado `Mcp.Tools.ReadWrite`; otros clientes pueden requerir su propia configuración o autorización.
4. En el chat de Copilot, solicite una operación de lectura, por ejemplo listar blobs de un contenedor existente de la cuenta configurada. Inspeccione la llamada a la herramienta y su resultado: una respuesta de chat sin una llamada MCP exitosa no verifica la integración.

La [documentación de VS Code](https://code.visualstudio.com/docs/agent-customization/mcp-servers) explica el flujo actual y los formatos de configuración; el [README](../README.md#using-the-server-from-vs-code) incluye además el formato `.vscode/mcp.json` usado por ese cliente. No guarde credenciales ni bearer tokens en archivos compartidos.

### Opción B: Microsoft Foundry (externo y opcional)

Esta integración **no está automatizada por este repositorio**. Se necesita un proyecto y agente de Foundry existentes, permisos para crear la conexión y una identidad administrada del proyecto habilitada. Foundry debe poder alcanzar la Route y confiar en su certificado. El servidor accede a Storage con su propia identidad; la identidad de Foundry necesita autorización **entrante** sobre la API de Entra, no los roles de Storage del servidor.

1. Obtenga el ID de objeto de la identidad administrada del proyecto y los datos del service principal de la API. El siguiente ejemplo usa la identidad asignada por el sistema de un proyecto en `$subscriptionId`; si el proyecto utiliza otra configuración, obtenga el principal que Foundry usará de su administrador.

   ```powershell
   $foundryProjectId = "/subscriptions/$subscriptionId/resourceGroups/<GRUPO>/providers/Microsoft.CognitiveServices/accounts/<CUENTA>/projects/<PROYECTO>"
   $foundryPrincipalId = az resource show --ids $foundryProjectId --api-version 2025-04-01-preview `
     --query identity.principalId -o tsv
   if ($LASTEXITCODE -ne 0 -or -not $foundryPrincipalId) { throw "No se encontró la identidad administrada del proyecto." }

   $apiSpJson = az ad sp show --id $deployment.ENTRA_APP_CLIENT_ID -o json
   if ($LASTEXITCODE -ne 0) { throw "No se encontró el service principal de la API." }
   $apiSp = $apiSpJson | ConvertFrom-Json -ErrorAction Stop
   $apiRoles = @($apiSp.appRoles | Where-Object {
     $_.value -eq 'Mcp.Tools.ReadWrite.All' -and $_.isEnabled -and $_.allowedMemberTypes -contains 'Application'
   })
   if ($apiRoles.Count -ne 1) { throw "No se encontró un único rol de aplicación MCP habilitado." }
   "principalId=$foundryPrincipalId"
   "resourceId=$($apiSp.id)"
   "appRoleId=$($apiRoles[0].id)"
   ```

2. Un administrador autorizado debe asignar `Mcp.Tools.ReadWrite.All` al principal de Foundry sobre el **service principal de la API**. Por ejemplo, mediante [Microsoft Graph Explorer](https://developer.microsoft.com/graph/graph-explorer), consulte primero `GET /v1.0/servicePrincipals/<resourceId>/appRoleAssignedTo` y sus páginas para evitar duplicados; si aún no existe la asignación, use la operación siguiente con los tres IDs del paso anterior:

   ```http
   POST https://graph.microsoft.com/v1.0/servicePrincipals/<resourceId>/appRoleAssignedTo
   Content-Type: application/json

   {
     "principalId": "<principalId>",
     "resourceId": "<resourceId>",
     "appRoleId": "<appRoleId>"
   }
   ```

   Una creación correcta devuelve `201 Created`. Esta operación externa modifica Entra y requiere permisos de Graph y un rol de administrador compatibles; el mínimo documentado para acceso delegado incluye `AppRoleAssignment.ReadWrite.All` y `Application.Read.All`. Consulte la [referencia de asignación de roles de Graph](https://learn.microsoft.com/graph/api/serviceprincipal-post-approleassignedto?view=graph-rest-1.0). No confunda el object ID del service principal de la API con `ENTRA_APP_OBJECT_ID`, que identifica el registro de aplicación.

3. En el proyecto de Foundry, agregue una herramienta **Model Context Protocol** al agente. Configure **Remote MCP Server** con `$deployment.MCP_SERVER_URL`, **Authentication** con **Microsoft Entra > Project Managed Identity**, y **Audience** con `api://<ENTRA_APP_CLIENT_ID>` (por ejemplo, `"api://$($deployment.ENTRA_APP_CLIENT_ID)"` en PowerShell). Conecte y ejecute una lectura de blobs, verificando la llamada y su resultado. Consulte la [guía oficial de conexión a Foundry](https://learn.microsoft.com/azure/developer/azure-mcp-server/how-to/deploy-remote-mcp-server-microsoft-foundry); su plantilla de Container Apps es distinta y no debe ejecutarse para desplegar este repositorio.

## 8. Problemas frecuentes

| Síntoma | Qué revisar |
| --- | --- |
| Contexto de ARO incorrecto | Compare `oc whoami --show-server` con `$aroApi` y vuelva a iniciar sesión en el clúster correcto. |
| Falta el emisor o el webhook | Configure primero Workload Identity en un clúster ARO compatible; el script no instala componentes de identidad del clúster. |
| Error de token o federación | Compare `$issuer` con la credencial federada de la identidad. El sujeto debe ser `system:serviceaccount:<namespace>:azure-mcp` y la audiencia `api://AzureADTokenExchange`; compruebe variables y volumen inyectados. |
| HTTP 401/403 con cliente autenticado | Compruebe tenant, audiencia, consentimiento o asignación del rol de aplicación, y que el cliente alcance la Route. El ID de la identidad saliente no es la audiencia de la API. |
| Error 403 al acceder a Storage | Compruebe los roles de la identidad administrada, su propagación, firewall, DNS y conectividad; RBAC no omite las restricciones de red. |
| Pod pendiente o rollout fallido | Revise eventos, logs, acceso al registro, recursos y compatibilidad de la imagen con UID arbitrario. No conceda `anyuid` como solución genérica. |
| Route inaccesible o certificado no confiable | Revise `oc -n $namespace describe route azure-mcp`, admisión, DNS, ingress y confianza desde el cliente real. |
| `ServiceManagementReference field is required` | Vuelva a desplegar agregando `-ServiceManagementReference "<GUID_DE_SERVICE_TREE>"`. |

Para inspeccionar la credencial federada del despliegue:

```powershell
az identity federated-credential show --name aro-service-account --identity-name $identityName `
  --resource-group $aroResourceGroup --subscription $subscriptionId -o json
```

## 9. Limpieza

Los siguientes pasos son destructivos. Confirme que se trata del clúster, namespace, identidad y aplicación de este despliegue y que **no se comparten** con otros. Se necesitan las variables de las secciones anteriores; si cerró la sesión, recupere las salidas como se indica en la sección 5.

Compruebe el contexto y obtenga el principal de la identidad **antes** de borrarla. Revise las asignaciones encontradas y sus IDs exactos:

```powershell
$currentApi = oc whoami --show-server
if ($LASTEXITCODE -ne 0 -or -not $currentApi -or $currentApi.TrimEnd('/') -ne $aroApi.TrimEnd('/')) {
  throw "El contexto actual de OpenShift no corresponde al clúster esperado."
}
$identityPrincipalId = az identity show --ids $deployment.MANAGED_IDENTITY_RESOURCE_ID --query principalId -o tsv
if ($LASTEXITCODE -ne 0 -or -not $identityPrincipalId) { throw "No se encontró la identidad administrada." }
az role assignment list --all --assignee-object-id $identityPrincipalId --scope $storageResourceId `
  --subscription $subscriptionId --query "[].{id:id,role:roleDefinitionName,scope:scope}" -o json
if ($LASTEXITCODE -ne 0) { throw "No se pudieron consultar las asignaciones de Storage." }
```

Elimine los recursos MCP y, **solo después de verificar los IDs**, las dos asignaciones creadas en la cuenta de Storage. Sustituya cada marcador por el ID completo de la asignación correspondiente; no use una eliminación masiva por rol o principal. Si hay duplicados y no puede identificar las asignaciones de este despliegue sin ambigüedad, investigue antes de borrarlas.

```powershell
oc -n $namespace delete route,service,deployment,serviceaccount azure-mcp
if ($LASTEXITCODE -ne 0) { throw "No se pudieron eliminar los recursos MCP de OpenShift." }
az role assignment delete --ids "<ID_COMPLETO_ASIGNACION_READER>"
if ($LASTEXITCODE -ne 0) { throw "No se pudo eliminar la asignación Reader." }
az role assignment delete --ids "<ID_COMPLETO_ASIGNACION_STORAGE_BLOB_DATA_READER>"
if ($LASTEXITCODE -ne 0) { throw "No se pudo eliminar la asignación Storage Blob Data Reader." }
az identity delete --ids $deployment.MANAGED_IDENTITY_RESOURCE_ID
if ($LASTEXITCODE -ne 0) { throw "No se pudo eliminar la identidad administrada." }
az ad app delete --id $deployment.ENTRA_APP_OBJECT_ID
if ($LASTEXITCODE -ne 0) { throw "No se pudo eliminar la aplicación de Entra." }
```

Eliminar la identidad elimina su credencial federada. Eliminar el registro de aplicación afecta a su service principal y a las autorizaciones de clientes, incluida la de Foundry si se creó. El namespace se deja intacto: elimínelo solo si es dedicado y no contiene otros recursos. El historial de despliegue ARM no elimina los recursos desplegados. **No elimine el grupo compartido que contiene ARO, el clúster ni la cuenta de Storage** como parte de esta limpieza.
