# Security model

## Trust boundaries

1. **Internet → VPN gateway.** UDP 1194 is the only port open. Packets without the `tls-crypt` key are dropped before TLS starts, so the TLS stack is not reachable for scanners.
2. **VPN client → on-prem/cloud.** A firewalld policy (`vpn-egress`) only lets clients reach an allow-list of destinations and ports, and logs and rejects everything else.
3. **On-prem ↔ cloud.** IPsec IKEv2 with pinned algorithms (no downgrade). The only cloud entry point is the internal NLB in front of Envoy.
4. **Gateway → pods.** JWT, basic auth or a source CIDR is checked per route.
5. **Pod ↔ pod.** Default deny, with explicit allows.
6. **Pod → secrets.** Vault's Kubernetes auth is bound to a ServiceAccount and namespace, and each policy grants the fewest paths needed.

## STRIDE summary

| Threat | Example | Mitigation |
|---|---|---|
| Spoofing | Stolen VPN password | FreeIPA OTP (password+code), the `vpn-users` group requirement, `nsAccountLock` check and lockout policy |
| Spoofing | Forged JWT to the API | Signature checked against JWKS, plus `iss`, `aud` and `exp` checks at both the Gateway and the service |
| Tampering | Changes to host config | auditd watches with an immutable ruleset (`-e 2`), AIDE runs daily, and ansible-pull reverts drift |
| Repudiation | "I didn't read that secret" | Vault audit logs go to stdout and Loki, and to a file on a PVC. Keycloak admin events are on. sudo use is audited. |
| Information disclosure | DB credentials leak from a pod | Credentials live 1h, belong to one pod, and can only `SELECT, INSERT` on one table. The root credential is rotated. |
| Information disclosure | Node credential theft via IMDS | IMDSv2 is required with hop limit 1, and IRSA scopes AWS access per ServiceAccount |
| Denial of service | Password spraying locks out users | Keycloak brute-force protection, FreeIPA lockout, and alerts for sprays and per-user attacks |
| Elevation of privilege | Compromised orders pod moves laterally | NetworkPolicy lets orders reach only inventory, the DB, Vault and Keycloak. Inventory still checks the user token. Containers run non-root with a read-only root filesystem and drop all capabilities. |

## Known limitations and next steps

These are deliberate scope cuts for a one-day build, not oversights:

- **In-cluster traffic is not encrypted between pods** (Gateway → Keycloak/apps is HTTP inside the cluster). NetworkPolicy keeps it isolated but not encrypted. Next step: Istio ambient or Cilium with WireGuard for transparent mTLS.
- **The site-to-site VPN uses one active tunnel** (policy-based IPsec). Tunnel 2 is standby with manual failover. Next step: VTI interfaces + BGP (FRR) for automatic failover.
- **PSA for the `apps` namespace is `baseline`, not `restricted`.** The app containers meet `restricted`, but the injected Vault Agent sidecar may not. Next step: Vault Secrets Operator or CSI provider instead of the injector, then enforce `restricted`.
- **Gateway TLS uses a private root CA.** Clients need `platform-root-ca.crt`, which Ansible installs on hosts. Laptops need it via MDM.
- **Loki runs as a single binary on a filesystem PVC.** For real log volumes, use SimpleScalable mode with S3.
- **The OpenVPN client certificate is optional** (`openvpn_require_client_cert`). With it on, a device certificate is required on top of user MFA.
- **The FreeIPA sysaccount LDIF only runs on create.** Rotating that password is a manual step (see the runbook).

## Secrets inventory

| Secret | Lives in | Rotation |
|---|---|---|
| FreeIPA admin / DS password | Ansible Vault | Manual |
| LDAP sysaccount passwords | Ansible Vault, k8s Secret `keycloak-ldap-bind` | Manual (runbook) |
| RADIUS shared secret | Ansible Vault | Ansible run (both ends) |
| IPsec PSKs | Terraform state (encrypted S3) → Ansible Vault | `terraform taint` the connection |
| Vault recovery keys / root token | Offline break-glass | Revoke root after bootstrap |
| App DB credentials | Vault (dynamic) | Every hour, automatically |
| Vault DB root credential | Vault only | `rotate-root` |
| TLS certificates | cert-manager / certmonger | Automatic (72h / IPA profile) |
| OIDC client secrets | `.secrets/` → k8s Secrets | Regenerate + re-run bootstrap |
