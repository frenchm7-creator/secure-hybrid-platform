#!/usr/bin/env bash
# Configure Vault: audit, auth methods, PKI, dynamic DB creds, KV, policies.
# Safe to re-run.
set -euo pipefail
# shellcheck source=scripts/lib.sh
source "$(dirname "$0")/lib.sh"

INIT_FILE="${SECRETS_DIR}/vault-init.json"
VAULT_TOKEN="${VAULT_TOKEN:-$(jq -r '.root_token' "${INIT_FILE}")}"
export VAULT_TOKEN
POLICY_DIR="${REPO_ROOT}/kubernetes/vault-config/policies"
OIDC_ISSUER="${OIDC_ISSUER:-https://sso.platform.internal/realms/platform}"

enabled() { # enabled <secrets|auth> <path/>
  vault_exec "$1" list -format=json | jq -e --arg p "$2" 'has($p)' >/dev/null
}

# ------------------------------------------------------------- OIDC (humans) ---
# Optional for the demo (Vault UI login via Keycloak). A failure here is
# reported but does not stop the bootstrap: apps and PKI are already done.
configure_oidc() {
  log "OIDC auth via Keycloak (LDAP groups -> Vault policies)"
  enabled auth oidc/ || vault_exec auth enable oidc || return 1
  vault_exec write auth/oidc/config \
    oidc_discovery_url="${OIDC_ISSUER}" \
    oidc_discovery_ca_pem="$(cat "${SECRETS_DIR}/platform-root-ca.crt")" \
    oidc_client_id=vault \
    oidc_client_secret="$(cat "${SECRETS_DIR}/vault-client-secret")" \
    default_role=engineer || return 1
  vault_exec write auth/oidc/role/engineer \
    user_claim=preferred_username groups_claim=groups bound_audiences=vault \
    oidc_scopes="openid,profile" \
    allowed_redirect_uris="https://vault.platform.internal/ui/vault/auth/oidc/oidc/callback,http://localhost:8250/oidc/callback" \
    token_policies=default token_ttl=1h token_max_ttl=8h || return 1

  local accessor
  accessor="$(vault_exec auth list -format=json | jq -r '."oidc/".accessor')" || return 1
  local group policy gid
  for pair in sre:sre-admin k8s-developers:developer; do
    group="${pair%%:*}"; policy="${pair##*:}"
    vault_exec write "identity/group/name/${group}" type=external policies="${policy}" >/dev/null || return 1
    gid="$(vault_exec read -field=id "identity/group/name/${group}")" || return 1
    vault_exec write identity/group-alias name="${group}" mount_accessor="${accessor}" canonical_id="${gid}" \
      >/dev/null 2>&1 || true   # already exists on re-runs
  done
}
if [[ "${ONLY_OIDC:-0}" == "1" ]]; then
  configure_oidc || warn "Vault OIDC login not configured (optional); everything else is set up. Re-run scripts/vault-configure.sh later."
  exit 0
fi

# ------------------------------------------------------------------ audit ---
log "Audit devices (stdout -> Loki, file -> PVC)"
vault_exec audit list -format=json 2>/dev/null | jq -e 'has("stdout/")' >/dev/null ||
  vault_exec audit enable -path=stdout file file_path=stdout
vault_exec audit list -format=json | jq -e 'has("file/")' >/dev/null ||
  vault_exec audit enable file file_path=/vault/audit/vault_audit.log

