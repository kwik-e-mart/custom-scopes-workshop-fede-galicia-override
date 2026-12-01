# Egress Interceptor (service nullplatform)

Lado emisor del patrón S2S, empaquetado como service instalable de nullplatform. Al crear una
instancia sobre un namespace, el agente np reconcilia y deja el namespace con:

- un **`Gateway` de egreso** (clase `istio`, listener HTTP interno) que auto-provisiona su
  Deployment y su Service de Envoy;
- una **`AuthPolicy` de Kuadrant** colgada de ese Gateway, que le hace acuñar a Authorino un
  JWT de corta vida (*festival wristband*, RS256) y lo inyecta en `X-NP-Token`;
- una **`HTTPRoute` por servicio interceptado**, con el reparto local/remoto en
  `backendRefs[].weight` y el juego de headers de ruteo en un `RequestHeaderModifier`;
- un **`DestinationRule`** que origina el TLS hacia el ingreso del peer validando su cert
  contra la CA propia.

La intercepción es un **swap de selector**: el `Service` original pasa a seleccionar los pods
del Gateway (misma ClusterIP, mismo nombre, mismo puerto — el cliente no se entera) y el alias
`<svc>-local` conserva el selector real. El selector original queda guardado en la annotation
`egress-interceptor/original-selector`, que es lo que hace reversible el `delete`.

`percent` es la perilla de migración, reversible en cualquier momento.

**No hay código propio en el camino del dato.** Antes este service desplegaba un OpenResty con
Lua que firmaba y sorteaba por peso; hoy ese pod es el Envoy del Gateway. El pod que ves en el namespace es el data plane que Istio
auto-provisiona a partir del `Gateway`, no un componente de este service.

## Alcance: intra-namespace

La migración es **intra-namespace**. El interceptor actúa sobre el `Service` del namespace del
destino — la instancia se cuelga de la aplicación dueña del servicio y todas las operaciones van
con `-n $NAMESPACE`. Migrar tráfico que cruza namespaces no es parte de este service: para eso
está **Endpoint Exposer**.

