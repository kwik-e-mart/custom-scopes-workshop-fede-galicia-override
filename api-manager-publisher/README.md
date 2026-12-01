# API Manager Publisher (service nullplatform)

Publica la API de una aplicación en APIM (Kuadrant) a través del **API Publisher** de APIM, y deja que otras
aplicaciones se suscriban a ella con un link. El service no genera manifiestos ni toca el cluster: APIM los
genera a partir del OpenAPI del repo, los commitea, espera a Argo CD y registra la API.

Contrato con APIM: [`docs/CONTRATO-APIM-PUBLISHER.md`](./docs/CONTRATO-APIM-PUBLISHER.md).

## Cómo se usa

- **Crear la instancia = publicar.** El formulario pide el **scope** que atiende la API (APIM genera su
  HTTPRoute contra el gateway privado y reescribe el host al dominio de ese scope) y, opcional en ADVANCED, el rate limit global (`rate_limit_enabled` con `window` + `hits_per_window`). La acción queda en
  curso hasta que APIM avisa `registered` (éxito) o `canceled` (falla). Quedan guardados `api_id`, `hostname` y
  `manifest_path`.
- **Se publica la versión desplegada en el scope**: el release del deployment activo, como tag de git. Sin deployment activo
  la acción falla. Desplegar no republica: hay que ejecutar la acción de actualizar después de cada deploy.
- **Actualizar = republicar** con la versión desplegada en ese momento o con otro rate limit: va a `PUT /v1/kuadrant/manifests/modify`
  con el mismo body que el publish. Si no cambió nada, la acción termina en success con el mensaje de APIM; si APIM no tiene la API publicada, falla.
- **Las routes del scope nacen cerradas.** El override (ver abajo) cuelga en cada deploy una AuthPolicy
  con el mismo nombre que cada route, que solo acepta las credenciales de la API (`app_key` con label `api-id`,
  `app_id` igual al label `app-id`). Sin suscripciones no entra nadie por la route; el s2s entra con su token
  porque su validador se combina en `merge` con esta. Si el `application_type` de la metadata de la aplicación
  está en `APPLICATION_TYPES_WITH_NO_AUTH_POLICY`, la route queda abierta y la autenticación queda en la aplicación.
- **Después del 200 del publish** vuelve a colgar la AuthPolicy con el `apiId` que devolvió APIM y borra las del
  scope con otro `apiId`. Para los tipos sin AuthPolicy borra las del scope.
- **Borrar**: pide la baja a APIM (`DELETE /v1/kuadrant/manifests`, con el legajo de quien borra en `user` y el nombre del repo sin la sigla en `name`). Las AuthPolicies
  quedan: la route sigue cerrada. La acción queda abierta hasta el callback de APIM.
- **Linkear una app = suscribirla.** El link pide el ticket aprobado y el plan, sin validar su formato, y lo pide al API Subscriber
  con el cliente de `scripts/subscriber_lib` y el callback del link. Editar el link cambia el plan
  con el ticket que autoriza el cambio. El unlink da de baja la suscripción solo si ese link la creó.
- **Los planes del link salen de APIM.** Al abrir el formulario del link, nullplatform le pide al agente los planes
  (`external` del link spec, acción `list-apim-plans`) y `entrypoint/external` los trae de `GET /v1/plans` del API
  Subscriber del ambiente del service. Si el agente no responde, el desplegable ofrece bronze, gold y no-limits.

Qué se manda a APIM y de dónde sale:

