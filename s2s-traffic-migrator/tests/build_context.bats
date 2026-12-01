#!/usr/bin/env bats
# build_context lee de DOS fuentes distintas y no son intercambiables:
#   $CONTEXT            lo arma el CLI con --build-context: account, application, namespace, providers
#   $NP_ACTION_CONTEXT  la notificación cruda: .notification.service y .notification.parameters
#
# El mock de `np` modela lo verificado contra el CLI real (v2.8.0): aplica el filtro de --query a la
# respuesta, y ante un 403 sale con status 1 escribiendo el error en STDOUT, no en stderr.

setup() {
  [ "${BASH_VERSINFO[0]}" -ge 4 ] || {
    echo "bats necesita bash >= 4 (tenés ${BASH_VERSION}). Corré: PATH=/opt/homebrew/bin:\$PATH bats tests/" >&2
    return 1
  }
  BC="${BATS_TEST_DIRNAME}/../scripts/k8s/build_context"
  source "${BATS_TEST_DIRNAME}/../logging"
  export -f log
  unset APPLICATION_TYPES_WITH_NO_AUTH_POLICY
  NS_PROVIDER=payments
  APP_ID=142495574
  ATTRS='{"cluster":"crc","interceptions":[{"service_name":"reports","scope":"prod","percent":100}]}'
  PARAMS='{"cluster":"crc","interceptions":[{"service_name":"reports","scope":"dev","percent":50}]}'

  # Configuración del workflow, no del form: la dirección del ingreso del sustrato opuesto.
  export PEER_GATEWAY_HOST=kuadrant.peer.example.io

  export NP_CALLS_LOG="$BATS_TEST_TMPDIR/np-calls.log"
  export NP_MOCK_MODE=ok
  export NP_MOCK_SCOPES='[
    {"slug":"dev","domain":"gal-poc-reports-dev-cvbdn.galicia-poc.nullapps.io"},
    {"slug":"prod","domain":"gal-poc-reports-prod-xiist.galicia-poc.nullapps.io"}
  ]'
  : >"$NP_CALLS_LOG"

  mkdir -p "$BATS_TEST_TMPDIR/bin"
  cat >"$BATS_TEST_TMPDIR/bin/np" <<'MOCK'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$NP_CALLS_LOG"
if [ "$NP_MOCK_MODE" = "forbidden" ]; then
  echo '{"error":"request failed with status 403: insufficient permission"}'
  exit 1
fi
QUERY=.
while [ $# -gt 0 ]; do
  case "$1" in
    --query) QUERY="$2"; shift 2 ;;
    *) shift ;;
  esac
done
printf %s "$NP_MOCK_SCOPES" | jq -c '{results: .}' | jq -c "$QUERY"
MOCK
  chmod +x "$BATS_TEST_TMPDIR/bin/np"
  export FAKE_SIGNING_KEY="$BATS_TEST_TMPDIR/signing-key.txt"
  : >"$FAKE_SIGNING_KEY"
  export AUTHPOLICY_ESTADO=""
  export KUBECTL_CALLS="$BATS_TEST_TMPDIR/kubectl-calls.log"
  : >"$KUBECTL_CALLS"
  cat >"$BATS_TEST_TMPDIR/bin/kubectl" <<'MOCK'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$KUBECTL_CALLS"
case "${AUTHPOLICY_ESTADO:-}" in
  notfound)
    echo 'Error from server (NotFound): authpolicies.kuadrant.io "sign" not found' >&2
    exit 1 ;;
  forbidden)
    echo 'Error from server (Forbidden): authpolicies.kuadrant.io is forbidden: User "system:serviceaccount:nullplatform-tools:np-agent" cannot get resource "authpolicies" in API group "kuadrant.io" in the namespace "payments"' >&2
    exit 1 ;;
esac
# El mock responde por campo pedido, como el kubectl real: el jsonpath de la llamada decide.
case "$*" in
  *signingKeyRefs*) cat "$FAKE_SIGNING_KEY" ;;
  *customClaims.src_cluster*) printf '%s' "${FAKE_SRC_CLUSTER-gal-poc}" ;;
  *wristband.issuer*) printf '%s' "${FAKE_ISSUER-https://egress.gal-poc.bancogalicia.com.ar}" ;;
  *) cat "$FAKE_SIGNING_KEY" ;;
esac
MOCK
  chmod +x "$BATS_TEST_TMPDIR/bin/kubectl"
  PATH="$BATS_TEST_TMPDIR/bin:$PATH"
}

ctx() {
  jq -nc --arg ns "$NS_PROVIDER" --argjson app "${APP_ID:-null}" \
    'if $ns == "" then {providers:{}} else {providers:{"container-orchestration":{cluster:{namespace:$ns}}}} end
     + {account:{}, namespace:{}, application: (if $app == null then {} else {id:$app} end)}'
}

notif() {  # <type> <attrs> <params>
  jq -nc --arg t "${1:-create}" --argjson a "${2:-$ATTRS}" --argjson p "${3:-$PARAMS}" \
    '{notification:{type:$t, service:{id:"svc-1", attributes:$a, dimensions:{site:"openshift-crc"}}, parameters:$p}}'
}

run_bc() { CONTEXT="$(ctx)" NP_ACTION_CONTEXT="$(notif "$@")" run bash "$BC"; }

run_bc_site() {  # <json de dimensions, o "" para omitirlas>
  local dims="$1" n
  if [ -z "$dims" ]; then
    n=$(jq -nc --argjson a "$ATTRS" '{notification:{type:"create", service:{id:"svc-1", attributes:$a}, parameters:{}}}')
  else
    n=$(jq -nc --argjson a "$ATTRS" --argjson d "$dims" '{notification:{type:"create", service:{id:"svc-1", attributes:$a, dimensions:$d}, parameters:{}}}')
  fi
  CONTEXT="$(ctx)" NP_ACTION_CONTEXT="$n" run bash "$BC"
}

interceptions() { echo "$1" | grep '^INTERCEPTIONS_JSON=' | sed 's/^INTERCEPTIONS_JSON=//'; }

@test "el namespace sale del provider container-orchestration, no de un atributo" {
  # Es el namespace del servicio DESTINO: la instancia se cuelga de la app dueña del servicio.
  run_bc
  [ "$status" -eq 0 ]
  [[ "$output" == *"ns=payments"* ]]
}

@test "el namespace NO se busca en la notificación" {
  # Son dos fuentes distintas: si se confundieran, el reconcile tocaría el namespace equivocado.
  NS_PROVIDER=""
  CONTEXT="$(ctx)" \
  NP_ACTION_CONTEXT="$(jq -nc --argjson a "$ATTRS" '{notification:{type:"create",service:{id:"s",attributes:($a+{namespace:"desde-la-notificacion"}),dimensions:{site:"openshift-crc"}},parameters:{}}}')" \
    run bash "$BC"
  [ "$status" -eq 0 ]
  [[ "$output" != *"ns=desde-la-notificacion"* ]]
  [[ "$output" == *"ns=nullplatform"* ]]
}

