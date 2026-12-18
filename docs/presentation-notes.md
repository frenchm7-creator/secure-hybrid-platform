# Presentation notes and Q&A prep

## 30-second pitch

> "I built a hybrid infrastructure platform where one directory identity controls VPN access, Linux logins, Kubernetes, dashboards and secrets. On-prem, a hardened RHEL host runs FreeIPA, and engineers connect through a RADIUS-authenticated VPN. In AWS, Keycloak turns those identities into tokens, and inside Kubernetes everything is denied by default, so each connection must be explicitly allowed and each request carries a verified identity. Vault issues credentials that expire within an hour, and Prometheus, Loki and Grafana alert on attacks like password spraying and on reliability targets. It's all built with Terraform and Ansible, and tested in CI."

## Mapping to the systems engineer role

The project was modeled on what systems engineering job postings ask for:

| Typical job requirement | Where it is in this project |
|---|---|
| Linux (RHEL) administration and hardening | `ansible/roles/common_hardening`: SELinux, auditd, AIDE, sshd, sysctl |
| Directory services (LDAP/AD), Kerberos | FreeIPA, sssd, HBAC and sudo rules |
| Network access control (RADIUS/802.1X/VPN) | FreeRADIUS + OpenVPN, firewalld zones and policies |
| Site-to-site networking / IPsec | libreswan ↔ AWS VPN, pinned crypto |
| Configuration management | Ansible roles, ansible-pull drift correction |
| Infrastructure as code / cloud | Terraform: VPC, endpoints, EKS, KMS, IRSA |
| Containers / Kubernetes | EKS/k3s, Gateway API, NetworkPolicies, PSA |
| Secrets and PKI | Vault dynamic DB credentials, Vault PKI + cert-manager |
| Monitoring / SRE | Prometheus, Loki, Grafana, SLOs, burn-rate alerts, runbooks |
| Automation and CI/CD | GitHub Actions: lint, schema validation, tests, Trivy, gitleaks |

## Likely questions, with short answers

**Why put RADIUS in front of the VPN when LDAP already exists?**
RADIUS is the standard AAA protocol for network devices. The same server can authenticate Wi-Fi (802.1X), switches and other VPNs, so each new device adds one `clients.conf` entry and no new LDAP integration. It also keeps directory credentials off the network devices themselves.

**Why not WireGuard?**
WireGuard authenticates peers only with static keys. There's no username, password, RADIUS or MFA hook. OpenVPN supports PAM and RADIUS natively. For admin access, identity matters more than throughput.

**What does "zero trust" actually mean here?**
Network location grants nothing. Each hop authenticates and authorizes on its own: the VPN checks directory groups, the gateway checks the JWT and groups, each service checks the token again, and NetworkPolicy allows only listed connections. Compromising one layer doesn't get you through the next.

**What's the difference between authentication and authorization in your design?**
Authentication (who you are) happens through the LDAP bind via RADIUS, and Keycloak login with TOTP. Authorization (what you can do) is group membership: `vpn-users` for the VPN, `k8s-admins` for cluster-admin, `app-orders-write` to create orders. Bob authenticates fine but isn't authorized for the VPN, and the demo shows exactly that.

**What happens if Keycloak goes down?**
New SSO logins fail: Grafana, kubectl via OIDC, the Vault UI. Existing tokens work until they expire (5 minutes). The VPN keeps working because it goes through RADIUS straight to FreeIPA. Break-glass: the EKS creator IAM role, Vault recovery keys, local admin on hosts. It's documented in the runbook.

**What if FreeIPA goes down?**
VPN logins and new SSO logins fail. sssd caches credentials for 1 day, so existing host logins continue. That's why production needs FreeIPA replicas, which is listed as a known limitation.

**Why dynamic secrets? Isn't a Kubernetes Secret enough?**
Kubernetes Secrets are long-lived and readable by anyone with get-secret rights. Vault issues a unique Postgres user per pod, valid for 1 hour, and every issue is audited. A leaked credential expires quickly and can be traced to one pod.

**How does a VPN login actually flow?**
The client sends TLS (with a tls-crypt pre-check) and username + password(+OTP). OpenVPN passes it to the PAM plugin, then to pam_radius, which sends an Access-Request to FreeRADIUS on loopback. FreeRADIUS searches LDAP for the user with an enabled account in vpn-users, then binds as the user to check the password and OTP. It returns Access-Accept, and OpenVPN assigns an IP and applies the firewalld egress allow-list.

**Why is SELinux worth the trouble?**
It's mandatory access control. Even root processes are limited to what their domain allows. A compromised radiusd can't read SSH keys. Disabling it to fix a problem throws away a free layer of defence. The demo shows the correct fix (`restorecon`).

**Why burn-rate alerts instead of "alert when errors exceed X"?**
Fixed thresholds page on harmless spikes and miss slow, sustained problems. Burn rate measures how fast you're using the error budget, so a page means the SLO is truly at risk.

**What's the weakest point?**
Be honest. Traffic between pods inside the cluster isn't encrypted, only isolated by policy. The IPsec tunnel doesn't fail over automatically. FreeIPA and Keycloak are single points of failure in the lab. Next steps: a service mesh for mTLS, VTI + BGP, and replicas.

**How do you know it works?**
CI validates all 69+ Kubernetes resources against their schemas and lints Ansible at the strictest level. 22 unit tests cover token validation (wrong issuer, audience, signature, expiry) and authorization. `make smoke` runs end-to-end checks, and the demo shows each control rejecting what it should.

**How would this scale to 1,000 engineers / 50 services?**
Identity already scales: adding a user or group is one directory change. Kubernetes scales with EKS node groups and HPA. The bottlenecks would be FreeIPA replication (add replicas per site), Loki (move to S3 and scalable mode) and NetworkPolicy management (generate policies per service from a template, or use a mesh with identity-based policy).

**Roughly what would it cost on AWS?**
EKS control plane, three m6i.large nodes, a NAT gateway and a Site-to-Site VPN come to very roughly $0.50 an hour in us-east-1 before data transfer, about $12 a day. Check the AWS pricing pages, and run `terraform destroy` after any demo.

## Questions only you can answer (prepare these yourself)

- What was the hardest bug or concept, and how did you work through it?
- What would you do differently if you started over?
- Which part did you learn the most from?
- How does this connect to what you covered in your networking and security course?

Interviewers ask these most often, and they want your own experience. Write down a real answer for each before your presentation.
