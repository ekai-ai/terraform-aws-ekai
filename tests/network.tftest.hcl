# The client's own VPC (var.network). Run from the repo root:
# terraform init && terraform test
#
# The first runs check the variable's validations against the root module.
# The rest plan modules/bootstrap's network part (targeted: its ACM validation
# records can't be planned against a mock) and modules/existing_vpc, for the
# checks that need the VPC's and subnets' attributes.

mock_provider "aws" {
  mock_data "aws_availability_zones" {
    defaults = {
      names = ["us-east-1a", "us-east-1b", "us-east-1c"]
    }
  }
  mock_data "aws_caller_identity" {
    defaults = {
      account_id = "111111111111"
      arn        = "arn:aws:iam::111111111111:user/ekai-terraform-test"
    }
  }
}

mock_provider "kubernetes" {}
mock_provider "helm" {}
mock_provider "kubectl" {}
mock_provider "tls" {}
mock_provider "time" {}
mock_provider "random" {}

override_module {
  target = module.bootstrap
  outputs = {
    route53_zone_id      = "Z0123456789TESTZONE"
    route53_zone_name    = "ekai.example.com"
    route53_name_servers = ["ns-1.awsdns-01.org"]
    ssl_certificate_arn  = "arn:aws:acm:us-east-1:111111111111:certificate/00000000-0000-0000-0000-000000000000"
    vpc_id               = "vpc-0123456789abcdef0"
    vpc_cidr             = "10.20.0.0/16"
    public_subnet_ids    = ["subnet-0000000000000000a", "subnet-0000000000000000b"]
    private_subnet_ids   = ["subnet-0000000000000000d", "subnet-0000000000000000e"]
    workload_cidrs       = ["10.20.0.0/22", "10.20.4.0/22"]
  }
}

# A good client VPC for modules/existing_vpc: 2 AZs, a /22 private subnet in
# each, DNS on, c5.2xlarge nodes. Each run below that plans that module
# overrides one of these to break one thing.
override_data {
  target = data.aws_vpc.this
  values = { id = "vpc-0123456789abcdef0", cidr_block = "10.20.0.0/16", enable_dns_support = true, enable_dns_hostnames = true }
}

override_data {
  target = data.aws_subnet.private[0]
  values = { id = "subnet-0000000000000000d", vpc_id = "vpc-0123456789abcdef0", availability_zone = "us-east-1a", cidr_block = "10.20.0.0/22", available_ip_address_count = 1019 }
}

override_data {
  target = data.aws_subnet.private[1]
  values = { id = "subnet-0000000000000000e", vpc_id = "vpc-0123456789abcdef0", availability_zone = "us-east-1b", cidr_block = "10.20.4.0/22", available_ip_address_count = 1019 }
}

override_data {
  target = data.aws_subnet.public[0]
  values = { id = "subnet-0000000000000000a", vpc_id = "vpc-0123456789abcdef0", availability_zone = "us-east-1a", cidr_block = "10.20.100.0/24", available_ip_address_count = 250 }
}

override_data {
  target = data.aws_subnet.public[1]
  values = { id = "subnet-0000000000000000b", vpc_id = "vpc-0123456789abcdef0", availability_zone = "us-east-1b", cidr_block = "10.20.101.0/24", available_ip_address_count = 250 }
}

override_data {
  target = data.aws_ec2_instance_type.node
  values = { maximum_network_interfaces = 4, maximum_ipv4_addresses_per_interface = 15 }
}

variables {
  region                  = "us-east-1"
  env                     = "test"
  vpc_cidr                = "172.16.0.0/20"
  public_subnet_cidrs     = ["172.16.4.0/26", "172.16.8.0/26", "172.16.0.0/26"]
  private_subnet_cidrs    = ["172.16.12.0/26", "172.16.14.0/26", "172.16.15.0/26"]
  node_min_size           = 4
  mode_max_size           = 6
  node_instance           = "c5.2xlarge"
  allocated_storage       = 40
  backup_retention_period = 7
  db_instance_class       = "db.t3.medium"
  multi_az                = true
  engine_version          = "15.19"
  dns_zone                = "ekai.example.com"
  cicd_provider           = "none"
}