@test "sin provider, cae al default nullplatform" {
  NS_PROVIDER=""
  run_bc
  [ "$status" -eq 0 ]
  [[ "$output" == *"ns=nullplatform"* ]]
}

@test "NAMESPACE_OVERRIDE gana sobre el provider" {
  CONTEXT="$(ctx)" NP_ACTION_CONTEXT="$(notif)" NAMESPACE_OVERRIDE=forzado run bash "$BC"
  [ "$status" -eq 0 ]
  [[ "$output" == *"ns=forzado"* ]]
}

@test "la regla del namespace es la MISMA para todas las acciones" {
  # Un delete que se saltee la resolución no sabe dónde borrar.
  for t in create update delete; do
    run_bc "$t"
    [ "$status" -eq 0 ]
    [[ "$output" == *"ns=payments"* ]]
  done
}

@test "RECHAZA un namespace inválido aunque venga del provider" {
  NS_PROVIDER="pay; rm -rf /"
  run_bc
  [ "$status" -ne 0 ]
}

@test "las interceptions salen de la notificación, no del CONTEXT del CLI" {
  run_bc
  [ "$status" -eq 0 ]
  [ "$(interceptions "$output" | jq -r 'length')" -eq 1 ]
}

@test "los parameters de la acción PISAN a los attributes guardados" {
  # Es lo que permite que un update sea una sola llamada, sin un `np service patch` previo.
  run_bc update
  [ "$status" -eq 0 ]
  local i; i=$(interceptions "$output")
  [ "$(echo "$i" | jq -r '.[0].scope')" = "dev" ]
  [ "$(echo "$i" | jq -r '.[0].percent')" -eq 50 ]
}

@test "sin parameters sobreviven los attributes guardados" {
  run_bc update "$ATTRS" '{}'
  [ "$status" -eq 0 ]
  [ "$(interceptions "$output" | jq -r '.[0].scope')" = "prod" ]
}

@test "una notificación sin interceptions no rompe: lista vacía" {
  run_bc create '{"cluster":"crc"}' '{}'
  [ "$status" -eq 0 ]
  [ "$(interceptions "$output")" = "[]" ]
}

@test "sin interceptions NO se llama a np: no hay nada que resolver" {
  run_bc create '{"cluster":"crc"}' '{}'
  [ "$status" -eq 0 ]
  [ ! -s "$NP_CALLS_LOG" ]
}

@test "el atributo cluster no lo lee ningún script: es sólo para el selector del channel" {
  # Va a morir cuando el cluster sea una dimension. Que el código lo ignore es lo que hace que
  # esa migración sea borrar un campo del form y nada más.
  run_bc
  [ "$status" -eq 0 ]
  [[ "$output" != *"cluster="* ]]
  run grep -rn "attributes.*cluster\|TARGET_CLUSTER" "${BATS_TEST_DIRNAME}/../scripts/"
  [ "$status" -ne 0 ]
}

@test "el Secret de firma se deriva del namespace: una clave por namespace" {
  # Es el invariante que sostiene la identidad en el ingreso, donde cada clave tiene su propia
  # regla. Un nombre fijo haría que todos los namespaces firmaran con la misma clave.
  run_bc
  [[ "$output" == *"key=wristband-key-payments-g0"* ]]

  NS_PROVIDER=other
  run_bc
  [[ "$output" == *"key=wristband-key-other-g0"* ]]
}

@test "sin AuthPolicy de firma todavía, el nombre es el de la generación inicial" {
  AUTHPOLICY_ESTADO=notfound run_bc
  [ "$status" -eq 0 ]
  [[ "$output" == *"key=wristband-key-payments-g0"* ]]
}

@test "la clave vigente sale de la AuthPolicy de firma, aunque no siga ningún patrón" {
  # El rotador le pone un nombre con timestamp que no se puede derivar: si esto se adivinara,
  # la AuthPolicy quedaría apuntando a un Secret que no existe y el tráfico se cae.
  printf 'wristband-key-payments-20260115030000' >"$FAKE_SIGNING_KEY"
  run_bc
  [ "$status" -eq 0 ]
  [[ "$output" == *"key=wristband-key-payments-20260115030000"* ]]
}

@test "una AuthPolicy sin clave declarada cae al nombre de la generación inicial" {
  : >"$FAKE_SIGNING_KEY"
  run_bc
  [ "$status" -eq 0 ]
  [[ "$output" == *"key=wristband-key-payments-g0"* ]]
}

@test "la consulta es a la AuthPolicy de firma, en el namespace de la app" {
  run_bc
  run grep -c -- "-n payments get authpolicy sign" "$KUBECTL_CALLS"
  [ "$output" -ge 1 ]
}

@test "lo que se lee es el signingKeyRefs del wristband, no cualquier campo" {
  run_bc
  run grep -c "wristband.signingKeyRefs\[0\].name" "$KUBECTL_CALLS"
  [ "$output" -ge 1 ]
}

@test "un error de API que no es NotFound ABORTA en vez de inventar un nombre" {
  # Un Forbidden tratado como 'todavía no hay' repuntaría la AuthPolicy de un namespace que ya
  # rotó, a una clave que no existe, y el tráfico se cae sin que nadie toque nada.
  AUTHPOLICY_ESTADO=forbidden run_bc
  [ "$status" -ne 0 ]
  [[ "$output" != *"key=wristband-key-payments-g0"* ]]
}

@test "el error de RBAC nombra la AuthPolicy y el namespace donde falló" {
  AUTHPOLICY_ESTADO=forbidden run_bc
  [[ "$output" == *"sign"* ]]
  [[ "$output" == *"payments"* ]]
}

@test "WRISTBAND_SECRET_NAME explícito le gana a lo que haya en el cluster" {
  printf 'wristband-key-payments-g7' >"$FAKE_SIGNING_KEY"
  CONTEXT="$(ctx)" NP_ACTION_CONTEXT="$(notif)" WRISTBAND_SECRET_NAME='{namespace}-fija' run bash "$BC"
  [ "$status" -eq 0 ]
  [[ "$output" == *"key=payments-fija"* ]]
}

@test "WRISTBAND_SECRET_NAME de la configuración del workflow sustituye {namespace}" {
  CONTEXT="$(ctx)" NP_ACTION_CONTEXT="$(notif)" WRISTBAND_SECRET_NAME='{namespace}-firma' run bash "$BC"
  [ "$status" -eq 0 ]
  [[ "$output" == *"key=payments-firma"* ]]
}

@test "la configuración llega por env del workflow, sin values.yaml" {
  [ ! -f "${BATS_TEST_DIRNAME}/../values.yaml" ]
  CONTEXT="$(ctx)" NP_ACTION_CONTEXT="$(notif)" \
    PEER_CA_SECRET=ca-propia LISTEN_PORT=9090 TOKEN_DURATION=60 GATEWAY_CLASS=otra run bash "$BC"
  [ "$status" -eq 0 ]
}

@test "la plataforma sale del site, no del entorno del agente" {
  run_bc
  [ "$status" -eq 0 ]
  [[ "$output" == *"site=openshift-crc"* ]]
  [[ "$output" == *"platform=openshift"* ]]
}

