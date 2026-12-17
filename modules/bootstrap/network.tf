# ──────────────────────────────────────────────────────────────────────────────
# The network: a VPC created here (modules/vpc, the default), or the
# client's own (network.vpc_id), read and checked by modules/existing_vpc
# and never changed. The outputs are the same either way.
# ──────────────────────────────────────────────────────────────────────────────

variable "network" {
  description = "The client's own VPC and subnets (see the root variables.tf). vpc_id = null creates a VPC from vpc_cidr and the subnet CIDRs."
  type = object({
    vpc_id             = optional(string)
    private_subnet_ids = optional(list(string), [])
    public_subnet_ids  = optional(list(string), [])
  })
  default  = {}
  nullable = false
}

variable "node_instance" {
  description = "Worker node instance type -- with network.vpc_id, for the private subnets' free-address check"
  type        = string
}

variable "node_max_size" {
  description = "The node group's maximum size -- with network.vpc_id, for the private subnets' free-address check"
  type        = number
}

variable "rds_multi_az" {
  description = "Whether RDS is Multi-AZ -- with network.vpc_id, for the private subnets' free-address check"
  type        = bool
}

locals {
  client_vpc = var.network.vpc_id != null
}

# Installs from before network.vpc_id have module.vpc without count. Without
# this, adding count would destroy and recreate the VPC, and with it the
# cluster and the database.
moved {
  from = module.vpc
  to   = module.vpc[0]
}

module "existing_vpc" {
  count  = local.client_vpc ? 1 : 0
  source = "../existing_vpc"

  vpc_id             = var.network.vpc_id
  private_subnet_ids = var.network.private_subnet_ids
  public_subnet_ids  = var.network.public_subnet_ids
  node_instance      = var.node_instance
  max_nodes          = var.node_max_size
  multi_az           = var.rds_multi_az
}

locals {
  vpc_id             = local.client_vpc ? module.existing_vpc[0].vpc_id : module.vpc[0].vpc_id
  vpc_cidr           = local.client_vpc ? module.existing_vpc[0].vpc_cidr : module.vpc[0].vpc_cidr
  public_subnet_ids  = local.client_vpc ? module.existing_vpc[0].public_subnet_ids : module.vpc[0].public_subnet_ids
  private_subnet_ids = local.client_vpc ? module.existing_vpc[0].private_subnet_ids : module.vpc[0].private_subnet_ids

  # Where RDS (5432) and EFS (2049) accept connections from. The VPC this
  # repo creates holds nothing else, so its whole CIDR. A client's VPC can be
  # large and shared, so only the private subnets the nodes are in.
  workload_cidrs = local.client_vpc ? module.existing_vpc[0].private_subnet_cidrs : [module.vpc[0].vpc_cidr]
}

output "workload_cidrs" {
  value       = local.workload_cidrs
  description = "CIDRs RDS and EFS accept connections from: the VPC's CIDR when it's created here, the private subnets' CIDRs with network.vpc_id."
}
