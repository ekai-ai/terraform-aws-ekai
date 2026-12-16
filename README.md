# terraform-aws-ekai

Deploy Ekai into **your own AWS account**. One script provisions the VPC, an
EKS cluster, RDS (PostgreSQL), in-cluster Redis/Neo4j, ArgoCD, and the
`ekai-saas` Helm chart — everything needed for a working Ekai install.

For how this repo is structured internally (why there are 2 Terraform
applies, the module layout), see [ARCHITECTURE.md](https://github.com/ekai-ai/terraform-aws-ekai/blob/main/ARCHITECTURE.md). This
doc only covers deploying it. Prefer consuming it directly as a module
instead of `self-deploy.sh`? See
[Using this as a Terraform Registry module](#using-this-as-a-terraform-registry-module)
below.

## Prerequisites

- [AWS CLI](https://docs.aws.amazon.com/cli/latest/userguide/getting-started-install.html),
  configured (`aws configure`) — see [PERMISSIONS.md](https://github.com/ekai-ai/terraform-aws-ekai/blob/main/PERMISSIONS.md) for
  exactly what this identity needs
- [Terraform](https://developer.hashicorp.com/terraform/install) >= 1.9
- `jq`, `htpasswd` (from `apache2-utils`/`httpd-tools`), `openssl`, `dig`,
  and `kubectl` for tearing down
- A domain you can either delegate a subdomain of to Route53, or that
  already has a Route53 hosted zone

## Network Requirements

Only relevant if your VPC forces egress through a restrictive firewall (a
centralized egress VPC, Transit Gateway or third-party appliance instead of a
plain NAT gateway). Give this list to whoever manages that firewall before
deploying — otherwise the EKS nodes never finish joining, or `terraform apply`
hangs on a Helm release. Running `self-deploy.sh` from a machine *inside* that
same restricted network? Then both lists apply to that one firewall, not just
the cluster's.

**Machine running `self-deploy.sh`:** `*.amazonaws.com` (every AWS API call
Terraform and the AWS CLI make), `github.com`, `raw.githubusercontent.com`,
`codeload.github.com`, `registry.terraform.io`, `releases.hashicorp.com`,
`licensing.ekai.ai`, plus the Helm chart repos: `argoproj.github.io`,
`aws.github.io`, `charts.external-secrets.io`, `stakater.github.io`,
`kubernetes.github.io`, `kedacore.github.io`, `helm.neo4j.com`,
`registry-1.docker.io`.

**The EKS cluster (nodes + pods):**

| Destination | Port | Why |
| --- | --- | --- |
| Cluster security group (itself) | TCP 443, TCP 10250, TCP+UDP 53 | AWS's documented minimum once the default allow-all outbound rule is removed ([source](https://docs.aws.amazon.com/eks/latest/userguide/sec-group-reqs.html)) |
| `*.<region>.eks.amazonaws.com` | HTTPS 443 | Node registration and cluster introspection at launch |
| `sts.amazonaws.com` | HTTPS 443 | IRSA — pods exchanging their ServiceAccount token for AWS credentials |
| `api.ecr.<region>.amazonaws.com`, `*.dkr.ecr.<region>.amazonaws.com`, `s3.<region>.amazonaws.com` | HTTPS 443 | EKS add-on images (ECR layers are stored in S3) |
| `quay.io`, `ghcr.io`, `registry.k8s.io`, `docker.io` | HTTPS 443 | Container images for ArgoCD, External Secrets/Reloader/KEDA, Cluster Autoscaler, and Redis/Neo4j respectively |
| `public.ecr.aws` | HTTPS 443 | The `ekai-saas` Helm chart + every app image |
| `licensing.ekai.ai` | HTTPS 443 | Backend pod's own runtime license checks (not just the installer) |
| `api.github.com` | HTTPS 443 | GitHub code sync |

Only if you fill in the optional AWS-SES placeholders in the customer
secret: `email.<region>.amazonaws.com` (your own SES credentials) — skip
if you leave those `REPLACE_ME`.

## Using your own VPC

By default the deploy creates its own VPC from `vpc_cidr` and the subnet
CIDRs. To deploy into a VPC you already have, set `network` in your
settings instead (the CIDR settings are then ignored and can be left out):

```hcl
network = {
  vpc_id             = "vpc-0123456789abcdef0"
  private_subnet_ids = ["subnet-0aaaaaaaaaaaaaaa1", "subnet-0aaaaaaaaaaaaaaa2", "subnet-0aaaaaaaaaaaaaaa3"]
  public_subnet_ids  = ["subnet-0bbbbbbbbbbbbbbb1", "subnet-0bbbbbbbbbbbbbbb2", "subnet-0bbbbbbbbbbbbbbb3"]
}
```

What the VPC needs:

- In the same region as `region`, with **DNS resolution** and **DNS
  hostnames** both on.
- **Private subnets**: at least 2, **one per AZ**. EKS nodes, RDS and EFS go
  here. They need outbound internet: a NAT gateway or a transit gateway to
  one, or the firewall list above. VPC endpoints alone aren't enough, since
  the app images come from `public.ecr.aws`.
- **Public subnets**: one in each of those AZs, with a route to an internet
  gateway. The internet-facing ALBs (ArgoCD, the app) go here.
- **Free addresses** in the private subnets. Pods get VPC addresses (the
  default VPC CNI), so a node can take up to its instance type's
  ENIs × addresses per ENI. The check is
  `ceil(mode_max_size × 1.5) × that + RDS + EFS + 4`: 549 for the defaults
  (six `c5.2xlarge` nodes at 60 each, Multi-AZ RDS, three private subnets;
  548 with two), so three /24s or two /23s.

Nothing in your VPC is created, changed or tagged except what this install
adds: two security groups (RDS and EFS, which accept connections from the
private subnets' CIDRs only), the EFS mount targets, and what EKS, RDS and
the load balancer controller create. Subnets aren't tagged for load balancer
discovery; the ALBs are given the public subnets directly.

`preflight.sh` (and so `self-deploy.sh`) checks all of this before anything
is created: the VPC and subnets, DNS settings, AZs, free addresses, and that
private subnets route out through a NAT or transit gateway and public ones
to an internet gateway (or, with a warning, a firewall endpoint). `terraform
plan` checks the same again, except the routing. The deployer's IAM policy
is narrower with your own VPC: see
[PERMISSIONS.md](https://github.com/ekai-ai/terraform-aws-ekai/blob/main/PERMISSIONS.md#your-own-vpc).

This is for new installs only. Switching an existing install to its own VPC
(or back) replaces the EKS cluster and the database.

## Deploy

```bash
git clone https://github.com/ekai-ai/terraform-aws-ekai.git
cd terraform-aws-ekai
cp env/customer.tfvars env/<name>.tfvars
```

`<name>` is your choice (e.g. client name) — it's both the filename and the
argument to `self-deploy.sh` below. Set `env` inside the file to the same
value. Don't edit `env/customer.tfvars` directly — it's the shared template.

**Required:** edit `env/<name>.tfvars` and set at minimum `region`, `env`,
`dns_zone` — `self-deploy.sh` won't work with placeholder values. Every
variable has an inline comment; worth a second look before your first
deploy:

| Variable | What it controls |
|---|---|
| `region` | AWS region everything is created in |
| `env` | Unique name embedded in every resource this creates — must be unique per deployment |
| `dns_zone` | Domain this deploys under (`portal.<dns_zone>`, `argocd.<dns_zone>`, ...) |

Prefer JSON? Write the same settings as `env/<name>.tfvars.json` instead
(`{"region": "us-east-1", "env": "<name>", ...}`). The scripts read either
one, but not both: keep only one per env.

Full reference (every variable, every default): `variables.tf` and
`cicd/variables.tf` — or the Terraform Registry's auto-generated Inputs
page ([registry.terraform.io/modules/ekai-ai/ekai/aws](https://registry.terraform.io/modules/ekai-ai/ekai/aws)),
keeping in mind it may be behind `main` (see [above](#using-this-as-a-terraform-registry-module)).

```bash
./scripts/self-deploy.sh <name>
```

The argument to `self-deploy.sh` must match the settings filename in `env/`
(without `.tfvars` or `.tfvars.json`) — i.e. whatever you named the copy above. Use a real,
unique `env` value if you're deploying more than once — every AWS resource
this creates embeds `env` in its name, so re-running with the same value
modifies the *same* infrastructure rather than creating a second one.

`self-deploy.sh` first runs `scripts/preflight.sh <name>`: read-only checks
of your tools, the settings (every Terraform validation), the AWS login and
the region. If any fail it stops before creating anything. You can run it
on its own any time.

It then creates the scoped IAM user Terraform needs, generates and
saves credentials, then runs both `terraform apply`s for you after one
confirmation (it creates real, billable AWS resources).

## TLS certificate

By default ACM issues a wildcard certificate for `<dns_zone>` and
`*.<dns_zone>`, validates it through the Route53 zone and renews it on its
own. To use your own certificate instead, set `tls` in your settings file.
It has to cover `*.<dns_zone>`, or every hostname this serves: `portal.`,
`backend.`, `erd.` and `argocd.<dns_zone>`.

Already in ACM, in the same account and region you deploy to:

```hcl
tls = {
  source              = "acm_arn"
  acm_certificate_arn = "arn:aws:acm:us-east-1:123456789012:certificate/..."
}
```

Renewing it in ACM is enough; the load balancers pick it up.

As PEM files, which Terraform imports into ACM (paths are relative to the
repo root, or absolute):

```hcl
tls = {
  source     = "file"
  cert_file  = "certs/wildcard.crt" # the certificate, or the full chain
  key_file   = "certs/wildcard.key" # unencrypted
  chain_file = "certs/chain.crt"    # optional: intermediates, if not in cert_file
}
```

Two things to know about `file`: the private key ends up in Terraform state
(the S3 state bucket, encrypted), and nothing renews an imported
certificate. Before it expires, replace the files and run `self-deploy.sh`
again; the certificate is re-imported under the same ARN. A `.pfx`/`.p12`
needs converting first:

```bash
openssl pkcs12 -in wildcard.pfx -nokeys -out wildcard.crt
openssl pkcs12 -in wildcard.pfx -nocerts -nodes -out wildcard.key
```

Switching an existing deployment from the ACM-issued certificate to your
own: the old certificate is deleted in the first apply, but ACM won't
delete it while the app's load balancer still uses it, and the app's
ingress only moves to the new one in the second (cicd) apply. If the first
apply stops with `ResourceInUseException`, run the cicd apply, then run
`self-deploy.sh` again.

`preflight.sh` checks your certificate before anything is created: the key
matches, it isn't expired (and warns within 30 days), it covers the
hostnames, and the chain is complete. You still delegate `dns_zone` to the
Route53 nameservers either way — the hostnames live in that zone.

## After a successful deploy

Check the ArgoCD URL/password, Route53 nameservers, portal URL, and
customer secret's ARN:

```bash
terraform output -C examples/self-deploy/root
terraform output -C examples/self-deploy/cicd
```

## Tearing down

```bash
./scripts/self-deploy-destroy.sh <name>
```

Destroys everything this created, with confirmation prompts at each
destructive stage. Safe to re-run if it fails partway.

With your own VPC, the VPC and its subnets are left alone, and the
VPC-wide cleanup the script falls back on when a destroy gets stuck on
leftover load balancers or network interfaces never runs in it. Instead it
lists the security groups and loose network interfaces tagged with this
cluster's name, for you to check and delete by hand.

**Lost `env/`?** `init-state-backend.sh` copies the settings file, and a
`tls.source = "file"` certificate, into the state bucket under
`<env>/settings/` each time it runs. `self-deploy.sh` runs it only once you
confirm the deploy step (Step 4), so a run you stop before that copies
nothing. When `env/<name>.tfvars(.json)` is missing,
`self-deploy-destroy.sh` restores it, the certificate and both backend files
from there before continuing. It searches the state buckets your
credentials can list for the copy made from that file name, so it also
finds it when the settings' `env` differs (copies made before the file name
was recorded are matched by `env`, and it asks before using one under
another name), and asks for the region if it can't list them or read their
regions. Run it with the file name you deployed with: the IAM user it
needs, `ekai-terraform-<name>`, is named after it. The copy is as current as the
last confirmed deploy, or the last `init-state-backend.sh` run: after
editing the settings by hand, run one of them again.

## Troubleshooting

**`InvalidClientTokenId` / `An error occurred ... The security token
included in the request is invalid` right at the start of the script** —
this means your *base* AWS credentials are broken, before the script even
gets to creating anything. Almost always caused by a stale
`AWS_ACCESS_KEY_ID`/`AWS_SECRET_ACCESS_KEY`/`AWS_SESSION_TOKEN` left
exported in your shell from an earlier, unrelated session (these
environment variables silently override your `~/.aws/credentials` file).
Check and clear them:

```bash
env | grep -i AWS_
unset AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN
aws sts get-caller-identity   # should succeed and show your real identity
```

Then re-run `self-deploy.sh`.

**`VcpuLimitExceeded` / node group stuck creating, or the EKS managed node
group's underlying Auto Scaling Group shows an `InsufficientInstanceCapacity`/
quota-related scaling error** — a fresh AWS account's default "Running
On-Demand Standard (A, C, D, H, I, M, R, T, Z) instances" vCPU quota is often
far smaller than this stack's default node sizing needs (every node counts
against it, system and app node groups together). Request a quota increase
in the EC2 console (Service Quotas → Amazon EC2 → the relevant "Running
On-Demand ... instances" quota — usually auto-approved within minutes), or
lower `node_instance`/`node_min_size`/`mode_max_size` in that env's tfvars to
fit the existing quota.

## Using this as a Terraform Registry module

Already published:
[registry.terraform.io/modules/ekai-ai/ekai/aws](https://registry.terraform.io/modules/ekai-ai/ekai/aws).
**The published version can lag behind `main`** — publishing a new one
needs its own semver tag pushed, a separate step from merging to `main`;
check the Registry page's version/date against this repo's own commit
history before assuming it's current.

```hcl
module "infra" {
  source  = "registry.terraform.io/ekai-ai/ekai/aws"
  version = "~> 0.1"

  region = "us-east-1"
  env    = "acme"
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

See [ARCHITECTURE.md](https://github.com/ekai-ai/terraform-aws-ekai/blob/main/ARCHITECTURE.md) for why this is 2 separate applies
and the full module layout.
