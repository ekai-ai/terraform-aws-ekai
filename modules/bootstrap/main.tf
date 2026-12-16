# ──────────────────────────────────────────────────────────────────────────────
# Bootstrap: Route53 zone, TLS certificate, VPC. The S3 state bucket is made
# outside Terraform by scripts/init-state-backend.sh.
# ──────────────────────────────────────────────────────────────────────────────

# ── Route53 zone ──────────────────────────────────────────────────────────────
resource "aws_route53_zone" "main" {
  count = var.manage_dns_zone ? 1 : 0
  name  = var.dns_zone

  tags = {
    Name      = var.dns_zone
    Env       = var.env
    ManagedBy = "terraform"
    Layer     = "01-bootstrap"
  }
}

data "aws_route53_zone" "existing" {
  count   = var.manage_dns_zone ? 0 : 1
  zone_id = var.route53_zone_id
}

locals {
  zone_id      = var.manage_dns_zone ? aws_route53_zone.main[0].zone_id : var.route53_zone_id
  zone_name    = var.manage_dns_zone ? aws_route53_zone.main[0].name : data.aws_route53_zone.existing[0].name
  name_servers = var.manage_dns_zone ? aws_route53_zone.main[0].name_servers : []
}

# ── TLS certificate ──────────────────────────────────────────────────────────
# Every source ends up as an ACM ARN in ssl_certificate_arn (see var.tls).
locals {
  tls_acm     = var.tls.source == "acm"
  tls_acm_arn = var.tls.source == "acm_arn"
  tls_file    = var.tls.source == "file"

  acm_domains = [var.dns_zone, "*.${var.dns_zone}"]
}

# ── acm: ACM certificate (wildcard + apex) ────────────────────────────────────
resource "aws_acm_certificate" "main" {
  count = local.tls_acm ? 1 : 0

  domain_name               = local.acm_domains[0]
  subject_alternative_names = slice(local.acm_domains, 1, length(local.acm_domains))
  validation_method         = "DNS"

  tags = {
    Name      = var.dns_zone
    Env       = var.env
    ManagedBy = "terraform"
    Layer     = "01-bootstrap"
  }

  lifecycle {
    create_before_destroy = true
  }
}

# Installs from before tls.source existed have these without an index.
moved {
  from = aws_acm_certificate.main
  to   = aws_acm_certificate.main[0]
}

# ── DNS validation records ────────────────────────────────────────────────────
# Keyed by the names the certificate is requested for -- the same keys
# domain_validation_options has, so existing records keep their addresses --
# which are known before the certificate exists.
resource "aws_route53_record" "cert_validation" {
  for_each = local.tls_acm ? toset(local.acm_domains) : toset([])

  zone_id = local.zone_id
  name    = one([for dvo in aws_acm_certificate.main[0].domain_validation_options : dvo.resource_record_name if dvo.domain_name == each.key])
  type    = one([for dvo in aws_acm_certificate.main[0].domain_validation_options : dvo.resource_record_type if dvo.domain_name == each.key])
  ttl     = 60
  records = [one([for dvo in aws_acm_certificate.main[0].domain_validation_options : dvo.resource_record_value if dvo.domain_name == each.key])]

  allow_overwrite = true
}

# ── Wait for certificate validation ──────────────────────────────────────────
resource "aws_acm_certificate_validation" "main" {
  count = local.tls_acm ? 1 : 0

  certificate_arn         = aws_acm_certificate.main[0].arn
  validation_record_fqdns = [for r in aws_route53_record.cert_validation : r.fqdn]
}

moved {
  from = aws_acm_certificate_validation.main
  to   = aws_acm_certificate_validation.main[0]
}

# ── file: the client's PEM files, imported into ACM ───────────────────────────
# ACM wants the server certificate and its chain separately; cert_file may
# hold either the server certificate alone or the full chain, so it's split
# here. Replacing the files and applying again re-imports into the same ARN.
# The private key ends up in Terraform state (as it does in ACM).
locals {
  pem_cert_re = "-----BEGIN CERTIFICATE-----[^-]+-----END CERTIFICATE-----"
  file_certs  = local.tls_file ? try(regexall(local.pem_cert_re, var.tls_certificate.certificate_pem), []) : []
  file_chain = concat(
    slice(local.file_certs, min(1, length(local.file_certs)), length(local.file_certs)),
    local.tls_file ? try(regexall(local.pem_cert_re, var.tls_certificate.certificate_chain_pem), []) : [],
  )
}

resource "aws_acm_certificate" "imported" {
  count = local.tls_file ? 1 : 0

  certificate_body  = try(local.file_certs[0], null)
  private_key       = try(var.tls_certificate.private_key_pem, null)
  certificate_chain = length(local.file_chain) > 0 ? join("\n", local.file_chain) : null

  tags = {
    Name      = var.dns_zone
    Env       = var.env
    ManagedBy = "terraform"
    Layer     = "01-bootstrap"
  }

  lifecycle {
    create_before_destroy = true

    # A precondition rather than a variable validation: preconditions aren't
    # checked on destroy, so a destroy still works after the files are gone.
    precondition {
      condition     = nonsensitive(length(local.file_certs) > 0 && try(trimspace(var.tls_certificate.private_key_pem), "") != "")
      error_message = "tls.source is \"file\" but the certificate or the private key is empty or not PEM. With examples/self-deploy, check that tls.cert_file and tls.key_file point at existing PEM files (relative paths are relative to the repo root)."
    }
  }
}

# Nothing renews an imported certificate. Warns, without failing the apply,
# when it expires within 30 days. The data source reads the first
# certificate in the PEM, the server certificate.
data "tls_certificate" "file" {
  count   = local.tls_file && nonsensitive(length(local.file_certs)) > 0 ? 1 : 0
  content = local.file_certs[0]
}

check "tls_file_expiry" {
  assert {
    condition     = try(timecmp(data.tls_certificate.file[0].certificates[0].not_after, timeadd(plantimestamp(), "720h")) > 0, true)
    error_message = "The certificate in tls.cert_file expires within 30 days (not after ${try(data.tls_certificate.file[0].certificates[0].not_after, "unknown")}). Replace tls.cert_file and tls.key_file with the renewed certificate and apply again."
  }
}

locals {
  ssl_certificate_arn = one(concat(
    aws_acm_certificate_validation.main[*].certificate_arn,
    aws_acm_certificate.imported[*].arn,
    local.tls_acm_arn ? [var.tls.acm_certificate_arn] : [],
  ))
}

# ── VPC ───────────────────────────────────────────────────────────────────────
# Here rather than in the cluster module so it's destroyed after the cluster:
# by then EKS's control-plane ENIs are gone, and the subnets and IGW delete
# without DependencyViolation. Not created with network.vpc_id (network.tf).
module "vpc" {
  count                = local.client_vpc ? 0 : 1
  source               = "../vpc"
  env                  = var.env
  vpc_cidr             = var.vpc_cidr
  public_subnet_cidrs  = var.public_subnet_cidrs
  private_subnet_cidrs = var.private_subnet_cidrs
  eks_cluster_name     = var.eks_cluster_name
}