@test "un site con prefijo aws- resuelve a la plataforma eks" {
  run_bc_site '{"site":"aws-us-east-1"}'
  [ "$status" -eq 0 ]
  [[ "$output" == *"platform=eks"* ]]
}

@test "el prefijo del site no exige guion: la dimension puede valer el sustrato" {
  run_bc_site '{"site":"openshift"}'
  [ "$status" -eq 0 ]
  [[ "$output" == *"platform=openshift"* ]] || false

  run_bc_site '{"site":"aws"}'
  [ "$status" -eq 0 ]
  [[ "$output" == *"platform=eks"* ]]
}

@test "sin la dimension site ABORTA en vez de asumir una plataforma" {
  run_bc_site ""
  [ "$status" -ne 0 ]
  [[ "$output" == *"no declara la dimension"* ]]
}

@test "un site con prefijo desconocido ABORTA" {
  run_bc_site '{"site":"gcp-europe"}'
  [ "$status" -ne 0 ]
  [[ "$output" == *"no reconocido"* ]]
}

# ── resolución de scope → FQDN ────────────────────────────────────────────────────────────────

@test "el slug del scope se resuelve al domain y viaja como scope_fqdn" {
  # Es el corazón del cambio: el dev declara una identidad de nullplatform y la plataforma resuelve
  # la dirección. Ningún campo del form contiene un hostname.
  run_bc update
  [ "$status" -eq 0 ]
  [ "$(interceptions "$output" | jq -r '.[0].scope_fqdn')" = "gal-poc-reports-dev-cvbdn.galicia-poc.nullapps.io" ]
}

@test "el slug original CONVIVE con el FQDN resuelto" {
  # El slug es lo que el dev eligió; el FQDN es derivado. Los dos tienen que sobrevivir: sin el slug
  # un update no puede mostrar en el form lo que estaba configurado, y sin el FQDN no hay a dónde
  # rutear. Se asertan juntos para que el test no pase con un objeto al que le falte uno.
  run_bc update
  [ "$(interceptions "$output" | jq -r '.[0] | [.scope, .scope_fqdn] | @tsv')" \
    = "$(printf 'dev\tgal-poc-reports-dev-cvbdn.galicia-poc.nullapps.io')" ]
}

@test "la resolución consulta los scopes de la aplicación del CONTEXT, sólo los activos" {
  run_bc
  [ "$status" -eq 0 ]
  grep -q -- "--application-id 142495574" "$NP_CALLS_LOG"
  grep -q -- "--status active" "$NP_CALLS_LOG"
  grep -q -- "scope list" "$NP_CALLS_LOG"
}

@test "una sola llamada a np aunque haya varias reglas con el mismo scope" {
  run_bc create "$ATTRS" '{"interceptions":[
    {"service_name":"reports","scope":"dev","percent":10},
    {"service_name":"ledger","scope":"dev","percent":90}]}'
  [ "$status" -eq 0 ]
  [ "$(wc -l <"$NP_CALLS_LOG")" -eq 1 ]
  [ "$(interceptions "$output" | jq -r '[.[].scope_fqdn] | unique | length')" -eq 1 ]
}

@test "un scope que no existe ABORTA y dice cuáles hay" {
  run_bc create "$ATTRS" '{"interceptions":[{"service_name":"reports","scope":"qa","percent":50}]}'
  [ "$status" -ne 0 ]
  [[ "$output" == *"qa"* ]]
  [[ "$output" == *"dev, prod"* ]]
}

@test "un scope creado pero SIN desplegar aborta en vez de rendir un hostname inválido" {
  # 'To be defined' es un string, no null: pasa cualquier chequeo de vacío.
  export NP_MOCK_SCOPES='[{"slug":"dev","domain":"To be defined"}]'
  run_bc update
  [ "$status" -ne 0 ]
  [[ "$output" == *"To be defined"* ]]
}

@test "una regla sin scope aborta antes de llamar a np" {
  run_bc create "$ATTRS" '{"interceptions":[{"service_name":"reports","percent":50}]}'
  [ "$status" -ne 0 ]
  [ ! -s "$NP_CALLS_LOG" ]
}

@test "si np falla, aborta: no sigue con el objeto de error como si fuera la lista" {
  # np escribe el error en stdout y sale con 1. Sin propagar el status, `(.results? // .)` tomaría
  # el objeto {error} como lista y NINGÚN scope resolvería, con el mensaje equivocado.
  export NP_MOCK_MODE=forbidden
  run_bc
  [ "$status" -ne 0 ]
  [[ "$output" != *"no está entre los scopes activos"* ]]
}

@test "RECHAZA un domain con inyección de YAML" {
  # El FQDN se interpola en el HTTPRoute. Viene de la API, pero la API no es una frontera de
  # confianza para YAML.
  export NP_MOCK_SCOPES='[{"slug":"dev","domain":"ok.example.io\n        - name: inyectado"}]'
  run_bc update
  [ "$status" -ne 0 ]
}

svc_name() { interceptions "$1" | jq -r '.[0].service_name'; }

rule() {  # <service_name tal cual lo escribe el dev>
  jq -nc --arg s "$1" '{interceptions:[{service_name:$s, scope:"dev", percent:50}]}'
}

@test "el nombre corto pasa tal cual" {
  run_bc create "$ATTRS" "$(rule reports)"
  [ "$status" -eq 0 ]
  [ "$(svc_name "$output")" = "reports" ]
}

@test "<svc>.<ns> normaliza al nombre corto" {
  run_bc create "$ATTRS" "$(rule reports.payments)"
  [ "$status" -eq 0 ]
  [ "$(svc_name "$output")" = "reports" ]
}

@test "<svc>.<ns>.svc normaliza al nombre corto" {
  run_bc create "$ATTRS" "$(rule reports.payments.svc)"
  [ "$status" -eq 0 ]
  [ "$(svc_name "$output")" = "reports" ]
}

@test "el FQDN completo normaliza al nombre corto" {
  run_bc create "$ATTRS" "$(rule reports.payments.svc.cluster.local)"
  [ "$status" -eq 0 ]
  [ "$(svc_name "$output")" = "reports" ]
}

@test "un FQDN absoluto -con el punto final- también normaliza" {
  run_bc create "$ATTRS" "$(rule reports.payments.svc.cluster.local.)"
  [ "$status" -eq 0 ]
  [ "$(svc_name "$output")" = "reports" ]
}

@test "el DNS es case-insensitive: las mayúsculas normalizan" {
  run_bc create "$ATTRS" "$(rule Reports.Payments.SVC.Cluster.Local)"
  [ "$status" -eq 0 ]
  [ "$(svc_name "$output")" = "reports" ]
}

@test "el nombre corto y el FQDN completo rinden el MISMO contexto de render" {
  run_bc create "$ATTRS" "$(rule reports)"
  [ "$status" -eq 0 ]
  local corto; corto=$(interceptions "$output")
  run_bc create "$ATTRS" "$(rule reports.payments.svc.cluster.local)"
  [ "$status" -eq 0 ]
  [ "$(interceptions "$output")" = "$corto" ]
}

