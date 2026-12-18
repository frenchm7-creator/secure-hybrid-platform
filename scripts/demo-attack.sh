#!/usr/bin/env bash
# Attack / failure simulations for the demo video. Each one shows a control
# doing its job and the matching signal in Grafana. Lab-only: never point this
# at systems you do not own.
#
#   ./scripts/demo-attack.sh sso-bruteforce   Keycloak brute-force lockout (k3d)
#   ./scripts/demo-attack.sh lateral          NetworkPolicy blocks lateral movement (k3d)
#   ./scripts/demo-attack.sh vault-creds      Show Vault-issued, expiring DB users (k3d)
#   ./scripts/demo-attack.sh outage           Kill inventory -> 503s -> SLO burn (k3d)
#   ./scripts/demo-attack.sh restore          Undo "outage"
#   ./scripts/demo-attack.sh vpn-spray        Password spray against RADIUS (VM lab)
#   ./scripts/demo-attack.sh vpn-groups       Right password, wrong group -> rejected (VM lab)
#   ./scripts/demo-attack.sh selinux          Mislabel a FreeRADIUS file -> AVC denial (VM lab)
#   ./scripts/demo-attack.sh selinux-fix      restorecon, the correct fix
set -euo pipefail
# shellcheck source=scripts/lib.sh
source "$(dirname "$0")/lib.sh"

LAB_DIR="${REPO_ROOT}/lab"
RADIUS_SECRET="$(sed -n 's/^vault_radius_client_secret: "\(.*\)"$/\1/p' "${LAB_DIR}/lab-secrets.yml")"
CURL_IMAGE=curlimages/curl:8.10.1

say() { printf '\n\033[1;35m## %s\033[0m\n' "$*"; }
on_vm() { (cd "${LAB_DIR}" && vagrant ssh "$1" -c "$2" 2>/dev/null) | tr -d '\r'; }

# Short-lived curl pod in "apps" with a given identity label. It waits a few
# seconds before testing so the NetworkPolicy rules have been applied to it
# (k3s/kube-router programs a new pod's rules shortly after it starts).
probe() { # probe <label-value> <url>
  local overrides
  overrides=$(jq -cn --arg img "${CURL_IMAGE}" --arg url "$2" --arg name "probe-$1" '{
    spec: {
      securityContext: {runAsNonRoot: true, runAsUser: 100, seccompProfile: {type: "RuntimeDefault"}},
      containers: [{name: $name, image: $img,
        command: ["sh", "-c", ("sleep 8; curl -s -m 4 -o /dev/null -w \"%{http_code} %{exitcode}\\n\" " + $url)],
        securityContext: {allowPrivilegeEscalation: false, capabilities: {drop: ["ALL"]}}}]}}')
  local out code rc
  out="$(kubectl -n apps run "probe-$1-${RANDOM}" --rm -i --restart=Never --quiet --image="${CURL_IMAGE}" \
    --labels="app.kubernetes.io/name=$1" --overrides="${overrides}" 2>/dev/null || true)"
  read -r code rc < <(grep -E '^[0-9]{3} [0-9]+$' <<<"${out}" | tail -1 || true)
  if [[ -z "${rc:-}" ]]; then echo "? (probe pod did not report)"
  elif [[ "${rc}" == 7 || "${rc}" == 28 ]]; then echo "BLOCKED (connection refused/dropped by NetworkPolicy)"
  elif [[ "${code}" != 000 ]]; then echo "ALLOWED (HTTP ${code})"
  else echo "REACHABLE (TCP connected, curl exit ${rc})"
  fi
}

