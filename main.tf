# ──────────────────────────────────────────────────────────────────────────────
# Root module: bootstrap, cluster and platform in one apply and one state.
#
# cicd stays a separate apply (../cicd/) because the ArgoCD provider reads its
# password eagerly, so it can't take a value generated in the same apply. The
# kubernetes/helm/kubectl providers can, since their exec auth is deferred.
#
# depends_on on each module enforces the order: some resources only rely on
# the provider configuration pointing at a live cluster, not on outputs.
# ──────────────────────────────────────────────────────────────────────────────

locals {
  # Must match ../cicd/main.tf's derivation: cicd creates the secret, this
  # root scopes ESO's read access to it.
  customer_secret_name = coalesce(var.customer_secret_name, "ekai-${var.env}")
}

module "bootstrap" {
  source = "./modules/bootstrap"

  env                  = var.env
  dns_zone             = var.dns_zone
  manage_dns_zone      = var.manage_dns_zone
  route53_zone_id      = var.route53_zone_id
  vpc_cidr             = var.vpc_cidr
  public_subnet_cidrs  = var.public_subnet_cidrs
  private_subnet_cidrs = var.private_subnet_cidrs
  eks_cluster_name     = var.eks_cluster_name
  tls                  = var.tls
  tls_certificate      = var.tls_certificate

  # The client's own VPC, when set; the rest is for its free-address check.
  network       = var.network
  node_instance = var.node_instance
  node_max_size = var.mode_max_size
  rds_multi_az  = var.multi_az
}

module "cluster" {
  source     = "./modules/cluster"
  depends_on = [module.bootstrap]

  region                  = var.region
  env                     = var.env
  eks_cluster_name        = var.eks_cluster_name
  cluster_version         = var.cluster_version
  node_min_size           = var.node_min_size
  mode_max_size           = var.mode_max_size
  node_instance           = var.node_instance
  node_ami_type           = var.node_ami_type
  node_disk_size          = var.node_disk_size
  db_instance_class       = var.db_instance_class
  engine_version          = var.engine_version
  rds_storage_type        = var.rds_storage_type
  allocated_storage       = var.allocated_storage
  backup_retention_period = var.backup_retention_period
  multi_az                = var.multi_az
  secrets_name            = var.secrets_name
  cicd_provider           = var.cicd_provider
  eks_public_access_cidrs = var.eks_public_access_cidrs
  enable_ecr_mirror       = var.enable_ecr_mirror
  ecr_mirror_prefix       = var.ecr_mirror_prefix

  vpc_id             = module.bootstrap.vpc_id
  vpc_cidr           = module.bootstrap.vpc_cidr
  private_subnet_ids = module.bootstrap.private_subnet_ids
  public_subnet_ids  = module.bootstrap.public_subnet_ids
  workload_cidrs     = module.bootstrap.workload_cidrs
}

module "platform" {
  source     = "./modules/platform"
  depends_on = [module.cluster]

  region                           = var.region
  env                              = var.env
  argocd_namespace                 = var.argocd_namespace
  argocd_admin_password_hashed     = var.argocd_admin_password_hashed
  cicd_provider                    = var.cicd_provider
  customer_secret_name             = local.customer_secret_name
  argocd_ingress_host              = var.argocd_ingress_host
  dns_zone                         = var.dns_zone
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

  oidc_issuer         = module.cluster.oidc_issuer
  public_subnet_ids   = module.cluster.public_subnet_ids
  private_subnet_ids  = module.cluster.private_subnet_ids
  vpc_id              = module.cluster.vpc_id
  workload_cidrs      = module.bootstrap.workload_cidrs
  eks_cluster_name    = module.cluster.eks_cluster_name
  node_group_asg_name = module.cluster.node_group_asg_name
  ssl_certificate_arn = module.bootstrap.ssl_certificate_arn
  route53_zone_id     = module.bootstrap.route53_zone_id
}