@test "un namespace distinto al del servicio ABORTA y manda a Endpoint Exposer" {
  run_bc create "$ATTRS" "$(rule reports.otro-ns)"
  [ "$status" -ne 0 ]
  [[ "$output" == *"otro-ns"* ]]
  [[ "$output" == *"payments"* ]]
  [[ "${output,,}" == *"intra-namespace"* ]]
  [[ "${output,,}" == *"endpoint exposer"* ]]
}

@test "un typo en cluster.local ABORTA en vez de interceptar un servicio que nadie llama" {
  run_bc create "$ATTRS" "$(rule reports.payments.svc.cluster.locl)"
  [ "$status" -ne 0 ]
}

@test "un host externo al cluster ABORTA" {
  run_bc create "$ATTRS" "$(rule reports.example.com)"
  [ "$status" -ne 0 ]
}

@test "el sufijo tiene que ser 'svc', no cualquier label" {
  run_bc create "$ATTRS" "$(rule reports.payments.pod)"
  [ "$status" -ne 0 ]
}

@test "RECHAZA un service_name con inyección de YAML" {
  run_bc create "$ATTRS" "$(rule 'reports\n  evil: si')"
  [ "$status" -ne 0 ]
}

@test "RECHAZA un service_name que no es un label DNS válido" {
  run_bc create "$ATTRS" "$(rule -reports)"
  [ "$status" -ne 0 ]
}

@test "un punto INICIAL ABORTA: el primer label vacío no es un nombre de servicio" {
  run_bc create "$ATTRS" "$(rule .reports)"
  [ "$status" -ne 0 ]
  [[ "$output" == *".reports"* ]]
}

@test "un nombre mal escrito NO menciona Endpoint Exposer: sería una pista falsa" {
  run_bc create "$ATTRS" "$(rule -reports)"
  [ "$status" -ne 0 ]
  [[ "${output,,}" != *"endpoint exposer"* ]]
}

@test "un newline al final del nombre ABORTA" {
  run_bc create "$ATTRS" "$(rule 'reports
')"
  [ "$status" -ne 0 ]
}

@test "una regla sin service_name ABORTA" {
  run_bc create "$ATTRS" '{"interceptions":[{"scope":"dev","percent":50}]}'
  [ "$status" -ne 0 ]
}

@test "dos grafías del MISMO servicio ABORTAN en vez de pisarse en silencio" {
  run_bc create "$ATTRS" '{"interceptions":[
    {"service_name":"reports","scope":"dev","percent":10},
    {"service_name":"reports.payments.svc.cluster.local","scope":"dev","percent":90}]}'
  [ "$status" -ne 0 ]
  [[ "$output" == *"reports"* ]]
}

@test "dos servicios DISTINTOS siguen conviviendo" {
  run_bc create "$ATTRS" '{"interceptions":[
    {"service_name":"reports.payments","scope":"dev","percent":10},
    {"service_name":"ledger.payments.svc","scope":"dev","percent":90}]}'
  [ "$status" -eq 0 ]
  [ "$(interceptions "$output" | jq -r '[.[].service_name] | join(",")')" = "reports,ledger" ]
}

@test "la traza dice a qué nombre corto normalizó lo que escribió el dev" {
  run_bc create "$ATTRS" "$(rule reports.payments.svc.cluster.local)"
  [ "$status" -eq 0 ]
  [[ "$output" == *"reports.payments.svc.cluster.local → service reports"* ]]
}

@test "la traza NO habla de normalización cuando el dev escribió el nombre corto" {
  run_bc create "$ATTRS" "$(rule reports)"
  [ "$status" -eq 0 ]
  [[ "$output" != *"→ service reports"* ]]
}

@test "sin PEER_GATEWAY_HOST aborta antes de llamar a np" {
  # Es la dirección por donde sale todo lo migrado. Sin ella el render emitiría un backendRef y un
  # DestinationRule con host vacío, que Istio acepta y nunca rutea.
  unset PEER_GATEWAY_HOST
  run_bc
  [ "$status" -ne 0 ]
  [[ "$output" == *"PEER_GATEWAY_HOST"* ]]
  [ ! -s "$NP_CALLS_LOG" ]
}

@test "sin PEER_INGRESS_HOST el SNI cae en la dirección del gateway, como antes" {
  unset PEER_INGRESS_HOST
  leer_vars PEER_INGRESS_HOST
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *"PEER_INGRESS_HOST=kuadrant.peer.example.io"* ]]
}

@test "RECHAZA un PEER_INGRESS_HOST con inyección" {
  export PEER_INGRESS_HOST='ok.example.io" evil: si'
  run_bc
  [ "$status" -ne 0 ]
}

@test "sin interceptions NO se exige PEER_GATEWAY_HOST: no hay a dónde salir" {
  unset PEER_GATEWAY_HOST
  run_bc create '{"cluster":"crc"}' '{}'
  [ "$status" -eq 0 ]
}

@test "RECHAZA un PEER_GATEWAY_HOST con inyección" {
  export PEER_GATEWAY_HOST='ok.example.io" evil: si'
  run_bc
  [ "$status" -ne 0 ]
}

@test "la traza dice a qué FQDN resolvió cada regla" {
  # Sin esto, diagnosticar un ruteo equivocado obliga a leer el HTTPRoute renderizado.
  run_bc update
  [[ "$output" == *"scope dev = gal-poc-reports-dev-cvbdn.galicia-poc.nullapps.io"* ]]
  [[ "$output" == *"50% al otro sustrato"* ]]
}

@test "un LOCAL_INGRESS_TLS_MODE desconocido ABORTA en vez de elegir uno" {
  LOCAL_INGRESS_TLS_MODE=verify run_bc
  [ "$status" -ne 0 ]
  [[ "$output" == *"LOCAL_INGRESS_TLS_MODE tiene que ser 'skip-verify' o 'certificate'"* ]]
}

@test "LOCAL_INGRESS_TLS_MODE vacío tambien ABORTA: declarar nada no es lo mismo que no declarar" {
  LOCAL_INGRESS_TLS_MODE="" run_bc
  [ "$status" -ne 0 ]
  [[ "$output" == *"LOCAL_INGRESS_TLS_MODE"* ]]
}

@test "sin declararlo, el modo es skip-verify" {
  run_bc
  [ "$status" -eq 0 ]
}

# El nombre del Service y la URL que el validador consulta son el mismo dato en dos lugares. Se
# deriva uno del otro justamente para que no puedan divergir; esto lo fija.
exportado() {  # <variable>
  CONTEXT="$(ctx)" NP_ACTION_CONTEXT="$(notif)" \
    bash -c "source '$BC' >/dev/null 2>&1; printf '%s' \"\$$1\""
}

@test "la URL del JWKS se deriva del nombre del Service y del namespace" {
  [ "$(exportado JWKS_SERVICE_NAME)" = "jwks-egress" ]
  [ "$(exportado LOCAL_JWKS_URL)" = "http://jwks-egress.payments.svc.cluster.local:8080/gal-poc/payments/jwks.json" ]
}