# ── var.network's validations ────────────────────────────────────────────────

run "client_vpc_accepted" {
  command = plan

  variables {
    network = {
      vpc_id             = "vpc-0123456789abcdef0"
      private_subnet_ids = ["subnet-0000000000000000d", "subnet-0000000000000000e"]
      public_subnet_ids  = ["subnet-0000000000000000a", "subnet-0000000000000000b"]
    }
  }

  assert {
    condition     = module.cluster.private_subnet_ids == tolist(["subnet-0000000000000000d", "subnet-0000000000000000e"])
    error_message = "The cluster should get the private subnets bootstrap passes on."
  }
}

run "client_vpc_needs_no_cidrs" {
  command = plan

  variables {
    vpc_cidr             = null
    public_subnet_cidrs  = []
    private_subnet_cidrs = []
    network = {
      vpc_id             = "vpc-0123456789abcdef0"
      private_subnet_ids = ["subnet-0000000000000000d", "subnet-0000000000000000e"]
      public_subnet_ids  = ["subnet-0000000000000000a", "subnet-0000000000000000b"]
    }
  }
}

run "own_vpc_needs_vpc_cidr" {
  command = plan

  variables {
    vpc_cidr = null
  }

  expect_failures = [var.vpc_cidr]
}

run "own_vpc_needs_subnet_cidrs" {
  command = plan

  variables {
    public_subnet_cidrs  = []
    private_subnet_cidrs = []
  }

  expect_failures = [var.private_subnet_cidrs]
}

run "vpc_needs_subnets" {
  command = plan

  variables {
    network = { vpc_id = "vpc-0123456789abcdef0" }
  }

  expect_failures = [var.network]
}

run "subnets_need_a_vpc" {
  command = plan

  variables {
    network = {
      private_subnet_ids = ["subnet-0000000000000000d", "subnet-0000000000000000e"]
      public_subnet_ids  = ["subnet-0000000000000000a", "subnet-0000000000000000b"]
    }
  }

  expect_failures = [var.network]
}

run "vpc_id_must_be_a_vpc_id" {
  command = plan

  variables {
    network = {
      vpc_id             = "corp-vpc"
      private_subnet_ids = ["subnet-0000000000000000d", "subnet-0000000000000000e"]
      public_subnet_ids  = ["subnet-0000000000000000a", "subnet-0000000000000000b"]
    }
  }

  expect_failures = [var.network]
}

run "subnet_ids_must_be_subnet_ids" {
  command = plan

  variables {
    network = {
      vpc_id             = "vpc-0123456789abcdef0"
      private_subnet_ids = ["subnet-0000000000000000d", "10.20.4.0/22"]
      public_subnet_ids  = ["subnet-0000000000000000a", "subnet-0000000000000000b"]
    }
  }

  expect_failures = [var.network]
}

run "at_least_two_subnets_each" {
  command = plan

  variables {
    network = {
      vpc_id             = "vpc-0123456789abcdef0"
      private_subnet_ids = ["subnet-0000000000000000d"]
      public_subnet_ids  = ["subnet-0000000000000000a"]
    }
  }

  expect_failures = [var.network]
}

# More public subnets than private ones is fine: what matters is a public
# subnet in each private subnet's AZ, which modules/existing_vpc checks.
run "more_public_than_private_subnets" {
  command = plan

  variables {
    network = {
      vpc_id             = "vpc-0123456789abcdef0"
      private_subnet_ids = ["subnet-0000000000000000d", "subnet-0000000000000000e"]
      public_subnet_ids  = ["subnet-0000000000000000a", "subnet-0000000000000000b", "subnet-0000000000000000c"]
    }
  }

  assert {
    condition     = length(var.network.public_subnet_ids) == 3
    error_message = "Three public subnets with two private ones should be accepted."
  }
}