| Campo | Origen |
|---|---|
| `organization`, `repository` | `repository_url` de la aplicación |
| `tag` | `semver` del release del deployment activo del scope (`scope` → `deployment` → `release`) |
| `environment` | dimensión `environment` del service (`dev`, `int`, `qas` o `prd`) |
| `tenant` | `b2c` fijo por ahora |
| `project` | tag `namespace` de la notificación de la acción, o `APIM_PROJECT` |
| `producerSigla` | primera parte de ese namespace, sin pasarla a mayúsculas, o `APIM_SIGLA` |
| `cluster` | `cluster.id` del provider de `container-orchestration` (el mismo que usa el s2s), o `APIM_CLUSTER_NAME` |
| `user` | legajo: mail de quien ejecuta la acción sin el dominio (`l1015317@bancogalicia.com.ar` → `l1015317`), o `LEGAJO_OVERRIDE`. Si no tiene el formato `l#######` o `a#######` la acción falla |
| `metadata.name`, `labels.app` | nombre del repo |
| `metadata.namespace` | namespace del provider |
| `metadata.parentRefs` | el Gateway de ingreso que usa el s2s: `INGRESS_GATEWAY_NAME` (`s2s-ingress`) en `GATEWAY_NAMESPACE` (`gateways`) |
| `metadata.backend` | Service del ingreso del cluster: `name` y `namespace` de `LOCAL_INGRESS_HOST` (igual que `s2s-traffic-migrator`), `port` `APIM_GATEWAY_PORT` (`443`) |
| `metadata.backend.destinationFqdn` | `https://` + dominio del scope elegido; APIM reescribe el host a ese valor |
| `callbackUrl` | la acción de nullplatform |
| `origen`, `channel` | `nullplatform` fijo (`origen` sigue siendo obligatorio en la firma) |
| `platform` | `kuadrant` fijo |

El tráfico de la API vuelve a entrar por el gateway privado con el host del scope, así que siempre llega al
despliegue activo del scope (también durante un blue-green) sin republicar.

## Configuración del agente

Las URLs del API Publisher y del API Subscriber salen de `apim-urls.json` según la dimensión `environment`
(`dev`, `int`, `qas`, `prd`) del service, también en los links.
`APIM_PUBLISHER_URL` y `API_SUBSCRIBER_URL` en el agente reemplazan esas URLs.

| Variable | Uso |
|---|---|
| `APIM_PUBLISHER_URL` | opcional: reemplaza la URL del API Publisher de `apim-urls.json` (https) |
| `INGRESS_GATEWAY_NAME`, `GATEWAY_NAMESPACE` | opcionales: el Gateway donde APIM cuelga su ruta, las mismas que usa `s2s-traffic-migrator` (`s2s-ingress` en `gateways`) |
| `APIM_CLUSTER_NAME` | opcional: reemplaza el `cluster.id` del provider |
| `APIM_SIGLA`, `APIM_PROJECT` | opcionales: reemplazan el `producerSigla` y el `project` que salen del namespace |
| `APIM_CONSUMER_NAMESPACE` | opcional: reemplaza el namespace que suscriben los links (y que se verifica en el unlink) en todas las apps del agente. No cambia el namespace de la API publicada |
| `LEGAJO_OVERRIDE` | opcional: reemplaza el legajo que sale del mail del usuario en el publish y la baja. Para probar con usuarios que no tienen mail de legajo |
| `LOCAL_INGRESS_HOST` | Service del ingreso del cluster como `<service>.<namespace>[.svc.cluster.local]` (default `s2s-ingress-istio.gateways.svc.cluster.local`); va como backend de la API |
| `APIM_GATEWAY_PORT` | opcional: puerto de ese Service (`443`) |
| `APPLICATION_TYPES_WITH_NO_AUTH_POLICY` | opcional: `application_type` de la metadata de la aplicación, separados por coma, cuyas routes quedan sin AuthPolicy (default `BFF,SPA`; vacía, todas la llevan) |
| `API_SUBSCRIBER_URL` | opcional: reemplaza la URL del API Subscriber de `apim-urls.json`, para los links (https) |
| `APIM_PUBLISHER_TOKEN`, `API_SUBSCRIBER_TOKEN` | opcionales: si están, van como `Authorization: Bearer` a cada API (dev no lleva token) |
| `APIM_TLS_INSECURE` | opcional, `false` por default: en `true` las llamadas a APIM no validan el certificado (`curl -k`). Solo para ambientes de prueba con CA privada |