case "${1:-}" in
  sso-bruteforce)
    say "Attacker guesses carol's password 6 times"
    for n in 1 2 3 4 5 6; do
      resp="$(pcurl -X POST https://sso.platform.internal/realms/platform/protocol/openid-connect/token \
        -d grant_type=password -d client_id=smoke-test --data-urlencode username=carol \
        --data-urlencode "password=Guess-${n}")"
      printf '  attempt %d: %s\n' "${n}" "$(jq -r '.error_description // .error' <<<"${resp}")"
    done
    say "Now the REAL password - still refused while the account is locked"
    if [[ -n "$(kc_token carol 'Carol-Lab-2026!')" ]]; then
      echo "  token issued (lockout not active)"
    else
      echo "  refused: brute-force protection has temporarily disabled carol"
    fi
    echo "  -> Grafana: 'Keycloak logins / min' shows invalid_user_credentials / user_temporarily_disabled"
    ;;

  lateral)
    say "Pretend the attacker owns a pod in 'apps' with no approved identity"
    printf '  unknown pod -> inventory:8080       %s\n' "$(probe attacker http://inventory.apps.svc:8080/healthz)"
    printf '  unknown pod -> internet             %s\n' "$(probe attacker https://example.com)"
    say "Same request from a pod with the 'orders' identity label (an allowed flow)"
    printf '  orders pod  -> inventory:8080       %s\n' "$(probe orders http://inventory.apps.svc:8080/healthz)"
    printf '  orders pod  -> keycloak-db:5432     %s\n' "$(probe orders http://keycloak-db-rw.keycloak.svc:5432/)"
    echo "  -> default-deny + explicit allows: only orders->inventory is permitted"
    ;;

  vault-creds)
    say "Credentials the orders pod is using right now (password masked)"
    kubectl -n apps exec deploy/orders -c orders -- cat /vault/secrets/db | sed -E 's#(://[^:]+:)[^@]+@#\1********@#'
    say "Postgres roles: Vault-issued users, each with an expiry"
    kubectl -n apps exec app-db-1 -c postgres -- psql -qAt -F ' | ' -c \
      "SELECT rolname, rolvaliduntil FROM pg_roles WHERE rolname LIKE 'v-%' ORDER BY rolvaliduntil DESC;"
    echo "  -> no static password exists anywhere; each lease expires within 1h and is renewed by Vault Agent"
    ;;

  outage)
    say "Simulating an inventory outage (scale to 0)"
    kubectl -n apps scale deploy/inventory --replicas=0
    echo "  POST /orders now returns 503 -> error ratio rises -> OrdersErrorBudgetBurnFast"
    echo "  Keep ./scripts/demo-traffic.sh running and watch 'Error budget remaining'"
    ;;

  restore)
    kubectl -n apps scale deploy/inventory --replicas=1
    kubectl -n apps rollout status deploy/inventory --timeout=180s
    ;;

  vpn-spray)
    say "Password spray against the VPN's RADIUS server (3 guesses x 8 users)"
    for u in alice bob carol admin root test jsmith svc-backup; do
      for p in 'Winter2026!' 'Password1' 'Company123'; do
        r="$(on_vm vpn1 "radtest '${u}' '${p}' 127.0.0.1 0 '${RADIUS_SECRET}' | grep -oE 'Access-(Accept|Reject)' | head -1")"
        printf '  %-11s %-12s %s\n' "${u}" "${p}" "${r:-no-response}"
      done
    done
    echo "  -> 24 failures in <5 min: RadiusAuthFailureSpike fires; per-user detail in Loki"
    ;;

  vpn-groups)
    say "alice (in vpn-users) with the right password"
    on_vm vpn1 "radtest alice 'Alice-Lab-2026!' 127.0.0.1 0 '${RADIUS_SECRET}' | grep -oE 'Access-(Accept|Reject)' | head -1"
    say "bob with HIS right password - but bob is not in vpn-users"
    on_vm vpn1 "radtest bob 'Bob-Lab-2026!' 127.0.0.1 0 '${RADIUS_SECRET}' | grep -oE 'Access-(Accept|Reject)' | head -1"
    echo "  -> authorization is group membership in FreeIPA, not just a valid password"
    ;;

  selinux)
    say "A careless admin copies a config file with the wrong SELinux label"
    on_vm vpn1 "sudo chcon -t user_tmp_t /etc/raddb/mods-available/ldap && ls -Z /etc/raddb/mods-available/ldap"
    on_vm vpn1 "sudo systemctl restart radiusd; systemctl is-active radiusd || true"
    say "SELinux blocked radiusd from reading it:"
    on_vm vpn1 "sudo ausearch -m AVC -c radiusd -ts recent 2>/dev/null | grep -m1 denied || echo '(no AVC yet - try again in a few seconds)'"
    echo "  -> Grafana: 'SELinux AVC denials by process' + SELinuxDenials alert; VPN logins now fail"
    ;;

  selinux-fix)
    say "Correct fix: restore the policy-defined label (never setenforce 0)"
    on_vm vpn1 "sudo restorecon -Rv /etc/raddb && sudo systemctl restart radiusd && systemctl is-active radiusd"
    ;;

  *)
    sed -n '2,16p' "$0"
    exit 1
    ;;
esac
