output "vpc_id" {
  value = module.network.vpc_id
}

output "vpc_cidr" {
  value = module.network.vpc_cidr
}

output "cluster_name" {
  value = module.eks.cluster_name
}

output "cluster_endpoint" {
  value = module.eks.cluster_endpoint
}

output "vault_role_arn" {
  value = module.vault_kms.vault_role_arn
}

output "vault_kms_alias" {
  value = module.vault_kms.kms_alias
}

output "vpn_tunnel1_address" {
  value = module.hybrid_vpn.tunnel1_address
}

output "vpn_tunnel2_address" {
  value = module.hybrid_vpn.tunnel2_address
}

output "vpn_tunnel1_psk" {
  value     = module.hybrid_vpn.tunnel1_preshared_key
  sensitive = true
}

output "vpn_tunnel2_psk" {
  value     = module.hybrid_vpn.tunnel2_preshared_key
  sensitive = true
}

output "kubeconfig_command" {
  value = "aws eks update-kubeconfig --name ${module.eks.cluster_name} --region ${var.region}"
}
