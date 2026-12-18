variable "name" {
  type = string
}

variable "oidc_provider_arn" {
  description = "EKS IRSA OIDC provider ARN."
  type        = string
}

variable "tags" {
  type    = map(string)
  default = {}
}
