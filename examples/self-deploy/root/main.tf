# ──────────────────────────────────────────────────────────────────────────────
# examples/self-deploy/root: the state-holding root config for the repo root
# module (bootstrap+cluster+platform). scripts/self-deploy.sh applies this.
#
# required_providers repeats ../../../providers.tf's versions: the true root
# decides what `terraform init` installs and locks.
# ──────────────────────────────────────────────────────────────────────────────

terraform {
  required_version = ">= 1.9"

  # Partial config: terraform init -backend-config=../../../env/backend-<env>.tfbackend
  # The bucket must exist first (scripts/init-state-backend.sh <env>).
  backend "s3" {}

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.38"
    }
    kubernetes = {
      source  = "hashicorp/kubernetes"
      version = "~> 2.38"
    }
    helm = {
      source  = "hashicorp/helm"
      version = "~> 2.16"
    }
    kubectl = {
      source  = "alekc/kubectl"
      version = "~> 3.0"
    }
    tls = {
      source  = "hashicorp/tls"
      version = "~> 4.0"
    }
    time = {
      source  = "hashicorp/time"
      version = "~> 0.12"
    }
    random = {
      source  = "hashicorp/random"
      version = "~> 3.6"
    }
  }
}

# tls.source = "file": the settings file names the certificate files,
# relative to the repo root (where env/ is) unless absolute -- not to this
# directory, which is where Terraform runs. A missing file becomes null here
# and fails the plan in the bootstrap module instead, so a destroy still works
# after the files are gone.
locals {
  tls_files = var.tls.source == "file" ? {
    for k, p in { cert = var.tls.cert_file, key = var.tls.key_file, chain = var.tls.chain_file } :
    k => startswith(pathexpand(p), "/") ? pathexpand(p) : "${path.module}/../../../${p}" if try(trimspace(p), "") != ""
  } : {}
}

module "infra" {
  source = "../../.."

  region                           = var.region
  env                              = var.env
  dns_zone                         = var.dns_zone
  eks_cluster_name                 = var.eks_cluster_name
  secrets_name                     = var.secrets_name
  customer_secret_name             = var.customer_secret_name
  argocd_ingress_host              = var.argocd_ingress_host
  cicd_provider                    = var.cicd_provider
  manage_dns_zone                  = var.manage_dns_zone
  route53_zone_id                  = var.route53_zone_id
  vpc_cidr                         = var.vpc_cidr
  public_subnet_cidrs              = var.public_subnet_cidrs
  private_subnet_cidrs             = var.private_subnet_cidrs
  network                          = var.network
  cluster_version                  = var.cluster_version
  node_min_size                    = var.node_min_size
  mode_max_size                    = var.mode_max_size
  node_instance                    = var.node_instance
  node_ami_type                    = var.node_ami_type
  node_disk_size                   = var.node_disk_size
  db_instance_class                = var.db_instance_class
  engine_version                   = var.engine_version
  rds_storage_type                 = var.rds_storage_type
  allocated_storage                = var.allocated_storage
  backup_retention_period          = var.backup_retention_period
  multi_az                         = var.multi_az
  eks_public_access_cidrs          = var.eks_public_access_cidrs
  enable_ecr_mirror                = var.enable_ecr_mirror
  ecr_mirror_prefix                = var.ecr_mirror_prefix
  argocd_namespace                 = var.argocd_namespace
  argocd_admin_password_hashed     = var.argocd_admin_password_hashed
  eso_chart_version                = var.eso_chart_version
  keda_chart_version               = var.keda_chart_version
  reloader_chart_version           = var.reloader_chart_version
  alb_controller_chart_version     = var.alb_controller_chart_version
  cluster_autoscaler_chart_version = var.cluster_autoscaler_chart_version
  enable_redis                     = var.enable_redis
  redis_namespace                  = var.redis_namespace
  redis_chart_version              = var.redis_chart_version
  redis_replica_count              = var.redis_replica_count
  redis_persistence_size           = var.redis_persistence_size
  redis_storage_class              = var.redis_storage_class
  redis_metrics_enabled            = var.redis_metrics_enabled
  redis_network_policy_enabled     = var.redis_network_policy_enabled
  enable_neo4j                     = var.enable_neo4j
  neo4j_namespace                  = var.neo4j_namespace
  neo4j_chart_version              = var.neo4j_chart_version
  neo4j_storage_size               = var.neo4j_storage_size
  neo4j_storage_class              = var.neo4j_storage_class
  neo4j_memory_request             = var.neo4j_memory_request
  neo4j_memory_limit               = var.neo4j_memory_limit
  neo4j_cpu_request                = var.neo4j_cpu_request
  neo4j_cpu_limit                  = var.neo4j_cpu_limit
  # Each source gets only its own settings: an ARN left in the settings file
  # after switching to another source is ignored, not passed on.
  tls = {
    source              = var.tls.source
    acm_certificate_arn = var.tls.source == "acm_arn" ? var.tls.acm_certificate_arn : null
  }
  tls_certificate = var.tls.source == "file" ? {
    certificate_pem       = try(file(local.tls_files.cert), null)
    private_key_pem       = try(file(local.tls_files.key), null)
    certificate_chain_pem = try(file(local.tls_files.chain), null)
  } : null
}
