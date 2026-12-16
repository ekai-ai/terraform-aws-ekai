#!/usr/bin/env bash
# ──────────────────────────────────────────────────────────────────────────────
# self-deploy-destroy.sh  —  tear down what self-deploy.sh created
#
# Usage:  ./scripts/self-deploy-destroy.sh <ENV>
#
# Destroys in reverse order:
#   1. examples/self-deploy/cicd first: its providers need the cluster and
#      ArgoCD still running.
#   2. examples/self-deploy/root, retried once after a VPC cleanup if it
#      fails on leftover ALBs/ENIs.
#   3. optional: the S3 state bucket, ECR repos, CloudWatch logs and master
#      secret (cleanup-aws-env.sh).
#   4. optional: the per-service secrets self-deploy.sh created.
#   5. optional: the ekai-terraform-<env> IAM user and its policies, and the
#      old shared policies once nothing is attached to them.
#
# Each destructive stage asks first. Safe to re-run if it fails partway.
#
# Requires: aws cli, terraform, jq.
# ──────────────────────────────────────────────────────────────────────────────
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

if [[ $# -lt 1 ]]; then
  echo "Usage: $0 <ENV>"
  exit 1
fi
ENV="$1"

for bin in aws terraform jq kubectl; do
  command -v "$bin" >/dev/null 2>&1 || { echo "ERROR: '$bin' is required but not installed."; exit 1; }
done

# shellcheck source=lib/config.sh
source "${SCRIPT_DIR}/lib/config.sh"

SETTINGS_RC=0
cfg_file_for "${ENV}" >/dev/null || SETTINGS_RC=$?
[[ ${SETTINGS_RC} -eq 2 ]] && exit 1
if [[ ${SETTINGS_RC} -eq 1 ]]; then
  echo "==> No settings for ${ENV} in env/ -- restoring the copy kept in its state bucket."
  cfg_restore "${ENV}" || exit 1
  echo "✓ Restored $(basename "${CFG_FILE}") and the backend files."
  echo
fi

cfg_load "${ENV}"
VAR_FILE=$(cfg_var_file)
REGION=$(cfg_get region)
CICD_PROVIDER=$(cfg_get cicd_provider)
# The settings' env value, which Terraform names the cluster and secrets
# after. ENV, the file name, names only the IAM user and its policies.
ENV_VALUE=$(cfg_get env)

echo "════════════════════════════════════════════════════════════════"
echo " Ekai AWS self-deploy DESTROY — environment: ${ENV} (region: ${REGION})"
echo "════════════════════════════════════════════════════════════════"
echo
if [[ -n "$(cfg_get network.vpc_id)" ]]; then
  echo "This will permanently destroy the EKS cluster, RDS database, ArgoCD,"
  echo "CI/CD pipelines, and DNS zone for '${ENV}'. This cannot be undone."
  echo "Your VPC ($(cfg_get network.vpc_id)) and its subnets are left alone."
else
  echo "This will permanently destroy the VPC, EKS cluster, RDS database,"
  echo "ArgoCD, CI/CD pipelines, and DNS zone for '${ENV}'. This cannot be undone."
fi
echo
read -rp "Type the environment name (${ENV}) to confirm: " CONFIRM_ENV
if [[ "${CONFIRM_ENV}" != "${ENV}" ]]; then
  echo "Did not match — aborted. Nothing was touched."
  exit 1
fi

# Only the ekai-terraform-<env> identity has Kubernetes access (cluster
# creator), so every Kubernetes/Helm destroy needs its credentials.
USER_NAME="ekai-terraform-${ENV}"
echo
echo "==> Minting a fresh access key for ${USER_NAME} (destroy needs the same"
echo "    identity that created the cluster — ambient credentials won't have"
echo "    Kubernetes RBAC access)..."
# A loop, not mapfile: macOS ships bash 3.2.
EXISTING_KEYS=()
while IFS= read -r key; do
  if [[ -n "${key}" ]]; then EXISTING_KEYS+=("${key}"); fi
done < <(aws iam list-access-keys --user-name "${USER_NAME}" --query 'sort_by(AccessKeyMetadata, &CreateDate)[].AccessKeyId' --output text 2>/dev/null | tr '\t' '\n')
if [[ ${#EXISTING_KEYS[@]} -ge 2 ]]; then
  echo "    ${USER_NAME} already has 2 access keys (AWS's max) — deleting the oldest (${EXISTING_KEYS[0]}) to make room."
  aws iam delete-access-key --user-name "${USER_NAME}" --access-key-id "${EXISTING_KEYS[0]}"
  EXISTING_KEYS=("${EXISTING_KEYS[@]:1}")
fi
# Key management stays on the operator's credentials: a new key takes a few
# seconds before AWS accepts it for any call.
AK_JSON=$(aws iam create-access-key --user-name "${USER_NAME}")
TF_AWS_ACCESS_KEY_ID=$(echo "${AK_JSON}" | jq -r .AccessKey.AccessKeyId)
TF_AWS_SECRET_ACCESS_KEY=$(echo "${AK_JSON}" | jq -r .AccessKey.SecretAccessKey)
for OLD_KEY in ${EXISTING_KEYS[@]+"${EXISTING_KEYS[@]}"}; do
  aws iam update-access-key --user-name "${USER_NAME}" --access-key-id "${OLD_KEY}" --status Inactive
done
echo "    Waiting for the new key to propagate..."
KEY_PROPAGATED=0
for i in $(seq 1 10); do
  AWS_ACCESS_KEY_ID="${TF_AWS_ACCESS_KEY_ID}" AWS_SECRET_ACCESS_KEY="${TF_AWS_SECRET_ACCESS_KEY}" \
    aws sts get-caller-identity >/dev/null 2>&1 && { echo "    ✓ Key is active."; KEY_PROPAGATED=1; break; }
  sleep 3
done
if [[ "${KEY_PROPAGATED}" -eq 0 ]]; then
  echo "    ⚠ Key still not accepted after 30s -- proceeding anyway, but the"
  echo "      upcoming terraform destroy may fail with InvalidClientTokenId/"
  echo "      SignatureDoesNotMatch if it's genuinely not propagated yet. Safe"
  echo "      to just re-run this script if that happens."
fi

# Section 5 deletes ekai-terraform-<env>, which its own policies can't do,
# so it switches back to the operator's credentials saved here.
_ORIG_AWS_ACCESS_KEY_ID_SET="${AWS_ACCESS_KEY_ID+x}"
_ORIG_AWS_ACCESS_KEY_ID="${AWS_ACCESS_KEY_ID-}"
_ORIG_AWS_SECRET_ACCESS_KEY_SET="${AWS_SECRET_ACCESS_KEY+x}"
_ORIG_AWS_SECRET_ACCESS_KEY="${AWS_SECRET_ACCESS_KEY-}"
_ORIG_AWS_SESSION_TOKEN_SET="${AWS_SESSION_TOKEN+x}"
_ORIG_AWS_SESSION_TOKEN="${AWS_SESSION_TOKEN-}"
restore_admin_credentials() {
  if [[ -n "${_ORIG_AWS_ACCESS_KEY_ID_SET}" ]]; then export AWS_ACCESS_KEY_ID="${_ORIG_AWS_ACCESS_KEY_ID}"; else unset AWS_ACCESS_KEY_ID; fi
  if [[ -n "${_ORIG_AWS_SECRET_ACCESS_KEY_SET}" ]]; then export AWS_SECRET_ACCESS_KEY="${_ORIG_AWS_SECRET_ACCESS_KEY}"; else unset AWS_SECRET_ACCESS_KEY; fi
  if [[ -n "${_ORIG_AWS_SESSION_TOKEN_SET}" ]]; then export AWS_SESSION_TOKEN="${_ORIG_AWS_SESSION_TOKEN}"; else unset AWS_SESSION_TOKEN; fi
}

export AWS_ACCESS_KEY_ID="${TF_AWS_ACCESS_KEY_ID}"
export AWS_SECRET_ACCESS_KEY="${TF_AWS_SECRET_ACCESS_KEY}"

# ── Which VPC: this install's, or the client's (network.vpc_id) ─────────────
# cleanup-vpc.sh deletes every load balancer, endpoint, security group and
# loose ENI in a VPC. Fine for the VPC this repo created; never for a
# client's, where those can be theirs. So it only runs when this env's state
# proves the VPC is ours: modules/vpc's aws_vpc, a resource Terraform
# manages. A client VPC is only ever a data source, and a failed destroy
# drops data sources from state, so a missing lookup proves nothing; the
# settings in hand can be stale too. Run from examples/self-deploy/root.

# own_vpc_id: prints the ID of the VPC this state manages. Exit 1 when there
# isn't exactly one, 2 when the state can't be read.
own_vpc_id() {
  local state
  state=$(terraform state pull 2>/dev/null) || return 2
  [[ -n "${state}" ]] || return 1
  jq -er '[.resources[]
      | select(.mode == "managed" and .type == "aws_vpc" and .name == "vpc"
          and ((.module // "") | test("(^|\\.)module\\.bootstrap\\.module\\.vpc(\\[0\\])?$")))
      | .instances[].attributes.id]
    | if length == 1 then .[0] else empty end' <<<"${state}" 2>/dev/null && return 0
  # jq -e: 4 when nothing matched; anything else, the state didn't parse.
  [[ $? -eq 4 ]] && return 1
  return 2
}

# Instead of deleting anything: list what this install's controllers may
# have left in the VPC, found by this cluster's own tags, to check and
# remove by hand.
vpc_leftovers() {
  local vpc_id cluster_name sgs enis
  vpc_id=$(cfg_get network.vpc_id)
  if [[ -z "${vpc_id}" ]]; then
    vpc_id=$(terraform output -raw vpc_id 2>/dev/null || true)
  fi
  [[ "${vpc_id}" == vpc-* ]] || return 0
  cluster_name="$(cfg_get eks_cluster_name)"
  cluster_name="${cluster_name:-ekai-eks}-saas-${ENV_VALUE}"
  sgs=$(aws ec2 describe-security-groups --region "${REGION}" \
    --filters "Name=vpc-id,Values=${vpc_id}" "Name=tag:elbv2.k8s.aws/cluster,Values=${cluster_name}" \
    --query 'SecurityGroups[].[GroupId,GroupName]' --output text 2>/dev/null || true)
  enis=$(aws ec2 describe-network-interfaces --region "${REGION}" \
    --filters "Name=vpc-id,Values=${vpc_id}" "Name=status,Values=available" "Name=tag:cluster.k8s.amazonaws.com/name,Values=${cluster_name}" \
    --query 'NetworkInterfaces[].[NetworkInterfaceId,SubnetId]' --output text 2>/dev/null || true)
  if [[ -z "${sgs}" && -z "${enis}" ]]; then
    echo "    No security groups or loose network interfaces tagged for ${cluster_name} found in ${vpc_id}."
    return 0
  fi
  echo "    Left in ${vpc_id} by ${cluster_name}'s controllers, and likely what's blocking the destroy -- check and delete them by hand:"
  if [[ -n "${sgs}" ]]; then
    echo "      security groups (AWS Load Balancer Controller):"
    sed 's/^/        /' <<<"${sgs}"
  fi
  if [[ -n "${enis}" ]]; then
    echo "      network interfaces (VPC CNI, not attached to anything):"
    sed 's/^/        /' <<<"${enis}"
  fi
}

# Unless the VPC is proven ours, nothing is deleted: the retry still runs,
# and if leftovers block it, the list above says what to remove.
vpc_cleanup() {
  local vpc_id rc=0
  echo "==> Checking for VPC orphan resources (ALBs, ENIs, SGs)..."
  cd "${REPO_ROOT}/examples/self-deploy/root"
  if [[ -n "$(cfg_get network.vpc_id)" ]]; then
    echo "    $(cfg_get network.vpc_id) is your own (network.vpc_id): nothing in it is deleted here."
    vpc_leftovers
    return
  fi
  vpc_id=$(own_vpc_id) || rc=$?
  case ${rc} in
    0) "${SCRIPT_DIR}/cleanup-vpc.sh" "${vpc_id}" "${REGION}" "${ENV_VALUE}" ;;
    1)
      echo "    This env's state has no VPC created by this install (already deleted, or the VPC"
      echo "    is your own) -- skipping the VPC cleanup, nothing is deleted."
      vpc_leftovers
      ;;
    *)
      echo "    ⚠ Couldn't read this env's Terraform state, so can't confirm the VPC is one this"
      echo "      install created -- skipping the VPC cleanup, nothing is deleted."
      vpc_leftovers
      ;;
  esac
}

# The ALB controller and external-secrets register webhooks with
# failurePolicy: Fail. After a failed destroy left a controller gone, deleting
# an Ingress, TargetGroupBinding or ClusterSecretStore hangs on the dead
# webhook, so clear them up front: nothing needs admission control here.
cleanup_stale_webhooks() {
  echo "==> Clearing ALB controller / external-secrets webhook configs (prevents stuck deletes if their controller is already gone)..."
  # Built like modules/cluster's name, not read from `terraform output`: the
  # output can be gone from state mid-destroy while the cluster is still up.
  local cluster_name_prefix
  cluster_name_prefix=$(cfg_get eks_cluster_name)
  cluster_name_prefix="${cluster_name_prefix:-ekai-eks}"
  local cluster_name="${cluster_name_prefix}-saas-${ENV_VALUE}"
  aws eks update-kubeconfig --name "${cluster_name}" --region "${REGION}" >/dev/null 2>&1 || { echo "    Could not reach the cluster — skipping."; return; }
  # By label, not name: each chart registers more than one webhook.
  kubectl delete validatingwebhookconfigurations,mutatingwebhookconfigurations \
    -l "app.kubernetes.io/instance=aws-load-balancer-controller" --ignore-not-found || true
  # external-secrets' webhooks have no app.kubernetes.io/instance label.
  kubectl delete validatingwebhookconfigurations,mutatingwebhookconfigurations \
    -l "external-secrets.io/component=webhook" --ignore-not-found || true
}

# The ALB controller sometimes deletes the ALB and target group but never
# removes its finalizers, leaving the namespace stuck in Terminating. A
# finalizer is only cleared once the AWS API confirms the resource is gone,
# or a live ALB/target group would leak.
cleanup_stuck_alb_finalizers() {
  echo "==> Checking for Ingress/TargetGroupBinding objects stuck on an AWS Load Balancer Controller finalizer..."
  local ingresses
  ingresses=$(kubectl get ingress -A -o json 2>/dev/null | jq -r '
    .items[] | select(.metadata.finalizers // [] | index("ingress.k8s.aws/resources"))
    | "\(.metadata.namespace)|\(.metadata.name)|\(.metadata.annotations["alb.ingress.kubernetes.io/load-balancer-name"] // "")"
  ' || true)
  if [[ -n "${ingresses}" ]]; then
    while IFS='|' read -r ns name lb_name; do
      [[ -z "${ns}" ]] && continue
      if [[ -z "${lb_name}" ]]; then
        echo "    ${ns}/${name}: no load-balancer-name annotation -- can't verify safely, leaving it."
        continue
      fi
      local lb_count
      lb_count=$(aws elbv2 describe-load-balancers --region "${REGION}" --query "length(LoadBalancers[?LoadBalancerName=='${lb_name}'])" --output text 2>/dev/null || echo "1")
      if [[ "${lb_count}" != "0" ]]; then
        echo "    ${ns}/${name}: ALB '${lb_name}' still exists (or couldn't confirm) -- leaving finalizer alone."
        continue
      fi
      echo "    ${ns}/${name}: ALB '${lb_name}' confirmed gone -- clearing stuck finalizer."
      kubectl patch ingress "${name}" -n "${ns}" --type=merge -p '{"metadata":{"finalizers":[]}}' || true
    done <<< "${ingresses}"
  fi

  local tgbs
  tgbs=$(kubectl get targetgroupbindings.elbv2.k8s.aws -A -o json 2>/dev/null | jq -r '
    .items[] | select(.metadata.finalizers // [] | index("elbv2.k8s.aws/resources"))
    | "\(.metadata.namespace)|\(.metadata.name)|\(.spec.targetGroupARN // "")"
  ' || true)
  [[ -z "${tgbs}" ]] && return
  while IFS='|' read -r ns name tg_arn; do
    [[ -z "${ns}" ]] && continue
    if [[ -n "${tg_arn}" ]]; then
      local lb_count
      lb_count=$(aws elbv2 describe-target-groups --region "${REGION}" --target-group-arns "${tg_arn}" --query "length(TargetGroups[0].LoadBalancerArns)" --output text 2>/dev/null || echo "")
      if [[ -n "${lb_count}" ]]; then
        if [[ "${lb_count}" != "0" ]]; then
          echo "    ${ns}/${name}: target group still attached to a load balancer -- leaving finalizer alone."
          continue
        fi
        # Attached to no ALB: the controller leaves these behind for good.
        echo "    ${ns}/${name}: target group orphaned (no load balancer attached) -- deleting it and clearing the finalizer."
        aws elbv2 delete-target-group --region "${REGION}" --target-group-arn "${tg_arn}" 2>/dev/null || true
      fi
    fi
    echo "    ${ns}/${name}: clearing finalizer."
    kubectl patch targetgroupbindings.elbv2.k8s.aws "${name}" -n "${ns}" --type=merge -p '{"metadata":{"finalizers":[]}}' || true
  done <<< "${tgbs}"
}

# The ALB and its target group can go minutes apart, so poll.
wait_for_alb_finalizers_clear() {
  for i in $(seq 1 6); do
    cleanup_stuck_alb_finalizers
    local remaining
    remaining=$(
      {
        kubectl get ingress -A -o json 2>/dev/null | jq -r '.items[] | select(.metadata.finalizers // [] | index("ingress.k8s.aws/resources")) | .metadata.name'
        kubectl get targetgroupbindings.elbv2.k8s.aws -A -o json 2>/dev/null | jq -r '.items[] | select(.metadata.finalizers // [] | index("elbv2.k8s.aws/resources")) | .metadata.name'
      } | wc -l
    )
    [[ "${remaining}" -eq 0 ]] && return
    echo "    ${remaining} object(s) still finalizer-blocked -- waiting 30s (attempt ${i}/6)..."
    sleep 30
  done
}

# Older state names gavinbunney/kubectl. Skipped on empty state: state
# subcommands exit 1 there, which set -e would turn into an exit.
migrate_kubectl_provider() {
  if [[ -n "$(terraform state list 2>/dev/null)" ]]; then
    terraform state replace-provider -auto-approve \
      registry.terraform.io/gavinbunney/kubectl registry.terraform.io/alekc/kubectl >/dev/null
  fi
}

# ── 1. Terraform destroy — cicd/ first ────────────────────────────────────────
# While the cluster and ArgoCD are still up: cicd's providers need them.
echo
echo "════════ terraform destroy (cicd) ════════"
cd "${REPO_ROOT}/examples/self-deploy/cicd"
terraform init -upgrade -reconfigure -backend-config="../../../env/backend-${ENV}-cicd.tfbackend" 1>/dev/null
migrate_kubectl_provider
terraform destroy -auto-approve -compact-warnings -var-file="${VAR_FILE}"

echo
echo "✓ cicd destroyed for env=${ENV}."

# ── 2. Terraform destroy — repo root (bootstrap+cluster+platform) ────────────
# The ALB controller, VPC CNI and GuardDuty create ENIs, security groups and
# endpoints Terraform doesn't track, which can block the subnets' deletion.
# cleanup-vpc.sh deletes every non-default security group in the VPC, so it
# only runs on the retry, once platform and the nodes are gone: run earlier,
# it pulls security groups out from under a live cluster.
echo
echo "════════ terraform destroy (bootstrap + cluster + platform) ════════"
cd "${REPO_ROOT}/examples/self-deploy/root"
terraform init -upgrade -reconfigure -backend-config="../../../env/backend-${ENV}.tfbackend" 1>/dev/null
migrate_kubectl_provider
cleanup_stale_webhooks
if ! terraform destroy -auto-approve -compact-warnings -var-file="${VAR_FILE}"; then
  echo "First destroy attempt failed — re-running VPC cleanup and retrying once..."
  vpc_cleanup
  cleanup_stale_webhooks
  echo "==> Waiting 5 minutes for EKS control-plane ENIs / ALBs to fully release before retrying..."
  sleep 300
  # After the wait: right after the failure the ALB is usually still
  # deregistering.
  wait_for_alb_finalizers_clear
  terraform refresh -compact-warnings -var-file="${VAR_FILE}" 2>/dev/null || true
  terraform destroy -auto-approve -compact-warnings -var-file="${VAR_FILE}"
fi

echo
echo "✓ Terraform infrastructure destroyed for env=${ENV}."

# ── 3. Optional: S3 state bucket + ECR + CW logs + master secret ─────────────
# With cicd_provider = "none" only the state bucket exists (plus the
# "<env>-*" ECR mirror repos with enable_ecr_mirror = true): images come from
# a public registry and self-deploy.sh creates no master secret.
echo
if [[ "${CICD_PROVIDER}" == "none" ]]; then
  read -rp "Also delete the S3 state bucket (and any ${ENV}-* ECR mirror repos)? [y/N] " CLEAN_AWS
else
  read -rp "Also delete the S3 state bucket, ECR repos, CloudWatch logs, and master secret? [y/N] " CLEAN_AWS
fi
if [[ "${CLEAN_AWS}" =~ ^[Yy]$ ]]; then
  "${SCRIPT_DIR}/cleanup-aws-env.sh" "${ENV}" "${REGION}" --yes
else
  echo "Skipped — the env name (${ENV}) is not reusable until this is run, since the S3 state bucket still exists."
fi

# ── 4. Optional: per-service secrets self-deploy.sh created ──────────────────
# Only created for cicd_provider != "none".
if [[ "${CICD_PROVIDER}" != "none" ]]; then
  echo
  read -rp "Also delete the per-service secrets (${ENV_VALUE}-ekai-backend/erd/profile)? [y/N] " CLEAN_SVC
  if [[ "${CLEAN_SVC}" =~ ^[Yy]$ ]]; then
    for SVC in ekai-backend ekai-erd ekai-profile; do
      SNAME="${ENV_VALUE}-${SVC}"
      if aws secretsmanager describe-secret --secret-id "${SNAME}" --region "${REGION}" >/dev/null 2>&1; then
        aws secretsmanager delete-secret --secret-id "${SNAME}" --region "${REGION}" --force-delete-without-recovery >/dev/null
        echo "  Deleted: ${SNAME}"
      fi
    done
  else
    echo "Skipped."
  fi
fi

# ── 5. Optional: the IAM user self-deploy.sh created ──────────────────────────
restore_admin_credentials
echo
USER_NAME="ekai-terraform-${ENV}"
ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
ENV_POLICY_NAMES="ekai-terraform-policy-infra-${ENV} ekai-terraform-policy-cicd-${ENV}"
LEGACY_POLICY_NAMES="ekai-terraform-policy-infra ekai-terraform-policy-cicd"

# A managed policy can only be deleted once its non-default versions are.
# Not fatal: a bootstrapping identity set up before iam:DeletePolicy was in
# PERMISSIONS.md can't, and a leftover policy attached to nothing is harmless.
delete_policy() {
  local arn="arn:aws:iam::${ACCOUNT_ID}:policy/$1" v
  aws iam get-policy --policy-arn "${arn}" >/dev/null 2>&1 || return 0
  for v in $(aws iam list-policy-versions --policy-arn "${arn}" --query 'Versions[?IsDefaultVersion==`false`].VersionId' --output text 2>/dev/null || true); do
    aws iam delete-policy-version --policy-arn "${arn}" --version-id "${v}" 2>/dev/null || true
  done
  if aws iam delete-policy --policy-arn "${arn}" 2>/dev/null; then
    echo "  Deleted IAM policy: $1"
  else
    echo "  ⚠ Couldn't delete IAM policy $1 (needs iam:DeletePolicy, see PERMISSIONS.md) — delete it by hand; nothing uses it now."
  fi
}

read -rp "Also delete the IAM user ${USER_NAME} and its access key? [y/N] " CLEAN_IAM
if [[ "${CLEAN_IAM}" =~ ^[Yy]$ ]]; then
  if aws iam get-user --user-name "${USER_NAME}" >/dev/null 2>&1; then
    for KEY in $(aws iam list-access-keys --user-name "${USER_NAME}" --query 'AccessKeyMetadata[].AccessKeyId' --output text); do
      aws iam delete-access-key --user-name "${USER_NAME}" --access-key-id "${KEY}"
      echo "  Deleted access key: ${KEY}"
    done
    for PNAME in ${ENV_POLICY_NAMES} ${LEGACY_POLICY_NAMES}; do
      aws iam detach-user-policy --user-name "${USER_NAME}" --policy-arn "arn:aws:iam::${ACCOUNT_ID}:policy/${PNAME}" 2>/dev/null || true
    done
    aws iam delete-user --user-name "${USER_NAME}"
    echo "  Deleted IAM user: ${USER_NAME}"
  else
    echo "  ${USER_NAME} not found — skipping."
  fi
  # This env's own policies always; the old shared ones only once nothing is
  # attached to them (other envs deployed before per-env names still use them).
  for PNAME in ${ENV_POLICY_NAMES}; do
    delete_policy "${PNAME}"
  done
  for PNAME in ${LEGACY_POLICY_NAMES}; do
    ATTACHED=$(aws iam get-policy --policy-arn "arn:aws:iam::${ACCOUNT_ID}:policy/${PNAME}" --query 'Policy.AttachmentCount' --output text 2>/dev/null || true)
    if [[ "${ATTACHED}" == "0" ]]; then
      delete_policy "${PNAME}"
    elif [[ -n "${ATTACHED}" ]]; then
      echo "  (old shared policy ${PNAME} left in place — ${ATTACHED} other env(s) still use it)"
    fi
  done
else
  echo "Skipped."
fi

echo
echo "✓ Done."
