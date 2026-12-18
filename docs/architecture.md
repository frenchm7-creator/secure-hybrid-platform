# Architecture

## Components

| Component | Where | Role |
|---|---|---|
| FreeIPA (389-ds, MIT Kerberos, Dogtag CA) | On-prem RHEL | Source of truth for users and groups. Also handles HBAC, sudo rules and OTP tokens. |
| sssd | Every on-prem host | OS login, Kerberos SSO and HBAC enforcement |
| FreeRADIUS | VPN gateway, bound to loopback only | Converts VPN logins into LDAP binds and requires membership in `vpn-users` |
| OpenVPN | VPN gateway | User VPN. Its server certificate comes from the FreeIPA CA. Auth runs PAM → RADIUS. |
| libreswan | VPN gateway | Site-to-site IPsec to the AWS VPN gateway |
| Ansible + ansible-pull | Controller | Configures the hosts and re-applies the config every 30 minutes |
| Grafana Alloy | Every on-prem host | Ships host metrics and security logs, and derives counters from those logs |
| Terraform | CI / operator | Builds the VPC, VPC endpoints, VPN, EKS, KMS and IRSA |
| Envoy Gateway | EKS, behind an internal NLB | The single ingress point. Handles TLS, JWT checks and source CIDR rules. |
| Keycloak (operator) + CloudNativePG | EKS | OIDC provider federated to FreeIPA over LDAPS |
| Vault (HA Raft, KMS unseal) | EKS | Issues dynamic DB credentials, holds KV config, runs the PKI and the OIDC login for humans |
| cert-manager | EKS | Gets certificates from Vault PKI (bootstrap CA only for Vault itself) |
| orders / inventory | EKS | Demo microservices |
| Prometheus, Alertmanager, Loki, Grafana | EKS | Metrics, logs, alerts, SLOs and dashboards |

## Flow 1: an engineer connects to the VPN

```mermaid
sequenceDiagram
    participant E as Engineer
    participant O as OpenVPN
    participant R as FreeRADIUS (127.0.0.1)
    participant L as FreeIPA LDAP
    E->>O: TLS (tls-crypt) + username, password+OTP
    O->>R: Access-Request via pam_radius
    R->>L: search uid=alice, memberOf=vpn-users, not locked (sysaccount bind)
    R->>L: bind as alice with password+OTP
    L-->>R: success (OTP validated by IPA)
    R-->>O: Access-Accept
    O-->>E: tunnel + routes (LAN, VPC); auth-gen-token for 8h
    Note over O: firewalld policy vpn-egress: allow-list only
    Note over R: radius.log "Login OK"/"Login incorrect" -> Alloy -> metrics + Loki
```

## Flow 2: kubectl with LDAP groups

1. `kubectl` runs the kubelogin plugin, which opens the Keycloak `kubernetes` client in a browser (PKCE).
2. Keycloak authenticates the user against FreeIPA (LDAP bind) and requires TOTP.
3. The ID token carries `groups: [k8s-admins, sre, ...]`.
4. The EKS OIDC identity provider maps these to `oidc:k8s-admins`, which `kubernetes/base/rbac/oidc-rbac.yaml` binds to `cluster-admin`.

## Flow 3: an API request

```mermaid
sequenceDiagram
    participant C as Client (device flow token)
    participant G as Envoy Gateway
    participant O as orders
    participant I as inventory
    participant VA as Vault Agent (sidecar)
    participant P as Postgres
    C->>G: POST /orders (Bearer JWT)
    G->>G: verify sig/iss/aud=orders-api, groups ∋ app-orders-*
    G->>O: forward
    O->>O: verify JWT again, require app-orders-write
    O->>I: POST /reserve (same user token relayed)
    I->>I: verify JWT (aud=inventory-api), require app-orders-write
    I-->>O: 200 remaining
    VA->>P: (renewed hourly) v-kubernetes-orders-xyz, VALID UNTIL +1h
    O->>P: INSERT using creds from /vault/secrets/db
    O-->>C: 201
```

## Network flows that are allowed (everything else is denied)

| From | To | Port |
|---|---|---|
| envoy-gateway-system | orders, keycloak, grafana, vault, prometheus (write), loki (push) | service ports |
| orders | inventory · app-db · vault · keycloak (JWKS) | 8080 · 5432 · 8200 · 8080 |
| inventory | vault · keycloak | 8200 · 8080 |
| vault | app-db (DB engine) · Envoy (OIDC discovery) · API server/KMS endpoint | 5432 · 10443 · 443 |
| keycloak | keycloak-db · FreeIPA 10.10.0.10 | 5432 · 636 |
| prometheus | all `/metrics` endpoints | various |
| VPN clients (10.8.0.0/24) | IPA DNS/Kerberos/HTTPS, SSH to LAN, VPC 443 | firewalld allow-list |

## Addressing

| Range | Use |
|---|---|
| 10.10.0.0/16 | On-prem LAN (FreeIPA at 10.10.0.10) |
| 10.8.0.0/24 | OpenVPN client pool |
| 10.20.0.0/16 | AWS VPC. Private subnets are /20 per AZ, public subnets are /24 starting at 10.20.200.0. |