run "subnet_listed_twice" {
  command = plan

  variables {
    network = {
      vpc_id             = "vpc-0123456789abcdef0"
      private_subnet_ids = ["subnet-0000000000000000d", "subnet-0000000000000000e"]
      public_subnet_ids  = ["subnet-0000000000000000d", "subnet-0000000000000000b"]
    }
  }

  expect_failures = [var.network]
}

# ── modules/bootstrap: which VPC ─────────────────────────────────────────────

run "bootstrap_creates_vpc_by_default" {
  command = plan

  module {
    source = "./modules/bootstrap"
  }

  plan_options {
    target = [module.vpc, module.existing_vpc]
  }

  variables {
    eks_cluster_name = "ekai-eks"
    node_max_size    = 6
    rds_multi_az     = true
  }

  assert {
    condition     = length(module.vpc) == 1 && length(module.existing_vpc) == 0
    error_message = "Without network.vpc_id bootstrap should create the VPC, as before."
  }

  assert {
    condition     = length(module.vpc[0].private_subnet_ids) == 3 && length(module.vpc[0].public_subnet_ids) == 3
    error_message = "The created VPC should get a subnet per CIDR."
  }
}

run "bootstrap_client_vpc_creates_nothing" {
  command = plan

  module {
    source = "./modules/bootstrap"
  }

  plan_options {
    target = [module.vpc, module.existing_vpc]
  }

  variables {
    eks_cluster_name = "ekai-eks"
    node_max_size    = 6
    rds_multi_az     = true
    network = {
      vpc_id             = "vpc-0123456789abcdef0"
      private_subnet_ids = ["subnet-0000000000000000d", "subnet-0000000000000000e"]
      public_subnet_ids  = ["subnet-0000000000000000a", "subnet-0000000000000000b"]
    }
  }

  override_data {
    target = module.existing_vpc[0].data.aws_vpc.this
    values = {
      id                   = "vpc-0123456789abcdef0"
      cidr_block           = "10.20.0.0/16"
      enable_dns_support   = true
      enable_dns_hostnames = true
    }
  }

  override_data {
    target = module.existing_vpc[0].data.aws_subnet.private[0]
    values = { id = "subnet-0000000000000000d", vpc_id = "vpc-0123456789abcdef0", availability_zone = "us-east-1a", cidr_block = "10.20.0.0/22", available_ip_address_count = 1000 }
  }

  override_data {
    target = module.existing_vpc[0].data.aws_subnet.private[1]
    values = { id = "subnet-0000000000000000e", vpc_id = "vpc-0123456789abcdef0", availability_zone = "us-east-1b", cidr_block = "10.20.4.0/22", available_ip_address_count = 1000 }
  }

  override_data {
    target = module.existing_vpc[0].data.aws_subnet.public[0]
    values = { id = "subnet-0000000000000000a", vpc_id = "vpc-0123456789abcdef0", availability_zone = "us-east-1a", cidr_block = "10.20.100.0/24", available_ip_address_count = 250 }
  }

  override_data {
    target = module.existing_vpc[0].data.aws_subnet.public[1]
    values = { id = "subnet-0000000000000000b", vpc_id = "vpc-0123456789abcdef0", availability_zone = "us-east-1b", cidr_block = "10.20.101.0/24", available_ip_address_count = 250 }
  }

  override_data {
    target = module.existing_vpc[0].data.aws_ec2_instance_type.node
    values = { maximum_network_interfaces = 4, maximum_ipv4_addresses_per_interface = 15 }
  }

  assert {
    condition     = length(module.vpc) == 0 && length(module.existing_vpc) == 1
    error_message = "With network.vpc_id bootstrap should create no VPC."
  }

  assert {
    condition = (
      local.vpc_id == "vpc-0123456789abcdef0"
      && local.private_subnet_ids == tolist(["subnet-0000000000000000d", "subnet-0000000000000000e"])
      && local.public_subnet_ids == tolist(["subnet-0000000000000000a", "subnet-0000000000000000b"])
    )
    error_message = "The client's VPC and subnets should be passed on as given."
  }

  assert {
    condition     = local.workload_cidrs == tolist(["10.20.0.0/22", "10.20.4.0/22"])
    error_message = "RDS and EFS should accept connections from the private subnets only, not the whole client VPC."
  }
}

