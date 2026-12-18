locals {
  name = "${var.project}-${var.environment}"
  tags = {
    Project     = var.project
    Environment = var.environment
    ManagedBy   = "terraform"
    Repository  = "secure-hybrid-platform"
  }
}

module "network" {
  source = "../../modules/network"

  name               = local.name
  vpc_cidr           = var.vpc_cidr
  azs                = var.azs
  single_nat_gateway = var.environment != "prod"
  tags               = local.tags
}

module "hybrid_vpn" {
  source = "../../modules/hybrid-vpn"

  name             = local.name
  vpc_id           = module.network.vpc_id
  route_table_ids  = module.network.private_route_table_ids
  onprem_public_ip = var.onprem_public_ip
  onprem_cidrs     = var.onprem_cidrs
  tags             = local.tags
}

module "eks" {
  source = "../../modules/eks"

  name                = local.name
  kubernetes_version  = var.kubernetes_version
  vpc_id              = module.network.vpc_id
  private_subnet_ids  = module.network.private_subnet_ids
  onprem_cidrs        = var.onprem_cidrs
  node_instance_types = var.node_instance_types
  oidc_issuer_url     = var.keycloak_issuer_url
  tags                = local.tags
}

module "vault_kms" {
  source = "../../modules/vault-kms"

  name              = local.name
  oidc_provider_arn = module.eks.oidc_provider_arn
  tags              = local.tags
}
