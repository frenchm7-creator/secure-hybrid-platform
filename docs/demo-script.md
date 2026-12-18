# Demo video script (about 10 minutes)

Every scene below has the exact commands to type and the points to make. Read the narration as a guide, not word for word: say it in your own voice, because natural delivery comes across as more credible.

**Be upfront about what's real.** Say clearly that k3d stands in for EKS and the Vagrant VMs stand in for the on-prem RHEL hosts. The same manifests and Ansible roles are used in both places. The AWS Terraform is checked in CI; if you did apply it to AWS, say so and show it. Reviewers respect "here's what I ran and here's the honest scope" far more than anything that looks staged.

---

## Before recording (the day before)

**Full dry run.** Run the whole thing once, start to finish, without recording. First runs hit surprises. If something breaks, keep the error output.

```bash
make local-up          # ~15 min: k3d "cloud" (Keycloak, Vault, apps, observability)
make smoke             # must print 7 PASS
make lab-up            # ~10 min: Rocky Linux VMs
make lab-provision     # ~20-30 min first time (FreeIPA install is slow)
make lab-vpn           # writes lab/.client/lab.ovpn
```

**Machine:** an x86_64 laptop with 16 GB RAM, Docker or Podman, k3d, kubectl, helm, jq, Vagrant + VirtualBox, and an OpenVPN client.

**Host setup:**
- Add this line to `/etc/hosts`: `127.0.0.1 sso.platform.internal api.platform.internal grafana.platform.internal vault.platform.internal`.
- Import `.secrets/platform-root-ca.crt` into your browser's trusted roots. Certificate warnings on screen look unfinished.

**Screen setup:**
- 1920×1080 recording (OBS works well). Terminal font at 18pt or larger, with a dark theme.
- Use two terminal panes (left: commands, right: `./scripts/demo-traffic.sh`), plus a browser with these tabs: the project site, Grafana (dashboard "Secure Hybrid Platform - Overview"), Grafana → Alerting → Alert rules, the Vault UI, and the GitHub repo's Actions tab.
- Start `make demo-traffic` **10 minutes before recording** so the graphs already have data.
- Close Slack, email and notifications. Make sure no real secrets are visible, and don't `cat` anything under `.secrets/` on camera.

**Editing:** cut every wait longer than about 5 seconds. Speed up long installs 8–16× with a caption like "provisioning, 20 min → 15 s". Add captions; many people watch with the sound off.

---

## Scene 1: Hook (0:00 – 0:30)

**Show:** the project site's hero section.

> "In most companies, an engineer's access is spread across a VPN, Linux servers, Kubernetes, dashboards and a secrets manager, each with its own accounts. When someone leaves, something gets missed. I built a hybrid platform where one directory identity controls all of it, and every hop checks that identity again: zero trust. In the next ten minutes I'll show it working and then try to break it."

## Scene 2: Architecture (0:30 – 2:00)

**Show:** the architecture diagram on the site. Trace a request with your cursor as you talk.

> "On-prem there's a hardened RHEL host running FreeIPA, our LDAP directory, Kerberos and certificate authority. Engineers connect through OpenVPN, which checks their password and one-time code through FreeRADIUS against that directory. Only members of the vpn-users group get in.
> An IPsec tunnel links on-prem to AWS. There, Keycloak federates the same directory and issues OIDC tokens to Kubernetes, Grafana, Vault and the application.
> Inside the cluster, all traffic is denied by default, apps get database passwords from Vault that expire after an hour, and every log and metric flows into Prometheus, Loki and Grafana."

Mention one design decision here, for example why RADIUS rather than plain LDAP (ADR-02).

## Scene 3: Everything is code (2:00 – 2:45)

**Show:** the repo tree in your editor, then the GitHub Actions run with every job green.

```bash
tree -L 2 -d terraform ansible kubernetes
make lint test
```

> "Terraform builds AWS: VPC, VPN, EKS and KMS. Ansible builds the RHEL hosts, and the same roles run in this lab and in production. CI lints every layer, validates Kubernetes manifests against their schemas, scans for vulnerabilities and leaked secrets, and runs the unit tests."

## Scene 4: VPN identity and RADIUS (2:45 – 4:15)

**Show:** the terminal, then Grafana.

```bash
(cd lab && vagrant ssh vpn1 -c "id alice; id bob")   # sssd resolves directory users + groups on the gateway
./scripts/demo-attack.sh vpn-groups
sudo openvpn --config lab/.client/lab.ovpn   # log in as alice -> "Initialization Sequence Completed"
```

> "Alice is in vpn-users and connects. Bob types his correct password and is still rejected, because authorization is group membership in the directory, not just a valid password."

Disconnect (Ctrl-C), then:

