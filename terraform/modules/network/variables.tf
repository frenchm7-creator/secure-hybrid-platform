variable "name" {
  description = "Name prefix for all network resources."
  type        = string
}

variable "vpc_cidr" {
  description = "CIDR for the cloud VPC. Must not overlap any on-prem range."
  type        = string
}

variable "azs" {
  description = "Availability zones to spread subnets across."
  type        = list(string)
}

variable "single_nat_gateway" {
  description = "Use one NAT gateway (cheaper, dev) instead of one per AZ (prod)."
  type        = bool
  default     = true
}

variable "flow_log_retention_days" {
  description = "CloudWatch retention for VPC flow logs."
  type        = number
  default     = 90
}

variable "interface_endpoints" {
  description = "AWS services reached through private interface endpoints."
  type        = list(string)
  default     = ["kms", "sts", "ecr.api", "ecr.dkr", "logs", "ec2"]
}

variable "tags" {
  description = "Tags applied to every resource."
  type        = map(string)
  default     = {}
}
