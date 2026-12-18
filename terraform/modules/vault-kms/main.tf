###############################################################################
# Vault auto-unseal: a dedicated, rotating KMS key that only the Vault service
# account (via IRSA) may use. No static AWS keys anywhere.
###############################################################################

data "aws_caller_identity" "current" {}

resource "aws_kms_key" "vault" {
  description             = "${var.name} Vault auto-unseal"
  enable_key_rotation     = true
  deletion_window_in_days = 30
  tags                    = var.tags
}

resource "aws_kms_alias" "vault" {
  name          = "alias/${var.name}-vault-unseal"
  target_key_id = aws_kms_key.vault.key_id
}

data "aws_iam_policy_document" "vault_kms" {
  statement {
    sid       = "VaultAutoUnseal"
    actions   = ["kms:Encrypt", "kms:Decrypt", "kms:DescribeKey"]
    resources = [aws_kms_key.vault.arn]
  }
}

resource "aws_iam_policy" "vault_kms" {
  name   = "${var.name}-vault-kms"
  policy = data.aws_iam_policy_document.vault_kms.json
  tags   = var.tags
}

module "vault_irsa" {
  source  = "terraform-aws-modules/iam/aws//modules/iam-role-for-service-accounts-eks"
  version = "~> 5.55"

  role_name = "${var.name}-vault"

  role_policy_arns = {
    kms = aws_iam_policy.vault_kms.arn
  }

  oidc_providers = {
    main = {
      provider_arn               = var.oidc_provider_arn
      namespace_service_accounts = ["vault:vault"]
    }
  }

  tags = var.tags
}
