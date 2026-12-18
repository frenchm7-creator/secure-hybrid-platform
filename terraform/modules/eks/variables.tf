variable "name" {
  type = string
}

variable "kubernetes_version" {
  description = "EKS Kubernetes version. Keep within AWS standard support."
  type        = string
}

variable "vpc_id" {
  type = string
}

variable "private_subnet_ids" {
  type = list(string)
}

variable "onprem_cidrs" {
  description = "On-prem networks allowed to reach the private API endpoint."
  type        = list(string)
}

variable "node_instance_types" {
  type    = list(string)
  default = ["m6i.large"]
}

variable "node_min_size" {
  type    = number
  default = 2
}

variable "node_max_size" {
  type    = number
  default = 5
}

variable "node_desired_size" {
  type    = number
  default = 3
}

variable "oidc_issuer_url" {
  description = "Keycloak realm issuer URL. Empty string skips OIDC provider (first apply)."
  type        = string
  default     = ""
}

variable "oidc_client_id" {
  type    = string
  default = "kubernetes"
}

variable "tags" {
  type    = map(string)
  default = {}
}