## Override del scope: la credencial en el deployment

`override/` agrega a cada deploy de un scope linkeado a este servicio la credencial de APIM como variables de entorno
del container `application`, desde un Secret de la aplicación, `apim-credentials-<application_id>`, en el namespace
del provider:

| Variable | Sale de |
|---|---|
| `APIM_APP_ID` | label `app-id` del Secret de la suscripción, guardado en la key `app_id` |
| `APIM_APP_KEY` | key `api_key` del Secret de la suscripción, guardada en la key `app_key` |

El Secret de la suscripción es el que deja el API Subscriber en `APIM_CREDENTIALS_NAMESPACE` (`apim-credentials`) con
los labels `consumer-ns` (el namespace del provider) y `api-id` (el `api_id` del servicio linkeado). Cada deploy
actualiza el Secret de la aplicación con server-side apply, así que una credencial rotada llega en el próximo deploy.

El link se busca por `selectors.provider` (`APIM_PUBLISHER_PROVIDER`, `API Manager`), a nivel scope o a nivel
aplicación con dimensiones que coinciden con las del scope, igual que en `pom-services/override/`. Sin link, el paso
no inyecta nada; el Secret de la aplicación se borra solo cuando ningún scope de la aplicación tiene link. La
credencial se arma con las APIs linkeadas en toda la aplicación, así todos sus scopes del namespace usan el mismo
Secret. Sin credencial en `apim-credentials`, o con APIs linkeadas que tienen credenciales distintas, avisa y el
deploy sigue sin las variables. El agente necesita leer
Secrets en `apim-credentials` y crear, actualizar y borrar Secrets en los namespaces de las aplicaciones. Para usarlo, el channel del scope
tiene que pasar `--overrides-path=<repo>/api-manager-publisher/override`.

El mismo override frena el borrado del deployment de un scope que tiene una API publicada: busca en la aplicación
services de `APIM_PUBLISHER_PROVIDER` (sin los archivados) cuyo `scope` sea el del deployment y, si hay alguno, el
delete falla avisando que no se puede borrar ni pausar el scope mientras la API esté publicada. Va en el delete del deployment y no en el del scope porque borrar un
scope primero borra su deployment: en el delete del scope ya sería tarde. El finalize del blue-green y el rollback no
pasan por ese workflow.

El initial y el blue-green del deployment también dejan en `$OUTPUT_DIR` la AuthPolicy de cada HTTPRoute rendeada,
así el `apply` del scope la crea antes que la route. El `apiId` sale del service de `APIM_PUBLISHER_PROVIDER` publicado
sobre el scope y, si no hay, es el que arma APIM, `<repo sin "<sigla>-">--b2c` (la sigla es el primer segmento del namespace); si la API se publica después con otro `apiId`, el siguiente
deploy la corrige. El delete del deployment la borra junto con la route.

## Instalación

```bash
cd specs/install
cp terraform.tfvars.example terraform.tfvars   # np_api_key, nrn y tags_selectors
tofu init && tofu apply
```

La instalación crea además el channel `list-apim-plans`, que manda al agente los pedidos de planes del formulario del
link. Va aparte del channel del servicio porque esos pedidos no traen el slug del service specification.

## Migración desde la versión anterior

La versión anterior publicaba por su cuenta (HTTPRoute, AuthPolicy y una API key por link en
`kuadrant-system`). Esta versión no tiene ese código, así que **no revoca esas keys ni borra esos recursos**.
Antes de instalarla en un cluster que usó la anterior, borrá las instancias viejas con la versión vieja, o
limpiá a mano los Secrets `api-manager-*` de `kuadrant-system` y los HTTPRoute/AuthPolicy `api-manager-*`.

## Tests

```bash
PATH=/opt/homebrew/bin:$PATH bats tests/
```

Requiere bash >= 4, jq y yq. Los mocks de `curl` y `np` están en `tests/helpers.bash`.
