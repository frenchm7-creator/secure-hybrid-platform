variable "name" {
  type = string
}

variable "vpc_id" {
  type = string
}

variable "route_table_ids" {
  description = "Private route tables that should learn on-prem routes."
  type        = list(string)
}

variable "onprem_public_ip" {
  description = "Public IP of the on-prem libreswan gateway."
  type        = string
}

variable "onprem_cidrs" {
  description = "On-prem networks reachable through the tunnel (LAN + OpenVPN client pool)."
  type        = list(string)
}

variable "onprem_bgp_asn" {
  description = "ASN for the customer gateway (required by AWS even with static routing)."
  type        = number
  default     = 65010
}

variable "amazon_side_asn" {
  type    = number
  default = 64512
}

variable "log_retention_days" {
  type    = number
  default = 90
}

variable "tags" {
  type    = map(string)
  default = {}
}
