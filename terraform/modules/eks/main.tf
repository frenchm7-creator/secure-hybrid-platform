###############################################################################
# EKS cluster
#  - Private API endpoint only; reachable from on-prem over the IPsec tunnel.
#  - Secrets envelope-encrypted with a dedicated KMS key.
#  - VPC CNI with network policy enforcement turned on (zero-trust pod-to-pod).
#  - IMDSv2 required with hop limit 1, so pods cannot steal node credentials;
#    workloads get AWS access only through IRSA.
#  - Optional OIDC identity provider (Keycloak) so engineers authenticate to
#    kubectl with their LDAP identity and RBAC binds to LDAP groups.
###############################################################################

module "eks" {
  source  = "terraform-aws-modules/eks/aws"
  version = "~> 20.37"

  cluster_name    = var.name
  cluster_version = var.kubernetes_version

  vpc_id     = var.vpc_id
  subnet_ids = var.private_subnet_ids

  cluster_endpoint_public_access  = false
  cluster_endpoint_private_access = true

  cluster_security_group_additional_rules = {
    onprem_api = {
      description = "kubectl from on-prem / VPN clients over the IPsec tunnel"
      protocol    = "tcp"
      from_port   = 443
      to_port     = 443
      type        = "ingress"
      cidr_blocks = var.onprem_cidrs
    }
  }

  authentication_mode                      = "API"
  enable_cluster_creator_admin_permissions = true

  cluster_enabled_log_types = ["api", "audit", "authenticator"]

  create_kms_key = true
  cluster_encryption_config = {
    resources = ["secrets"]
  }

  cluster_addons = {
    coredns    = {}
    kube-proxy = {}
    vpc-cni = {
      before_compute = true
      configuration_values = jsonencode({
        enableNetworkPolicy = "true"
      })
    }
    aws-ebs-csi-driver = {
      service_account_role_arn = module.ebs_csi_irsa.iam_role_arn
    }
  }

  eks_managed_node_groups = {
    default = {
      ami_type       = "AL2023_x86_64_STANDARD"
      instance_types = var.node_instance_types
      min_size       = var.node_min_size
      max_size       = var.node_max_size
      desired_size   = var.node_desired_size

      metadata_options = {
        http_endpoint               = "enabled"
        http_tokens                 = "required"
        http_put_response_hop_limit = 1
      }

      block_device_mappings = {
        root = {
          device_name = "/dev/xvda"
          ebs = {
            volume_size = 50
            volume_type = "gp3"
            encrypted   = true
          }
        }
      }
    }
  }

  # Keycloak as OIDC provider for the Kubernetes API. AWS must be able to reach
  # the issuer's discovery document, so this is applied in a second pass once
  # Keycloak is published (see docs/runbook.md, step 6).
  cluster_identity_providers = var.oidc_issuer_url == "" ? {} : {
    keycloak = {
      identity_provider_config_name = "keycloak"
      issuer_url                    = var.oidc_issuer_url
      client_id                     = var.oidc_client_id
      username_claim                = "preferred_username"
      username_prefix               = "oidc:"
      groups_claim                  = "groups"
      groups_prefix                 = "oidc:"
    }
  }

  tags = var.tags
}

module "ebs_csi_irsa" {
  source  = "terraform-aws-modules/iam/aws//modules/iam-role-for-service-accounts-eks"
  version = "~> 5.55"

  role_name             = "${var.name}-ebs-csi"
  attach_ebs_csi_policy = true

  oidc_providers = {
    main = {
      provider_arn               = module.eks.oidc_provider_arn
      namespace_service_accounts = ["kube-system:ebs-csi-controller-sa"]
    }
  }

  tags = var.tags
}