# --------------------------------------------------------------- policies ---
log "Policies"
for f in "${POLICY_DIR}"/*.hcl; do
  name="$(basename "${f}" .hcl)"
  vault_exec policy write "${name}" - < "${f}"
done

# ----------------------------------------------------------- kubernetes ---
log "Kubernetes auth"
enabled auth kubernetes/ || vault_exec auth enable kubernetes
vault_exec write auth/kubernetes/config kubernetes_host="https://kubernetes.default.svc:443"

vault_exec write auth/kubernetes/role/orders \
  bound_service_account_names=orders bound_service_account_namespaces=apps \
  token_policies=orders token_ttl=1h token_max_ttl=4h
vault_exec write auth/kubernetes/role/inventory \
  bound_service_account_names=inventory bound_service_account_namespaces=apps \
  token_policies=inventory token_ttl=1h token_max_ttl=4h
vault_exec write auth/kubernetes/role/cert-manager \
  bound_service_account_names=vault-issuer bound_service_account_namespaces=cert-manager \
  audience="vault://vault-pki" token_policies=cert-manager token_ttl=10m

# --------------------------------------------------------------------- KV ---
log "KV v2"
enabled secrets secret/ || vault_exec secrets enable -path=secret kv-v2
vault_exec kv put secret/inventory/config low_stock_threshold=5 reservation_ttl_seconds=900

# -------------------------------------------------------------------- PKI ---
log "PKI: root + intermediate"
if ! enabled secrets pki/; then
  vault_exec secrets enable pki
  vault_exec secrets tune -max-lease-ttl=87600h pki
  vault_exec write -field=certificate pki/root/generate/internal \
    common_name="Platform Root CA" issuer_name=platform-root ttl=87600h key_type=ec key_bits=384 \
    > "${SECRETS_DIR}/platform-root-ca.crt"
  vault_exec write pki/config/urls \
    issuing_certificates="https://vault.vault.svc:8200/v1/pki/ca" \
    crl_distribution_points="https://vault.vault.svc:8200/v1/pki/crl"
fi
[[ -s "${SECRETS_DIR}/platform-root-ca.crt" ]] ||
  vault_exec read -field=certificate pki/cert/ca > "${SECRETS_DIR}/platform-root-ca.crt"

if ! enabled secrets pki_int/; then
  vault_exec secrets enable -path=pki_int pki
  vault_exec secrets tune -max-lease-ttl=43800h pki_int
  CSR="$(vault_exec write -format=json pki_int/intermediate/generate/internal \
    common_name="Platform Intermediate CA" key_type=ec key_bits=384 | jq -r '.data.csr')"
  SIGNED="$(printf '%s' "${CSR}" | vault_exec write -format=json pki/root/sign-intermediate \
    csr=- format=pem_bundle ttl=43800h | jq -r '.data.certificate')"
  printf '%s' "${SIGNED}" | vault_exec write pki_int/intermediate/set-signed certificate=-
fi
vault_exec write pki_int/roles/platform-internal \
  allowed_domains="platform.internal,svc,svc.cluster.local" \
  allow_subdomains=true allow_wildcard_certificates=true allow_bare_domains=false \
  key_type=any max_ttl=72h require_cn=false

# The Gateway certificate was requested before PKI existed; retry it now
# instead of waiting out cert-manager's failure backoff.
log "Re-issuing Gateway certificate from Vault PKI"
kubectl -n envoy-gateway-system delete certificaterequest --all --ignore-not-found >/dev/null
if ! kubectl -n envoy-gateway-system wait --for=condition=Ready certificate/platform-wildcard-tls --timeout=300s; then
  kubectl get clusterissuer vault-pki -o jsonpath='{.status.conditions[*].message}{"\n"}' || true
  kubectl -n envoy-gateway-system describe certificaterequest | tail -n 15 || true
  die "Gateway certificate was not issued by Vault PKI (details above)"
fi

# ------------------------------------------------------- database (dynamic) ---
log "Database secrets engine (app-db)"
kubectl -n apps wait --for=condition=Ready cluster.postgresql.cnpg.io/app-db --timeout=600s
enabled secrets database/ || vault_exec secrets enable database
if ! vault_exec read database/config/app-db >/dev/null 2>&1; then
  vault_exec write database/config/app-db \
    plugin_name=postgresql-database-plugin \
    connection_url='postgresql://{{username}}:{{password}}@app-db-rw.apps.svc:5432/app?sslmode=require' \
    allowed_roles=orders \
    username=vault_admin \
    password="$(cat "${SECRETS_DIR}/app-db-vault-admin")" \
    password_authentication=scram-sha-256
  # Not rotating the root credential: CloudNativePG manages vault_admin's
  # password (from a Kubernetes Secret) and would reset it, breaking Vault.
  # In production, rotate it in the Secret and re-run this, or drop the
  # managed role and let Vault own it with rotate-root.
fi
vault_exec write database/roles/orders db_name=app-db \
  creation_statements="CREATE ROLE \"{{name}}\" WITH LOGIN PASSWORD '{{password}}' VALID UNTIL '{{expiration}}' IN ROLE orders_rw;" \
  revocation_statements="REVOKE orders_rw FROM \"{{name}}\"; DROP ROLE IF EXISTS \"{{name}}\";" \
  default_ttl=1h max_ttl=24h


if [[ "${SKIP_OIDC:-0}" != "1" ]]; then
  configure_oidc || warn "Vault OIDC login not configured (optional); everything else is set up. Re-run scripts/vault-configure.sh later."
fi

log "Vault configured. Revoke the root token when done: vault token revoke <root>"