@test "cambiar el nombre del Service mueve la URL con el" {
  export JWKS_SERVICE_NAME=otro-jwks
  [ "$(exportado LOCAL_JWKS_URL)" = "http://otro-jwks.payments.svc.cluster.local:8080/gal-poc/payments/jwks.json" ]
  unset JWKS_SERVICE_NAME
}

@test "una LOCAL_JWKS_URL declarada le gana a la derivada" {
  export LOCAL_JWKS_URL="http://propio:9999/{namespace}/jwks.json"
  [ "$(exportado LOCAL_JWKS_URL)" = "http://propio:9999/payments/jwks.json" ]
  unset LOCAL_JWKS_URL
}

@test "un nombre de Service invalido ABORTA en vez de rendear un Service imposible" {
  export JWKS_SERVICE_NAME="Mal Nombre"
  CONTEXT="$(ctx)" NP_ACTION_CONTEXT="$(notif)" run bash "$BC"
  unset JWKS_SERVICE_NAME
  [ "$status" -ne 0 ]
  [[ "$output" == *"jwks_service_name"* ]]
}

@test "la clave de firma se busca donde la lee Authorino, no en el namespace de la app" {
  [ "$(exportado KEYS_NAMESPACE)" = "kuadrant-system" ]
}

@test "el namespace de las claves no lo puede pisar el entorno" {
  local v
  v=$(CONTEXT="$(ctx)" NP_ACTION_CONTEXT="$(notif)" KEYS_NAMESPACE=payments \
    bash -c "source '$BC' >/dev/null 2>&1; printf '%s' \"\$KEYS_NAMESPACE\"")
  [ "$v" = "kuadrant-system" ]
}

auth_policy_enabled_for() {  # <application_type>
  CONTEXT="$(ctx | jq -c --arg type "$1" '.application.metadata = {scaffolding: {application_type: $type}}')" \
  NP_ACTION_CONTEXT="$(notif)" \
    run bash -c 'source "$1" >/dev/null; bash -c "echo INGRESS_AUTH_POLICY_ENABLED=\$INGRESS_AUTH_POLICY_ENABLED"' _ "$BC"
}

@test "una aplicacion API lleva el validador de ingreso" {
  auth_policy_enabled_for API
  [ "$status" -eq 0 ]
  [[ "$output" == *"INGRESS_AUTH_POLICY_ENABLED=true"* ]]
}

@test "una aplicacion BFF o SPA queda sin validador de ingreso" {
  for type in BFF SPA; do
    auth_policy_enabled_for "$type"
    [ "$status" -eq 0 ] || false
    [[ "$output" == *"INGRESS_AUTH_POLICY_ENABLED=false"* ]] || false
  done
}

@test "una aplicacion sin application_type lleva el validador de ingreso" {
  CONTEXT="$(ctx)" NP_ACTION_CONTEXT="$(notif)" \
    run bash -c 'source "$1" >/dev/null; bash -c "echo INGRESS_AUTH_POLICY_ENABLED=\$INGRESS_AUTH_POLICY_ENABLED"' _ "$BC"
  [ "$status" -eq 0 ]
  [[ "$output" == *"INGRESS_AUTH_POLICY_ENABLED=true"* ]]
}

@test "APPLICATION_TYPES_WITH_NO_AUTH_POLICY elige que tipos quedan sin validador" {
  APPLICATION_TYPES_WITH_NO_AUTH_POLICY=API auth_policy_enabled_for API
  [[ "$output" == *"INGRESS_AUTH_POLICY_ENABLED=false"* ]] || false
  APPLICATION_TYPES_WITH_NO_AUTH_POLICY=API auth_policy_enabled_for BFF
  [[ "$output" == *"INGRESS_AUTH_POLICY_ENABLED=true"* ]]
}

@test "la traza dice que la aplicacion queda sin validador y por que tipo" {
  CONTEXT="$(ctx | jq -c '.application.metadata = {scaffolding: {application_type: "BFF"}}')" \
  NP_ACTION_CONTEXT="$(notif)" run bash "$BC"
  [ "$status" -eq 0 ]
  [[ "$output" == *"BFF"*"sin validador"* ]]
}

@test "la traza dice que una aplicacion API lleva validador" {
  CONTEXT="$(ctx | jq -c '.application.metadata = {scaffolding: {application_type: "API"}}')" \
  NP_ACTION_CONTEXT="$(notif)" run bash "$BC"
  [ "$status" -eq 0 ]
  [[ "$output" == *"tipo API"*"llevan el validador"* ]]
}

@test "sin metadata no aborta y la traza dice que no hay application_type" {
  CONTEXT="$(ctx)" NP_ACTION_CONTEXT="$(notif)" run bash "$BC"
  [ "$status" -eq 0 ]
  [[ "$output" == *"no declara application_type"*"llevan el validador"* ]]
}

@test "entre dos routes con el mismo hostname gana la del Gateway de ingreso configurado" {
  # Caso real: la route de un scope `internet-facing` queda colgada de un Gateway que no existe y
  # comparte hostname con la que sí atiende. Elegir por hostname solo deja el validador en
  # TargetNotFound, adjunto a una route que ningún Gateway sirve.
  cat >"$BATS_TEST_TMPDIR/bin/kubectl" <<'MOCK'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$KUBECTL_CALLS"
case "$*" in
  *"get httproute -o json"*)
    echo '{"items":[
      {"metadata":{"name":"k-8-s-huerfana-internet-facing"},"spec":{"hostnames":["f.example"],"parentRefs":[{"name":"gateway-public","namespace":"gateways"}]}},
      {"metadata":{"name":"k-8-s-la-buena-internal"},"spec":{"hostnames":["f.example"],"parentRefs":[{"name":"s2s-ingress","namespace":"gateways"}]}}]}' ;;
  *signingKeyRefs*) printf 'wristband-key-payments-g0' ;;
  *customClaims.src_cluster*) printf 'gal-poc' ;;
  *wristband.issuer*) printf 'https://egress.gal-poc.bancogalicia.com.ar' ;;
esac
exit 0
MOCK
  chmod +x "$BATS_TEST_TMPDIR/bin/kubectl"
  local elegida
  elegida=$(CONTEXT="$(ctx)" NP_ACTION_CONTEXT="$(notif)" INGRESS_GATEWAY_NAME=s2s-ingress GATEWAY_NAMESPACE=gateways \
    bash -c "source '$BC' >/dev/null 2>&1; route_del_scope f.example")
  [ "$elegida" = "k-8-s-la-buena-internal" ]
}

@test "la sigla sale del namespace del CONTEXT y se exporta para el reconcile" {
  CONTEXT="$(ctx | jq -c '.namespace.slug = "ayrm-menuatenciondig"')" NP_ACTION_CONTEXT="$(notif)" \
    run bash -c 'source "$1" >/dev/null; bash -c "echo SIGLA=\$SIGLA"' _ "$BC"
  [ "$status" -eq 0 ]
  [[ "$output" == *"SIGLA=AYRM"* ]]
}