# ── modules/existing_vpc: the checks against the real VPC ────────────────────
# Each run breaks one thing in the good VPC mocked above.

run "existing_vpc_good" {
  command = plan

  module {
    source = "./modules/existing_vpc"
  }

  variables {
    vpc_id             = "vpc-0123456789abcdef0"
    private_subnet_ids = ["subnet-0000000000000000d", "subnet-0000000000000000e"]
    public_subnet_ids  = ["subnet-0000000000000000a", "subnet-0000000000000000b"]
    node_instance      = "c5.2xlarge"
    max_nodes          = 6
    multi_az           = true
  }

  assert {
    # 9 nodes (6 + half) x 60, + 2 RDS + 2 EFS + 4 EKS
    condition     = local.ips_needed == 548
    error_message = "Expected 548 addresses for 6 c5.2xlarge nodes with Multi-AZ RDS, got ${local.ips_needed}."
  }

  assert {
    condition     = output.vpc_cidr == "10.20.0.0/16" && output.private_subnet_cidrs == ["10.20.0.0/22", "10.20.4.0/22"]
    error_message = "The VPC's and private subnets' CIDRs should come from the lookups."
  }
}

run "existing_vpc_subnet_in_another_vpc" {
  command = plan

  module {
    source = "./modules/existing_vpc"
  }

  variables {
    vpc_id             = "vpc-0123456789abcdef0"
    private_subnet_ids = ["subnet-0000000000000000d", "subnet-0000000000000000e"]
    public_subnet_ids  = ["subnet-0000000000000000a", "subnet-0000000000000000b"]
    node_instance      = "c5.2xlarge"
    max_nodes          = 6
    multi_az           = true
  }

  override_data {
    target = data.aws_subnet.private[1]
    values = { id = "subnet-0000000000000000e", vpc_id = "vpc-0fedcba9876543210", availability_zone = "us-east-1b", cidr_block = "10.30.4.0/22", available_ip_address_count = 1019 }
  }

  expect_failures = [data.aws_subnet.private]
}

run "existing_vpc_public_subnet_in_another_vpc" {
  command = plan

  module {
    source = "./modules/existing_vpc"
  }

  variables {
    vpc_id             = "vpc-0123456789abcdef0"
    private_subnet_ids = ["subnet-0000000000000000d", "subnet-0000000000000000e"]
    public_subnet_ids  = ["subnet-0000000000000000a", "subnet-0000000000000000b"]
    node_instance      = "c5.2xlarge"
    max_nodes          = 6
    multi_az           = true
  }

  override_data {
    target = data.aws_subnet.public[0]
    values = { id = "subnet-0000000000000000a", vpc_id = "vpc-0fedcba9876543210", availability_zone = "us-east-1a", cidr_block = "10.30.100.0/24", available_ip_address_count = 250 }
  }

  expect_failures = [data.aws_subnet.public]
}

run "existing_vpc_private_subnets_share_an_az" {
  command = plan

  module {
    source = "./modules/existing_vpc"
  }

  variables {
    vpc_id             = "vpc-0123456789abcdef0"
    private_subnet_ids = ["subnet-0000000000000000d", "subnet-0000000000000000e"]
    public_subnet_ids  = ["subnet-0000000000000000a", "subnet-0000000000000000b"]
    node_instance      = "c5.2xlarge"
    max_nodes          = 6
    multi_az           = true
  }

  override_data {
    target = data.aws_subnet.private[1]
    values = { id = "subnet-0000000000000000e", vpc_id = "vpc-0123456789abcdef0", availability_zone = "us-east-1a", cidr_block = "10.20.4.0/22", available_ip_address_count = 1019 }
  }

  expect_failures = [output.private_subnet_ids]
}

