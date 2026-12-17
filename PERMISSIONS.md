# Permissions the bootstrapping identity actually needs

`scripts/self-deploy.sh` and `scripts/self-deploy-destroy.sh` run as **two
different AWS identities**, not one:

1. **The bootstrapping identity** — whatever's active in your terminal when
   you run the script (`aws configure`'d credentials, an SSO session, a named
   profile, ...). Its only job is creating/deleting one specific IAM user and
   its two specific IAM policies. It never touches EC2/EKS/RDS/S3 directly.
2. **The scoped deployer** (`ekai-terraform-<env>`) — a fresh IAM user the
   bootstrapping identity creates. Terraform runs as *this* identity for
   everything else (VPC, EKS, RDS, ALB, Secrets Manager, ...), via the
   `ekai-terraform-policy-infra-<env>`/`ekai-terraform-policy-cicd-<env>`
   policies the script generates for you (see `scripts/self-deploy.sh` for their exact
   content — no need to hand-author or review those).

This file is about identity 1 only. The README's "admin rights" phrasing was
broader than reality — traced against every AWS CLI call both scripts
actually make (not identity 2's, which are self-contained in the policies
above), the real requirement is exactly this, nothing more:

```json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Sid": "ManageTheScopedDeployerUser",
      "Effect": "Allow",
      "Action": [
        "iam:GetUser",
        "iam:CreateUser",
        "iam:DeleteUser",
        "iam:AttachUserPolicy",
        "iam:DetachUserPolicy",
        "iam:ListAccessKeys",
        "iam:CreateAccessKey",
        "iam:DeleteAccessKey",
        "iam:UpdateAccessKey"
      ],
      "Resource": "arn:aws:iam::*:user/ekai-terraform-*"
    },
    {
      "Sid": "ManageTheScopedDeployerPolicies",
      "Effect": "Allow",
      "Action": [
        "iam:GetPolicy",
        "iam:GetPolicyVersion",
        "iam:ListPolicyVersions",
        "iam:CreatePolicy",
        "iam:CreatePolicyVersion",
        "iam:DeletePolicyVersion",
        "iam:DeletePolicy"
      ],
      "Resource": "arn:aws:iam::*:policy/ekai-terraform-policy-*"
    },
    {
      "Sid": "WhoAmIAndWhere",
      "Effect": "Allow",
      "Action": ["sts:GetCallerIdentity", "ec2:DescribeRegions"],
      "Resource": "*"
    }
  ]
}
```

That's the entire bootstrapping identity's footprint: create/delete one IAM
user matching `ekai-terraform-*`, create/version/delete two IAM policies
matching `ekai-terraform-policy-*`, and identify itself. It cannot read or modify
anything the scoped deployer later creates — no VPC, no EKS, no RDS, no
Secrets Manager, no S3 — those all belong to identity 2's own policy.

## Where each permission is used

