# Test helper: a throwaway CA and a server certificate it signed, for the
# tls.source = "file" tests. Generated at test time so no key is committed.
terraform {
  required_version = ">= 1.9"

  required_providers {
    tls = {
      source  = "hashicorp/tls"
      version = "~> 4.0"
    }
  }
}

variable "dns_names" {
  description = "DNS names the test server certificate covers; the first is its common name."
  type        = list(string)
}

resource "tls_private_key" "ca" {
  algorithm   = "ECDSA"
  ecdsa_curve = "P256"
}

# Stands in for the intermediate CA a real chain has.
resource "tls_self_signed_cert" "ca" {
  private_key_pem       = tls_private_key.ca.private_key_pem
  is_ca_certificate     = true
  validity_period_hours = 8760
  allowed_uses          = ["cert_signing", "crl_signing"]

  subject {
    common_name = "Ekai Test CA"
  }
}

resource "tls_private_key" "server" {
  algorithm   = "ECDSA"
  ecdsa_curve = "P256"
}

resource "tls_cert_request" "server" {
  private_key_pem = tls_private_key.server.private_key_pem
  dns_names       = var.dns_names

  subject {
    common_name = var.dns_names[0]
  }
}

resource "tls_locally_signed_cert" "server" {
  cert_request_pem      = tls_cert_request.server.cert_request_pem
  ca_private_key_pem    = tls_private_key.ca.private_key_pem
  ca_cert_pem           = tls_self_signed_cert.ca.cert_pem
  validity_period_hours = 8760
  allowed_uses          = ["digital_signature", "server_auth"]
}

output "cert_pem" {
  description = "The server certificate alone."
  value       = tls_locally_signed_cert.server.cert_pem
}

output "chain_pem" {
  description = "The CA certificate, as the chain."
  value       = tls_self_signed_cert.ca.cert_pem
}

output "fullchain_pem" {
  description = "The server certificate followed by the chain."
  value       = "${tls_locally_signed_cert.server.cert_pem}${tls_self_signed_cert.ca.cert_pem}"
}

output "private_key_pem" {
  description = "The server certificate's private key."
  value       = tls_private_key.server.private_key_pem
  sensitive   = true
}
