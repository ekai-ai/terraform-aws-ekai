# The certificate source (var.tls), planned against mocked providers. Run
# from the repo root: terraform init -backend=false && terraform test
#
# The "certificate" run makes a throwaway CA and server certificate with the
# real tls provider (tests/setup); everything else uses the mocked one.

mock_provider "aws" {
  mock_data "aws_availability_zones" {
    defaults = {
      names = ["us-east-1a", "us-east-1b", "us-east-1c"]
    }
  }
  mock_data "aws_caller_identity" {
    defaults = {
      account_id = "111111111111"
      arn        = "arn:aws:iam::111111111111:user/ekai-terraform-test"
    }
  }
}
mock_provider "kubernetes" {}
mock_provider "helm" {}
mock_provider "kubectl" {}
mock_provider "tls" {}
mock_provider "time" {}
mock_provider "random" {}

provider "tls" {
  alias = "real"
}

variables {
  region                  = "us-east-1"
  env                     = "test"
  vpc_cidr                = "172.16.0.0/20"
  public_subnet_cidrs     = ["172.16.4.0/26", "172.16.8.0/26", "172.16.0.0/26"]
  private_subnet_cidrs    = ["172.16.12.0/26", "172.16.14.0/26", "172.16.15.0/26"]
  node_min_size           = 4
  mode_max_size           = 6
  node_instance           = "c5.2xlarge"
  node_max_size           = 6
  rds_multi_az            = true
  allocated_storage       = 40
  backup_retention_period = 7
  db_instance_class       = "db.t3.medium"
  multi_az                = true
  engine_version          = "15.19"
  dns_zone                = "ekai.example.com"
  eks_cluster_name        = "ekai-eks"
  cicd_provider           = "none"
}

run "certificate" {
  providers = {
    tls = tls.real
  }

  module {
    source = "./tests/setup"
  }

  variables {
    dns_names = ["*.ekai.example.com", "ekai.example.com"]
  }
}

# ── What each source creates (modules/bootstrap) ─────────────────────────────

# No tls settings: exactly what every install had before tls existed -- one
# ACM certificate for the zone and its wildcard, validated through Route53.
run "acm_is_the_default" {
  command = plan

  module {
    source = "./modules/bootstrap"
  }

  assert {
    condition     = length(aws_acm_certificate.main) == 1 && length(aws_acm_certificate_validation.main) == 1 && length(aws_acm_certificate.imported) == 0
    error_message = "The default should be one ACM-issued certificate, validated, and nothing imported."
  }

  assert {
    condition     = aws_acm_certificate.main[0].domain_name == "ekai.example.com" && length(aws_acm_certificate.main[0].subject_alternative_names) == 1 && contains(aws_acm_certificate.main[0].subject_alternative_names, "*.ekai.example.com") && aws_acm_certificate.main[0].validation_method == "DNS"
    error_message = "The ACM certificate should be for ekai.example.com and *.ekai.example.com, validated by DNS."
  }

  # The keys domain_validation_options has, so installs from before tls
  # existed keep their validation records.
  assert {
    condition     = keys(aws_route53_record.cert_validation) == ["*.ekai.example.com", "ekai.example.com"]
    error_message = "Expected one validation record per name on the certificate, keyed by that name."
  }
}

run "acm_arn" {
  command = plan

  module {
    source = "./modules/bootstrap"
  }

  variables {
    tls = {
      source              = "acm_arn"
      acm_certificate_arn = "arn:aws:acm:us-east-1:111111111111:certificate/11111111-2222-3333-4444-555555555555"
    }
  }

  assert {
    condition     = length(aws_acm_certificate.main) + length(aws_acm_certificate_validation.main) + length(aws_route53_record.cert_validation) + length(aws_acm_certificate.imported) == 0
    error_message = "acm_arn uses the client's certificate: no certificate, validation or validation records here."
  }

  assert {
    condition     = output.ssl_certificate_arn == "arn:aws:acm:us-east-1:111111111111:certificate/11111111-2222-3333-4444-555555555555"
    error_message = "ssl_certificate_arn should be the ARN given in tls.acm_certificate_arn."
  }
}