run "existing_vpc_az_without_a_public_subnet" {
  command = plan

  module {
    source = "./modules/existing_vpc"
  }

  variables {
    vpc_id             = "vpc-0123456789abcdef0"
    private_subnet_ids = ["subnet-0000000000000000d", "subnet-0000000000000000e"]
    public_subnet_ids  = ["subnet-0000000000000000a", "subnet-0000000000000000b"]
    node_instance      = "c5.2xlarge"
    max_nodes          = 6
    multi_az           = true
  }

  override_data {
    target = data.aws_subnet.public[1]
    values = { id = "subnet-0000000000000000b", vpc_id = "vpc-0123456789abcdef0", availability_zone = "us-east-1c", cidr_block = "10.20.101.0/24", available_ip_address_count = 250 }
  }

  expect_failures = [output.public_subnet_ids]
}

run "existing_vpc_dns_hostnames_off" {
  command = plan

  module {
    source = "./modules/existing_vpc"
  }

  variables {
    vpc_id             = "vpc-0123456789abcdef0"
    private_subnet_ids = ["subnet-0000000000000000d", "subnet-0000000000000000e"]
    public_subnet_ids  = ["subnet-0000000000000000a", "subnet-0000000000000000b"]
    node_instance      = "c5.2xlarge"
    max_nodes          = 6
    multi_az           = true
  }

  override_data {
    target = data.aws_vpc.this
    values = { id = "vpc-0123456789abcdef0", cidr_block = "10.20.0.0/16", enable_dns_support = true, enable_dns_hostnames = false }
  }

  expect_failures = [data.aws_vpc.this]
}

run "existing_vpc_too_few_addresses" {
  command = plan

  module {
    source = "./modules/existing_vpc"
  }

  # Two /24s: 502 free, 548 needed. A check, so a warning: the plan still
  # succeeds.
  variables {
    vpc_id             = "vpc-0123456789abcdef0"
    private_subnet_ids = ["subnet-0000000000000000d", "subnet-0000000000000000e"]
    public_subnet_ids  = ["subnet-0000000000000000a", "subnet-0000000000000000b"]
    node_instance      = "c5.2xlarge"
    max_nodes          = 6
    multi_az           = true
  }

  override_data {
    target = data.aws_subnet.private[0]
    values = { id = "subnet-0000000000000000d", vpc_id = "vpc-0123456789abcdef0", availability_zone = "us-east-1a", cidr_block = "10.20.0.0/24", available_ip_address_count = 251 }
  }

  override_data {
    target = data.aws_subnet.private[1]
    values = { id = "subnet-0000000000000000e", vpc_id = "vpc-0123456789abcdef0", availability_zone = "us-east-1b", cidr_block = "10.20.1.0/24", available_ip_address_count = 251 }
  }

  expect_failures = [check.free_addresses]
}

run "existing_vpc_fewer_nodes_fit" {
  command = plan

  module {
    source = "./modules/existing_vpc"
  }

  # The same two /24s with mode_max_size 5: 8 x 60 + 8 = 488 needed.
  variables {
    vpc_id             = "vpc-0123456789abcdef0"
    private_subnet_ids = ["subnet-0000000000000000d", "subnet-0000000000000000e"]
    public_subnet_ids  = ["subnet-0000000000000000a", "subnet-0000000000000000b"]
    node_instance      = "c5.2xlarge"
    max_nodes          = 5
    multi_az           = true
  }

  override_data {
    target = data.aws_subnet.private[0]
    values = { id = "subnet-0000000000000000d", vpc_id = "vpc-0123456789abcdef0", availability_zone = "us-east-1a", cidr_block = "10.20.0.0/24", available_ip_address_count = 251 }
  }

  override_data {
    target = data.aws_subnet.private[1]
    values = { id = "subnet-0000000000000000e", vpc_id = "vpc-0123456789abcdef0", availability_zone = "us-east-1b", cidr_block = "10.20.1.0/24", available_ip_address_count = 251 }
  }

  assert {
    condition     = local.ips_needed == 488
    error_message = "Expected 488 addresses for 5 c5.2xlarge nodes, got ${local.ips_needed}."
  }
}
