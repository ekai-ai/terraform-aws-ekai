# Architecture

For how to actually deploy this, see [README.md](https://github.com/ekai-ai/terraform-aws-ekai/blob/main/README.md). This doc
covers how the repo is structured and why, for anyone modifying it or
consuming it a different way than `self-deploy.sh`.

## Why 2 Terraform applies, not 1

This repo has 2 layers:

- **The modules** — the repo root (this directory) and `cicd/` are plain,
  reusable Terraform modules: no `backend` block, nothing applied directly.
  The repo root wires up the `bootstrap`, `cluster`, and `platform`
  submodules into one apply's worth of resources; `cicd/` wires up
  `modules/cicd` (the customer secret, ExternalSecrets, IRSA, and the
  ArgoCD Application that actually deploys the app).
- **The root configs** — `examples/self-deploy/root/` and
  `examples/self-deploy/cicd/` are the actual state-holding configs that
  call those two modules and get applied. `examples/self-deploy/cicd/`
  reads `examples/self-deploy/root/`'s state via `terraform_remote_state`.

Why 2 applies and not 1: the ArgoCD Terraform provider's `password` field
has to be a value Terraform already knows *before* it starts applying — it
can't be a same-apply resource's computed attribute (unlike the
kubernetes/helm/kubectl providers, whose `exec`-based auth is specifically
designed to defer until first use). The root config generates that
password; `cicd/` has to run afterward, as its own apply, to read it back
safely. See `cicd/main.tf`'s header comment for the full explanation.

## Manual deploy (without self-deploy.sh)

```bash
./scripts/init-state-backend.sh <name>

cd examples/self-deploy/root
terraform init -backend-config=../../../env/backend-<name>.tfbackend
terraform apply -var-file=../../../env/<name>.tfvars

cd ../cicd
terraform init -backend-config=../../../env/backend-<name>-cicd.tfbackend
terraform apply -var-file=../../../env/<name>.tfvars
```

To destroy manually: `terraform destroy` in `examples/self-deploy/cicd/`
first (it needs the cluster/ArgoCD from the root apply still live to clean
up against), then in `examples/self-deploy/root/`.

## Using this as a Terraform Registry module

The repo root and `cicd/` are structured as ordinary Terraform modules, and
this repo is already connected to the Terraform Registry:
[registry.terraform.io/modules/ekai-ai/ekai/aws](https://registry.terraform.io/modules/ekai-ai/ekai/aws).
**The published version can lag behind `main`** -- publishing a new one
needs a new semver tag pushed (`git tag vX.Y.Z && git push origin vX.Y.Z`),
a separate manual step from merging to `main`; check the Registry page's
"Published" date/version against this repo's own commit history before
assuming it's current. You can consume it directly instead of using
`examples/self-deploy/`:

```hcl
module "infra" {
  source  = "registry.terraform.io/ekai-ai/ekai/aws"
  version = "~> 0.1"

  region = "us-east-1"
  env    = "<your-name>"
  # ...every variable in variables.tf
}

module "cicd" {
  source  = "registry.terraform.io/ekai-ai/ekai/aws//cicd"
  version = "~> 0.1"
  # ...every variable in cicd/variables.tf, plus the values module.infra
  # exports that cicd needs (see examples/self-deploy/cicd/main.tf for
  # exactly which — with a registry module you'd normally wire these with
  # module.infra.X directly if both modules live in the same config, instead
  # of examples/self-deploy's terraform_remote_state indirection, which only
  # exists because self-deploy.sh's 2-apply split needs an actual state
  # boundary between them)
}
```

`examples/self-deploy/` is the reference implementation of exactly this
pattern (plus the backend/provider wiring a real deployment needs) — read it
before writing your own. Note that `provider "aws"/"kubernetes"/etc.` are
configured *inside* root/cicd themselves (not left for the consumer to
supply) — that's what makes the kubernetes/helm/kubectl exec-auth pattern
above work at all, but it also means a registry consumer can't override
provider configuration via `providers = {}`.

## Layout

```
main.tf / variables.tf / outputs.tf / providers.tf   # "infra" module (bootstrap+cluster+platform) — no backend, not applied directly
cicd/
  main.tf / variables.tf / outputs.tf / providers.tf  # "cicd" module — no backend, not applied directly
examples/self-deploy/
  root/    # actual root config wrapping the "infra" module — backend + required_providers + module "infra" { source = "../../.." }
  cicd/    # actual root config wrapping the "cicd" module — backend + required_providers + module "cicd" { source = "../../../cicd" }
modules/
  bootstrap/   # Route53 zone + ACM certificate + VPC
  cluster/     # IAM, EKS, RDS, OIDC provider
  platform/    # ALB controller, ESO, Redis, Neo4j, ArgoCD, KEDA, reloader
  cicd/        # customer secret, ExternalSecret, IRSA, ArgoCD Application, DNS records
  <shared low-level modules used by the above>
env/
  customer.tfvars   # template — copy and fill in; shared by both applies
scripts/
  self-deploy.sh            # IAM setup + both terraform applies, guided
  self-deploy-destroy.sh     # both terraform destroys + optional cleanup
  init-state-backend.sh       # creates the S3 state bucket + both backend configs, copies the settings into it
  cleanup-vpc.sh / cleanup-aws-env.sh   # helpers used by the above
```

## Scope

Only the self-service path (`cicd_provider = "none"`) is supported in this
distribution. See the comments in `modules/cicd/main.tf` and each
`variables.tf` if you're wondering why `cicd_provider` still accepts
`"codebuild"`/`"github_actions"` values without them actually doing anything
— those are Ekai-internal deployment paths and their supporting Terraform
modules aren't included here.

## Network

`modules/bootstrap/network.tf` picks the VPC. With `network.vpc_id` unset it's
`module.vpc` (`modules/vpc`: VPC, subnets, one NAT gateway), as it always
was; with it set, `module.vpc` has no instance and `module.existing_vpc`
looks up the client's VPC and subnets with data sources. Both give bootstrap
the same outputs (VPC ID and CIDR, subnet IDs), so nothing after it knows the
difference, with one exception: `workload_cidrs`, what the RDS and EFS
security groups accept connections from, is the VPC's CIDR for a VPC created
here and the private subnets' CIDRs for a client's (which can be large and
shared).

`module.existing_vpc` creates nothing. Its postconditions and output
preconditions fail the plan when a subnet is in another VPC, two private
subnets share an AZ (EFS: one mount target per AZ), an AZ has no public
subnet, or DNS support or hostnames are off. A `check` block warns when the
private subnets have too few free addresses for `ceil(mode_max_size × 1.5)`
nodes at the instance type's ENIs × addresses per ENI, plus RDS, EFS and
EKS. Only a warning: on an existing install the free count already leaves
out what the install holds. `preflight.sh` fails on it only before the
cluster exists.

`module.vpc` used to have no `count`; the `moved` block in `network.tf` keeps
existing installs' state where it was, so they plan no changes. Changing
`network` on an existing install replaces the cluster and the database: it's
for new installs.

Destroy runs `scripts/cleanup-vpc.sh` (VPC-wide deletes) only when the env's
state holds `modules/vpc`'s `aws_vpc`, i.e. the VPC is one Terraform created.
With `network.vpc_id` set, or when the state can't be read, it only lists
what this cluster's controllers left behind. `cleanup-vpc.sh` itself also
refuses a VPC without the `Name=<env>-vpc` / `ManagedBy=Terraform` tags
`modules/vpc` sets.

## Variable reference

Every variable in `variables.tf` and `cicd/variables.tf` — the README's
table only covers the handful worth a second look. `region`/`env`/`dns_zone`
are declared in both files identically (see "Shared across layers" below);
everything else lives in only one.

### Shared across layers (`variables.tf` and `cicd/variables.tf`)

| Variable | Default | What it controls |
|---|---|---|
| `region` | — (required) | AWS region — must match the state bucket region |
| `env` | — (required) | Environment slug (e.g. `client1`, `dev`, `prod`) — used in tags and state key |
| `dns_zone` | — (required) | Domain this deploys under, e.g. `client1.ekai.ai` |
| `secrets_name` | `""` | Legacy master-secret name; ignored when `cicd_provider = "none"` |
| `customer_secret_name` | `"ekai-customer"` | Secrets Manager secret Terraform creates holding every app env var |
| `argocd_ingress_host` | `null` → `argocd.<dns_zone>` | ArgoCD's hostname / the ArgoCD provider's connection target |
| `cicd_provider` | `"none"` | `"none"` (supported) / `"codebuild"` / `"github_actions"` (not functional here) |

### Bootstrap submodule (Route53 zone + TLS certificate + VPC)

| Variable | Default | What it controls |
|---|---|---|
| `eks_cluster_name` | — (required) | Base cluster name — prefix for the full name (`<name>-saas-<env>`), also used to tag subnets for ALB/ELB discovery |
| `manage_dns_zone` | `true` | Terraform creates the Route53 zone; `false` to use an existing one (`route53_zone_id`) |
| `route53_zone_id` | `""` | Pre-existing zone ID, required when `manage_dns_zone = false` |
| `vpc_cidr` | — (required) | CIDR block for the VPC |
| `public_subnet_cidrs` | — (required) | Public subnet CIDRs (ALB + NAT gateway) |
| `private_subnet_cidrs` | — (required) | Private subnet CIDRs (EKS nodes + RDS) — must be the same length as `public_subnet_cidrs`, see the validation error message if not |
| `network` | `{}` → create the VPC | Your own VPC instead: `vpc_id`, `private_subnet_ids`, `public_subnet_ids`, all or none. See "Network" below |
| `tls` | `{}` → `source = "acm"` | Where the ALBs' certificate comes from: `"acm"` (ACM-issued, DNS-validated, auto-renewed), `"acm_arn"` (`acm_certificate_arn`, yours, same account and region), `"file"` (your PEM files imported into ACM). See below |
| `tls_certificate` | `null` | PEM content for `tls.source = "file"` when using the module directly (`certificate_pem`, `private_key_pem`, optional `certificate_chain_pem`). `examples/self-deploy/root` reads it from `tls.cert_file`/`key_file`/`chain_file` |

**TLS.** Every source ends up as one ACM certificate ARN, the bootstrap
submodule's `ssl_certificate_arn` output, which the ArgoCD ingress and the
app chart's ingress (via the cicd apply's remote state read) put on their
ALB listeners. Only `"acm"` creates the certificate, its Route53 validation
records and the validation wait; installs from before `tls` existed keep
those resources through `moved` blocks, so upgrading plans no changes.
`"file"` imports with `aws_acm_certificate` (`certificate_body` is the first
certificate in `cert_file`, `certificate_chain` the rest plus `chain_file`),
so the private key is in state, and a `check` block warns when the
certificate is within 30 days of expiry. `"acm_arn"` is checked for format
and region at plan time; whether it's issued, unexpired and covers the
hostnames is checked by `preflight.sh` (the AWS provider has no data source
that reads a certificate by ARN).

### Cluster submodule (IAM, EKS, RDS, OIDC provider)

| Variable | Default | What it controls |
|---|---|---|
| `cluster_version` | `null` → AWS latest | Kubernetes version |
| `node_min_size` | — (required) | Worker node floor / initial desired size |
| `mode_max_size` | — (required) | Worker node ceiling — Cluster Autoscaler scales between the two |
| `node_instance` | — (required) | EC2 instance type for worker nodes |
| `node_ami_type` | `"AL2023_x86_64_STANDARD"` | EKS node AMI type (AL2 is EOL for K8s 1.33+) |
| `node_disk_size` | `80` | Worker node root disk size, GiB |
| `db_instance_class` | — (required) | RDS instance class |
| `engine_version` | — (required) | PostgreSQL engine version — check `aws rds describe-db-engine-versions` if a fresh apply 400s |
| `rds_storage_type` | `"gp2"` | RDS storage type |
| `allocated_storage` | — (required) | RDS allocated storage, GB |
| `backup_retention_period` | — (required) | Days to retain automated RDS backups |
| `multi_az` | — (required) | RDS Multi-AZ — roughly doubles cost when `true` |
| `eks_public_access_cidrs` | `["0.0.0.0/0"]` | CIDRs allowed to reach the EKS public API endpoint |
| `enable_ecr_mirror` | `false` | Creates a private ECR pull-through cache of `public.ecr.aws`, and the cicd apply pulls app images from it. See "Private ECR mirror" below |
| `ecr_mirror_prefix` | `null` → `"<env>-ekai-public"` | Repository prefix of the mirror, 2 to 30 characters, unique per account and region |

### Platform submodule (ALB controller, Cluster Autoscaler, ESO, Redis, Neo4j, ArgoCD, KEDA, Reloader)

| Variable | Default | What it controls |
|---|---|---|
| `argocd_namespace` | `"argocd"` | ArgoCD's namespace |
| `argocd_admin_password_hashed` | `""` | Bcrypt hash; ignored for self-service (generated directly instead) |
| `eso_chart_version` | `"0.10.3"` | External Secrets Operator chart version |
| `keda_chart_version` | `"2.16.0"` | KEDA chart version |
| `reloader_chart_version` | `"1.2.0"` | Stakater Reloader chart version — restarts pods when K8s Secrets change |
| `alb_controller_chart_version` | `"1.12.0"` | AWS Load Balancer Controller chart version |
| `cluster_autoscaler_chart_version` | `"9.59.0"` | Cluster Autoscaler chart version |
| `enable_redis` | `false` | Deploy in-cluster Redis (Bitnami Redis Stack) — the app's ERD/KEDA features need it |
| `redis_namespace` | `"redis"` | Redis namespace |
| `redis_chart_version` | `"20.6.2"` | Bitnami Redis chart version |
| `redis_replica_count` | `1` | Redis read-replica pod count |
| `redis_persistence_size` | `"8Gi"` | PVC size per Redis pod |
| `redis_storage_class` | `"gp2"` | StorageClass for Redis PVCs (`gp3` for prod) |
| `redis_metrics_enabled` | `false` | Deploy the redis-exporter sidecar — off by default, nothing scrapes it |
| `redis_network_policy_enabled` | `true` | Restrict Redis traffic to in-cluster pods |
| `enable_neo4j` | `false` | Deploy in-cluster Neo4j (community edition) — the app's ERD features need it |
| `neo4j_namespace` | `"neo4j"` | Neo4j namespace |
| `neo4j_chart_version` | `"5.26.0"` | Neo4j chart version |
| `neo4j_storage_size` | `"20Gi"` | PVC size for Neo4j's data volume |
| `neo4j_storage_class` | `"gp3"` | StorageClass for the Neo4j PVC |
| `neo4j_memory_request` / `neo4j_memory_limit` | `"2Gi"` / `"4Gi"` | Neo4j pod memory sizing |
| `neo4j_cpu_request` / `neo4j_cpu_limit` | `"500m"` / `"2"` | Neo4j pod CPU sizing |

### `cicd/variables.tf` — self-service app config

| Variable | Default | What it controls |
|---|---|---|
| `shared_service_account_name` | `"ekai-app-sa"` | ServiceAccount every service runs as — must match the `ekai-saas` chart's `serviceAccountName` |
| `image_tag` | `""` | Image tag deployed — passed through as the chart's `imageTag` |
| `erd_storage_class` | `"gp3"` | StorageClass for ERD's workspace PVC |
| `ingress_class_name` | `"alb"` | Ingress controller class — only `"alb"` wires `shared_alb_name`/cert/subnets automatically |
| `shared_alb_name` | `""` → `"ekai<env>-shared-alb"` | Name of the shared ALB the chart's Ingress creates |
| `secret_recovery_window_days` | `0` | Recovery window before the app secret is permanently deleted after `terraform destroy` — `0` lets an immediate re-apply reuse the same name |
| `secret_value_overrides` | `{}` | Map to override any individual key in the generated app secret |
| `manifest_folder` | `"manifest-files"` | Folder in the `deployment-files` repo where K8s manifests live |
| `helm_chart_repo_url` | `""` | OCI registry the `ekai-saas` chart is published to — bare host+path, no `oci://` prefix |
| `helm_chart_version` | `"*"` | Chart version — `"*"` auto-tracks latest via ArgoCD, no apply needed per release |
| `ekai_namespace` | — (required) | Kubernetes namespace for the app's services |
| `existing_ecr_base_url` | `null` | Where container images are pulled from — also the chart's `imageRegistry` |

### Private ECR mirror

If you set `enable_ecr_mirror = true`, the combined apply creates an ECR
pull-through cache rule (an ECR rule that copies images from an upstream
registry on first pull). The upstream is `public.ecr.aws`, which needs no
credentials. The node role gets `ecr:BatchImportUpstreamImage` and
`ecr:CreateRepository` on the mirror repositories, because the first pull of
each image creates its repository.

The cicd apply reads the combined state's `ecr_mirror_registry` output. It
then sets the chart's `imageRegistry` and the secret's `AWS_ECR_REGISTRY` to
`<account>.dkr.ecr.<region>.amazonaws.com/<prefix>/<namespace>`, where
`<namespace>` is the part of `existing_ecr_base_url` after `public.ecr.aws/`.
The plan fails if `existing_ecr_base_url` is not a `public.ecr.aws` path.
ArgoCD Image Updater still watches `public.ecr.aws` for new digests, but with
the mirror on it writes only each service's `image.tag` (`latest@sha256:...`).
It does not write `image.repository`, because the chart prefers that value
over `imageRegistry`. The mirror keeps the upstream digest, so the pinned
image resolves through the mirror.
The Helm chart itself is still pulled from `helm_chart_repo_url`.

To turn the mirror on for an existing install, run the combined apply, then
the cicd apply. The customer secret ignores later changes, so
`AWS_ECR_REGISTRY` keeps its old value on an existing install. Use
`secret_value_overrides` or edit the secret if the app needs the new value.

ECR creates the cached repositories, not Terraform, so `terraform destroy`
leaves them. With the default prefix, `scripts/cleanup-aws-env.sh` deletes
them with the other `<env>-*` repositories.

### `cicd/variables.tf` — not functional in this distribution

Declared (so `cicd_provider` still validates) but inert — their supporting
modules (`code_build`, `github_actions_cicd`) aren't included here:
`pipelines`, `CD_branch`, `github_org`.
