# ──────────────────────────────────────────────────────────────────────────────
# The client's own VPC (network.vpc_id), read and checked at plan time, never
# changed or tagged. Same outputs as modules/vpc.
#
# The lookup only searches this region, so a VPC elsewhere is "not found".
# One private subnet per AZ: EFS allows one mount target per AZ. A public
# subnet in each of those AZs: the ALBs only reach nodes in AZs they're in.
# ──────────────────────────────────────────────────────────────────────────────

data "aws_vpc" "this" {
  id = var.vpc_id

  lifecycle {
    postcondition {
      condition     = self.enable_dns_support && self.enable_dns_hostnames
      error_message = "VPC ${var.vpc_id} needs both DNS resolution and DNS hostnames turned on (VPC > Actions > Edit VPC settings). EKS nodes can't join the cluster without them."
    }
  }
}

data "aws_subnet" "private" {
  count = length(var.private_subnet_ids)
  id    = var.private_subnet_ids[count.index]

  lifecycle {
    postcondition {
      condition     = self.vpc_id == var.vpc_id
      error_message = "Private subnet ${self.id} is in ${self.vpc_id}, not in network.vpc_id (${var.vpc_id})."
    }
  }
}

data "aws_subnet" "public" {
  count = length(var.public_subnet_ids)
  id    = var.public_subnet_ids[count.index]

  lifecycle {
    postcondition {
      condition     = self.vpc_id == var.vpc_id
      error_message = "Public subnet ${self.id} is in ${self.vpc_id}, not in network.vpc_id (${var.vpc_id})."
    }
  }
}

# For the node's ENI and address limits.
data "aws_ec2_instance_type" "node" {
  instance_type = var.node_instance
}

locals {
  private_azs = data.aws_subnet.private[*].availability_zone
  public_azs  = data.aws_subnet.public[*].availability_zone

  # How many private addresses this install can take up at its largest. The
  # default VPC CNI gives pods addresses from the node's subnet and can fill
  # every ENI the instance type allows, so a node can hold up to
  # ENIs x addresses-per-ENI (60 for a c5.2xlarge). Nodes: the node group's
  # maximum plus half again, for the extra nodes a node group upgrade starts
  # before it drains the old ones. Then the rest: RDS (a second ENI for the
  # Multi-AZ standby), one EFS mount target per subnet, and up to 4 ENIs the
  # EKS control plane places in the subnets.
  ips_per_node = data.aws_ec2_instance_type.node.maximum_network_interfaces * data.aws_ec2_instance_type.node.maximum_ipv4_addresses_per_interface
  max_nodes    = ceil(var.max_nodes * 1.5)
  ips_needed   = local.max_nodes * local.ips_per_node + (var.multi_az ? 2 : 1) + length(var.private_subnet_ids) + 4
  ips_free     = sum(data.aws_subnet.private[*].available_ip_address_count)
}

# A warning, not an error: once installed, the free count already leaves out
# the addresses this install holds, so it would wrongly block a re-apply.
check "free_addresses" {
  assert {
    condition     = local.ips_free >= local.ips_needed
    error_message = "The private subnets have ${local.ips_free} free addresses; this install can use up to ${local.ips_needed} (${local.max_nodes} nodes at ${local.ips_per_node} each for ${var.node_instance}, plus RDS, EFS and EKS). Use bigger subnets, or lower mode_max_size. On an existing install, the addresses it already holds aren't counted as free."
  }
}
