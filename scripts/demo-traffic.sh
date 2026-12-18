#!/usr/bin/env bash
# Generate realistic API traffic so Grafana's SLO panels have data on camera.
#   ./scripts/demo-traffic.sh [seconds]      (default 600)
# Mix: bob lists orders (200), alice creates orders (201), bob occasionally
# tries to create one (403 - counted as a "good" event, it's policy working).
set -euo pipefail
# shellcheck source=scripts/lib.sh
source "$(dirname "$0")/lib.sh"
require curl jq

DURATION="${1:-600}"
END=$((SECONDS + DURATION))
REFRESH_EVERY=240   # Keycloak access tokens live 300 s
# Plain counters: macOS ships bash 3.2, which has no associative arrays.
N200=0; N201=0; N403=0; NOTHER=0
SKUS=(WIDGET-1 WIDGET-2)

refresh_tokens() {
  ALICE="$(kc_token alice 'Alice-Lab-2026!')"
  BOB="$(kc_token bob 'Bob-Lab-2026!')"
  [[ -n "${ALICE}" && -n "${BOB}" ]] || die "could not get tokens (is the stack up? see make smoke)"
  LAST_REFRESH=${SECONDS}
}

tally() {
  case "$1" in
    200) N200=$((N200 + 1)) ;; 201) N201=$((N201 + 1)) ;; 403) N403=$((N403 + 1)) ;;
    *) NOTHER=$((NOTHER + 1)) ;;
  esac
}

call() { # call <token> <method> [json]
  local args=(-o /dev/null -w '%{http_code}' -X "$2" -H "Authorization: Bearer $1")
  [[ $# -ge 3 ]] && args+=(-H 'Content-Type: application/json' -d "$3")
  pcurl "${args[@]}" https://api.platform.internal/orders || echo 000
}

refresh_tokens
log "Sending traffic for ${DURATION}s (Ctrl-C to stop)"
i=0
while (( SECONDS < END )); do
  (( SECONDS - LAST_REFRESH > REFRESH_EVERY )) && refresh_tokens
  i=$((i + 1))
  tally "$(call "${BOB}" GET)"
  if (( i % 3 == 0 )); then
    sku="${SKUS[$((RANDOM % ${#SKUS[@]}))]}"
    tally "$(call "${ALICE}" POST "{\"sku\":\"${sku}\",\"quantity\":1}")"
  fi
  if (( i % 10 == 0 )); then
    tally "$(call "${BOB}" POST '{"sku":"WIDGET-1","quantity":1}')"
  fi
  printf '\r  %3ds left   200=%d  201=%d  403=%d  other=%d ' \
    $(( END - SECONDS )) "${N200}" "${N201}" "${N403}" "${NOTHER}"
  sleep 0.3
done
echo