# cert_file holding the whole chain: ACM gets the server certificate and the
# intermediate separately.
run "file_full_chain" {
  command = plan

  module {
    source = "./modules/bootstrap"
  }

  variables {
    tls = { source = "file" }
    tls_certificate = {
      certificate_pem = run.certificate.fullchain_pem
      private_key_pem = run.certificate.private_key_pem
    }
  }

  assert {
    condition     = length(aws_acm_certificate.imported) == 1 && length(aws_acm_certificate.main) + length(aws_acm_certificate_validation.main) + length(aws_route53_record.cert_validation) == 0
    error_message = "file should import one certificate and request none."
  }

  assert {
    condition     = nonsensitive(trimspace(aws_acm_certificate.imported[0].certificate_body) == trimspace(run.certificate.cert_pem))
    error_message = "certificate_body should be the server certificate only, the first in cert_file."
  }

  assert {
    condition     = nonsensitive(trimspace(aws_acm_certificate.imported[0].certificate_chain) == trimspace(run.certificate.chain_pem))
    error_message = "certificate_chain should be the intermediate(s) after the server certificate in cert_file."
  }
}

# The server certificate and the chain in separate files.
run "file_separate_chain" {
  command = plan

  module {
    source = "./modules/bootstrap"
  }

  variables {
    tls = { source = "file" }
    tls_certificate = {
      certificate_pem       = run.certificate.cert_pem
      private_key_pem       = run.certificate.private_key_pem
      certificate_chain_pem = run.certificate.chain_pem
    }
  }

  assert {
    condition     = nonsensitive(trimspace(aws_acm_certificate.imported[0].certificate_body) == trimspace(run.certificate.cert_pem) && trimspace(aws_acm_certificate.imported[0].certificate_chain) == trimspace(run.certificate.chain_pem))
    error_message = "certificate_body should be cert_file and certificate_chain chain_file."
  }
}

# No intermediates at all: no certificate_chain rather than an empty one,
# which ACM rejects.
run "file_without_chain" {
  command = plan

  module {
    source = "./modules/bootstrap"
  }

  variables {
    tls = { source = "file" }
    tls_certificate = {
      certificate_pem = run.certificate.cert_pem
      private_key_pem = run.certificate.private_key_pem
    }
  }

  assert {
    condition     = aws_acm_certificate.imported[0].certificate_chain == null
    error_message = "Without intermediates, certificate_chain should be unset."
  }
}

# A path that doesn't resolve reaches the module as null content: the plan
# fails, a destroy (which skips preconditions) wouldn't.
run "file_missing_content" {
  command = plan

  module {
    source = "./modules/bootstrap"
  }

  variables {
    tls = { source = "file" }
    tls_certificate = {
      certificate_pem = null
      private_key_pem = null
    }
  }

  expect_failures = [aws_acm_certificate.imported]
}

run "file_expired_or_expiring_warns" {
  command = plan

  module {
    source = "./modules/bootstrap"
  }

  variables {
    tls = { source = "file" }
    tls_certificate = {
      certificate_pem = run.certificate.fullchain_pem
      private_key_pem = run.certificate.private_key_pem
    }
  }

  override_data {
    target = data.tls_certificate.file[0]
    values = {
      certificates = [{ not_after = "2001-01-01T00:00:00Z" }]
    }
  }

  expect_failures = [check.tls_file_expiry]
}

# ── Settings validations (repo root) ─────────────────────────────────────────

run "unknown_source" {
  command = plan

  variables {
    tls = { source = "letsencrypt" }
  }

  expect_failures = [var.tls]
}

run "acm_arn_needs_an_arn" {
  command = plan

  variables {
    tls = { source = "acm_arn" }
  }

  expect_failures = [var.tls]
}

run "acm_arn_must_be_an_acm_arn" {
  command = plan

  variables {
    tls = {
      source              = "acm_arn"
      acm_certificate_arn = "arn:aws:iam::111111111111:server-certificate/ekai"
    }
  }

  expect_failures = [var.tls]
}

run "acm_arn_must_be_in_this_region" {
  command = plan

  variables {
    tls = {
      source              = "acm_arn"
      acm_certificate_arn = "arn:aws:acm:eu-west-1:111111111111:certificate/11111111-2222-3333-4444-555555555555"
    }
  }

  expect_failures = [var.tls]
}

run "file_needs_tls_certificate" {
  command = plan

  variables {
    tls = { source = "file" }
  }

  expect_failures = [var.tls_certificate]
}

# The whole root with a client certificate: the ARN reaches the ALBs.
run "root_with_acm_arn" {
  command = plan

  variables {
    tls = {
      source              = "acm_arn"
      acm_certificate_arn = "arn:aws:acm:us-east-1:111111111111:certificate/11111111-2222-3333-4444-555555555555"
    }
  }

  assert {
    condition     = output.ssl_certificate_arn == "arn:aws:acm:us-east-1:111111111111:certificate/11111111-2222-3333-4444-555555555555"
    error_message = "The root's ssl_certificate_arn (read by the cicd apply) should be the client's ARN."
  }
}
