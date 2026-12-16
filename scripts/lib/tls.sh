# shellcheck shell=bash
# ──────────────────────────────────────────────────────────────────────────────
# scripts/lib/tls.sh — checks on a certificate you bring (tls.source "file" or
# "acm_arn"). Needs lib/checks.sh sourced first.
#
# Only openssl commands LibreSSL (macOS) has too, always with -inform PEM:
# OpenSSL 3 otherwise also reads DER and PKCS#12 files, which ACM won't
# import.
# ──────────────────────────────────────────────────────────────────────────────

# tls_covers <certificate name> <hostname>: exact match, or a wildcard
# covering exactly one label (*.example.com covers a.example.com, not
# a.b.example.com or example.com).
tls_covers() {
  local name host
  name=$(tr '[:upper:]' '[:lower:]' <<<"$1")
  host=$(tr '[:upper:]' '[:lower:]' <<<"$2")
  [[ "${name}" == "${host}" ]] && return 0
  [[ "${name}" == "*."* && "${host}" == *.* && "${host#*.}" == "${name#\*.}" ]]
}

# tls_check_names <zone> <names, one per line> <hostname>...
tls_check_names() {
  local zone="$1" names="$2" name host covered missing=""
  shift 2
  for host in "$@"; do
    covered=false
    while IFS= read -r name; do
      if [[ -n "${name}" ]] && tls_covers "${name}" "${host}"; then covered=true; fi
    done <<<"${names}"
    [[ "${covered}" == "true" ]] || missing="${missing} ${host}"
  done
  if [[ -n "${missing}" ]]; then
    check_fail "the certificate doesn't cover${missing} (it covers: $(echo "${names:-nothing}" | paste -sd' ' -)). It needs *.${zone}, or every one of these names."
  elif grep -qix "\*\.${zone//./\\.}" <<<"${names}"; then
    check_ok "the certificate covers *.${zone}"
  else
    check_warn "the certificate covers today's hostnames ($*) but not *.${zone} -- a hostname added later would need a new certificate."
  fi
}

# tls_check_expiry <expiry, epoch seconds> <expiry, readable>
tls_check_expiry() {
  local not_after="$1" shown="$2" now
  now=$(date +%s)
  if [[ "${not_after}" -le "${now}" ]]; then
    check_fail "the certificate expired on ${shown}"
  elif [[ "${not_after}" -le $((now + 30 * 86400)) ]]; then
    check_warn "the certificate expires on ${shown} -- within 30 days. Nothing renews a certificate you bring; replace it before then."
  else
    check_ok "the certificate is valid until ${shown}"
  fi
}

# tls_check_files <certificate file> <private key file> <chain file or ""> <zone> <hostname>...
# The certificate file holds the server certificate, alone or followed by its
# intermediates; the chain file, if any, more intermediates.
tls_check_files() {
  local cert="$1" key="$2" chain="$3" zone="$4" tmp n end expired
  shift 4

  if ! grep -q -- '-----BEGIN CERTIFICATE-----' "${cert}" || ! openssl x509 -inform PEM -in "${cert}" -noout 2>/dev/null; then
    check_fail "${cert} isn't a PEM certificate. A .pfx/.p12 file needs converting first (see the README's TLS section)."
    return 0
  fi
  if [[ -n "${chain}" ]] && ! openssl x509 -inform PEM -in "${chain}" -noout 2>/dev/null; then
    check_fail "${chain} isn't a PEM certificate chain."
    return 0
  fi
  if ! grep -q -- '-----BEGIN' "${key}" || ! openssl pkey -inform PEM -in "${key}" -noout -passin pass: </dev/null 2>/dev/null; then
    check_fail "${key} isn't an unencrypted PEM private key. If it has a passphrase, remove it: openssl pkey -in ${key} -out <new file>"
    return 0
  fi
  if [[ "$(openssl x509 -inform PEM -in "${cert}" -noout -pubkey)" != "$(openssl pkey -inform PEM -in "${key}" -pubout)" ]]; then
    check_fail "the private key doesn't belong to the first certificate in ${cert} (the server certificate has to come first, then its intermediates)."
    return 0
  fi
  check_ok "the private key matches the certificate"

  # -checkend rather than parsing the date: the same on OpenSSL and LibreSSL.
  end=$(openssl x509 -inform PEM -in "${cert}" -noout -enddate | cut -d= -f2)
  expired=0
  if ! openssl x509 -inform PEM -in "${cert}" -noout -checkend 0 >/dev/null; then
    expired=1
    check_fail "the certificate expired on ${end}"
  elif ! openssl x509 -inform PEM -in "${cert}" -noout -checkend 2592000 >/dev/null; then
    check_warn "the certificate expires on ${end} -- within 30 days. Nothing renews a certificate you bring; replace the files before then and run self-deploy.sh again."
  else
    check_ok "the certificate is valid until ${end}"
  fi

  # Browsers only look at the subject alternative names, not the CN.
  tls_check_names "${zone}" "$(openssl x509 -inform PEM -in "${cert}" -noout -text | sed -n '/Subject Alternative Name/{n;p;}' | tr ',' '\n' | sed -n 's/^ *DNS://p')" "$@"

  # openssl verify fails on an expired certificate whatever its chain.
  [[ ${expired} -eq 0 ]] || return 0
  tmp=$(mktemp -d)
  awk '/BEGIN CERTIFICATE/{n++} n==1' "${cert}" >"${tmp}/leaf.pem"
  awk '/BEGIN CERTIFICATE/{n++} n>1' "${cert}" >"${tmp}/chain.pem"
  if [[ -n "${chain}" ]]; then cat "${chain}" >>"${tmp}/chain.pem"; fi
  n=$(grep -c 'BEGIN CERTIFICATE' "${tmp}/chain.pem" || true)
  if { [[ "${n}" -gt 0 ]] && openssl verify -untrusted "${tmp}/chain.pem" "${tmp}/leaf.pem" >/dev/null 2>&1; } ||
    { [[ "${n}" -eq 0 ]] && openssl verify "${tmp}/leaf.pem" >/dev/null 2>&1; }; then
    check_ok "the chain verifies against this machine's trusted CAs"
  elif [[ "${n}" -eq 0 ]]; then
    check_warn "no intermediate certificates (in tls.cert_file after the server certificate, or in tls.chain_file), and the certificate doesn't verify on its own. Browsers often cope; curl, API clients and some phones won't. Add your CA's intermediate certificate(s)."
  else
    check_warn "the chain doesn't verify against this machine's trusted CAs. Expected for a private/internal CA (clients need that CA installed); otherwise check the intermediates are complete and in order."
  fi
  rm -rf "${tmp:?}"
}

