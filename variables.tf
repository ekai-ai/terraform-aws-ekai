# ──────────────────────────────────────────────────────────────────────────────
# Root variables: bootstrap + cluster + platform. ../cicd/variables.tf declares
# the ones cicd needs again; both configs read the same env/<env>.tfvars, and
# Terraform ignores keys a config doesn't declare.
#
# Values one module produces for another (ssl_certificate_arn, ...) aren't
# variables here: main.tf wires them module to module.
#
# Same name, different meaning: the platform module's eks_cluster_name is the
# full name (<base>-saas-<env>) and its route53_zone_id is the authoritative
# zone, both from module outputs, never from these root variables.
# ──────────────────────────────────────────────────────────────────────────────

# ═══════════════════════════════════════════════════════════════════════════
# Shared across modules (cicd needs some of these too)
# ═══════════════════════════════════════════════════════════════════════════

variable "region" {
  description = "AWS region (e.g. us-east-1). Must match the state bucket region."
  type        = string
}

variable "env" {
  description = "Environment slug (e.g. client1, dev, prod). Used in tags and state key."
  type        = string
}

variable "dns_zone" {
  description = "DNS zone for this env (e.g. client1.ekai.ai). Created by the bootstrap submodule when manage_dns_zone = true."
  type        = string
}

variable "eks_cluster_name" {
  description = "Base EKS cluster name — used to tag subnets for ALB/ELB discovery and as the prefix for the full cluster name (<name>-saas-<env>, so env is always baked in regardless of this value). Defaults to \"ekai-eks\"."
  type        = string
  default     = "ekai-eks"
}

variable "secrets_name" {
  description = "AWS Secrets Manager secret name containing DB credentials + GitHub token. Defaults to <env>-ekai-db-credentials. Ignored when cicd_provider = \"none\" (self-service)."
  type        = string
  default     = ""
}

variable "customer_secret_name" {
  description = "AWS Secrets Manager secret name Terraform creates and holds every env var every service needs (cicd_provider = \"none\" only, created by the cicd submodule). Defaults to \"ekai-<env>\" -- override only if the client wants a different naming convention."
  type        = string
  default     = null
}

variable "argocd_ingress_host" {
  description = "Hostname for the ArgoCD ingress / the ArgoCD Terraform provider's connection target. Optional — defaults to \"argocd.<dns_zone>\" when omitted."
  type        = string
  default     = null
}

# ── CI/CD provider ─────────────────────────────────────────────────────────────
variable "cicd_provider" {
  description = <<-EOT
    CI/CD provider for building and pushing Docker images.
      codebuild      — AWS CodeBuild projects with GitHub webhooks.
                       NOT functional in this distribution (module not included).
      github_actions — GitHub Actions workflows with OIDC → IAM role.
                       NOT functional in this distribution (module not included).
      none           — self-service client mode: no CI at all. This is the
                       only supported value in this distribution.
  EOT
  type        = string
  default     = "none"
  validation {
    condition     = contains(["codebuild", "github_actions", "none"], var.cicd_provider)
    error_message = "cicd_provider must be 'codebuild', 'github_actions', or 'none'."
  }
}

# ═══════════════════════════════════════════════════════════════════════════
# bootstrap submodule (Route53 zone + ACM certificate + VPC)
# ═══════════════════════════════════════════════════════════════════════════

variable "manage_dns_zone" {
  description = "If true, the bootstrap submodule creates the Route53 hosted zone. Set false when the zone already exists — pass route53_zone_id instead."
  type        = bool
  default     = true
}

variable "route53_zone_id" {
  description = "Pre-existing Route53 zone ID. Required when manage_dns_zone = false."
  type        = string
  default     = ""
}

variable "vpc_cidr" {
  description = "CIDR block for the VPC created here. Required unless network.vpc_id is set, and ignored then."
  type        = string
  default     = null
  validation {
    condition     = var.vpc_cidr != null || var.network.vpc_id != null
    error_message = "Set vpc_cidr, or network.vpc_id to use your own VPC."
  }
}

variable "public_subnet_cidrs" {
  description = "CIDR blocks for the public subnets created here, one per AZ. Required unless network.vpc_id is set, and ignored then."
  type        = list(string)
  default     = []
  nullable    = false
}

variable "private_subnet_cidrs" {
  description = "CIDR blocks for the private subnets created here, one per AZ. Required unless network.vpc_id is set, and ignored then."
  type        = list(string)
  default     = []
  nullable    = false
  validation {
    condition     = length(var.private_subnet_cidrs) > 0 || var.network.vpc_id != null
    error_message = "Set private_subnet_cidrs and public_subnet_cidrs, or network.vpc_id to use your own VPC."
  }
  validation {
    condition     = length(var.private_subnet_cidrs) == length(var.public_subnet_cidrs)
    error_message = "private_subnet_cidrs and public_subnet_cidrs must have the same number of entries. The ALB (ArgoCD, app ingress) only ever attaches to public_subnet_cidrs' AZs; if private_subnet_cidrs spans more AZs than that, nodes/pods can land in an AZ the ALB has no subnet in and never receive traffic (ELB target state Target.NotInUse -> 503, even though the pod itself is healthy)."
  }
}

