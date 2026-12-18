#!/usr/bin/env bash
# Bootstrap the cloud half of the platform onto the current kube-context.
#
#   MODE=local ./scripts/bootstrap.sh   # k3d demo (see `make local-up`)
#   MODE=aws   ./scripts/bootstrap.sh   # EKS from terraform/envs/dev
#
# AWS mode also needs:
#   VAULT_ROLE_ARN       terraform output -raw vault_role_arn
#   VAULT_KMS_ALIAS      terraform output -raw vault_kms_alias
#   IPA_CA_FILE          path to FreeIPA's /etc/ipa/ca.crt
#   LDAP_BIND_PASSWORD   password of uid=keycloak,cn=sysaccounts (Ansible Vault)
#   TELEMETRY_PASSWORD   same value as vault_telemetry_password in Ansible Vault
set -euo pipefail
# shellcheck source=scripts/lib.sh
source "$(dirname "$0")/lib.sh"

MODE="${MODE:-local}"
[[ "${MODE}" == "local" || "${MODE}" == "aws" ]] || die "MODE must be local or aws"
require kubectl helm openssl jq

log "Context: $(kubectl config current-context) (mode=${MODE})"

# ---------------------------------------------------------------- 1. base ---
log "Namespaces"
kubectl apply -f "${REPO_ROOT}/kubernetes/base/namespaces.yaml"
kubectl create namespace cert-manager --dry-run=client -o yaml | kubectl apply -f -
kubectl create namespace cnpg-system --dry-run=client -o yaml | kubectl apply -f -

# ------------------------------------------------------------ 2. operators ---
log "Helm repositories"
helm repo add jetstack https://charts.jetstack.io --force-update >/dev/null
helm repo add cnpg https://cloudnative-pg.github.io/charts --force-update >/dev/null
helm repo add prometheus-community https://prometheus-community.github.io/helm-charts --force-update >/dev/null
helm repo add grafana https://grafana.github.io/helm-charts --force-update >/dev/null
helm repo add hashicorp https://helm.releases.hashicorp.com --force-update >/dev/null
helm repo update >/dev/null

log "cert-manager ${CERT_MANAGER_VERSION}"
helm upgrade --install cert-manager jetstack/cert-manager -n cert-manager \
  --version "${CERT_MANAGER_VERSION}" --set crds.enabled=true --wait

log "CloudNativePG"
helm upgrade --install cnpg cnpg/cloudnative-pg -n cnpg-system \
  --version "${CNPG_CHART_VERSION}" --wait

log "Keycloak operator ${KEYCLOAK_VERSION}"
KC_BASE="https://raw.githubusercontent.com/keycloak/keycloak-k8s-resources/${KEYCLOAK_VERSION}/kubernetes"
kubectl apply -f "${KC_BASE}/keycloaks.k8s.keycloak.org-v1.yml"
kubectl apply -f "${KC_BASE}/keycloakrealmimports.k8s.keycloak.org-v1.yml"
kubectl -n keycloak apply -f "${KC_BASE}/kubernetes.yml"

log "Envoy Gateway ${ENVOY_GATEWAY_VERSION}"
helm upgrade --install eg oci://docker.io/envoyproxy/gateway-helm \
  --version "${ENVOY_GATEWAY_VERSION}" -n envoy-gateway-system --wait

# Laptop profile: extra values files that shrink memory use (fits 8 GB).
KPS_VALUES=(-f "${REPO_ROOT}/kubernetes/helm/kube-prometheus-stack/values.yaml")
LOKI_VALUES=(-f "${REPO_ROOT}/kubernetes/helm/loki/values.yaml")
if [[ "${MODE}" == "local" ]]; then
  KPS_VALUES+=(-f "${REPO_ROOT}/kubernetes/helm/kube-prometheus-stack/values-local.yaml")
  LOKI_VALUES+=(-f "${REPO_ROOT}/kubernetes/helm/loki/values-local.yaml")
fi

log "kube-prometheus-stack"
GRAFANA_SECRET="$(secret_value grafana-client-secret)"
apply_secret observability grafana-oidc \
  --from-literal=GF_AUTH_GENERIC_OAUTH_CLIENT_SECRET="${GRAFANA_SECRET}"
helm upgrade --install kube-prometheus-stack prometheus-community/kube-prometheus-stack \
  -n observability --version "${KPS_CHART_VERSION}" \
  "${KPS_VALUES[@]}" --wait --timeout 15m

# -------------------------------------------------------------- 3. secrets ---
log "Platform secrets (values kept in .secrets/, gitignored)"
VAULT_SECRET="$(secret_value vault-client-secret)"
apply_secret keycloak keycloak-client-secrets \
  --from-literal=grafana="${GRAFANA_SECRET}" \
  --from-literal=vault="${VAULT_SECRET}"

if [[ "${MODE}" == "aws" ]]; then
  : "${LDAP_BIND_PASSWORD:?set LDAP_BIND_PASSWORD}"
  : "${IPA_CA_FILE:?set IPA_CA_FILE}"
  apply_secret keycloak keycloak-ldap-bind --from-literal=password="${LDAP_BIND_PASSWORD}"
  apply_secret keycloak ipa-ca --from-file=ipa-ca.crt="${IPA_CA_FILE}"
fi

kubectl -n apps create secret generic app-db-vault-admin --type=kubernetes.io/basic-auth \
  --from-literal=username=vault_admin \
  --from-literal=password="$(secret_value app-db-vault-admin)" \
  --dry-run=client -o yaml | kubectl apply -f -

