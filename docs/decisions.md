# Design decisions

Each decision below lists the problem, what was chosen, what else was considered, and what the choice costs. The format follows lightweight Architecture Decision Records (ADRs).

**Guiding principle:** *one identity, verified at every hop, with nothing trusted because of where it sits on the network.* An engineer has exactly one account. Every system (VPN, SSH, Kubernetes, Grafana, Vault, the API) checks that account and its group membership for itself.

---

## ADR-01: FreeIPA as the single source of identity

**Context.** Users, groups and credentials must be managed in one place. Disabling someone has to cut off VPN, SSH and cloud access together.

**Decision.** FreeIPA, on the on-prem RHEL host. It runs a 389-ds LDAP server, MIT Kerberos and a Dogtag CA.

**Alternatives.**
- *Plain OpenLDAP:* RHEL no longer ships the OpenLDAP server. You'd also have to build Kerberos, a CA, host access rules and sudo policy separately.
- *Active Directory:* the most common choice in enterprises, but it needs Windows Server licensing, and it's a poor fit for a RHEL-centric lab.
- *A cloud-only IdP (Entra ID, Okta):* the VPN and on-prem hosts would then depend on internet reachability to authenticate.

**Consequences.** One `ipa user-disable` blocks VPN, SSH and new SSO logins at once. HBAC rules give SSH access by group, and OTP tokens provide MFA with no extra product. The cost is that FreeIPA is a stateful, critical service. Production needs at least two replicas, while this lab runs one.

---

## ADR-02: RADIUS in front of the VPN

**Context.** The VPN must authenticate against the directory and enforce group membership.

**Decision.** OpenVPN sends logins through PAM to FreeRADIUS, which binds to FreeIPA over LDAPS. FreeRADIUS listens on loopback only.

**Alternatives.**
- *The VPN talks to LDAP directly* (an OpenVPN LDAP plugin): this works, but each network device would then need its own LDAP integration.
- *Certificates only:* strong device identity, but you can't tie access to directory groups or revoke it by disabling the user.

**Why RADIUS.** RADIUS is the standard AAA protocol for network access. The same FreeRADIUS server can authenticate Wi-Fi (802.1X), switch and router admin logins, and other VPN concentrators. Adding a new network device then means adding one `clients.conf` entry rather than building another LDAP integration. The group check (`memberOf=vpn-users`) and the account-lock check (`nsAccountLock`) live in a single LDAP filter.

**Consequences.** It adds one more hop and one shared secret (rotated by Ansible). Binding to loopback keeps the shared secret from crossing the network.

---

## ADR-03: OpenVPN instead of WireGuard for the user VPN

**Context.** The original design listed "WireGuard / OpenVPN".

**Decision.** OpenVPN 2.6.

**Why.** WireGuard is faster and simpler, but its peers authenticate only with static public keys. It has no username, password, RADIUS or MFA hook. Getting directory-backed auth on WireGuard requires an extra control plane (Firezone, Netbird, Tailscale). OpenVPN supports PAM and RADIUS natively.

**Hardening applied.** `tls-crypt` drops unauthenticated packets before the TLS handshake, so scanners can't reach the TLS stack. TLS 1.2 is the minimum, with AEAD ciphers only. The server certificate comes from the FreeIPA CA and certmonger renews it automatically. Each session gets a token for 8 hours, so users don't re-enter their OTP on every renegotiation.

**Trade-off.** Lower throughput than WireGuard. That matters little for admin access, where identity matters more than bandwidth.

---

## ADR-04: MFA via FreeIPA OTP

**Decision.** A user with an OTP token enters `password+123456` as their VPN password. FreeIPA checks both parts in the LDAP bind. Keycloak requires TOTP enrollment for browser SSO.

**Alternatives.** A RADIUS-side TOTP module (a second secret store), or a commercial push-MFA product such as Duo (cost and an external dependency).

**Trade-off.** Combining password and OTP in one field is less user-friendly than a push prompt. In return, there's no new system to operate.

---

## ADR-05: Keycloak as the OIDC broker, federated to FreeIPA

**Context.** Cloud apps, Kubernetes, Grafana and Vault need modern tokens (OIDC/OAuth2), not LDAP binds.

**Decision.** Keycloak runs in the cluster. It federates FreeIPA over LDAPS in read-only mode, and LDAP groups become a `groups` claim in tokens.

**Alternatives.**
- *Each app binds to LDAP:* every app would handle passwords, and there'd be no SSO and no MFA.
- *Dex:* lighter, but it has no admin UI, brute-force protection or required actions such as TOTP enrollment.
- *A managed IdP:* simpler to run, but it duplicates the directory.

**Consequences.** The directory stays the source of truth on-prem, and apps get a standard OIDC provider nearby. Group names act as the authorization contract across every system. The cost is that a Keycloak outage breaks SSO, so break-glass access is documented.

---

## ADR-06: Site-to-site IPsec for on-prem ↔ cloud

**Context.** The original diagram said "VPC Peering". VPC peering only connects two VPCs inside AWS, so it can't reach an on-prem network.

**Decision.** An AWS Site-to-Site VPN, with libreswan on the RHEL gateway and the crypto pinned to IKEv2, AES-256, SHA2-384 and DH group 20 on both ends.

**Alternatives.**
- *Direct Connect:* the right answer for production bandwidth and SLAs, but it means weeks of lead time and a monthly port fee.
- *Tailscale/overlay networks:* simple, but they add a third-party control plane to the trust chain.