Es una afirmación de alcance, no una barrera que el data plane imponga: los objetos de Istio que
se generan no llevan `exportTo`, así que un caller de otro namespace podría atravesar la ruta de
forma incidental (Gotcha #19). Si eso hay que impedirlo, es un cambio aparte.

El nombre del servicio se declara como lo invoca la app que llama: el nombre corto o cualquiera de
sus formas DNS del cluster. `build_context` las normaliza al nombre corto antes de que nada más
las vea, porque abajo de ahí el nombre se usa como **nombre de objeto** (`s2s-egress-<svc>`,
`s2s-ingress-<svc>`, `<svc>-local`), como el **Service que se hijackea** y como valor del header
`X-NP-SVC` — y los tres quieren el nombre corto.

| Se escribe | Queda |
|---|---|
| `reports` | `reports` |
| `reports.<ns>` | `reports` |
| `reports.<ns>.svc` | `reports` |
| `reports.<ns>.svc.cluster.local` | `reports` |

Cualquier otro sufijo aborta en `build_context`, antes de tocar el cluster: un namespace que no es
el del destino, un typo en `cluster.local` o un host externo. `cluster.local` va literal porque los
templates lo emiten literal en `hostnames`; un cluster con otro dominio pediría parametrizarlo en
los dos lugares a la vez.

## Dos cosas que no son obvias y rompen en silencio

**La clave de firma vive en `kuadrant-system`, no en el namespace de la app.** Kuadrant traduce
toda `AuthPolicy` a un `AuthConfig` en `kuadrant-system` sin importar el namespace de la policy,
y Authorino resuelve `signingKeyRefs` contra el namespace del `AuthConfig`. Con el Secret en el
namespace de la app el `AuthConfig` no reconcilia, el `ext_authz` falla cerrado y se cae el
camino de la app entera. Hay una consecuencia de autorización que se hereda de esto: ver el
comentario de `egress_transport.tf` en el layer.

**RSA 2048 en PKCS#1, y el formato no es un detalle.** El verificador `jwt` de Authorino está
fijado a RS256; el firmador acepta RS256 pero sólo parsea la clave en PKCS#1. Con EC el destino
rechaza el 100% de los tokens con un 401 idéntico a "falta el token"; con PKCS#8 el firmador
falla con `invalid signing key algorithm`, que culpa al algoritmo cuando el problema es el
encoding. Y el `kid` del token lo deriva Authorino del **nombre del Secret**: si no coincide con
el `kid` del JWKS que publica el destino, ninguna clave se prueba y todo da 401 con los objetos
en verde.

## Firma del tráfico de egreso

El tráfico que sale del namespace lleva su identidad en el header `x-egress-token`: un wristband
que firma Authorino con una clave del cluster, el `Secret <ns>-wristband-key` de `kuadrant-system`.
El `Gateway`, las `HTTPRoute` y las `DestinationRule` no participan de la identidad: sólo la
`AuthPolicy` de egreso y el validador del ingreso.

El validador del ingreso es del layer de plataforma y no lo crea el service, así que el orden de
rollout no es negociable:

1. Aplicar en el cluster el set de prerequisites (`30-`, `35-`, `40-` y `50-`).
2. Recién después, reconciliar las instancias.

Al revés, el tráfico que cruza muere con un 401 en el ingreso del peer.

### La identidad es por namespace

Hay una clave y un JWKS **por namespace**, y el token lleva `iss` y `src_namespace` propios de ese
namespace. El validador de destino los chequea explícitamente (`auth.identity.iss` y
`auth.identity.src_namespace`) y puede decir "este namespace sí, este no"; el JWKS por namespace es
lo que impide que otro los falsifique.

Quien pueda crear una `AuthPolicy` en cualquier namespace del cluster alcanza todos los `Secret` de
`kuadrant-system` — porque ahí es donde Kuadrant crea el `AuthConfig` y donde Authorino resuelve
`signingKeyRefs` y `sharedSecretRef`. Si eso importa, se acota con RBAC sobre `authpolicies`.

## Templating

Los manifests son templates de **gomplate**, renderizados contra un contexto JSON:

- `manifests/egress/` — **un archivo por objeto de Kubernetes**. El contexto lo arma `reconcile`
  con `jq`; `scripts/k8s/manifests_lib` rendea el directorio entero y aplica archivo por archivo.

  | archivo | objeto | cuándo se emite |
  |---|---|---|
  | `10-gateway.yaml.tpl` | `Gateway` de egreso | siempre |
  | `30-destinationrule-peer.yaml.tpl` | TLS hacia el ingreso del sustrato opuesto | si hay reglas |
  | `40-destinationrule-local-ingress.yaml.tpl` | TLS hacia el ingreso de este cluster | si hay reglas **y** `origin=EKS` |
  | `50-httproute-egress.yaml.tpl` | `HTTPRoute` de salida, una por regla | una por regla |
  | `60-httproute-ingress.yaml.tpl` | `HTTPRoute` de entrada, en el ns del Gateway; saca los headers s2s antes de entregar | una por regla, sólo `origin=OS` |

  El orden de aplicación sale del glob, que es alfabético. El prefijo numérico lo vuelve
  explícito —el `Gateway` primero, después lo que lo referencia— en vez de dejarlo librado a cómo
  caigan los nombres. **No es una dependencia dura:** los controllers son level-triggered, así que
  un `HTTPRoute` aplicado antes que su `Gateway` queda un momento en `Accepted=False` y reconcilia
  solo. Los saltos de 10 dejan lugar para insertar un objeto sin renumerar el resto.

  Los cuatro condicionales renderean vacío cuando su condición no se cumple. `kubectl apply -f`
  sobre un archivo vacío falla, así que el loop los descarta — y gomplate directamente no crea el
  archivo cuando la salida es vacía.
- `manifests/signing/` — el validador del ingreso. Se rendea al mismo directorio que el set
  compartido y la lista de aplicación se reordena por nombre, así que queda entre el `10-gateway` y
  el `30-destinationrule`. Ver [Firma del tráfico de egreso](#firma-del-tráfico-de-egreso).

  | archivo | objeto | cuándo se emite |
  |---|---|---|
  | `25-authpolicy-validator.yaml.tpl` | `AuthPolicy` que valida el wristband en el ingreso | salvo que la aplicación quede exenta por su `application_type` |
- `rbac/np-agent-rbac.yaml.tpl` (en la raíz del repo) — usa `{{ getenv "VAR" }}` porque se
  renderiza a mano, fuera del workflow.

Los valores que vienen de los attributes de la instancia se tipan (`conv.ToInt`) o se escapan
(`quote`) en el template: es lo que impide que un valor con saltos de línea inyecte claves en un
manifest que después se aplica con credenciales del cluster.

## Instalación

`specs/` tiene dos layers de Terraform que se aplican en momentos distintos y con alcances
distintos. Confundirlos es el error fácil.

| | alcance | cuándo |
|---|---|---|
| `specs/prerequisites/` | **por cluster** | una vez por cada cluster donde va a correr el service |
| `specs/install/` | **por organización** | una sola vez, registra el service y su channel |

### `specs/prerequisites/` — lo que el cluster tiene que tener

Instala **Gateway API** (opcional: OpenShift ya lo trae) y **Kuadrant**, con el CR `Kuadrant` que
levanta Authorino y el Limitador. Sin ese CR las `AuthPolicy` quedan aceptadas y **nunca
enforceadas**: los objetos se ven en verde y el tráfico pasa sin validar.

```bash
cd specs/prerequisites
cp terraform.tfvars.example terraform.tfvars   # completar kube_context
tofu init && tofu apply
```

⚠️ **Es un ejemplo de referencia, no la instalación del cliente.** Las versiones están pineadas a
las validadas en la PoC (Kuadrant `1.5.2`, Gateway API `v1.3.0`); el cluster destino puede tener
otras. Y `manage_gateway_api_crds` tiene que quedar en `false` en OpenShift: ahí los CRDs los
gestiona su propio operator y reinstalarlos genera drift.

**Lo que este layer NO instala** con Terraform, y el service igual da por hecho: el `Gateway` de
**ingreso** y su `AuthPolicy` de validación, la PKI, y los Secrets de firma en `kuadrant-system`.
Son decisiones de plataforma —qué expone cada cluster, con qué certificados— que no corresponden a
un ejemplo, así que viajan como **manifiestos explícitos** en
[`specs/prerequisites/manifests/`](./specs/prerequisites/manifests), con los placeholders y el orden
de aplicación documentados en [`specs/prerequisites/README.md`](./specs/prerequisites/README.md).

### `specs/install/` — registrar el service

Registra el service specification leyendo las specs **de este repo** (`git_provider = "local"`) y
le asocia el notification channel con su API key.

```bash
cd specs/install
cp terraform.tfvars.example terraform.tfvars   # completar nrn y las dos api keys
tofu init && tofu apply
```

El `tags_selectors` es lo que decide **qué agente** atiende las notificaciones. Con un agente por
cluster, tiene que matchear los tags con los que arranca cada uno.

## Puesta en marcha

El service lo ejecuta un **agente de nullplatform** con `runtime host` o in-cluster. Hay dos juegos
de configuración y viven en lugares distintos a propósito.

### 1. Propiedades del cluster: van en el env del agente

Son de la instalación, no del formulario, así que las pasa quien levanta el agente
(`-command-executor-env` con `runtime host`, o el `env` del chart in-cluster). Un agente por cluster.

| variable | qué es |
|---|---|
| ~~`ORIGIN`~~ | Ya no existe. La plataforma sale de la dimensión `site` de la instancia: `aws-*` → `eks`, `openshift-*` → `openshift`. Sin `site`, el `build_context` aborta. |
| `CLUSTER_LABEL` | cómo se identifica este cluster en el header `X-S2S-Cluster` de las respuestas. |
| `KUBECONFIG` | dedicado, no el `~/.kube/config` del usuario: los scripts invocan `kubectl` sin `--context`, así que dependen del `current-context`. Un `use-context` en otra terminal redirigiría el reconcile a otro cluster sin avisar. |
| `PATH` | tiene que resolver `bash` **>= 4**, `kubectl`, `jq`, `gomplate` y `git`. En macOS el `/bin/bash` 3.2 rompe el `logging` con *bad substitution*. |
| `APPLICATION_TYPES_WITH_NO_AUTH_POLICY` | opcional: `application_type` de la metadata de la aplicación, separados por coma, cuyas routes de ingreso quedan sin validador (default `BFF,SPA`; vacía, todas lo llevan). Con `cluster-keys` el apply borra el validador que la route ya tuviera. |

que está versionado. Va sólo por el env del agente.

### 2. Direcciones del sustrato: van en el `configuration:` de los workflows

Esas sí están versionadas, en `workflows/openshift/*.yaml`. Son iguales para todas las instancias de
un cluster y ninguna es un secreto:

La mayoría no hace falta declararlas: `defaults.json` tiene el valor que
corresponde a cada **sustrato** y **entorno**, y de ahí salen el Gateway de ingreso, su namespace,
la dirección del peer y el cluster del que se arma `PEER_JWKS_URL`. Declarar una la saca de la
tabla, y un `*_OVERRIDE` le gana a todo. El ingreso local y la URL del JWKS del peer no están en
la tabla porque se derivan de los otros valores.

Dentro del entorno puede haber un sub-bloque por **cluster**, y ese le gana al valor suelto del
entorno. El cluster sale de la metadata `infrastructure.clusters.<entorno>` del namespace de
nullplatform: es el cluster de OpenShift donde corre ese namespace en ese entorno. Se usa para que
una instancia en EKS apunte al OCP que le toca, que en QAS y PRD no es el mismo para todos los
namespaces. El sub-bloque declara el par `PEER_GATEWAY_HOST` + `PEER_CLUSTER`: el shard por el que
sale el tráfico y el cluster cuyo JWKS se valida son el mismo destino, y declarar uno sin el otro
deja `PEER_JWKS_URL` vacío sin que nada falle. El resto de las claves sigue saliendo del entorno.
Si el namespace no declara la metadata, el entorno no figura en ella, o el sub-bloque trae la clave
vacía, la resolución cae al valor del entorno como siempre. En QAS ese valor es el par de
`paas-apps1-qapg`, así que un namespace al que todavía no le cargaron la metadata sale por el
shard 1: es el default elegido, no un descuido. La cadena completa queda:

```
*_OVERRIDE  →  declarado en el workflow o el agente  →  bloque del cluster  →  bloque del entorno  →  global
```

| clave | qué es |
|---|---|
| `PEER_GATEWAY_HOST` | host del registro de Istio que alcanza al ingreso del sustrato **opuesto**. Lo publica el `ServiceEntry` del chart del namespace y los dos valores tienen que coincidir. |
| `LOCAL_INGRESS_HOST` | ingreso de **este** cluster. Con un `site` `aws-*` la rama que atiende EKS también entra por acá. |
| `LOCAL_INGRESS_TLS_MODE` | `skip-verify` (default) o `certificate`. Con `certificate` el egreso valida el cert del ingreso contra `PEER_CA_SECRET`; con `skip-verify` cifra pero **no autentica al servidor**, que es lo que hace falta cuando el cert del ingreso no cubre su nombre interno de Service. Cualquier otro valor aborta. |
| `GATEWAY_NAMESPACE` | namespace del Gateway de ingreso. |
| `INGRESS_AUTHPOLICY` | la `AuthPolicy` que valida el token en el ingreso. El service no la crea: espera a que quede `Enforced` después de colgarle su route. |
| `EGRESS_ISSUER_URL` | el `iss` del token, con `{namespace}` sustituido. Default `https://egress.{namespace}.s2s.local`. Tiene que coincidir con el `__EGRESS_ISSUER__` del validador del cluster. |
| `WRISTBAND_SECRET_NAME` | Secret con la clave de firma. `{namespace}` se interpola. |
| `PEER_CA_SECRET` | CA con la que se valida el cert del peer, y el del ingreso local sólo con `LOCAL_INGRESS_TLS_MODE=certificate`. |
| `GATEWAY_CLASS`, `LISTEN_PORT` | del Gateway. |
| `TOKEN_DURATION` | vigencia del wristband, en segundos. |

⚠️ **Los valores que vienen en este repo son los de la PoC** y hay que cambiarlos antes de usarlo.
El más importante es `PEER_GATEWAY_HOST`: apunta a un overlay de Tailscale, que era el andamiaje
para conectar un OpenShift local con un EKS en AWS. En el destino real ese rol lo cumple la
conectividad corporativa y el valor es otro. El mecanismo de identidad no se entera del cambio.

### 3. Lo que tiene que existir antes

Este service **no provisiona el layer de plataforma**. Da por hecho, en cada cluster:

- el `Gateway` de **ingreso** y su `AuthPolicy` de validación, en `GATEWAY_NAMESPACE`;
- un `ReferenceGrant` en el namespace del ingreso que habilite a cada namespace de aplicación a
  consumir el `Service` del ingreso. **El service no lo crea: lo verifica y aborta si falta**, con
  el detalle de lo que hay que pedirle al equipo que administra el cluster. Si el agente no tiene
  permiso para listarlos, no aborta: **avisa por warning y sigue**, porque no poder mirar y saber
  que falta son cosas distintas;
- el endpoint de JWKS de este cluster y la resolución del JWKS del peer;
- los Secrets de firma en `kuadrant-system` y la CA del peer;
- Kuadrant y Gateway API instalados, con una `GatewayClass` utilizable;
- el RBAC de abajo, aplicado una vez por namespace destino.

Todo eso está como manifiesto listo para aplicar en
[`specs/prerequisites/manifests/`](./specs/prerequisites/manifests).

## Tests

```bash
PATH=/opt/homebrew/bin:$PATH bats tests/
```

Requieren **bash >= 4**, **yq**, **gomplate** y **git**. La suite aborta si falta alguno en vez de saltear los tests:
en el bash 3.2 de macOS un test con varias `[[ ]]` evalúa sólo la última y la suite daría verde
sin probar nada.

## RBAC

El agente np necesita permisos sobre `services` y sobre los objetos de Gateway API, Kuadrant e
Istio del namespace de cada app. **No necesita leer Secrets**: la clave de firma la referencia la
`AuthPolicy` por nombre y vive en otro namespace.

El RBAC es uno solo para los dos services del entregable: éste y el `api-manager-publisher` corren
en el mismo pod y comparten ServiceAccount, así que cubre la unión de lo que hacen los dos. El
operador del cluster lo aplica **una vez por cluster**:

```bash
KEYS_NAMESPACE=kuadrant-system \
AGENT_SA=np-agent AGENT_NAMESPACE=nullplatform-tools \
  gomplate -f rbac/np-agent-rbac.yaml.tpl | kubectl apply -f -
```

Los permisos sobre los objetos de red van en un `ClusterRole`, no en un `Role` por namespace: el
namespace de cada app sale del provider `container-orchestration` de la instancia, así que no se
conoce al instalar y crece a medida que se onboardean aplicaciones. `AGENT_NAMESPACE` es dónde vive
el ServiceAccount del agente, que es otra cosa: el pod corre en `nullplatform-tools` y actúa sobre
los namespaces de las apps.

Lo único namespaced es el `Role` de `KEYS_NAMESPACE`, con `secrets: [create, delete]` y sin `get` ni
`list`. Queda acotado a propósito: en ese namespace también vive la clave de firma del wristband.

Si el cluster-wide no pasa la aprobación de seguridad, el template trae comentada una alternativa
con una lista explícita de namespaces (`TARGET_NAMESPACES`): mismo `ClusterRole`, pero bindeado con
un `RoleBinding` por namespace en vez de un `ClusterRoleBinding`. Las instrucciones para activarla
están en el propio archivo. Ojo con dos cosas: la lista tiene que incluir `gateways`, y onboardear
una app nueva pasa a requerir un `RoleBinding` más.

Ajustar `AGENT_SA`/`AGENT_NAMESPACE` al ServiceAccount real del agente en el cluster.

---

## Procedencia

Este service se desarrolló y se validó punta a punta en el repo de implementación de la PoC
(`nullplatform-implementations/galicia-banco`, bajo `services/egress-interceptor/`). Acá viaja
**sólo el service**: código, manifiestos, spec, workflows y tests.

Lo que quedó allá y no hace falta para correrlo:

- los planes de diseño y los documentos de decisiones;
- el runbook de pruebas y los scripts de la demo;
- los launchers del agente de la PoC, atados a un CRC local, a un perfil de AWS y a un overlay de
  Tailscale. Lo que esos scripts hacían está descripto en **Puesta en marcha**: son las variables
  que hay que pasarle al agente, no código del service.

El layer de plataforma que este service **asume que ya existe** —el `Gateway` de ingreso, su
`AuthPolicy` de validación, la PKI y los Secrets de firma— no viaja como código de la PoC: viaja
como los manifiestos de [`specs/prerequisites/manifests/`](./specs/prerequisites/manifests), para
aplicar con los valores del cluster destino.

## Documentación de trabajo

El diseño, los planes y el registro de los pivotes están en [`docs/`](./docs/README.md). Es material
interno del desarrollo, no documentación de uso.
