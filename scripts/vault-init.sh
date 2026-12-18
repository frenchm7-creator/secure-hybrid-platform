#!/usr/bin/env bash
# Initialise Vault once. AWS mode: KMS auto-unseal, recovery keys.
# Local mode: a single Shamir key (demo only) and unseal.
# Output goes to .secrets/vault-init.json - move the recovery keys and root
# token into your offline break-glass process, then revoke the root token.
set -euo pipefail
# shellcheck source=scripts/lib.sh
source "$(dirname "$0")/lib.sh"
MODE="${MODE:-local}"
INIT_FILE="${SECRETS_DIR}/vault-init.json"

log "Waiting for vault-0 to run"
for _ in $(seq 1 60); do
  kubectl -n vault get pod vault-0 >/dev/null 2>&1 && break
  sleep 5
done
kubectl -n vault wait --for=jsonpath='{.status.phase}'=Running pod/vault-0 --timeout=600s
# The API inside the pod needs a moment after the container starts.
for _ in $(seq 1 30); do
  if vault_exec status -format=json >/dev/null 2>&1; then rc=0; else rc=$?; fi
  [[ ${rc} -eq 0 || ${rc} -eq 2 ]] && break   # 2 = sealed/uninitialised but answering
  sleep 3
done

STATUS="$(vault_exec status -format=json 2>/dev/null || true)"
INITIALIZED="$(jq -r '.initialized // false' <<<"${STATUS}")"

if [[ "${INITIALIZED}" != "true" ]]; then
  log "Initialising Vault"
  if [[ "${MODE}" == "aws" ]]; then
    vault_exec operator init -recovery-shares=5 -recovery-threshold=3 -format=json > "${INIT_FILE}"
  else
    vault_exec operator init -key-shares=1 -key-threshold=1 -format=json > "${INIT_FILE}"
  fi
  chmod 600 "${INIT_FILE}"
else
  log "Vault already initialised"
fi

if [[ "${MODE}" == "local" ]]; then
  # `vault status` exits 2 while sealed; swallow that so jq still reads the JSON.
  SEALED="$( (vault_exec status -format=json 2>/dev/null || true) | jq -r 'if .sealed == false then "false" else "true" end')"
  if [[ "${SEALED}" == "true" ]]; then
    log "Unsealing (local demo)"
    vault_exec operator unseal "$(jq -r '.unseal_keys_b64[0]' "${INIT_FILE}")" >/dev/null
  fi
fi

log "Waiting for active node"
for _ in $(seq 1 60); do
  if vault_exec status -format=json 2>/dev/null | jq -e '.sealed == false' >/dev/null; then
    break
  fi
  sleep 5
done
vault_exec status
