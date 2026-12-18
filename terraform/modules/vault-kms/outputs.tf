output "kms_key_id" {
  value = aws_kms_key.vault.key_id
}

output "kms_alias" {
  value = aws_kms_alias.vault.name
}

output "vault_role_arn" {
  description = "Annotate the vault ServiceAccount with this (eks.amazonaws.com/role-arn)."
  value       = module.vault_irsa.iam_role_arn
}