variable "network" {
  description = <<-EOT
    Your own VPC, instead of one created from vpc_cidr and the subnet CIDRs
    above (those are then ignored). All three or none:
      vpc_id             -- the VPC, in `region`, with DNS resolution and DNS
                            hostnames on.
      private_subnet_ids -- one per AZ, at least 2 AZs, with outbound internet
                            (NAT gateway or transit gateway). EKS nodes, RDS
                            and EFS go here, and need enough free addresses
                            (see README "Using your own VPC").
      public_subnet_ids  -- one in each of those AZs, routed to an internet
                            gateway. The internet-facing ALBs go here.
    Nothing in your VPC is created, changed or tagged, apart from the
    security groups, network interfaces and EKS/RDS/EFS this install adds.
    For a new install only: changing this on an existing one replaces the
    cluster and the database.
  EOT
  type = object({
    vpc_id             = optional(string)
    private_subnet_ids = optional(list(string), [])
    public_subnet_ids  = optional(list(string), [])
  })
  default  = {}
  nullable = false

  validation {
    condition = (var.network.vpc_id == null
      ? length(var.network.private_subnet_ids) == 0 && length(var.network.public_subnet_ids) == 0
      : length(var.network.private_subnet_ids) > 0 && length(var.network.public_subnet_ids) > 0
    )
    error_message = "network needs vpc_id, private_subnet_ids and public_subnet_ids together, or none of them."
  }

  validation {
    condition     = var.network.vpc_id == null || can(regex("^vpc-([0-9a-f]{8}|[0-9a-f]{17})$", var.network.vpc_id))
    error_message = "network.vpc_id must be a VPC ID, like vpc-0123456789abcdef0."
  }

  validation {
    condition = alltrue([
      for s in concat(var.network.private_subnet_ids, var.network.public_subnet_ids) : can(regex("^subnet-([0-9a-f]{8}|[0-9a-f]{17})$", s))
    ])
    error_message = "network.private_subnet_ids and network.public_subnet_ids must be subnet IDs, like subnet-0123456789abcdef0."
  }

  validation {
    condition     = var.network.vpc_id == null || (length(var.network.private_subnet_ids) >= 2 && length(var.network.public_subnet_ids) >= 2)
    error_message = "network needs at least 2 private and 2 public subnets, in different AZs: EKS and RDS both need subnets in 2 AZs."
  }

  validation {
    condition = (
      length(distinct(concat(var.network.private_subnet_ids, var.network.public_subnet_ids)))
      == length(var.network.private_subnet_ids) + length(var.network.public_subnet_ids)
    )
    error_message = "network lists a subnet twice. Each private and public subnet must be a different subnet."
  }
}

# ── TLS certificate ─────────────────────────────────────────────────────────

variable "tls" {
  description = <<-EOT
    Where the certificate the ALBs serve comes from. It has to cover
    *.<dns_zone>, or every hostname this serves (argocd, portal, backend, erd).
      source = "acm" (default) -- ACM issues a wildcard certificate for
               <dns_zone> and *.<dns_zone>, validated through the Route53
               zone, and renews it itself.
      source = "acm_arn" -- the client's certificate, already in ACM in this
               region: acm_certificate_arn. Renewing it in ACM is enough.
      source = "file" -- the client's PEM certificate and key, passed in
               tls_certificate (examples/self-deploy/root reads them from
               files) and imported into ACM. Nothing renews it: replace the
               files and apply again. The private key is kept in Terraform
               state.
  EOT
  type = object({
    source              = optional(string, "acm")
    acm_certificate_arn = optional(string)
  })
  default  = {}
  nullable = false

  validation {
    condition     = contains(["acm", "acm_arn", "file"], var.tls.source)
    error_message = "tls.source must be \"acm\", \"acm_arn\" or \"file\"."
  }

  validation {
    condition     = var.tls.source != "acm_arn" || can(regex("^arn:aws[a-z-]*:acm:[a-z0-9-]+:[0-9]{12}:certificate/[0-9a-f-]+$", var.tls.acm_certificate_arn))
    error_message = "tls.source = \"acm_arn\" needs tls.acm_certificate_arn, the certificate's ARN (arn:aws:acm:<region>:<account>:certificate/<id>)."
  }

  # An ALB can only use a certificate from its own region.
  validation {
    condition     = var.tls.source != "acm_arn" || try(split(":", var.tls.acm_certificate_arn)[3] == var.region, true)
    error_message = "tls.acm_certificate_arn is in a different region from region. A load balancer can only use an ACM certificate from its own region: import or request the certificate in ${var.region}."
  }
}

variable "tls_certificate" {
  description = "PEM content for tls.source = \"file\": the certificate (alone, or followed by its intermediate certificates), its unencrypted private key, and optionally the intermediates separately in certificate_chain_pem. Ignored for other sources."
  type = object({
    certificate_pem       = string
    private_key_pem       = string
    certificate_chain_pem = optional(string)
  })
  default   = null
  sensitive = true

  validation {
    condition     = var.tls.source != "file" || var.tls_certificate != null
    error_message = "tls.source is \"file\" but tls_certificate isn't set."
  }
}