**Trade-off.** The lab uses policy-based tunnels with one active tunnel. Production should use route-based VTIs with BGP for automatic failover.

---

## ADR-07: Zero-trust networking inside the cluster

**Decision.** Every workload namespace starts with `default-deny-all` (ingress *and* egress). Each allowed flow is a separate NetworkPolicy, and each service verifies the user's JWT again even after the Gateway has.

**Why both.** NetworkPolicy limits *who can connect*. Token checks limit *who can act*. If an attacker takes over a pod, they get only that pod's allowed connections, and they still need a valid user token with the right groups. Blocking egress also stops data exfiltration and command-and-control traffic.

**Trade-off.** Every new dependency needs a policy change, or its traffic is silently dropped. That's intentional, and the demo shows it.

---

## ADR-08: Vault dynamic secrets instead of static credentials

**Decision.** Vault's database engine creates a Postgres role for each pod, valid for 1 hour, and Vault Agent renews it. Vault rotates its own root DB credential right after setup.

**Alternatives.**
- *Kubernetes Secrets:* base64-encoded, long-lived, and readable by anyone with get-secret rights.
- *Sealed Secrets / SOPS:* encrypted in git, but the credentials are still static.
- *AWS Secrets Manager:* good, but specific to AWS, and its credential rotation is coarser.

**Consequences.** A leaked credential expires within an hour and maps to a single pod's lease, so the audit log shows exactly who used it. Vault becomes critical infrastructure, which is why it runs as a 3-node Raft cluster with KMS auto-unseal.

---

## ADR-09: Envoy Gateway (Gateway API) instead of ingress-nginx

**Decision.** Envoy Gateway on Gateway API, behind an internal-only NLB.

**Why.** ingress-nginx has been retired upstream. Gateway API is the Kubernetes successor to Ingress. Envoy Gateway also handles JWT checks, group-claim rules, basic auth and source-CIDR rules as declarative `SecurityPolicy` resources, without annotation tricks.

**Trade-off.** Some of these features are `v1alpha1` APIs, so expect version churn.

---

## ADR-10: Short-lived certificates from Vault PKI

**Decision.** A Vault root CA (10 years) signs an intermediate CA (5 years). cert-manager issues 72-hour certificates from the intermediate and renews them automatically. A self-signed bootstrap CA is used only for Vault's own listener.

**Why.** Short lifetimes make revocation mostly unnecessary, and automation makes a short lifetime cost nothing to run.

**Trade-off.** Clients must trust a private root CA. Ansible distributes it to hosts, and laptops would need MDM.

---

## ADR-11: Prometheus + Loki + Grafana, with Grafana Alloy at the edge

**Decision.** Alloy runs on every RHEL host. It ships logs to Loki and also **turns security log lines into Prometheus counters at the edge**: `radius_auth_events_total`, `ldap_invalid_credentials_total` and `selinux_avc_denials_total`.

**Why log-derived metrics.** Alerting on metrics is cheap and dependable, and it keeps working if Loki is degraded. Per-user detail (who is being brute-forced) stays in Loki, because usernames as metric labels would create unbounded label cardinality and spread personal data across the metrics store.

**Alternatives.** ELK (heavier to run). Datadog/Splunk (cost, and data leaves your environment). Promtail is end-of-life, so Alloy is its replacement.

---

## ADR-12: SLOs with multi-window burn-rate alerts

**Decision.** The orders API targets 99.9% availability and 99% of requests under 300 ms, over 30 days. Alerts fire on *error-budget burn rate* (14.4× over 1h and 5m pages someone, 1× over 3d opens a ticket), not on raw error counts.

**Why.** Threshold alerts ("5xx > 10/min") page too often during traffic spikes and miss slow degradation. Burn-rate alerts measure how fast you're spending the reliability you promised, which is what users experience (Google SRE Workbook, ch. 5).

---

## ADR-13: Terraform for cloud, Ansible for hosts, ansible-pull for drift

**Decision.** Terraform owns AWS resources, which are declarative and have state. Ansible owns the RHEL hosts with idempotent roles, and `ansible-pull` re-applies them from git every 30 minutes.

**Why both tools.** Each one fits its layer: Terraform builds infrastructure, and Ansible manages what's on the OS. Re-applying from git means a manual change on a host gets undone and leaves an audit trail.

**Alternatives.** Puppet or Chef agents (more infrastructure to run), or CloudFormation (AWS-only).

---

## ADR-14: SELinux stays enforcing

**Decision.** Every host runs SELinux in enforcing mode, and denials are alerted on. Fixes go through booleans or `restorecon` applied by Ansible, never through `setenforce 0`.

**Why.** SELinux limits what a compromised service can touch even when it runs as root. A hijacked `radiusd` can't read SSH keys or write to web roots. Turning SELinux off to "fix" a problem is a common habit that throws away a free layer of defence. The demo deliberately triggers a denial to show the correct fix.

---

## What I'd change for production

- Run FreeIPA as 2+ replicas, and the VPN gateways as an HA pair.
- Use route-based IPsec with BGP, or Direct Connect.
- Add a service mesh (Istio ambient or Cilium) for mTLS between pods.
- Replace the Vault Agent injector with the Vault Secrets Operator, then enforce `restricted` Pod Security.
- Run Loki in SimpleScalable mode on S3, with longer retention.
- Wire Alertmanager to PagerDuty/Slack, and connect the per-alert runbooks.