@test "si no se pueden listar las HTTPRoute, ABORTA en vez de dejar el destino sin validador" {
  cat >"$BATS_TEST_TMPDIR/bin/kubectl" <<'MOCK'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$KUBECTL_CALLS"
case "$*" in
  *"get httproute"*)
    echo 'Error from server (Forbidden): httproutes.gateway.networking.k8s.io is forbidden' >&2
    exit 1 ;;
  *signingKeyRefs*) printf 'wristband-key-payments-g0' ;;
  *customClaims.src_cluster*) printf 'gal-poc' ;;
  *wristband.issuer*) printf 'https://egress.gal-poc.bancogalicia.com.ar' ;;
esac
exit 0
MOCK
  chmod +x "$BATS_TEST_TMPDIR/bin/kubectl"
  run_bc_site '{"site":"aws-us-east-1"}'
  [ "$status" -ne 0 ]
  [[ "$output" == *"no se pudieron listar las HTTPRoute"* ]] || false
  [[ "$output" == *"sin que nadie valide el token"* ]]
}

leer_vars() {  # <nombres...>
  local expr="" n
  for n in "$@"; do expr="${expr}echo ${n}=\$${n}; "; done
  CONTEXT="$(ctx)" NP_ACTION_CONTEXT="$(notif)" run bash -c 'source "$1" >/dev/null; bash -c "$2"' _ "$BC" "$expr"
}

@test "el override del agente le gana al valor que fija el workflow" {
  export GATEWAY_NAMESPACE=gateways GATEWAY_NAMESPACE_OVERRIDE=ingress-ocp
  export INGRESS_GATEWAY_NAME=s2s-ingress INGRESS_GATEWAY_NAME_OVERRIDE=gateway-mesh
  leer_vars GATEWAY_NAMESPACE INGRESS_GATEWAY_NAME
  [ "$status" -eq 0 ]
  [[ "$output" == *"GATEWAY_NAMESPACE=ingress-ocp"* ]] || false
  [[ "$output" == *"INGRESS_GATEWAY_NAME=gateway-mesh"* ]]
}

@test "un override vacío no pisa el valor del workflow" {
  export GATEWAY_NAMESPACE=gateways GATEWAY_NAMESPACE_OVERRIDE=""
  export INGRESS_GATEWAY_NAME=s2s-ingress INGRESS_GATEWAY_NAME_OVERRIDE=""
  export LOCAL_INGRESS_HOST=s2s-ingress-istio.gateways.svc.cluster.local LOCAL_INGRESS_HOST_OVERRIDE=""
  leer_vars GATEWAY_NAMESPACE INGRESS_GATEWAY_NAME LOCAL_INGRESS_HOST
  [ "$status" -eq 0 ]
  [[ "$output" == *"GATEWAY_NAMESPACE=gateways"* ]] || false
  [[ "$output" == *"INGRESS_GATEWAY_NAME=s2s-ingress"* ]] || false
  [[ "$output" == *"LOCAL_INGRESS_HOST=s2s-ingress-istio.gateways.svc.cluster.local"* ]]
}

@test "el override del host de ingreso se propaga al Service y a su namespace" {
  export LOCAL_INGRESS_HOST=s2s-ingress-istio.gateways.svc.cluster.local
  export LOCAL_INGRESS_HOST_OVERRIDE=gateway-mesh-istio.ingress-ocp.svc.cluster.local
  leer_vars LOCAL_INGRESS_HOST LOCAL_INGRESS_SERVICE LOCAL_INGRESS_SERVICE_NAMESPACE
  [ "$status" -eq 0 ]
  [[ "$output" == *"LOCAL_INGRESS_SERVICE=gateway-mesh-istio"* ]] || false
  [[ "$output" == *"LOCAL_INGRESS_SERVICE_NAMESPACE=ingress-ocp"* ]]
}

leer_vars_en() {  # <site> <environment> <nombres...>
  local site="$1" entorno="$2" expr="" n nf
  shift 2
  for n in "$@"; do expr="${expr}echo ${n}=\$${n}; "; done
  nf=$(jq -nc --argjson a "$ATTRS" --argjson p "$PARAMS" --arg s "$site" --arg e "$entorno" \
    '{notification:{type:"create", service:{id:"svc-1", attributes:$a, dimensions:{site:$s, environment:$e}}, parameters:$p}}')
  CONTEXT="$(ctx)" NP_ACTION_CONTEXT="$nf" run bash -c 'source "$1" >/dev/null; bash -c "$2"' _ "$BC" "$expr"
}

@test "en OpenShift los valores salen de la tabla, sin configurar nada en el agente" {
  unset PEER_GATEWAY_HOST
  leer_vars_en openshift dev INGRESS_GATEWAY_NAME GATEWAY_NAMESPACE LOCAL_INGRESS_HOST PEER_GATEWAY_HOST PEER_INGRESS_HOST PEER_TLS_MODE
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *"INGRESS_GATEWAY_NAME=gw-mesh"* ]] || false
  [[ "$output" == *"GATEWAY_NAMESPACE=apim-gateways"* ]] || false
  [[ "$output" == *"LOCAL_INGRESS_HOST=gw-mesh-istio.apim-gateways.svc.cluster.local"* ]] || false
  [[ "$output" == *"PEER_GATEWAY_HOST=eks-backend.external"* ]] || false
  [[ "$output" == *"PEER_INGRESS_HOST=s2s.ms.wd.bancogalicia.com.ar"* ]]
}

@test "la tabla NO apaga la verificación de TLS: eso se declara a mano" {
  unset PEER_GATEWAY_HOST
  leer_vars_en openshift dev PEER_TLS_MODE
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *"PEER_TLS_MODE=certificate"* ]] || false
  [ "$(jq -r '[.. | objects | keys[]] | map(select(. == "PEER_TLS_MODE")) | length' "${BATS_TEST_DIRNAME}/../defaults.json")" -eq 0 ]
}

@test "en EKS los valores salen de la tabla, sin configurar nada en el agente" {
  unset PEER_GATEWAY_HOST
  leer_vars_en aws-us-east-1 dev INGRESS_GATEWAY_NAME GATEWAY_NAMESPACE LOCAL_INGRESS_HOST PEER_GATEWAY_HOST PEER_TLS_MODE
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *"INGRESS_GATEWAY_NAME=gateway-private"* ]] || false
  [[ "$output" == *"GATEWAY_NAMESPACE=gateways"* ]] || false
  [[ "$output" == *"LOCAL_INGRESS_HOST=gateway-private-istio.gateways.svc.cluster.local"* ]] || false
  [[ "$output" == *"PEER_GATEWAY_HOST=shard1.paas-dev.mesh-noprod.bancogalicia.com.ar"* ]] || false
  [[ "$output" == *"PEER_TLS_MODE=certificate"* ]]
}

