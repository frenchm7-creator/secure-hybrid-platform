variable "project" {
  type    = string
  default = "shp"
}

variable "environment" {
  type    = string
  default = "dev"
}

variable "region" {
  type    = string
  default = "us-east-1"
}

variable "azs" {
  type    = list(string)
  default = ["us-east-1a", "us-east-1b", "us-east-1c"]
}

variable "vpc_cidr" {
  type    = string
  default = "10.20.0.0/16"
}

variable "onprem_public_ip" {
  description = "Public IP of the on-prem IPsec gateway (libreswan)."
  type        = string
}

variable "onprem_cidrs" {
  description = "On-prem LAN and OpenVPN client pool."
  type        = list(string)
  default     = ["10.10.0.0/16", "10.8.0.0/24"]

  validation {
    condition     = alltrue([for c in var.onprem_cidrs : can(cidrhost(c, 0))])
    error_message = "Every onprem_cidrs entry must be a valid CIDR."
  }
}

variable "kubernetes_version" {
  type    = string
  default = "1.34"
}

variable "node_instance_types" {
  type    = list(string)
  default = ["m6i.large"]
}

variable "keycloak_issuer_url" {
  description = "Set after Keycloak is published, e.g. https://sso.platform.example.com/realms/platform"
  type        = string
  default     = ""
}
