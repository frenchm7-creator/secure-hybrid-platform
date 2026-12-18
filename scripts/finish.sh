#!/usr/bin/env bash
# One command to bring the laptop demo back after a restart or a low-memory
# crash: waits for Docker, starts the cluster, unlocks Vault, makes sure the
# databases, Keycloak, the gateway and the apps are healthy, then runs the
# smoke test and saves the proof file.
#   bash scripts/finish.sh
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
export PATH="/usr/local/bin:/opt/homebrew/bin:${PATH}"
export MODE=local

step() { printf '\n\033[1;34m==> %s\033[0m\n' "$*"; }
retry() { # retry <tries> <description> <command...>  (15 s between tries)
  local tries="$1" desc="$2"; shift 2
  for ((n = 1; n <= tries; n++)); do
    if "$@" >/dev/null 2>&1; then return 0; fi
    echo "   waiting for ${desc} (${n}/${tries})"; sleep 15
  done
  echo "   ${desc}: gave up"; return 1
}
wait_ready() { # wait_ready <namespace> <pod-name-prefix> <tries>
  retry "$3" "$2" bash -c "kubectl -n $1 get pods --no-headers | awk '\$1 ~ /^$2/ {split(\$2,a,\"/\"); if (a[1]==a[2] && \$3==\"Running\") ok=1} END {exit ok?0:1}'"
}

step "1/8 Docker"
if ! retry 12 "Docker Desktop (open it from Applications if it isn't running)" docker info; then
  echo "Open Docker Desktop, wait for the whale icon to stop moving, then run this again."; exit 1
fi

step "2/8 Starting the cluster"
k3d cluster start shp >/dev/null 2>&1 || true
retry 16 "Kubernetes API" kubectl get nodes || { echo "Kubernetes did not answer. Run this again in a minute."; exit 1; }
echo "   cluster is up"

step "3/8 Database operator on, background extras off (saves memory)"
kubectl -n cnpg-system scale deploy --all --replicas=1 >/dev/null 2>&1
kubectl -n cert-manager scale deploy --all --replicas=0 >/dev/null 2>&1
kubectl -n keycloak scale deploy keycloak-operator --replicas=0 >/dev/null 2>&1
kubectl -n observability patch alertmanager kube-prometheus-stack-alertmanager --type merge \
  -p '{"spec":{"replicas":0}}' >/dev/null 2>&1
echo "   done"

step "4/8 Unlocking Vault (it locks itself on every restart)"
wait_ready vault vault-0 20 || true
retry 6 "Vault unlock" ./scripts/vault-init.sh || { echo "Vault did not unlock - send a photo of this screen"; exit 1; }
echo "   Vault unlocked"

step "5/8 Databases"
wait_ready keycloak keycloak-db 40 || { kubectl -n keycloak get pods; echo "Keycloak database not up - send a photo"; exit 1; }
wait_ready apps app-db 40 || { kubectl -n apps get pods; echo "App database not up - send a photo"; exit 1; }
echo "   both databases running"

step "6/8 Keycloak (login server) and the gateway"
if ! wait_ready keycloak "keycloak-0" 24; then
  kubectl -n keycloak delete pod keycloak-0 >/dev/null 2>&1
  wait_ready keycloak "keycloak-0" 30 || { kubectl -n keycloak get pods; echo "Keycloak not up - send a photo"; exit 1; }
fi
wait_ready envoy-gateway-system envoy 20 || true
echo "   Keycloak and gateway running"

step "7/8 Syncing Vault's database login, then restarting the apps"
# The database operator owns vault_admin's password and resets it to the value
# in .secrets/ whenever it reconciles, so give Vault that value again.
# shellcheck source=scripts/lib.sh
source scripts/lib.sh
set +e
VAULT_TOKEN="$(jq -r '.root_token' .secrets/vault-init.json)"
export VAULT_TOKEN
vault_exec write database/config/app-db \
  plugin_name=postgresql-database-plugin \
  connection_url='postgresql://{{username}}:{{password}}@app-db-rw.apps.svc:5432/app?sslmode=require' \
  allowed_roles=orders username=vault_admin \
  password="$(cat .secrets/app-db-vault-admin)" \
  password_authentication=scram-sha-256 >/dev/null
if ! vault_exec read -field=username database/creds/orders >/dev/null; then
  echo "Vault still cannot log into the app database - send a photo of this screen"; exit 1
fi
echo "   Vault can issue database passwords again"
kubectl -n apps delete pod -l app.kubernetes.io/name=orders --wait=false >/dev/null 2>&1
kubectl -n apps rollout restart deployment/orders deployment/inventory >/dev/null
if ! kubectl -n apps rollout status deployment/orders --timeout=420s; then
  kubectl -n apps get pods; echo "orders did not become ready - send a photo"; exit 1
fi
kubectl -n apps rollout status deployment/inventory --timeout=300s
kubectl -n apps get pods

step "8/8 Smoke test + proof file"
sleep 10
./scripts/smoke-test.sh
rc=$?
./scripts/proof.sh >/dev/null 2>&1 && echo "Proof saved in the proof/ folder."

if [[ ${rc} -eq 0 ]]; then
  printf '\n\033[1;32mALL DONE. Everything passed. Now record your demo.\033[0m\n'
else
  printf '\n\033[1;31mSome checks failed - send a photo of this screen.\033[0m\n'
fi
