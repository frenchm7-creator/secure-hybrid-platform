#!/usr/bin/env bash
# Fast checks before the ~15-minute install, so problems show up in seconds.
set -euo pipefail
# shellcheck source=scripts/lib.sh
source "$(dirname "$0")/lib.sh"

ok=true
for bin in docker k3d kubectl helm jq openssl curl; do
  if command -v "${bin}" >/dev/null 2>&1; then
    printf '  \033[32mok\033[0m   %s\n' "${bin}"
  else
    printf '  \033[31mmissing\033[0m %s\n' "${bin}"; ok=false
  fi
done
${ok} || die "install the missing tools (see README 'Run it on your laptop'), then re-run"

docker info >/dev/null 2>&1 || die "Docker is not running. Start Docker Desktop (or the docker service) and re-run."

mem_bytes="$(docker info --format '{{.MemTotal}}')"
mem_gb=$(( mem_bytes / 1024 / 1024 / 1024 ))
if (( mem_gb < 5 )); then
  die "Docker has ${mem_gb} GB of memory; it needs at least 6 GB. Docker Desktop: Settings > Resources > Memory."
fi
if (( mem_gb < 7 )); then
  warn "Docker has ${mem_gb} GB: enough, but close other apps (especially browsers) while it installs."
fi
printf '  \033[32mok\033[0m   Docker memory: %s GB\n' "${mem_gb}"

if k3d cluster list 2>/dev/null | awk 'NR>1{print $1}' | grep -qx shp; then
  die "a k3d cluster named 'shp' already exists. Run 'make local-down' first for a clean start."
fi

if (exec 3<>/dev/tcp/127.0.0.1/443) 2>/dev/null; then
  die "something on this machine already listens on port 443 (another web server or cluster). Stop it and re-run."
fi
printf '  \033[32mok\033[0m   port 443 is free\n'
log "Preflight passed"
