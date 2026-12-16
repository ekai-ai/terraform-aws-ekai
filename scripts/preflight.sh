#!/usr/bin/env bash
# ──────────────────────────────────────────────────────────────────────────────
# preflight.sh  —  read-only checks before self-deploy.sh creates anything
#
# Usage:  ./scripts/preflight.sh <ENV>
#
# Changes nothing. Checks the tools, the settings (every variable
# validation), the AWS login and account, the region, a certificate you
# bring (tls.source), and with network.vpc_id your VPC and subnets.
#
# Exit 0: all passed (warnings allowed). Exit 1: at least one ✗.
# ──────────────────────────────────────────────────────────────────────────────
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

if [[ $# -ne 1 ]]; then
  echo "Usage: $0 <ENV>"
  exit 1
fi
ENV="$1"

# shellcheck source=lib/config.sh
source "${SCRIPT_DIR}/lib/config.sh"
# shellcheck source=lib/checks.sh
source "${SCRIPT_DIR}/lib/checks.sh"
# shellcheck source=lib/tls.sh
source "${SCRIPT_DIR}/lib/tls.sh"

# The oldest Terraform this repo supports (providers.tf's required_version).
MIN_TERRAFORM="1.9"

# Everything self-deploy.sh calls. kubectl only matters for
# self-deploy-destroy.sh, so it's a warning here.
check_tools() {
  local bin missing="" tf_version
  for bin in aws terraform jq htpasswd openssl dig; do
    command -v "${bin}" >/dev/null 2>&1 || missing="${missing} ${bin}"
  done
  if [[ -n "${missing}" ]]; then
    check_fail "missing tools:${missing} -- install them and run again."
  else
    check_ok "aws, terraform, jq, htpasswd, openssl and dig are installed"
  fi
  if ! command -v kubectl >/dev/null 2>&1; then
    check_warn "kubectl isn't installed. Deploying doesn't need it, but self-deploy-destroy.sh does."
  fi
  if command -v terraform >/dev/null 2>&1 && command -v jq >/dev/null 2>&1; then
    tf_version=$(terraform version -json 2>/dev/null | jq -r '.terraform_version // empty' || true)
    if [[ -z "${tf_version}" ]]; then
      check_warn "couldn't tell which Terraform version is installed (needs ${MIN_TERRAFORM} or newer)."
    elif version_at_least "${tf_version}" "${MIN_TERRAFORM}"; then
      check_ok "Terraform ${tf_version}"
    else
      check_fail "Terraform ${tf_version} is too old -- this repo needs ${MIN_TERRAFORM} or newer."
    fi
  fi
}

# version_at_least 1.10.2 1.9: numeric, field by field.
version_at_least() {
  local have="$1" want="$2" h w i
  for i in 1 2 3; do
    h=$(echo "${have}" | cut -d. -f"${i}" | sed 's/[^0-9].*//')
    w=$(echo "${want}" | cut -d. -f"${i}" | sed 's/[^0-9].*//')
    h=${h:-0}
    w=${w:-0}
    if ((10#${h} > 10#${w})); then return 0; fi
    if ((10#${h} < 10#${w})); then return 1; fi
  done
  return 0
}

# Loads the settings (CFG_FILE, cfg_get) when they're valid. cfg_load exits on
# invalid settings, so it's tried in a subshell first to keep the summary.
SETTINGS_OK=0
check_settings() {
  if ! command -v terraform >/dev/null 2>&1 || ! command -v jq >/dev/null 2>&1; then
    check_fail "can't read the settings without terraform and jq."
    return 0
  fi
  if ! (cfg_load "${ENV}"); then
    check_fail "the settings for ${ENV} aren't usable (see the error above)."
    return 0
  fi
  cfg_load "${ENV}"
  SETTINGS_OK=1
  check_ok "settings in ${CFG_FILE} are valid"
  if [[ "$(cfg_get dns_zone)" == "REPLACE_ME" ]]; then
    check_fail "dns_zone is still the template's REPLACE_ME -- set it to the domain you're deploying under."
  fi
}

# An existing state bucket's name ends in the account it was deployed to.
AWS_OK=0
check_aws_login() {
  local account arn backend bucket backend_account
  if ! command -v aws >/dev/null 2>&1; then
    return 0
  fi
  if ! account=$(aws sts get-caller-identity --query Account --output text 2>/dev/null); then
    check_fail "the AWS CLI isn't logged in (aws sts get-caller-identity failed). Log in, or set AWS_PROFILE, and run again."
    return 0
  fi
  arn=$(aws sts get-caller-identity --query Arn --output text 2>/dev/null || true)
  AWS_OK=1
  check_ok "AWS CLI logged in to account ${account} as ${arn}"

  backend="${REPO_ROOT}/env/backend-${ENV}.tfbackend"
  [[ -f "${backend}" ]] || return 0
  bucket=$(sed -n 's/^[[:space:]]*bucket[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' "${backend}" | head -1)
  backend_account="${bucket##*-}"
  if [[ ! "${backend_account}" =~ ^[0-9]{12}$ ]]; then
    check_warn "couldn't tell which account ${backend} belongs to (bucket \"${bucket}\")."
  elif [[ "${backend_account}" == "${account}" ]]; then
    check_ok "same account as this env's existing state (${bucket})"
  else
    check_fail "this env's state (${backend}) is in account ${backend_account}, but the AWS CLI is logged in to ${account}. Switch accounts, or use a different env name."
  fi
}

check_region() {
  local region status
  region=$(cfg_get region)
  if [[ ! "${region}" =~ ^[a-z]{2}(-[a-z]+)+-[0-9]+$ ]]; then
    check_fail "region \"${region}\" doesn't look like an AWS region (e.g. us-east-1)."
    return 0
  fi
  if [[ ${AWS_OK} -eq 0 ]]; then
    return 0
  fi
  if ! status=$(aws ec2 describe-regions --all-regions --region-names "${region}" --region us-east-1 \
    --query 'Regions[0].OptInStatus' --output text 2>&1); then
    if [[ "${status}" == *InvalidParameterValue* ]]; then
      check_fail "region ${region} doesn't exist."
    else
      check_warn "couldn't look up region ${region} (this identity may not have ec2:DescribeRegions); checked its format only."
    fi
    return 0
  fi
  case "${status}" in
    not-opted-in) check_fail "region ${region} isn't enabled for this account. Enable it (AWS console > Account > AWS Regions) or pick another." ;;
    *) check_ok "region ${region} is available" ;;
  esac
}

# Hostnames: the ekai-saas chart's ingress (portal, backend, erd --
# modules/cicd's self_service_services records) and ArgoCD's.
check_tls() {
  local zone argocd cert key chain account="" f unreadable=""
  zone=$(cfg_get dns_zone)
  argocd=$(cfg_get argocd_ingress_host)
  argocd=${argocd:-argocd.${zone}}
  case "$(cfg_get tls.source)" in
    acm)
      check_ok "TLS: ACM issues and renews the certificate for ${zone} and *.${zone}"
      ;;
    file)
      cert=$(cfg_path tls.cert_file)
      key=$(cfg_path tls.key_file)
      chain=$(cfg_path tls.chain_file)
      echo "  TLS: your certificate files, imported into ACM"
      for f in "${cert}" "${key}" ${chain:+"${chain}"}; do
        [[ -r "${f}" ]] || unreadable="${unreadable} ${f}"
      done
      if [[ -n "${unreadable}" ]]; then
        check_fail "can't read${unreadable} -- check tls.cert_file, tls.key_file and tls.chain_file (relative paths are relative to ${REPO_ROOT})."
        return 0
      fi
      tls_check_files "${cert}" "${key}" "${chain}" "${zone}" "portal.${zone}" "backend.${zone}" "erd.${zone}" "${argocd}"
      ;;
    acm_arn)
      echo "  TLS: your certificate in ACM, $(cfg_get tls.acm_certificate_arn)"
      if [[ ${AWS_OK} -eq 0 ]]; then
        check_warn "the AWS CLI isn't logged in, so the certificate wasn't checked."
        return 0
      fi
      account=$(aws sts get-caller-identity --query Account --output text 2>/dev/null || true)
      tls_check_acm "$(cfg_get tls.acm_certificate_arn)" "$(cfg_get region)" "${account}" "${zone}" "portal.${zone}" "backend.${zone}" "erd.${zone}" "${argocd}"
      ;;
  esac
}

# The checks modules/existing_vpc makes at plan time, plus routing, which
# the plan can't see.
check_network() {
  local vpc_id region priv pub ids err vpc_json subnets_json rts_json eps
  local dns_support dns_hostnames it_json ips_per_node max_nodes multi_az needed report line
  local installed cluster eks_err
  vpc_id=$(cfg_get network.vpc_id)
  [[ -n "${vpc_id}" ]] || return 0
  if [[ ${AWS_OK} -eq 0 ]]; then
    check_warn "network.vpc_id is set, but without an AWS login its VPC and subnets weren't checked."
    return 0
  fi
  region=$(cfg_get region)
  priv=$(cfg_get network.private_subnet_ids)
  pub=$(cfg_get network.public_subnet_ids)

  if ! vpc_json=$(aws ec2 describe-vpcs --vpc-ids "${vpc_id}" --region "${region}" --output json 2>&1); then
    if [[ "${vpc_json}" == *InvalidVpcID.NotFound* ]]; then
      check_fail "VPC ${vpc_id} doesn't exist in ${region}. It has to be in the region you deploy to."
    else
      check_warn "couldn't look up VPC ${vpc_id} (this identity may not have ec2:DescribeVpcs); skipped the network checks."
    fi
    return 0
  fi
  check_ok "VPC ${vpc_id} is in ${region} ($(jq -r '[.Vpcs[0].CidrBlockAssociationSet[]? | select(.CidrBlockState.State == "associated") | .CidrBlock] | join(", ")' <<<"${vpc_json}"))"

  dns_support=$(aws ec2 describe-vpc-attribute --vpc-id "${vpc_id}" --attribute enableDnsSupport --region "${region}" \
    --query 'EnableDnsSupport.Value' --output text 2>/dev/null || true)
  dns_hostnames=$(aws ec2 describe-vpc-attribute --vpc-id "${vpc_id}" --attribute enableDnsHostnames --region "${region}" \
    --query 'EnableDnsHostnames.Value' --output text 2>/dev/null || true)
  if [[ "${dns_support}" == "True" && "${dns_hostnames}" == "True" ]]; then
    check_ok "DNS resolution and DNS hostnames are on"
  elif [[ -z "${dns_support}" || -z "${dns_hostnames}" ]]; then
    check_warn "couldn't read the VPC's DNS settings (needs ec2:DescribeVpcAttribute); Terraform's plan checks them too."
  else
    check_fail "VPC ${vpc_id} needs both DNS resolution and DNS hostnames on (VPC > Actions > Edit VPC settings); EKS nodes can't join without them."
  fi

  # One describe-subnets call for all of them: a missing one fails the call.
  ids=$(jq -r '.[]' <<<"${priv}" | tr '\n' ' ')
  ids="${ids}$(jq -r '.[]' <<<"${pub}" | tr '\n' ' ')"
  # shellcheck disable=SC2086 # the subnet IDs are separate arguments
  if ! subnets_json=$(aws ec2 describe-subnets --subnet-ids ${ids} --region "${region}" --output json 2>&1); then
    if [[ "${subnets_json}" == *InvalidSubnetID.NotFound* ]]; then
      err=$(grep -o "subnet-[0-9a-f]*" <<<"${subnets_json}" | sort -u | paste -sd ' ' -)
      check_fail "subnet(s) not found in ${region}: ${err}"
    else
      check_warn "couldn't look up the subnets (needs ec2:DescribeSubnets); skipped the subnet checks."
    fi
    return 0
  fi

  # The address estimate, as modules/existing_vpc works it out.
  it_json=$(aws ec2 describe-instance-types --instance-types "$(cfg_get node_instance)" --region "${region}" --output json 2>/dev/null || echo '{}')
  ips_per_node=$(jq -r '(.InstanceTypes[0].NetworkInfo // {}) | ((.MaximumNetworkInterfaces // 0) * (.Ipv4AddressesPerInterface // 0))' <<<"${it_json}")
  max_nodes=$(cfg_get mode_max_size)
  multi_az=$(cfg_get multi_az)
  needed=$(jq -rn --argjson m "${max_nodes}" --argjson p "${ips_per_node}" --argjson n "$(jq length <<<"${priv}")" --argjson multi "${multi_az}" \
    '(($m * 1.5) | ceil) * $p + (if $multi then 2 else 1 end) + $n + 4')

  # Once installed, the free count leaves out the addresses the install
  # already holds, so a shortfall is only a warning then. Without
  # eks:DescribeCluster, a backend file means init-state-backend.sh has run.
  installed=false
  cluster="$(cfg_get eks_cluster_name)"
  cluster="${cluster:-ekai-eks}-saas-$(cfg_get env)"
  if eks_err=$(aws eks describe-cluster --name "${cluster}" --region "${region}" --query cluster.name --output text 2>&1 >/dev/null); then
    installed=true
  elif [[ "${eks_err}" != *ResourceNotFoundException* && -f "${REPO_ROOT}/env/backend-${ENV}.tfbackend" ]]; then
    installed=true
  fi

  report=$(jq -r --arg vpc "${vpc_id}" --argjson priv "${priv}" --argjson pub "${pub}" \
    --argjson needed "${needed}" --argjson per_node "${ips_per_node}" --argjson installed "${installed}" '
    .Subnets as $s
    | ($s | map({key: .SubnetId, value: .}) | from_entries) as $by
    | [$priv[] | $by[.]] as $p | [$pub[] | $by[.]] as $q
    | ([$p[].AvailabilityZone]) as $paz | ([$q[].AvailabilityZone]) as $qaz
    | ([$p[].AvailableIpAddressCount] | add) as $free
    | ( [$s[] | select(.VpcId != $vpc) | "fail|subnet \(.SubnetId) is in \(.VpcId), not \($vpc)"]
      + (if ($paz | unique | length) == ($paz | length)
         then ["ok|private subnets are one per AZ: \($paz | join(", "))"]
         else ["fail|network.private_subnet_ids needs one subnet per AZ (EFS allows one mount target per AZ); they are in \($paz | join(", "))"] end)
      + (if ($paz - $qaz | length) == 0
         then ["ok|a public subnet in each of those AZs"]
         else ["fail|no public subnet in \($paz - $qaz | join(", ")): the ALBs could not reach nodes there"] end)
      + (if $per_node == 0
         then ["warn|could not look up the node instance type (needs ec2:DescribeInstanceTypes); free addresses not checked: \($free) in the private subnets"]
         elif $free >= $needed
         then ["ok|\($free) free addresses in the private subnets (this install can use up to \($needed))"]
         elif $installed
         then ["warn|the private subnets have \($free) free addresses besides the ones this install already holds; at its largest it can use up to \($needed) in all. Fine while the cluster stays below mode_max_size"]
         else ["fail|the private subnets have \($free) free addresses; this install can use up to \($needed). Use bigger subnets, or lower mode_max_size"] end)
    )[]' <<<"${subnets_json}")
  while IFS= read -r line; do
    case "${line%%|*}" in
      ok) check_ok "${line#*|}" ;;
      warn) check_warn "${line#*|}" ;;
      fail) check_fail "${line#*|}" ;;
    esac
  done <<<"${report}"

  # Routing. A subnet with no route table of its own uses the VPC's main one.
  if ! rts_json=$(aws ec2 describe-route-tables --filters "Name=vpc-id,Values=${vpc_id}" --region "${region}" --output json 2>/dev/null); then
    check_warn "couldn't read the VPC's route tables (needs ec2:DescribeRouteTables); outbound routing not checked."
  else
    report=$(jq -r --argjson priv "${priv}" --argjson pub "${pub}" '
      .RouteTables as $rts
      | ($rts | map(select(any(.Associations[]?; .Main == true))) | first) as $main
      | def rt($id): ([$rts[] | select(any(.Associations[]?; .SubnetId == $id))] | first) // $main;
        def default_route($id): [rt($id).Routes[]? | select(.DestinationCidrBlock == "0.0.0.0/0" and .State == "active")] | first;
      ( [$priv[] as $id | default_route($id) as $r
          | if $r == null then "warn|private subnet \($id) has no default route: fine only if VPC endpoints cover everything (ECR, S3, STS, EC2, ELB, logs) and images are mirrored, since nodes pull from public.ecr.aws"
            elif ($r.NatGatewayId // $r.TransitGatewayId // $r.NetworkInterfaceId // $r.InstanceId) != null then "ok|private subnet \($id) routes out through \($r.NatGatewayId // $r.TransitGatewayId // $r.NetworkInterfaceId // $r.InstanceId)"
            elif (($r.GatewayId // "") | startswith("igw-")) then "fail|private subnet \($id) routes straight to an internet gateway: nodes get no public address there, so they have no way out. Route it through a NAT gateway"
            else "warn|private subnet \($id) default route goes to \($r.GatewayId // "something unexpected"), check it reaches the internet" end ]
      + [$pub[] as $id | default_route($id) as $r
          | ($r.GatewayId // $r.TransitGatewayId // $r.NatGatewayId // $r.NetworkInterfaceId // $r.InstanceId) as $t
          | if (($r.GatewayId // "") | startswith("igw-")) then "ok|public subnet \($id) routes to \($r.GatewayId)"
            elif $t != null then "warn|public subnet \($id) default route goes to \($t), not an internet gateway: fine for a firewall endpoint (Network Firewall, Gateway Load Balancer) that passes traffic on to one, otherwise internet-facing ALBs there are unreachable"
            else "fail|public subnet \($id) has no route to an internet gateway: internet-facing ALBs there would be unreachable" end ]
      )[]' <<<"${rts_json}")
    while IFS= read -r line; do
      case "${line%%|*}" in
        ok) check_ok "${line#*|}" ;;
        warn) check_warn "${line#*|}" ;;
        fail) check_fail "${line#*|}" ;;
      esac
    done <<<"${report}"
  fi

  # Interface endpoints with private DNS take over that service's name for
  # the whole VPC: their security groups must let the nodes in on 443.
  eps=$(aws ec2 describe-vpc-endpoints --filters "Name=vpc-id,Values=${vpc_id}" "Name=vpc-endpoint-type,Values=Interface" \
    --region "${region}" --output json 2>/dev/null \
    | jq -r '[.VpcEndpoints[]? | select(.PrivateDnsEnabled == true and .State == "available") | .ServiceName | split(".") | .[3:] | join(".")] | join(", ")' || true)
  if [[ -n "${eps}" ]]; then
    check_warn "the VPC has interface endpoints with private DNS (${eps}): their security groups must allow 443 from the private subnets, or the nodes can't reach those services."
  fi
}

echo "==> Preflight checks for ${ENV}"
check_tools
check_settings
check_aws_login
if [[ ${SETTINGS_OK} -eq 1 ]]; then
  check_region
  check_tls
  check_network
fi

if [[ ${CHECK_FAILURES} -gt 0 ]]; then
  echo "✗ Preflight failed -- fix the ✗ above and run again. Nothing was created."
  exit 1
fi
echo "✓ Preflight passed."
