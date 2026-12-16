output "vpc_id" {
  description = "VPC ID"
  value       = data.aws_vpc.this.id
}

output "vpc_cidr" {
  description = "The VPC's primary CIDR block"
  value       = data.aws_vpc.this.cidr_block
}

output "public_subnet_ids" {
  description = "Public subnet IDs, as given"
  value       = var.public_subnet_ids

  precondition {
    condition     = length(setsubtract(local.private_azs, local.public_azs)) == 0
    error_message = "Every AZ with a private subnet needs a public subnet too, or the ALBs can't reach the nodes there. Private subnets are in ${join(", ", local.private_azs)}; public ones in ${join(", ", local.public_azs)}."
  }
}

output "private_subnet_ids" {
  description = "Private subnet IDs, as given"
  value       = var.private_subnet_ids

  precondition {
    condition     = length(distinct(local.private_azs)) == length(local.private_azs)
    error_message = "network.private_subnet_ids needs one subnet per AZ (EFS allows one mount target per AZ). They're in ${join(", ", local.private_azs)}."
  }
}

output "private_subnet_cidrs" {
  description = "The private subnets' CIDR blocks -- what RDS and EFS accept connections from"
  value       = data.aws_subnet.private[*].cidr_block
}