# tls_epoch: a timestamp from the AWS CLI on stdin -- ISO 8601 with any UTC
# offset (CLI v2's default) or epoch seconds (cli_timestamp_format = none) --
# as epoch seconds. jq, not date: GNU and BSD date parse differently.
tls_epoch() {
  jq -r 'if type == "number" then floor else
    (.[19:] | sub("^\\.[0-9]+"; "")) as $tz
    | (.[0:19] + "Z" | fromdateiso8601)
      - (if $tz == "" or $tz == "Z" then 0
         else ($tz | capture("^(?<s>[+-])(?<h>[0-9]{2}):?(?<m>[0-9]{2})$")
               | (if .s == "-" then -1 else 1 end) * ((.h | tonumber) * 3600 + (.m | tonumber) * 60))
         end)
  end'
}

# tls_check_acm <certificate ARN> <region> <account> <zone> <hostname>...
# A certificate already in ACM: issued, in this account and region, covering
# our hostnames, not about to expire.
tls_check_acm() {
  local arn="$1" region="$2" account="$3" zone="$4" json err status not_after shown in_use
  shift 4

  if [[ -n "${account}" && "$(cut -d: -f5 <<<"${arn}")" != "${account}" ]]; then
    check_fail "tls.acm_certificate_arn is in account $(cut -d: -f5 <<<"${arn}"), not ${account} -- a load balancer can only use a certificate from its own account."
    return 0
  fi
  if ! json=$(aws acm describe-certificate --certificate-arn "${arn}" --region "${region}" --output json 2>&1); then
    err="${json}"
    if [[ "${err}" == *ResourceNotFoundException* ]]; then
      check_fail "certificate ${arn} not found in ACM -- check tls.acm_certificate_arn."
    else
      check_warn "couldn't read certificate ${arn} ($(head -1 <<<"${err}")). Skipping the certificate checks."
    fi
    return 0
  fi

  status=$(jq -r '.Certificate.Status' <<<"${json}")
  if [[ "${status}" != "ISSUED" ]]; then
    check_fail "certificate ${arn} is ${status}, not ISSUED -- a load balancer can't use it."
    return 0
  fi
  check_ok "the certificate is issued by $(jq -r '.Certificate.Issuer // "an unknown issuer"' <<<"${json}")"

  not_after=$(jq '.Certificate.NotAfter' <<<"${json}" | tls_epoch)
  shown=$(jq -rn --argjson e "${not_after}" '$e | todate')
  tls_check_expiry "${not_after}" "${shown}"
  if [[ "$(jq -r '.Certificate.Type' <<<"${json}")" == "AMAZON_ISSUED" && "$(jq -r '.Certificate.RenewalEligibility' <<<"${json}")" == "ELIGIBLE" ]]; then
    check_ok "ACM renews it"
  fi

  tls_check_names "${zone}" "$(jq -r '[.Certificate.DomainName] + (.Certificate.SubjectAlternativeNames // []) | unique | .[]' <<<"${json}")" "$@"

  in_use=$(jq -r '.Certificate.InUseBy // [] | length' <<<"${json}")
  if [[ "${in_use}" -gt 0 ]]; then
    check_ok "already used by ${in_use} other resource(s) too -- fine, a certificate can be shared"
  fi
}