# ═══════════════════════════════════════════════════════════════════════════
# cluster submodule (IAM, EKS, RDS, OIDC provider)
# ═══════════════════════════════════════════════════════════════════════════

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

variable "eks_public_access_cidrs" {
  description = "CIDRs allowed to reach the EKS public API endpoint"
  type        = list(string)
  default     = ["0.0.0.0/0"]
}

variable "enable_ecr_mirror" {
  description = "Create a private ECR pull-through cache that mirrors public.ecr.aws in this account and region. The cicd apply then points the ekai-saas chart's imageRegistry at the mirror instead of existing_ecr_base_url (which must be a public.ecr.aws path). The Helm chart itself is still pulled from helm_chart_repo_url."
  type        = bool
  default     = false
}

variable "ecr_mirror_prefix" {
  description = "Repository prefix of the private ECR mirror (2-30 characters). Null uses \"<env>-ekai-public\". Must be unique per account and region."
  type        = string
  default     = null
}

# ═══════════════════════════════════════════════════════════════════════════
# platform submodule (ALB controller, ESO, Redis, Neo4j, ArgoCD, KEDA, reloader)
# ═══════════════════════════════════════════════════════════════════════════

variable "argocd_namespace" {
  description = "Kubernetes namespace for ArgoCD"
  type        = string
  default     = "argocd"
}

variable "argocd_admin_password_hashed" {
  description = "Bcrypt-hashed ArgoCD admin password. Ignored when cicd_provider = \"none\" — generated directly instead."
  type        = string
  sensitive   = true
  default     = ""
}

variable "eso_chart_version" {
  description = "ESO Helm chart version"
  type        = string
  default     = "0.10.3"
}

variable "keda_chart_version" {
  description = "KEDA Helm chart version"
  type        = string
  default     = "2.16.0"
}

variable "reloader_chart_version" {
  description = "Stakater Reloader Helm chart version — auto-restarts pods when K8s Secrets change"
  type        = string
  default     = "1.2.0"
}

variable "alb_controller_chart_version" {
  description = "AWS Load Balancer Controller Helm chart version."
  type        = string
  default     = "1.12.0"
}

variable "cluster_autoscaler_chart_version" {
  description = "Cluster Autoscaler Helm chart version."
  type        = string
  default     = "9.59.0"
}

# ── Redis (optional) ──────────────────────────────────────────────────────────

variable "enable_redis" {
  description = "Deploy in-cluster Redis (Bitnami Redis Stack). Set true to enable; false skips all Redis resources."
  type        = bool
  default     = false
}

variable "redis_namespace" {
  description = "Kubernetes namespace for Redis."
  type        = string
  default     = "redis"
}

variable "redis_chart_version" {
  description = "Bitnami Redis Helm chart version."
  type        = string
  default     = "20.6.2"
}

variable "redis_replica_count" {
  description = "Number of Redis read-replica pods (0 for dev, 1+ for prod)."
  type        = number
  default     = 1
}

variable "redis_persistence_size" {
  description = "PVC size for each Redis pod."
  type        = string
  default     = "8Gi"
}

variable "redis_storage_class" {
  description = "StorageClass for Redis PVCs. AWS default is gp2; use gp3 for prod."
  type        = string
  default     = "gp2"
}

variable "redis_metrics_enabled" {
  description = "Deploy the redis-exporter sidecar for Prometheus scraping. Default false: nothing in this stack scrapes it, and Bitnami has been pruning old free-tier image tags (see modules/redis/variables.tf)."
  type        = bool
  default     = false
}

variable "redis_network_policy_enabled" {
  description = "Apply a NetworkPolicy restricting Redis traffic to in-cluster pods."
  type        = bool
  default     = true
}

# ── Neo4j (optional) ────────────────────────────────────────────────────────

variable "enable_neo4j" {
  description = "Deploy in-cluster Neo4j (community edition). Set true to enable; false skips all Neo4j resources."
  type        = bool
  default     = false
}

variable "neo4j_namespace" {
  description = "Kubernetes namespace for Neo4j."
  type        = string
  default     = "neo4j"
}

variable "neo4j_chart_version" {
  description = "Neo4j Helm chart version."
  type        = string
  default     = "5.26.0"
}

variable "neo4j_storage_size" {
  description = "PVC size for Neo4j's data volume."
  type        = string
  default     = "20Gi"
}

variable "neo4j_storage_class" {
  description = "StorageClass for the Neo4j PVC (provisioned by the EBS CSI driver addon in the cluster submodule)."
  type        = string
  default     = "gp3"
}

variable "neo4j_memory_request" {
  description = "Memory request for the Neo4j pod."
  type        = string
  default     = "2Gi"
}

variable "neo4j_memory_limit" {
  description = "Memory limit for the Neo4j pod."
  type        = string
  default     = "4Gi"
}

variable "neo4j_cpu_request" {
  description = "CPU request for the Neo4j pod."
  type        = string
  default     = "500m"
}

variable "neo4j_cpu_limit" {
  description = "CPU limit for the Neo4j pod."
  type        = string
  default     = "2"
}
