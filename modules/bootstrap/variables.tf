variable "env" {
  description = "Environment slug (e.g. client1, dev, prod). Used in tags and state key."
  type        = string
}

variable "dns_zone" {
  description = "DNS zone for this env (e.g. client1.ekai.ai). Created here when manage_dns_zone = true."
  type        = string
}

variable "manage_dns_zone" {
  description = "If true, this layer creates the Route53 hosted zone. Set false when the zone already exists — pass route53_zone_id instead."
  type        = bool
  default     = true
}

variable "route53_zone_id" {
  description = "Pre-existing Route53 zone ID. Required when manage_dns_zone = false."
  type        = string
  default     = ""
}


variable "vpc_cidr" {
  description = "CIDR block for the VPC"
  type        = string
}

variable "public_subnet_cidrs" {
  description = "CIDR blocks for public subnets"
  type        = list(string)
}

variable "private_subnet_cidrs" {
  description = "CIDR blocks for private subnets"
  type        = list(string)
}

variable "eks_cluster_name" {
  description = "Base EKS cluster name — used to tag subnets for ALB/ELB discovery"
  type        = string
}

variable "tls" {
  description = "Where the certificate comes from -- see the root module's variable of the same name."
  type = object({
    source              = optional(string, "acm")
    acm_certificate_arn = optional(string)
  })
  default  = {}
  nullable = false

  validation {
    condition     = contains(["acm", "acm_arn", "file"], var.tls.source)
    error_message = "tls.source must be \"acm\", \"acm_arn\" or \"file\"."
  }
}

variable "tls_certificate" {
  description = "tls.source = \"file\" only: the PEM certificate (alone or followed by its intermediates), its unencrypted private key, and optionally the intermediates separately."
  type = object({
    certificate_pem       = string
    private_key_pem       = string
    certificate_chain_pem = optional(string)
  })
  default   = null
  sensitive = true
}
