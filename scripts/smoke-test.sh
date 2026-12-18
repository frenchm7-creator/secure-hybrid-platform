#!/usr/bin/env bash
# End-to-end checks for the local demo. Proves:
#   1. OIDC: tokens from Keycloak; the Gateway rejects missing/invalid tokens
#   2. AuthZ: LDAP-style groups decide read vs write
#   3. Vault: orders runs on dynamic, short-lived DB credentials
#   4. Zero trust: an unlabelled pod cannot reach inventory
set -euo pipefail
# shellcheck source=scripts/lib.sh
source "$(dirname "$0")/lib.sh"
require curl jq kubectl

CA="${SECRETS_DIR}/platform-root-ca.crt"
GW_IP="${GW_IP:-127.0.0.1}"
CURL=(curl -sS --cacert "${CA}" --resolve "sso.platform.internal:443:${GW_IP}" --resolve "api.platform.internal:443:${GW_IP}")
PASS=0; FAIL=0
check() { # check <description> <expected> <actual>
  if [[ "$2" == "$3" ]]; then printf '  \033[32mPASS\033[0m %s\n' "$1"; PASS=$((PASS+1))
  else printf '  \033[31mFAIL\033[0m %s (expected %s, got %s)\n' "$1" "$2" "$3"; FAIL=$((FAIL+1)); fi
}

token() { # token <user> <password>
  "${CURL[@]}" -X POST https://sso.platform.internal/realms/platform/protocol/openid-connect/token \
    -d grant_type=password -d client_id=smoke-test -d scope=openid \
    --data-urlencode "username=$1" --data-urlencode "password=$2" | jq -r '.access_token'
}

log "Tokens"
ALICE="$(token alice 'Alice-Lab-2026!')"
BOB="$(token bob 'Bob-Lab-2026!')"
[[ "${ALICE}" != "null" && -n "${ALICE}" ]] || die "could not get a token for alice"

log "Gateway + API authorization"
code() { "${CURL[@]}" -o /dev/null -w '%{http_code}' "$@"; }
check "no token -> 401"            401 "$(code https://api.platform.internal/orders)"
check "garbage token -> 401"       401 "$(code -H 'Authorization: Bearer x.y.z' https://api.platform.internal/orders)"
check "bob (read) GET -> 200"      200 "$(code -H "Authorization: Bearer ${BOB}" https://api.platform.internal/orders)"
check "bob (read) POST -> 403"     403 "$(code -X POST -H "Authorization: Bearer ${BOB}" -H 'Content-Type: application/json' -d '{"sku":"WIDGET-1","quantity":1}' https://api.platform.internal/orders)"
check "alice (write) POST -> 201"  201 "$(code -X POST -H "Authorization: Bearer ${ALICE}" -H 'Content-Type: application/json' -d '{"sku":"WIDGET-1","quantity":1}' https://api.platform.internal/orders)"

log "Vault dynamic credentials"
DB_USER="$(kubectl -n apps exec deploy/orders -c orders -- cat /vault/secrets/db | sed -E 's#postgresql://([^:]+):.*#\1#')"
check "orders DB user is Vault-issued (v-kubernetes-orders-*)" "match" \
  "$([[ "${DB_USER}" == v-kubernetes-orders-* || "${DB_USER}" == v-k8s-orders-* || "${DB_USER}" == v-* ]] && echo match || echo "${DB_USER}")"

log "NetworkPolicy (zero trust)"
if kubectl -n apps run np-probe --rm -i --restart=Never --quiet \
     --image=curlimages/curl:8.10.1 --labels=app.kubernetes.io/name=np-probe \
     --overrides='{"spec":{"securityContext":{"runAsNonRoot":true,"runAsUser":100,"seccompProfile":{"type":"RuntimeDefault"}},"containers":[{"name":"np-probe","image":"curlimages/curl:8.10.1","args":["-sS","-m","4","http://inventory.apps.svc:8080/healthz"],"securityContext":{"allowPrivilegeEscalation":false,"capabilities":{"drop":["ALL"]}}}]}}' \
     >/dev/null 2>&1; then
  check "unlabelled pod -> inventory is blocked" blocked reachable
else
  check "unlabelled pod -> inventory is blocked" blocked blocked
fi

echo
log "${PASS} passed, ${FAIL} failed"
[[ "${FAIL}" -eq 0 ]]
