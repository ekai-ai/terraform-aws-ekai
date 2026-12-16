# ──────────────────────────────────────────────────────────────────────────────
# Cluster: IAM, EKS, RDS, OIDC provider.
# ──────────────────────────────────────────────────────────────────────────────

locals {
  eks_cluster_full_name = "${var.eks_cluster_name}-saas-${var.env}"
  secrets_name          = var.secrets_name != "" ? var.secrets_name : "${var.env}-ekai-db-credentials"
  self_service          = var.cicd_provider == "none"
  ecr_mirror_prefix     = coalesce(var.ecr_mirror_prefix, "${var.env}-ekai-public")
}

data "aws_caller_identity" "current" {}
data "aws_partition" "current" {}

# ── IAM roles (cluster + node group) ─────────────────────────────────────────
module "iam" {
  source = "../iam"
  env    = var.env
  region = var.region

  ecr_mirror_repository_arn = var.enable_ecr_mirror ? "arn:${data.aws_partition.current.partition}:ecr:${var.region}:${data.aws_caller_identity.current.account_id}:repository/${local.ecr_mirror_prefix}/*" : ""
}

# ── Private ECR mirror of public.ecr.aws (optional) ──────────────────────────
# ECR creates the cached repos, so destroy leaves them (cleanup-aws-env.sh
# deletes them with the default "<env>-" prefix).
resource "aws_ecr_pull_through_cache_rule" "public_mirror" {
  count                 = var.enable_ecr_mirror ? 1 : 0
  ecr_repository_prefix = local.ecr_mirror_prefix
  upstream_registry_url = "public.ecr.aws"

  lifecycle {
    precondition {
      condition     = can(regex("^[a-z0-9]+(?:[._-][a-z0-9]+)*(?:/[a-z0-9]+(?:[._-][a-z0-9]+)*)*$", local.ecr_mirror_prefix)) && length(local.ecr_mirror_prefix) >= 2 && length(local.ecr_mirror_prefix) <= 30
      error_message = "ecr_mirror_prefix (\"${local.ecr_mirror_prefix}\") must be 2-30 characters of lowercase letters, digits, and . _ - / separators. If the default \"<env>-ekai-public\" is too long, set ecr_mirror_prefix."
    }
  }
}

# ── EKS cluster ───────────────────────────────────────────────────────────────
module "eks" {
  source               = "../eks"
  cluster_version      = var.cluster_version
  private_subnet_ids   = var.private_subnet_ids
  env                  = var.env
  eks_cluster_name     = var.eks_cluster_name
  eks_cluster_role_arn = module.iam.eks_cluster_role_arn
  public_access_cidrs  = var.eks_public_access_cidrs
}

# ── Managed node group ────────────────────────────────────────────────────────
module "node_group" {
  source             = "../node_group"
  eks_cluster_name   = module.eks.eks_cluster_name
  NODE_GROUP_ARN     = module.iam.NODE_GROUP_ROLE_ARN
  node_min_size      = var.node_min_size
  mode_max_size      = var.mode_max_size
  node_instance      = var.node_instance
  ami_type           = var.node_ami_type
  node_disk_size     = var.node_disk_size
  private_subnet_ids = var.private_subnet_ids
  depends_on         = [module.eks]
}

# ── aws-auth ConfigMap ────────────────────────────────────────────────────────
# authentication_mode is CONFIG_MAP (the default without access_config), so
# nothing is automatic: without this the nodes never join, and the identity
# running Terraform gets "Unauthorized" on every kubernetes/helm/kubectl
# resource, modules/rds's db-init job included.
resource "kubernetes_config_map_v1_data" "aws_auth" {
  force = true

  metadata {
    name      = "aws-auth"
    namespace = "kube-system"
  }

  data = {
    mapRoles = yamlencode([
      {
        rolearn  = module.iam.NODE_GROUP_ROLE_ARN
        username = "system:node:{{EC2PrivateDNSName}}"
        groups   = ["system:bootstrappers", "system:nodes"]
      }
    ])
    # mapUsers: self-deploy.sh runs as an IAM user. An assumed role would
    # need its role ARN in mapRoles, not the STS session ARN returned here.
    mapUsers = yamlencode([
      {
        userarn  = data.aws_caller_identity.current.arn
        username = "terraform-deployer"
        groups   = ["system:masters"]
      }
    ])
  }

  depends_on = [module.eks, module.node_group]
}

# ── CloudWatch Observability addon ────────────────────────────────────────────
module "amazon_cloudwatch_addon" {
  source           = "../amazon_cloudwatch_addon"
  eks_cluster_name = module.eks.eks_cluster_name
  depends_on       = [module.node_group]
}

# ── EBS CSI driver addon — needed for any PVC to provision storage ───────────
# Needs the OIDC provider registered below.
module "ebs_csi_driver" {
  source           = "../ebs_csi_driver"
  env              = var.env
  region           = var.region
  eks_cluster_name = module.eks.eks_cluster_name
  oidc_issuer_url  = module.eks.oidc_issuer
  depends_on       = [aws_iam_openid_connect_provider.eks]
}

# EFS, not EBS, for ERD's shared workspace: an EBS volume attaches to one node,
# which deadlocks rollouts that spread the ERD workers across nodes.
module "efs_csi_driver" {
  source           = "../efs_csi_driver"
  env              = var.env
  region           = var.region
  eks_cluster_name = module.eks.eks_cluster_name
  oidc_issuer_url  = module.eks.oidc_issuer
  depends_on       = [aws_iam_openid_connect_provider.eks]
}

# ── RDS (PostgreSQL) + K8s DB-init job ───────────────────────────────────────
module "rds" {
  source                  = "../rds"
  vpc_id                  = var.vpc_id
  ingress_cidrs           = var.workload_cidrs
  private_subnet_ids      = var.private_subnet_ids
  db_instance_class       = var.db_instance_class
  engine_version          = var.engine_version
  storage_type            = var.rds_storage_type
  allocated_storage       = var.allocated_storage
  backup_retention_period = var.backup_retention_period
  multi_az                = var.multi_az
  env                     = var.env
  secrets_name            = local.secrets_name
  self_service            = local.self_service
  # Without the aws-auth mapping, module.rds's Kubernetes resources are
  # Unauthorized.
  depends_on = [module.node_group, kubernetes_config_map_v1_data.aws_auth]
}

# ── OIDC Provider — registered in IAM for IRSA (ALB controller, ESO, etc.) ───
# EKS creates the issuer; registering it in IAM lets role trust policies use
# sts:AssumeRoleWithWebIdentity.
data "tls_certificate" "eks_oidc" {
  url        = module.eks.oidc_issuer
  depends_on = [module.eks]
}

resource "aws_iam_openid_connect_provider" "eks" {
  url             = module.eks.oidc_issuer
  client_id_list  = ["sts.amazonaws.com"]
  thumbprint_list = [data.tls_certificate.eks_oidc.certificates[0].sha1_fingerprint]

  tags = {
    Name      = "eks-oidc-${local.eks_cluster_full_name}"
    ManagedBy = "Terraform"
    Env       = var.env
  }

  depends_on = [module.eks]
}