@test "el JWKS del peer se arma con el cluster de la tabla y el namespace de la instancia" {
  leer_vars_en openshift dev PEER_JWKS_URL
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *"PEER_JWKS_URL=http://jwks-egress.payments.svc.cluster.local:8080/arqc-delta-136/payments/jwks.json"* ]]
}

@test "cada sustrato apunta al JWKS del OTRO: los dos sentidos no se pisan" {
  leer_vars_en openshift dev PEER_JWKS_URL
  [[ "$output" == *"/arqc-delta-136/"* ]] || false
  leer_vars_en aws-us-east-1 dev PEER_JWKS_URL
  [[ "$output" == *"/paas-dev/"* ]]
}

@test "los cuatro entornos estan declarados en los dos sustratos" {
  local f="${BATS_TEST_DIRNAME}/../defaults.json" s e
  for s in openshift aws-us-east-1; do
    for e in dev int qas prd; do
      [ "$(jq -r --arg s "$s" --arg e "$e" '.[$s] | has($e)' "$f")" = "true" ] \
        || { echo "falta $s/$e en defaults.json" >&2; false; }
    done
  done
}

@test "un placeholder vacio se comporta como no configurado y NO tapa el valor global" {
  unset PEER_GATEWAY_HOST
  local t="$BATS_TEST_TMPDIR/placeholder-vacio.json"
  jq '.openshift.int.PEER_CLUSTER = ""' "${BATS_TEST_DIRNAME}/../defaults.json" >"$t" || false
  leer_vars_meta openshift int "" "$t" PEER_JWKS_URL PEER_INGRESS_HOST
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" != *"PEER_JWKS_URL=http"* ]] || { echo "$output"; false; }
  [[ "$output" == *"PEER_INGRESS_HOST=s2s.ms.wd.bancogalicia.com.ar"* ]]
}

@test "un valor declarado le gana a la tabla" {
  export INGRESS_GATEWAY_NAME=puesto-a-mano
  leer_vars_en openshift dev INGRESS_GATEWAY_NAME
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *"INGRESS_GATEWAY_NAME=puesto-a-mano"* ]]
}

@test "un *_OVERRIDE le gana a la tabla y al valor declarado" {
  export INGRESS_GATEWAY_NAME=del-workflow INGRESS_GATEWAY_NAME_OVERRIDE=del-agente
  leer_vars_en openshift dev INGRESS_GATEWAY_NAME
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *"INGRESS_GATEWAY_NAME=del-agente"* ]]
}

@test "un PEER_TLS_MODE declarado vacío sigue abortando: la tabla no lo tapa" {
  export PEER_TLS_MODE=""
  CONTEXT="$(ctx)" NP_ACTION_CONTEXT="$(jq -nc --argjson a "$ATTRS" --argjson p "$PARAMS" '{notification:{type:"create", service:{id:"svc-1", attributes:$a, dimensions:{site:"openshift", environment:"dev"}}, parameters:$p}}')" run bash "$BC"
  [ "$status" -ne 0 ] || { echo "$output"; false; }
  [[ "$output" == *"PEER_TLS_MODE"* ]]
}

@test "un sitio que la tabla no conoce cae en los defaults genéricos" {
  leer_vars GATEWAY_NAMESPACE INGRESS_GATEWAY_NAME LOCAL_INGRESS_HOST LOCAL_INGRESS_SERVICE_NAMESPACE
  [ "$status" -eq 0 ]
  [[ "$output" == *"GATEWAY_NAMESPACE=gateways"* ]] || false
  [[ "$output" == *"INGRESS_GATEWAY_NAME=s2s-ingress"* ]] || false
  [[ "$output" == *"LOCAL_INGRESS_HOST=s2s-ingress-istio.gateways.svc.cluster.local"* ]] || false
  [[ "$output" == *"LOCAL_INGRESS_SERVICE_NAMESPACE=gateways"* ]]
}

@test "el ingreso local se deriva del Gateway, no se declara aparte" {
  export INGRESS_GATEWAY_NAME_OVERRIDE=gw-mesh GATEWAY_NAMESPACE_OVERRIDE=apim-gateways
  leer_vars LOCAL_INGRESS_HOST LOCAL_INGRESS_SERVICE LOCAL_INGRESS_SERVICE_NAMESPACE
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *"LOCAL_INGRESS_HOST=gw-mesh-istio.apim-gateways.svc.cluster.local"* ]] || false
  [[ "$output" == *"LOCAL_INGRESS_SERVICE=gw-mesh-istio"* ]] || false
  [[ "$output" == *"LOCAL_INGRESS_SERVICE_NAMESPACE=apim-gateways"* ]]
}

@test "un override con un valor inválido aborta, igual que uno del workflow" {
  export GATEWAY_NAMESPACE_OVERRIDE="Ingress OCP"
  run_bc
  [ "$status" -ne 0 ]
  [[ "$output" == *"gateway_namespace"* ]]
}

@test "el log dice qué valores pisó el entorno del agente" {
  export GATEWAY_NAMESPACE_OVERRIDE=ingress-ocp
  run_bc
  [ "$status" -eq 0 ]
  [[ "$output" == *"el entorno del agente pisa la configuración del workflow"* ]] || false
  [[ "$output" == *"GATEWAY_NAMESPACE=ingress-ocp"* ]]
}

tabla_con_cluster() {  # <entorno> <cluster> <valor del cluster> [<peer cluster>]
  local f="$BATS_TEST_TMPDIR/defaults-$1-$2.json"
  jq --arg e "$1" --arg c "$2" --arg v "$3" --arg pc "${4:-}" \
    '.["aws-us-east-1"][$e].PEER_GATEWAY_HOST = "shard1.generico.example.ar"
     | .["aws-us-east-1"][$e].PEER_CLUSTER = "generico"
     | .["aws-us-east-1"][$e][$c] = ({PEER_GATEWAY_HOST: $v}
         + (if $pc == "" then {} else {PEER_CLUSTER: $pc} end))' \
    "${BATS_TEST_DIRNAME}/../defaults.json" >"$f" || return 1
  printf %s "$f"
}

leer_vars_meta() {  # <site> <entorno> <metadata json o ""> <tabla o ""> <nombres...>
  local site="$1" entorno="$2" meta="$3" tabla="$4" expr="" n nf c
  shift 4
  for n in "$@"; do expr="${expr}echo ${n}=\$${n}; "; done
  nf=$(jq -nc --argjson a "$ATTRS" --argjson p "$PARAMS" --arg s "$site" --arg e "$entorno" \
    '{notification:{type:"create", service:{id:"svc-1", attributes:$a, dimensions:{site:$s, environment:$e}}, parameters:$p}}') || return 1
  if [ -n "$meta" ]; then
    c=$(ctx | jq -c --argjson m "$meta" '.namespace.metadata = $m') || return 1
  else
    c=$(ctx) || return 1
  fi
  if [ -n "$tabla" ]; then
    CONTEXT="$c" NP_ACTION_CONTEXT="$nf" DEFAULTS_FILE="$tabla" \
      run bash -c 'source "$1" >/dev/null; bash -c "$2"' _ "$BC" "$expr"
  else
    CONTEXT="$c" NP_ACTION_CONTEXT="$nf" \
      run bash -c 'source "$1" >/dev/null; bash -c "$2"' _ "$BC" "$expr"
  fi
}