```bash
./scripts/demo-attack.sh vpn-spray
```

> "This is a password spray, a few common passwords across many accounts, which is how real attackers avoid lockouts."

**Show in Grafana:** the "RADIUS auth results" failure line spikes, and "Failed VPN logins" lists each attempt. Wait about a minute, then switch to Alerting and show `RadiusAuthFailureSpike` as firing.

> "The agent on the gateway turns those log lines into metrics right on the host, so this alert keeps working even if the log system is down."

## Scene 5: SSO and token-based access (4:15 – 5:15)

**Show:** the browser.
1. Open `https://grafana.platform.internal`. It redirects to Keycloak. Log in as **alice**, and Grafana opens with Admin rights.
   > "Grafana never saw a password. Keycloak issued a token, and Alice's sre group from the directory became her Admin role."
2. In the terminal:
   ```bash
   make smoke
   ```
   > "No token gets 401 at the gateway. Bob can read orders but gets 403 on writes. Alice can write. These checks happen at the gateway, and again inside each service."

## Scene 6: Zero trust inside the cluster (5:15 – 6:15)

```bash
./scripts/demo-attack.sh lateral
```

> "Say an attacker gets code running in a pod. With no approved identity, they can't reach the inventory service, and they can't reach the internet to exfiltrate data. A pod with the orders identity can reach inventory, but still can't reach Keycloak's database. And even with network access, inventory checks the user's token itself."

If there's time, show `kubernetes/base/network-policies/apps.yaml` on screen for 5 seconds.

## Scene 7: Secrets that expire (6:15 – 7:00)

```bash
./scripts/demo-attack.sh vault-creds
```

> "The orders service has no database password in its config. Vault created this Postgres user for this pod, and it expires within an hour. If it leaks, it's useless soon after, and Vault's audit log shows exactly which pod had it."

Optional: open `https://vault.platform.internal`, choose OIDC login, and log in as alice. Point out that her Vault policy also comes from her directory group.

## Scene 8: SELinux (7:00 – 8:00)

```bash
./scripts/demo-attack.sh selinux
```

> "Here's a classic mistake: a config file copied with the wrong security label. SELinux stops FreeRADIUS from reading it, even though FreeRADIUS runs with elevated privileges."

**Show in Grafana:** "SELinux AVC denials by process" and the raw denial line in "Latest AVC denials", then the `SELinuxDenials` alert.

> "The common reflex is `setenforce 0`, turning SELinux off. That fixes the symptom and removes a layer of defence. The right fix restores the label the policy expects:"

```bash
./scripts/demo-attack.sh selinux-fix
```

## Scene 9: Reliability as a number (8:00 – 9:00)

**Show:** the SLO row in Grafana, then the terminal.

```bash
./scripts/demo-attack.sh outage
```

> "The orders API promises 99.9% success over 30 days, which leaves about 43 minutes of failure as an error budget. I've just taken inventory down."

Point at the request-rate panel as 503s appear and the error-budget gauge drops. Then:

```bash
./scripts/demo-attack.sh restore
```

> "Alerts here are based on how fast the error budget is being used up, not on raw error counts. They page a human only when we're on track to break the promise, so on-call isn't woken by one-off blips."

## Scene 10: Wrap-up (9:00 – 10:00)

**Show:** the design decisions section of the site.

> "The main trade-offs: OpenVPN over WireGuard because WireGuard can't do RADIUS; FreeIPA over plain OpenLDAP for Kerberos, a CA and host access rules; dynamic secrets over static ones. Known limits: traffic between pods isn't encrypted yet (next step is a service mesh), and the IPsec tunnel doesn't fail over automatically.
> I built this because this is what a systems engineer does day to day: making identity, networking, hosts and cloud work as one secure, observable system. Thanks for watching. The code and design write-up are linked below."

---

## If something goes wrong while recording

| Symptom | Likely cause | Fix |
|---|---|---|
| `make smoke` gives 000 or connection refused | Gateway not ready, or `/etc/hosts` is missing entries | `kubectl -n envoy-gateway-system get pods,svc`, then check `/etc/hosts` |
| Grafana login loops | Browser doesn't trust the CA | Import `.secrets/platform-root-ca.crt` |
| VM panels empty | `make lab-provision` ran before `make local-up`, so the CA and password mismatch | Run `make lab-provision` again |
| `vpn-groups` shows no-response | radiusd stopped (for example, left broken after the SELinux scene) | `./scripts/demo-attack.sh selinux-fix` |
| carol stays locked | Keycloak lockout increases the wait each time | Wait it out, or clear it in the Keycloak admin console under Users → carol |
| Alert not firing yet | Rules evaluate every 30–60 s, and some have `for:` delays | Cut away in editing and come back |
