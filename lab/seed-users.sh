#!/usr/bin/env bash
# Create the demo users in the lab FreeIPA. Same names as the k3d realm.
#   alice  SRE: vpn-users, sre, k8s-admins, app-orders-write, app-orders-read
#   bob    developer: app-orders-read, k8s-developers (NOT in vpn-users)
#   carol  read-only: app-orders-read (used as the brute-force target)
set -euo pipefail
cd "$(dirname "$0")"

ADMIN_PW="$(sed -n 's/^vault_ipa_admin_password: "\(.*\)"$/\1/p' lab-secrets.yml)"
[[ -n "${ADMIN_PW}" ]] || { echo "admin password not found in lab-secrets.yml" >&2; exit 1; }

vagrant ssh idm1 -c "sudo ADMIN_PW='${ADMIN_PW}' bash -s" <<'REMOTE'
set -euo pipefail
echo "${ADMIN_PW}" | kinit admin >/dev/null

SOCKET="ldapi://%2Frun%2Fslapd-CORP-EXAMPLE-COM.socket"

add_user() { # add_user <uid> <first> <last> <password> <group>...
  local uid="$1" first="$2" last="$3" pw="$4"; shift 4
  if ! ipa user-show "${uid}" >/dev/null 2>&1; then
    echo "${pw}" | ipa user-add "${uid}" --first "${first}" --last "${last}" \
      --email "${uid}@corp.example.com" --password >/dev/null
    # Admin-set passwords start expired (forces a change at first login).
    # This is a lab, so un-expire them; Directory Manager via root autobind.
    ldapmodify -Y EXTERNAL -H "${SOCKET}" -Q <<EOF
dn: uid=${uid},cn=users,cn=accounts,dc=corp,dc=example,dc=com
changetype: modify
replace: krbPasswordExpiration
krbPasswordExpiration: 20301231000000Z
EOF
    echo "created ${uid}"
  else
    echo "${uid} already exists"
  fi
  local g
  for g in "$@"; do
    ipa group-add-member "${g}" --users="${uid}" >/dev/null 2>&1 || true
  done
}

add_user alice Alice Admin   'Alice-Lab-2026!' vpn-users sre k8s-admins app-orders-write app-orders-read
add_user bob   Bob   Builder 'Bob-Lab-2026!'   app-orders-read k8s-developers
add_user carol Carol Reader  'Carol-Lab-2026!' app-orders-read

echo
for u in alice bob carol; do
  printf '%-6s %s\n' "${u}" "$(ipa user-show "${u}" --raw | sed -n 's/^ *memberof: cn=\([^,]*\),cn=groups.*/\1/p' | paste -sd, -)"
done
REMOTE
