# Runbook

## First deployment

### 1. Cloud infrastructure

```bash
cd terraform/envs/dev
cp backend.hcl.example backend.hcl            # S3 state bucket with native locking
cp terraform.tfvars.example terraform.tfvars  # set onprem_public_ip
terraform init -backend-config=backend.hcl
terraform plan -out=tfplan && terraform apply tfplan
terraform output vpn_tunnel1_address vpn_tunnel2_address
terraform output -raw vpn_tunnel1_psk   # -> ansible vault: vault_aws_tunnel1_psk
terraform output -raw vpn_tunnel2_psk   # -> ansible vault: vault_aws_tunnel2_psk
```

### 2. On-prem hosts

```bash
cd ansible
ansible-galaxy collection install -r requirements.yml -p collections
cp inventory/hosts.example.yml inventory/hosts.yml
cp group_vars/all/vault.yml.example group_vars/all/vault.yml
$EDITOR group_vars/all/vault.yml && ansible-vault encrypt group_vars/all/vault.yml
# Put the tunnel addresses into roles/site_to_site_vpn/defaults or group_vars (s2s_tunnels)
ansible-playbook site.yml --check --diff --ask-vault-pass
ansible-playbook site.yml --ask-vault-pass
```

Check the result:

```bash
ipsec trafficstatus                          # tunnel up
radtest alice 'pass123456' 127.0.0.1 0 "$SECRET"   # Access-Accept (password+OTP)
sudo ausearch -m AVC -ts boot                # expect no denials
```

### 3. Cluster

Reach the private EKS endpoint over the tunnel or the VPN, then run:

```bash
$(terraform -chdir=terraform/envs/dev output -raw kubeconfig_command)
export VAULT_ROLE_ARN=$(terraform -chdir=terraform/envs/dev output -raw vault_role_arn)
export VAULT_KMS_ALIAS=$(terraform -chdir=terraform/envs/dev output -raw vault_kms_alias)
export IPA_CA_FILE=./ipa-ca.crt            # scp idm1:/etc/ipa/ca.crt
export LDAP_BIND_PASSWORD=...              # vault_ldap_keycloak_password
export TELEMETRY_PASSWORD=...              # vault_telemetry_password
make aws-bootstrap
```

`*.platform.internal` must resolve to the internal NLB for on-prem clients (FreeIPA DNS zone) **and inside the cluster** (Route53 private hosted zone associated with the VPC), so Vault can reach the OIDC issuer.

### 4. Close the loop

1. Store `.secrets/vault-init.json` in your break-glass process (recovery keys + root token), then delete the local copy and run `vault token revoke <root>`.
2. Run Ansible again. This installs `.secrets/platform-root-ca.crt` into each host's trust store, and Alloy starts pushing telemetry.
3. Set `keycloak_issuer_url` in tfvars and run `terraform apply` again. This creates the EKS OIDC provider for kubectl.

## Day-2 operations

| Task | How |
|---|---|
| Onboard an engineer | `ipa user-add`, then `ipa group-add-member vpn-users --users=alice` (plus other groups). They can use the VPN immediately and get Keycloak access within 15 minutes, at the next changed-users sync. |
| Offboard | `ipa user-disable alice`. VPN, SSH and new Keycloak logins fail at once. Existing Keycloak sessions last up to 30 minutes idle, and OpenVPN tokens last up to 8 hours. To cut those immediately, also run `kill` on the OpenVPN management interface or restart the service. |
| Rotate the RADIUS shared secret | Change `vault_radius_client_secret`, then run `ansible-playbook site.yml --tags all -l vpn_gateways`. Both sides change in the same run. |
| Rotate an LDAP sysaccount password | Update the Ansible Vault value and run the `freeipa_server` role (the LDIF only runs on create, so first run `ldappasswd` manually). Then update the `keycloak-ldap-bind` secret and restart Keycloak. |
| Rotate Vault's DB root credential | `vault write -f database/rotate-root/app-db` |
| Add an allowed VPN destination | Add an entry to `openvpn_allowed_destinations` and run Ansible. |
| Add a new service | Create a Deployment, a NetworkPolicy (ingress and egress), a Vault role and policy, and a ServiceMonitor. Without the policy, its traffic is dropped. |

## Alerts

### radius-auth-failures
`RadiusAuthFailureSpike`: more than 20 failures in 5 minutes.
1. In Grafana Explore, run `{job="freeradius"} |= "Login incorrect"` and group by username.
2. If one user has many failures, they mistyped their password or their OTP clock has drifted. If many users have a few failures each, someone is password spraying. Block the source IPs at the edge firewall and confirm FreeIPA lockout policy (`ipa pwpolicy-show`).

### vpn-logins-all-failing
`RadiusNoSuccessfulLogins`: the shared path is broken. Check in this order:
1. `systemctl status radiusd` and `radiusd -X` (stop the service first) to see the error.
2. LDAPS from the gateway: `openssl s_client -connect idm1:636 -CAfile /etc/ipa/ca.crt`.
3. The sysaccount bind: `ldapwhoami -H ldaps://idm1 -D uid=freeradius,cn=sysaccounts,cn=etc,dc=... -W`.
4. SELinux: `ausearch -m AVC -c radiusd -ts recent`.

### selinux-denials
`SELinuxDenials`:
1. `ausearch -m AVC -c <comm> -ts recent | audit2why`
2. A boolean may cover it (`audit2why` says so). Set it with `ansible.posix.seboolean` in the role, not by hand.
3. A file may have the wrong context. Run `restorecon -Rv <path>` and fix the role so the next run doesn't break it again.
4. Do not set the domain to permissive and do not run `setenforce 0`. A custom module (`audit2allow -M`) needs a security review.

### vault-sealed
`VaultSealed`: with KMS auto-unseal, this means Vault can't reach KMS.
1. `kubectl -n vault logs vault-0 | grep -i seal`
2. Check IRSA: `kubectl -n vault get sa vault -o yaml` (role annotation) and the IAM role's trust policy.
3. Check that the KMS VPC endpoint and the NetworkPolicy egress to 10.0.0.0/8:443 are in place.
4. Check that nobody disabled the key or scheduled its deletion (CloudTrail).

### orders-slo-burn
`OrdersErrorBudgetBurnFast`:
1. Open the dashboard and look at the request rate by status. Find out whether the 5xx come from orders or are 502/503 errors caused by inventory or the DB.
2. 503 "inventory unavailable" means a NetworkPolicy changed or inventory pods are down.
3. 500s with DB errors point to Vault Agent renewal. Run `kubectl -n apps logs deploy/orders -c vault-agent` and check the `database/creds/orders` lease.
4. If a rollout is the cause, run `kubectl -n apps rollout undo deploy/orders`.

## Break-glass

If Keycloak or FreeIPA is down, SSO stops working. EKS still accepts the IAM principal that created the cluster (`enable_cluster_creator_admin_permissions`). Vault can be unlocked with the recovery keys from the break-glass store. On-prem hosts still have the local `admin` group, and sssd caches credentials for 1 day.
