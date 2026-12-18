# Secure Hybrid Platform

**[Project site](https://frenchm7-creator.github.io/secure-hybrid-platform/)** · **[Demo video](https://frenchm7-creator.github.io/secure-hybrid-platform/#demo)** ([file](site/demo.mp4)) · **[Design decisions](docs/decisions.md)**

A zero-trust hybrid platform with one LDAP identity everywhere. An engineer's FreeIPA account controls their **VPN login** (RADIUS), **SSH** (sssd + HBAC), **kubectl** (OIDC), **Grafana**, **Vault** and the **application API**. Group membership in the directory is the only thing that grants access.

```mermaid
flowchart TB
    U["Engineer / User"] -->|"1. OpenVPN: password + OTP"| GW

    subgraph ONPREM["On-prem (hardened RHEL 9, Ansible)"]
        GW["OpenVPN gateway<br/>pam_radius"] --> RAD["FreeRADIUS<br/>LDAP module"]
        RAD -->|LDAPS| IPA["FreeIPA<br/>389-ds LDAP · Kerberos · CA"]
        SSSD["sssd on every host<br/>HBAC + sudo rules"] --> IPA
        ANS["Ansible<br/>ansible-pull drift correction"]
        ALLOY["Grafana Alloy<br/>metrics + security logs"]
        IPSEC["libreswan IPsec"]
    end

    IPSEC <-->|"Site-to-site VPN (IKEv2, AES-256)"| VGW

    subgraph AWS["AWS (Terraform)"]
        VGW["VPN gateway"] --> NLB["Internal NLB"]
        NLB --> EG["Envoy Gateway<br/>JWT · basic auth · CIDR authz"]
        subgraph EKS["EKS (private API, KMS-encrypted secrets)"]
            KC["Keycloak<br/>LDAP federation → OIDC"] -->|LDAPS over tunnel| IPA
            EG --> KC
            EG --> ORD["orders"] --> INV["inventory"]
            ORD --> DB[("Postgres<br/>CloudNativePG")]
            V["Vault HA Raft<br/>KMS auto-unseal"] -->|"dynamic creds, 1h"| DB
            V -->|"PKI: short-lived certs"| CM["cert-manager"]
            NP["NetworkPolicies:<br/>default deny everywhere"]
            OBS["Prometheus · Loki · Grafana<br/>SLO + security alerts"]
        end
    end

    ALLOY -->|"remote_write / push via Gateway"| OBS
```

## What makes it zero-trust

| Layer | Control |
|---|---|
| Network edge | OpenVPN requires a RADIUS check against LDAP (vpn-users group) with FreeIPA OTP. A firewalld policy limits VPN clients to an allow-list of destination ports. |
| Hosts | SELinux in enforcing mode, auditd, AIDE and CIS-style sysctl/sshd settings. Explicit HBAC rules replace FreeIPA's allow_all rule. |
| Cluster ingress | Only an internal NLB exists. Envoy checks the JWT (issuer, audience and groups claim) before any request reaches a pod. |
| Pod-to-pod | Every namespace has a `default-deny-all` policy (ingress and egress). Each flow is allowed separately, and inventory only accepts traffic from orders. |
| Service auth | Every service checks the token itself and does not rely on the Gateway or its network position. The user's token is passed on to inventory, so no shared service secret is needed. |
| Secrets | No static app credentials exist. Vault mints Postgres users with a 1h TTL, and Vault's root DB credential is rotated right after setup. |
| Certificates | Vault PKI (root → intermediate) issues certificates through cert-manager with a 72h lifetime and automatic rotation. |
| Kubernetes RBAC | Kubernetes RBAC binds only to `oidc:<ldap-group>`. Nobody gets a personal binding. |
| Detection | Alerts cover RADIUS spraying, per-user brute force, LDAP bind failures and enumeration, SELinux AVC denials, sealed Vault and SLO burn. |

## Repository layout

```
terraform/        AWS: VPC + endpoints, site-to-site VPN, EKS, Vault KMS/IRSA
ansible/          On-prem RHEL: hardening, FreeIPA, sssd, FreeRADIUS, OpenVPN, IPsec, Alloy, ansible-pull
kubernetes/
  base/           Gateway, NetworkPolicies, Keycloak + realm, apps, alerts, SLOs, dashboard
  overlays/aws    EKS
  overlays/local  k3d demo (local users instead of LDAP)
  helm/           Values for Vault, kube-prometheus-stack, Loki, Alloy
  vault-config/   Vault policies (HCL)
services/         orders + inventory (FastAPI, OIDC, Vault, Prometheus), tests, Containerfiles
scripts/          bootstrap, vault init/configure, smoke test, demo traffic + attack simulations
lab/              Vagrant VMs for the on-prem side (same Ansible roles)
site/             GitHub Pages project site
docs/             architecture, design decisions, runbook, security model, SLOs, demo script, Q&A prep
```

## Run it on your laptop (~20 min, mostly waiting)

Needs Docker with **6 GB of memory** allotted (an 8 GB laptop works; close other apps during install), plus `k3d`, `kubectl`, `helm`, `jq`, `make`, `openssl` and `curl`. macOS and Linux work natively. On Windows, use WSL2 (Ubuntu) with Docker Desktop's WSL integration.

```bash
make local-up        # preflight checks, build images, k3d cluster, install everything, set up Vault
make smoke           # end-to-end checks: OIDC, group authz, Vault dynamic creds, NetworkPolicy isolation
make proof           # saves pods, Vault status and smoke-test output to proof/
make hosts           # optional: lets your browser open https://grafana.platform.internal (login alice / Alice-Lab-2026!)
make local-down      # delete everything when finished
```

The smoke test checks four things. A passing run should print:

```
  PASS no token -> 401
  PASS garbage token -> 401
  PASS bob (read) GET -> 200
  PASS bob (read) POST -> 403
  PASS alice (write) POST -> 201
  PASS orders DB user is Vault-issued (v-kubernetes-orders-*)
  PASS unlabelled pod -> inventory is blocked
```

The local overlay swaps LDAP federation for test users (`alice`, `bob`, `carol`) with the same group names. Everything else (Vault, TLS, NetworkPolicies, the Gateway) works the same as on EKS.

## On-prem lab (FreeIPA, RADIUS, OpenVPN, SELinux)

Two Rocky Linux 9 VMs stand in for the on-prem RHEL hosts. They are configured by the **same Ansible roles** as production. Only the lab overrides in `lab/lab-vars.yml` differ. Needs Vagrant + VirtualBox (or libvirt) on an x86_64 machine. Run `make local-up` first, because the VMs ship telemetry to the k3d stack.

```bash
make lab-up          # idm1 (FreeIPA) + vpn1 (FreeRADIUS, OpenVPN)
make lab-provision   # production roles + demo users alice/bob/carol
make lab-vpn         # lab/.client/lab.ovpn  ->  sudo openvpn --config lab/.client/lab.ovpn
```

## Demo and attack simulations

`scripts/demo-attack.sh` shows each control refusing something and the matching signal in Grafana: `vpn-spray`, `vpn-groups`, `sso-bruteforce`, `lateral`, `vault-creds`, `selinux` / `selinux-fix`, and `outage` / `restore`. `make demo-traffic` fills the SLO panels. The full recording plan is in [docs/demo-script.md](docs/demo-script.md), and Q&A prep is in [docs/presentation-notes.md](docs/presentation-notes.md).

## Project site (GitHub Pages)

`site/` is a static page that deploys with `.github/workflows/pages.yml`. To enable it, go to **Settings → Pages → Source: GitHub Actions**, then edit the `SITE` block at the bottom of `site/index.html` (name, repo URL, YouTube id). Pages only hosts this write-up. The platform itself runs on k3d/VMs (or AWS).

## Full deployment

Run the steps in this order. Each one is covered in [docs/runbook.md](docs/runbook.md).

1. `terraform/envs/dev`: VPC, VPN, EKS and KMS (`make tf-init tf-plan tf-apply`)
2. `ansible/`: hardening, FreeIPA, VPN and IPsec, using the tunnel PSKs from step 1 (`make ansible-apply`)
3. `make aws-bootstrap`: operators, Keycloak, Vault, apps and observability
4. Run Ansible again so on-prem hosts trust the platform CA and start shipping telemetry
5. Run Terraform again with `keycloak_issuer_url` set, which turns on kubectl OIDC

## Development

```bash
make lint   # yamllint, terraform fmt, ansible-lint (production profile), kubeconform (incl. CRDs), shellcheck, ruff
make test   # service unit tests: token validation, authz, input validation, metrics
```

CI (`.github/workflows/ci.yml`) runs all of these. It also runs `terraform validate`, Trivy config and image scans, and gitleaks.

## Design decisions

- **OpenVPN instead of WireGuard for the user VPN.** WireGuard authenticates with keys only and has no RADIUS hook. RADIUS is a requirement here, and OpenVPN supports it natively through PAM. WireGuard would only fit behind a portal such as Firezone or Netbird.
- **FreeIPA instead of plain OpenLDAP.** RHEL dropped the OpenLDAP server, and FreeIPA brings Kerberos, a CA (which issues the VPN server certificate through certmonger), HBAC, sudo rules and OTP.
- **Envoy Gateway (Gateway API) instead of ingress-nginx.** ingress-nginx is retired. Envoy Gateway also handles JWT checks, basic auth and CIDR rules as declarative policies.
- **Grafana Alloy instead of Promtail and node_exporter.** Promtail is end-of-life. Alloy turns security log lines into Prometheus counters at the edge, so alerts still work when Loki is down.
- **Keycloak in the cloud, federated to on-prem LDAP.** The directory stays the source of truth on-prem, while apps get a standard OIDC provider close to them.

See [docs/security.md](docs/security.md) for the threat model and known limitations.