@test "en EKS el bloque del cluster de la metadata le gana al del entorno" {
  unset PEER_GATEWAY_HOST
  t=$(tabla_con_cluster qas paas-apps1-qapg shard1.qapg.example.ar)
  leer_vars_meta aws-us-east-1 qas '{"infrastructure":{"clusters":{"qas":"paas-apps1-qapg"}}}' "$t" PEER_GATEWAY_HOST
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *"PEER_GATEWAY_HOST=shard1.qapg.example.ar"* ]]
}

@test "un cluster sin sub-bloque en la tabla cae al valor del entorno" {
  unset PEER_GATEWAY_HOST
  t=$(tabla_con_cluster qas paas-apps1-qapg shard1.qapg.example.ar)
  leer_vars_meta aws-us-east-1 qas '{"infrastructure":{"clusters":{"qas":"paas-apps1-otro"}}}' "$t" PEER_GATEWAY_HOST
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *"PEER_GATEWAY_HOST=shard1.generico.example.ar"* ]]
}

@test "sin metadata de infrastructure el valor es el mismo que hoy" {
  unset PEER_GATEWAY_HOST
  t=$(tabla_con_cluster qas paas-apps1-qapg shard1.qapg.example.ar)
  leer_vars_meta aws-us-east-1 qas "" "$t" PEER_GATEWAY_HOST
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *"PEER_GATEWAY_HOST=shard1.generico.example.ar"* ]]
}

@test "un PEER_GATEWAY_HOST declarado le gana al bloque del cluster" {
  export PEER_GATEWAY_HOST=declarado.example.ar
  t=$(tabla_con_cluster qas paas-apps1-qapg shard1.qapg.example.ar)
  leer_vars_meta aws-us-east-1 qas '{"infrastructure":{"clusters":{"qas":"paas-apps1-qapg"}}}' "$t" PEER_GATEWAY_HOST
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *"PEER_GATEWAY_HOST=declarado.example.ar"* ]]
}

@test "un sub-bloque con la clave vacia NO tapa el valor del entorno" {
  unset PEER_GATEWAY_HOST
  t=$(tabla_con_cluster qas paas-apps1-qapg "")
  leer_vars_meta aws-us-east-1 qas '{"infrastructure":{"clusters":{"qas":"paas-apps1-qapg"}}}' "$t" PEER_GATEWAY_HOST
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *"PEER_GATEWAY_HOST=shard1.generico.example.ar"* ]]
}

@test "una metadata malformada se trata como ausente y no aborta" {
  unset PEER_GATEWAY_HOST
  t=$(tabla_con_cluster qas paas-apps1-qapg shard1.qapg.example.ar)
  leer_vars_meta aws-us-east-1 qas '{"infrastructure":{"clusters":"paas-apps1-qapg"}}' "$t" PEER_GATEWAY_HOST
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *"PEER_GATEWAY_HOST=shard1.generico.example.ar"* ]]
}

@test "sin dimension environment la resolucion cae al global y no aborta" {
  unset PEER_GATEWAY_HOST
  leer_vars_meta openshift "" '{"infrastructure":{"clusters":{"qas":"paas-apps1-qapg"}}}' "" PEER_GATEWAY_HOST
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *"PEER_GATEWAY_HOST=eks-backend.external"* ]]
}

@test "un nombre de cluster que colisiona con una clave no rompe el jq" {
  unset PEER_GATEWAY_HOST
  t=$(tabla_con_cluster qas paas-apps1-qapg shard1.qapg.example.ar)
  leer_vars_meta aws-us-east-1 qas '{"infrastructure":{"clusters":{"qas":"PEER_GATEWAY_HOST"}}}' "$t" PEER_GATEWAY_HOST
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *"PEER_GATEWAY_HOST=shard1.generico.example.ar"* ]]
}

@test "un DEFAULTS_FILE inexistente aborta en vez de seguir sin tabla" {
  unset PEER_GATEWAY_HOST
  leer_vars_meta aws-us-east-1 qas "" "$BATS_TEST_TMPDIR/no-existe.json" PEER_GATEWAY_HOST
  [ "$status" -ne 0 ] || { echo "$output"; false; }
  [[ "$output" == *"no se pudo leer"* ]]
}

@test "la tabla declara el sub-bloque de cada cluster conocido de qas y prd" {
  local f="${BATS_TEST_DIRNAME}/../defaults.json"
  [ "$(jq -r '.["aws-us-east-1"].qas | keys_unsorted - ["PEER_GATEWAY_HOST","PEER_CLUSTER"] | join(",")' "$f")" \
    = "paas-apps1-qapg,paas-apps2-qapg,paas-apps3-qapg" ]
  [ "$(jq -r '.["aws-us-east-1"].prd["paas-apps1-prdpg"] | type' "$f")" = "object" ]
}

@test "un DEFAULTS_FILE vacio aborta en vez de caer a la tabla del repo" {
  unset PEER_GATEWAY_HOST
  CONTEXT="$(ctx)" NP_ACTION_CONTEXT="$(notif)" DEFAULTS_FILE="" \
    run bash -c 'source "$1" >/dev/null; bash -c "$2"' _ "$BC" 'echo PEER_GATEWAY_HOST=$PEER_GATEWAY_HOST'
  [ "$status" -ne 0 ] || { echo "$output"; false; }
  [[ "$output" == *"no se pudo leer"* ]]
}

@test "los sub-bloques por cluster solo declaran el par del peer" {
  local f="${BATS_TEST_DIRNAME}/../defaults.json"
  [ "$(jq -r '[.[] | to_entries[] | select(.key != "global") | .value | to_entries[]
               | select(.value | type == "object") | .value | keys[]] | unique | join(",")' "$f")" \
    = "PEER_CLUSTER,PEER_GATEWAY_HOST" ]
}

@test "un sub-bloque con PEER_GATEWAY_HOST declara tambien su PEER_CLUSTER" {
  local f="${BATS_TEST_DIRNAME}/../defaults.json"
  [ "$(jq -r '[.[] | to_entries[] | select(.key != "global") | .value | to_entries[]
               | select(.value | type == "object") | .value
               | select((.PEER_GATEWAY_HOST // "") != "" and (.PEER_CLUSTER // "") == "")] | length' "$f")" = "0" ]
}

@test "en EKS el sub-bloque del cluster tambien elige el JWKS del peer" {
  unset PEER_GATEWAY_HOST PEER_CLUSTER PEER_JWKS_URL
  local t
  t=$(tabla_con_cluster qas paas-apps2-qapg shard1.apps2.example.ar paas-apps2-qapg)
  leer_vars_meta aws-us-east-1 qas '{"infrastructure":{"clusters":{"qas":"paas-apps2-qapg"}}}' "$t" PEER_JWKS_URL
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *":8080/paas-apps2-qapg/"* ]] || { echo "$output"; false; }
  [[ "$output" != *"/generico/"* ]]
}
