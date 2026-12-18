#!/usr/bin/env bash
# Collect evidence that the platform runs on this machine into proof/<timestamp>.txt.
set -uo pipefail
# shellcheck source=scripts/lib.sh
source "$(dirname "$0")/lib.sh"

mkdir -p "${REPO_ROOT}/proof"
OUT="${REPO_ROOT}/proof/proof-$(date +%Y%m%d-%H%M%S).txt"

section() { printf '\n===== %s =====\n' "$*"; }
{
  section "Run on"
  date
  uname -a
  docker version --format 'Docker {{.Server.Version}}' 2>/dev/null
  k3d version 2>/dev/null | head -2
  kubectl version 2>/dev/null | tail -1

  section "Cluster nodes"
  kubectl get nodes -o wide

  section "Platform pods (all should be Running / Completed)"
  kubectl get pods -A -o wide | grep -E 'NAMESPACE|apps|keycloak|vault|observability|envoy-gateway|cert-manager|cnpg'

  section "Keycloak, realm import, Postgres clusters, certificates"
  kubectl -n keycloak get keycloak,keycloakrealmimport
  kubectl get clusters.postgresql.cnpg.io -A
  kubectl get certificates -A

  section "Gateway and routes"
  kubectl get gateway -A
  kubectl get httproute -A

  section "NetworkPolicies (zero trust)"
  kubectl get networkpolicy -A

  section "Vault status"
  vault_exec status 2>&1 | grep -E 'Initialized|Sealed|Version|HA Mode|Storage'

  section "Vault-issued database users (expire automatically)"
  kubectl -n apps exec app-db-1 -c postgres -- psql -qAt -F ' | ' -c \
    "SELECT rolname, rolvaliduntil FROM pg_roles WHERE rolname LIKE 'v-%' ORDER BY rolvaliduntil DESC;" 2>&1

  section "End-to-end smoke test"
  "${REPO_ROOT}/scripts/smoke-test.sh" 2>&1 | perl -pe 's/\e\[[0-9;]*m//g'
} 2>&1 | tee "${OUT}"

echo
log "Saved ${OUT}"