# Envoy basic auth accepts {SHA} htpasswd entries.
TELEMETRY_PASSWORD="${TELEMETRY_PASSWORD:-$(secret_value telemetry-password)}"
TELEMETRY_HASH="$(printf '%s' "${TELEMETRY_PASSWORD}" | openssl dgst -binary -sha1 | openssl base64)"
apply_secret observability telemetry-htpasswd \
  --from-literal=.htpasswd="onprem-agent:{SHA}${TELEMETRY_HASH}"

# ------------------------------------------------------- 4. our manifests ---
log "Applying kubernetes/overlays/${MODE}"
# Webhooks of freshly installed operators can take a few seconds to answer;
# retry instead of failing the whole bootstrap.
for attempt in 1 2 3 4 5; do
  if kubectl apply -k "${REPO_ROOT}/kubernetes/overlays/${MODE}"; then break; fi
  [[ ${attempt} -eq 5 ]] && die "kubectl apply kept failing; see the errors above"
  warn "apply attempt ${attempt} failed, retrying in 20s"
  sleep 20
done

log "Waiting for Vault TLS certificate"
kubectl -n vault wait --for=condition=Ready certificate/vault-tls --timeout=180s
CA_PEM="$(kubectl -n vault get secret vault-tls -o go-template='{{index .data "ca.crt" | base64decode}}')"
kubectl -n vault create configmap vault-ca --from-literal=ca.crt="${CA_PEM}" \
  --dry-run=client -o yaml | kubectl apply -f -
apply_secret apps vault-agent-ca --from-literal=ca.crt="${CA_PEM}"

# ------------------------------------------------------------ 5. charts ---
log "Loki + Alloy"
helm upgrade --install loki grafana/loki -n observability --version "${LOKI_CHART_VERSION}" \
  "${LOKI_VALUES[@]}" --wait --timeout 15m
helm upgrade --install alloy grafana/alloy -n observability --version "${ALLOY_CHART_VERSION}" \
  -f "${REPO_ROOT}/kubernetes/helm/alloy/values.yaml" --wait

log "Vault"
VAULT_ARGS=(-f "${REPO_ROOT}/kubernetes/helm/vault/values.yaml")
if [[ "${MODE}" == "local" ]]; then
  VAULT_ARGS+=(-f "${REPO_ROOT}/kubernetes/helm/vault/values-local.yaml")
else
  : "${VAULT_ROLE_ARN:?set VAULT_ROLE_ARN}"
  : "${VAULT_KMS_ALIAS:?set VAULT_KMS_ALIAS}"
  VAULT_ARGS+=(--set "server.serviceAccount.annotations.eks\.amazonaws\.com/role-arn=${VAULT_ROLE_ARN}")
  # Patch the seal stanza with the real alias.
  sed "s#alias/shp-dev-vault-unseal#${VAULT_KMS_ALIAS}#" \
    "${REPO_ROOT}/kubernetes/helm/vault/values.yaml" > "${SECRETS_DIR}/vault-values.yaml"
  VAULT_ARGS=(-f "${SECRETS_DIR}/vault-values.yaml" "${VAULT_ARGS[@]:2}")
fi
# Install once. Re-running "helm upgrade" conflicts with the agent injector,
# which rewrites its own webhook CA bundle after install.
if helm status vault -n vault >/dev/null 2>&1; then
  log "Vault already installed; leaving it as is"
else
  helm install vault hashicorp/vault -n vault --version "${VAULT_CHART_VERSION}" "${VAULT_ARGS[@]}"
fi

"${REPO_ROOT}/scripts/vault-init.sh"

log "Waiting for Keycloak and the realm import"
kubectl -n keycloak wait --for=condition=Ready keycloak/keycloak --timeout=900s
kubectl -n keycloak wait --for=condition=Done keycloakrealmimport/platform-realm --timeout=600s

# Vault: audit, auth, PKI (which issues the Gateway certificate), DB creds.
# Human OIDC login is done last because it needs the Gateway to be serving.
SKIP_OIDC=1 "${REPO_ROOT}/scripts/vault-configure.sh"

log "Restarting apps so Vault Agent picks up roles"
kubectl -n apps rollout restart deployment/orders deployment/inventory
kubectl -n apps rollout status deployment/orders --timeout=300s
kubectl -n apps rollout status deployment/inventory --timeout=300s

# Optional extra: Vault UI login through Keycloak. Vault must resolve
# *.platform.internal in-cluster (k3s coredns-custom; on AWS a Route53 private
# zone). Failures here only warn - the platform and demo don't depend on it.
EG_SVC=""
if [[ "${MODE}" == "local" ]]; then
  log "CoreDNS override for *.platform.internal (k3s coredns-custom)"
  for _ in $(seq 1 24); do
    EG_SVC="$(kubectl -n envoy-gateway-system get svc \
      -l gateway.envoyproxy.io/owning-gateway-name=platform -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)"
    [[ -n "${EG_SVC}" ]] && break
    sleep 5
  done
  if [[ -n "${EG_SVC}" ]]; then
    kubectl apply -f - <<EOF
apiVersion: v1
kind: ConfigMap
metadata:
  name: coredns-custom
  namespace: kube-system
data:
  platform.override: |
    rewrite name regex (.*)\.platform\.internal ${EG_SVC}.envoy-gateway-system.svc.cluster.local answer auto
EOF
    kubectl -n kube-system rollout restart deployment coredns
    kubectl -n kube-system rollout status deployment coredns --timeout=120s || true
  else
    warn "Envoy Gateway service not found; skipping in-cluster DNS for Vault OIDC login"
  fi
fi
if [[ "${MODE}" != "local" || -n "${EG_SVC}" ]]; then
  ONLY_OIDC=1 "${REPO_ROOT}/scripts/vault-configure.sh" || true
fi

kubectl -n envoy-gateway-system get svc -l gateway.envoyproxy.io/owning-gateway-name=platform
log "Done. Root CA for clients: ${SECRETS_DIR}/platform-root-ca.crt"
