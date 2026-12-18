#!/usr/bin/env bash
# Shared helpers for the bootstrap scripts.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SECRETS_DIR="${REPO_ROOT}/.secrets"
mkdir -p "${SECRETS_DIR}"
chmod 700 "${SECRETS_DIR}"

# shellcheck source=scripts/versions.env
source "${REPO_ROOT}/scripts/versions.env"

log()  { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[warn]\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m[fail]\033[0m %s\n' "$*" >&2; exit 1; }

require() {
  local bin
  for bin in "$@"; do
    command -v "${bin}" >/dev/null 2>&1 || die "missing dependency: ${bin}"
  done
}

# Random secret, generated once and kept in .secrets/ (gitignored).
secret_value() {
  local name="$1" file="${SECRETS_DIR}/$1"
  if [[ ! -s "${file}" ]]; then
    (umask 077; openssl rand -base64 32 | tr -d '\n/+=' | cut -c1-32 > "${file}")
  fi
  cat "${file}"
}

# kubectl apply for a generic secret, idempotent.
apply_secret() {
  local ns="$1" name="$2"; shift 2
  kubectl -n "${ns}" create secret generic "${name}" "$@" \
    --dry-run=client -o yaml | kubectl apply -f -
}

# ---- local demo helpers (k3d, *.platform.internal on GW_IP) ----------------
GW_IP="${GW_IP:-127.0.0.1}"
PLATFORM_CA="${SECRETS_DIR}/platform-root-ca.crt"
pcurl() {
  curl -sS --cacert "${PLATFORM_CA}" \
    --resolve "sso.platform.internal:443:${GW_IP}" \
    --resolve "api.platform.internal:443:${GW_IP}" "$@"
}

# kc_token <user> <password>  -> access token (local "smoke-test" client only)
kc_token() {
  pcurl -X POST https://sso.platform.internal/realms/platform/protocol/openid-connect/token \
    -d grant_type=password -d client_id=smoke-test -d scope=openid \
    --data-urlencode "username=$1" --data-urlencode "password=$2" | jq -r '.access_token // empty'
}

vault_exec() {
  kubectl -n vault exec -i vault-0 -c vault -- \
    env VAULT_TOKEN="${VAULT_TOKEN:-}" vault "$@"
}
