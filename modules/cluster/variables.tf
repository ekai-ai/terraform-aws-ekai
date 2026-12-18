variable "region" {
  description = "AWS region to deploy resources"
  type        = string
}

variable "env" {
  description = "Environment name (e.g., dev, test, prod)"
  type        = string
}

variable "eks_cluster_name" {
  description = "Base name of the EKS cluster (full name: <name>-saas-<env>)"
  type        = string
}

variable "cluster_version" {
  description = "Kubernetes version for the EKS cluster. Null → AWS latest."
  type        = string
  default     = null
}

variable "node_min_size" {
  description = "Minimum number of worker nodes"
  type        = number
}

variable "mode_max_size" {
  description = "Maximum number of worker nodes"
  type        = number
}

variable "node_instance" {
  description = "EC2 instance type for worker nodes (e.g., c5.large)"
  type        = string

  validation {
    condition = (
      can(regex("^[a-z]+[0-9]+g[a-z]*\\.", lower(var.node_instance)))
      == contains(["AL2023_ARM_64_STANDARD", "AL2_ARM_64", "BOTTLEROCKET_ARM_64", "BOTTLEROCKET_ARM_64_NVIDIA"], var.node_ami_type)
    )
    error_message = "node_instance's CPU architecture must match node_ami_type -- a Graviton (ARM) instance type (e.g. t4g.large, c7g.xlarge) needs an ARM node_ami_type (AL2023_ARM_64_STANDARD, AL2_ARM_64, BOTTLEROCKET_ARM_64, BOTTLEROCKET_ARM_64_NVIDIA); any other instance type needs an x86_64 node_ami_type."
  }
}

variable "node_ami_type" {
  description = "EKS node group AMI type. AL2023_x86_64_STANDARD required for K8s 1.33+ (AL2 is EOL for 1.33+)."
  type        = string
  default     = "AL2023_x86_64_STANDARD"
}

variable "node_disk_size" {
  description = "Worker node root disk size in GiB."
  type        = number
  default     = 80
}

variable "db_instance_class" {
  description = "RDS instance class (e.g., db.t3.medium)"
  type        = string
}

variable "engine_version" {
  description = "PostgreSQL engine version. AWS periodically drops old minor versions from the supported list (aws rds describe-db-engine-versions --engine postgres) -- check that command if a fresh apply 400s with InvalidParameterCombination."
  type        = string
}

variable "rds_storage_type" {
  description = "RDS storage type (gp2, gp3, io1, ...)."
  type        = string
  default     = "gp2"
}

variable "allocated_storage" {
  description = "Allocated storage in GB for the RDS instance"
  type        = number
}

variable "backup_retention_period" {
  description = "Days to retain automated RDS backups"
  type        = number
}

variable "multi_az" {
  description = "Enable Multi-AZ deployment for RDS"
  type        = bool
}

variable "secrets_name" {
  description = "AWS Secrets Manager secret name containing DB credentials. Defaults to <env>-ekai-db-credentials. Ignored when cicd_provider = \"none\"."
  type        = string
  default     = ""
}

variable "cicd_provider" {
  description = <<-EOT
    Same value as the cicd submodule's cicd_provider (the root module's single
    tfvars file is shared across all 4 submodules) — only checked here for
    whether it's "none" (self-service: generate RDS credentials directly
    instead of requiring a pre-existing Secrets Manager secret). Which of
    "codebuild"/"github_actions" otherwise makes no difference to this layer.
  EOT
  type        = string
  default     = "none"
  validation {
    condition     = contains(["codebuild", "github_actions", "none"], var.cicd_provider)
    error_message = "cicd_provider must be 'codebuild', 'github_actions', or 'none'."
  }
}

variable "eks_public_access_cidrs" {
  description = "CIDRs allowed to reach the EKS public API endpoint"
  type        = list(string)
  default     = ["0.0.0.0/0"]
}

# ── From module.bootstrap, wired by the root module ──────────────────────────

variable "vpc_id" {
  description = "VPC ID (sourced from the bootstrap submodule's output)"
  type        = string
}

variable "vpc_cidr" {
  description = "VPC CIDR block (sourced from the bootstrap submodule's output)"
  type        = string
}

variable "private_subnet_ids" {
  description = "Private subnet IDs (sourced from the bootstrap submodule's output)"
  type        = list(string)
}

variable "public_subnet_ids" {
  description = "Public subnet IDs (sourced from the bootstrap submodule's output) — this layer doesn't consume it directly, only re-exports it for the platform/cicd submodules."
  type        = list(string)
}

variable "workload_cidrs" {
  description = "CIDRs the RDS security group accepts PostgreSQL from (sourced from the bootstrap submodule's output): the VPC's CIDR, or the private subnets' with network.vpc_id."
  type        = list(string)
}

variable "enable_ecr_mirror" {
  description = "Create a private ECR pull-through cache that mirrors public.ecr.aws in this account and region."
  type        = bool
  default     = false
}

variable "ecr_mirror_prefix" {
  description = "Repository prefix of the private ECR mirror. Null uses \"<env>-ekai-public\"."
  type        = string
  default     = null
}
