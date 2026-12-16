# The repo root module planned with env/customer.tfvars against mocked
# providers: no AWS credentials, nothing created.
#
# Run from the repo root: terraform init -backend=false && terraform test
# Init first even though nothing is downloaded: without it, terraform test can
# fail with a misleading "Provider type mismatch" for alekc/kubectl, or for any
# helper a test loads with module { source = ... }.

mock_provider "aws" {
  # modules/vpc places subnets with names[count.index % length(names)]; the
  # mock's default empty list would divide by zero.
  mock_data "aws_availability_zones" {
    defaults = {
      names = ["us-east-1a", "us-east-1b", "us-east-1c"]
    }
  }
  # ARNs and IDs built from the account ID have to look like the real thing.
  mock_data "aws_caller_identity" {
    defaults = {
      account_id = "111111111111"
      arn        = "arn:aws:iam::111111111111:user/ekai-terraform-test"
    }
  }
}
# The bootstrap module replaced by its outputs: its validation records'
# for_each needs domain_validation_options, which a mock only knows after
# apply. The VPC is planned on its own in the vpc run below.
override_module {
  target = module.bootstrap
  outputs = {
    route53_zone_id      = "Z0123456789TESTZONE"
    route53_zone_name    = "ekai.example.com"
    route53_name_servers = ["ns-1.awsdns-01.org"]
    ssl_certificate_arn  = "arn:aws:acm:us-east-1:111111111111:certificate/00000000-0000-0000-0000-000000000000"
    vpc_id               = "vpc-0123456789abcdef0"
    vpc_cidr             = "172.16.0.0/20"
    public_subnet_ids    = ["subnet-0000000000000000a", "subnet-0000000000000000b", "subnet-0000000000000000c"]
    private_subnet_ids   = ["subnet-0000000000000000d", "subnet-0000000000000000e", "subnet-0000000000000000f"]
  }
}

mock_provider "kubernetes" {}
mock_provider "helm" {}
mock_provider "kubectl" {}
mock_provider "tls" {}
mock_provider "time" {}
mock_provider "random" {}

# env/customer.tfvars, with a real-looking domain in place of REPLACE_ME.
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
  rds_storage_type        = "gp2"
  dns_zone                = "ekai.example.com"
  manage_dns_zone         = true
  argocd_namespace        = "argocd"
  enable_redis            = true
  enable_neo4j            = true
  cicd_provider           = "none"
}

run "defaults_plan" {
  command = plan

  assert {
    condition     = output.region == "us-east-1"
    error_message = "region didn't pass through."
  }

  assert {
    condition     = output.argocd_url == "https://argocd.ekai.example.com"
    error_message = "ArgoCD's hostname should default to argocd.<dns_zone>."
  }

  assert {
    condition     = output.eks_cluster_name == "ekai-eks-saas-test"
    error_message = "the cluster name should be <eks_cluster_name>-saas-<env>."
  }
}

# modules/vpc on its own, with the same settings: a subnet per CIDR, spread
# over the region's zones.
run "vpc_plan" {
  command = plan

  module {
    source = "./modules/vpc"
  }

  variables {
    eks_cluster_name = "ekai-eks-saas-test"
  }

  assert {
    condition     = length(aws_subnet.public_subnets) == 3 && length(aws_subnet.private_subnets) == 3
    error_message = "expected one subnet per CIDR in public_subnet_cidrs and private_subnet_cidrs."
  }
}
