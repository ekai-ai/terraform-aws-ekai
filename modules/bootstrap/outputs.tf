output "route53_zone_id" {
  value       = local.zone_id
  description = "Route53 hosted zone ID. Copy to route53_zone_id in tfvars."
}

output "route53_zone_name" {
  value       = local.zone_name
  description = "Route53 hosted zone name."
}

output "route53_name_servers" {
  value       = local.name_servers
  description = "NS records to delegate from the parent zone. Add these to ekai.ai DNS. Empty when manage_dns_zone = false."
}

output "ssl_certificate_arn" {
  value       = local.ssl_certificate_arn
  description = "ACM certificate ARN the ALBs use: the validated ACM-issued certificate (tls.source = \"acm\"), the client's (\"acm_arn\"), or the imported one (\"file\")."
}

output "vpc_id" {
  value       = local.vpc_id
  description = "VPC ID — consumed by 02-cluster via terraform_remote_state"
}

output "vpc_cidr" {
  value       = local.vpc_cidr
  description = "VPC CIDR block"
}

output "public_subnet_ids" {
  value       = local.public_subnet_ids
  description = "Public subnet IDs"
}

output "private_subnet_ids" {
  value       = local.private_subnet_ids
  description = "Private subnet IDs"
}
