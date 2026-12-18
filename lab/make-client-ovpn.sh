#!/usr/bin/env bash
# Build an OpenVPN client profile for the lab gateway (vpn1).
# Output: lab/.client/lab.ovpn (gitignored - it contains the tls-crypt key).
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p .client
chmod 700 .client

CA="$(vagrant ssh idm1 -c 'cat /etc/ipa/ca.crt' 2>/dev/null | tr -d '\r')"
TC="$(vagrant ssh vpn1 -c 'sudo cat /etc/openvpn/server/tc.key' 2>/dev/null | tr -d '\r')"
[[ "${CA}" == *"BEGIN CERTIFICATE"* ]] || { echo "could not read the FreeIPA CA from idm1" >&2; exit 1; }
[[ "${TC}" == *"BEGIN OpenVPN Static key"* ]] || { echo "could not read tc.key from vpn1" >&2; exit 1; }

umask 077
cat > .client/lab.ovpn <<EOF
# Lab VPN profile. Username + password (+ OTP if enabled) are checked by
# FreeRADIUS against FreeIPA; only members of vpn-users get in.
client
dev tun
proto udp
remote 192.168.56.20 1194
nobind
persist-key
persist-tun
auth-user-pass
remote-cert-tls server
verify-x509-name vpn1.corp.example.com name
tls-version-min 1.2
data-ciphers AES-256-GCM:CHACHA20-POLY1305
verb 3
<ca>
${CA}
</ca>
<tls-crypt>
${TC}
</tls-crypt>
EOF

echo "Wrote lab/.client/lab.ovpn"
echo "Connect with: sudo openvpn --config lab/.client/lab.ovpn"