| Permission | Where | Why |
|---|---|---|
| `sts:GetCallerIdentity` | both scripts, throughout | reads the account ID to build ARNs; confirms who's currently authenticated |
| `ec2:DescribeRegions` | `preflight.sh` (optional) | checks the region exists and is enabled; without it preflight only checks the region's format |
| `ec2:DescribeVpcs` / `DescribeVpcAttribute` / `DescribeSubnets` / `DescribeRouteTables` / `DescribeInstanceTypes` / `DescribeVpcEndpoints` | `preflight.sh` (optional, only with `network.vpc_id`) | checks your own VPC and subnets before deploying; without them preflight warns and `terraform plan` makes most of the same checks |
| `eks:DescribeCluster` | `preflight.sh` (optional, only with `network.vpc_id`) | tells a new install, where too few free addresses is a ✗, from an existing one, where it's a warning; without it, an existing `env/backend-<env>.tfbackend` counts as installed |
| `iam:GetPolicy` / `GetPolicyVersion` / `ListPolicyVersions` | `self-deploy.sh` Step 1 | checks whether `ekai-terraform-policy-infra-<env>`/`-cicd-<env>` already exist and whether their content has drifted, before deciding to create vs. version-bump |
| `iam:CreatePolicy` / `CreatePolicyVersion` / `DeletePolicyVersion` | `self-deploy.sh` Step 1 | creates the two policies on first run; publishes a new version if this repo's embedded policy document has changed since (IAM caps policies at 5 versions, so the oldest non-default is deleted first if needed) |
| `acm:DescribeCertificate` | `preflight.sh` (optional, `tls.source = "acm_arn"` only) | checks your certificate is issued, unexpired and covers the hostnames; without it preflight warns and skips those checks |
| `iam:GetUser` | both scripts | checks whether `ekai-terraform-<env>` already exists |
| `iam:CreateUser` | `self-deploy.sh` Step 1 | creates `ekai-terraform-<env>` on first run |
| `iam:AttachUserPolicy` | `self-deploy.sh` Step 1 | attaches both policies to the new user |
| `iam:ListAccessKeys` / `CreateAccessKey` / `DeleteAccessKey` / `UpdateAccessKey` | both scripts | every run mints a fresh access key for Terraform to use (deactivating/deleting old ones — IAM caps a user at 2 keys) |
| `iam:DetachUserPolicy` | `self-deploy.sh` Step 1 | moves a user deployed before per-env policy names off the old shared `ekai-terraform-policy-infra`/`-cicd` |
| `s3:ListAllMyBuckets` / `GetBucketLocation` / `ListBucket` / `GetObject` on `ekai-terraform-state-*` | `self-deploy-destroy.sh` (optional, only when `env/<env>.tfvars(.json)` is missing) | restores the settings, certificate and backend files from the copy in the state bucket. Without the first two it asks for the region instead of finding the bucket |
| `iam:DetachUserPolicy` / `DeleteUser` / `DeletePolicy` | `self-deploy-destroy.sh` Section 5 (optional) | only reached if you opt into deleting `ekai-terraform-<env>` entirely during teardown; also deletes its two policies, and the old shared ones once nothing uses them. Without `DeletePolicy` the policies are left behind, unattached, with a warning |

## Your own VPC

With `network.vpc_id` set, `self-deploy.sh` gives the deployer
(`ekai-terraform-policy-infra-<env>`) a narrower policy, since Terraform only
reads your VPC and adds two security groups and the EFS mount targets'
network interfaces to it:

- **No** `ec2:CreateVpc`/`DeleteVpc`, subnet, internet/NAT gateway, route
  table, Elastic IP or VPC endpoint create/delete actions at all.
- EC2 and load balancer reads: `ec2:Describe*`,
  `elasticloadbalancing:Describe*`.
- `ec2:CreateSecurityGroup` on your VPC's ARN only (and on new
  `security-group/*`, which is required too). Tags at creation only
  (`ec2:CreateAction` = `CreateSecurityGroup`).
- Security group rule changes, tags and deletes, and network interface
  creates/deletes, only where `ec2:Vpc` is your VPC's ARN. Creating a network
  interface also needs `network-interface/*` unconditionally: the new
  interface has no VPC yet to condition on, but the subnet and security
  group it's created with still have to be in your VPC.
- Tag removal (`ec2:DeleteTags`) only on those two security groups, matched
  by their `Name` tags (see below).
- Load balancer, listener and target group deletes (used by the destroy's
  stuck-finalizer cleanup) only on resources tagged
  `elbv2.k8s.aws/cluster` = this install's cluster name.

The rest (EKS, RDS, EFS, IAM, autoscaling) is the same as the default policy.
The condition keys were checked against the EC2 and ELB entries of AWS's
[Service Authorization Reference](https://docs.aws.amazon.com/service-authorization/latest/reference/list_amazonec2.html):
`ec2:Vpc` (an ARN) on the `security-group`, `subnet` and `network-interface`
resources of those actions, `ec2:CreateAction` on `CreateTags`, and
`aws:ResourceTag/<key>` on the three ELB deletes. `ec2:DeleteTags` has no
`ec2:Vpc` key, so it's granted only on security groups whose `Name` tag is one
of the two Terraform creates (`<env>-rds-postgresql-sg`,
`<env>-erd-workspace-efs-sg`).

## Why this had to be two identities in the first place

EKS clusters here use `authentication_mode = CONFIG_MAP` — Kubernetes RBAC
is granted *only* to the exact IAM identity that ran `terraform apply` when
the cluster was created (`aws-auth` ConfigMap, see `modules/cluster/main.tf`).
A dedicated, script-managed identity means anyone who can run this script
can also destroy what it created, instead of needing your original session.
