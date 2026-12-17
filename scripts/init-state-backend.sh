#!/usr/bin/env bash
# ──────────────────────────────────────────────────────────────────────────────
# init-state-backend.sh  —  AWS Terraform state bootstrap
#
# Usage:  ./scripts/init-state-backend.sh <ENV>
#
#   1. Creates (or verifies) the S3 bucket
#      ekai-terraform-state-<env>-<region>-<account ID>, with versioning,
#      AES256 encryption and public access blocked.
#   2. Writes the backend files for examples/self-deploy/{root,cicd}:
#        env/backend-<ENV>.tfbackend, env/backend-<ENV>-cicd.tfbackend
#   3. Copies the settings file (and a tls.source = "file" certificate) to
#      <env>/settings/ in the bucket, for self-deploy-destroy.sh to restore
#      env/ from on another machine. A certificate copied there before that
#      the settings no longer use is deleted.
#
# Idempotent.
# ──────────────────────────────────────────────────────────────────────────────
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

# ── Args ──────────────────────────────────────────────────────────────────────
if [[ $# -lt 1 ]]; then
  echo "Usage: $0 <ENV>"
  echo "  ENV  one of: dev, test, qa, staging, prod"
  exit 1
fi
ENV="$1"

for bin in aws terraform jq; do
  command -v "$bin" >/dev/null 2>&1 || { echo "ERROR: '$bin' is required but not installed."; exit 1; }
done

# ── Read region and env from the settings ─────────────────────────────────────
# shellcheck source=lib/config.sh
source "${SCRIPT_DIR}/lib/config.sh"
cfg_load "${ENV}"
REGION=$(cfg_get region)

# The settings' env, not the file name: cicd/main.tf's terraform_remote_state
# computes the bucket and key from var.env.
ENV_PREFIX=$(cfg_get env)
if [[ -z "${ENV_PREFIX}" ]]; then
  ENV_PREFIX="${ENV}"
fi

ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
BUCKET=$(cfg_bucket "${ENV_PREFIX}" "${REGION}" "${ACCOUNT_ID}")
echo "==> State bucket: ${BUCKET} (region: ${REGION})"

# ── Create or verify S3 bucket ────────────────────────────────────────────────
if aws s3api head-bucket --bucket "${BUCKET}" --region "${REGION}" 2>/dev/null; then
  echo "==> Bucket already exists — skipping creation."
else
  echo "==> Creating bucket..."
  # Recreating a bucket minutes after deleting it (destroy, then redeploy)
  # fails with OperationAborted for a couple of minutes. Retry only that.
  for attempt in $(seq 1 5); do
    CREATE_ERR=$(
      if [[ "${REGION}" == "us-east-1" ]]; then
        aws s3api create-bucket --bucket "${BUCKET}" --region "${REGION}" 2>&1
      else
        aws s3api create-bucket --bucket "${BUCKET}" --region "${REGION}" \
          --create-bucket-configuration LocationConstraint="${REGION}" 2>&1
      fi
    ) && { CREATE_ERR=""; break; }
    if ! echo "${CREATE_ERR}" | grep -q "OperationAborted"; then
      echo "${CREATE_ERR}" >&2
      exit 1
    fi
    echo "==> Bucket recently deleted and still settling (OperationAborted) -- retrying in 15s (attempt ${attempt}/5)..."
    sleep 15
  done
  if [[ -n "${CREATE_ERR}" ]]; then
    echo "${CREATE_ERR}" >&2
    echo "ERROR: bucket still not creatable after 5 attempts -- try again in a minute." >&2
    exit 1
  fi
fi

# ── Versioning ────────────────────────────────────────────────────────────────
echo "==> Enabling versioning..."
aws s3api put-bucket-versioning \
  --bucket "${BUCKET}" \
  --versioning-configuration Status=Enabled \
  --region "${REGION}"

# ── Encryption ────────────────────────────────────────────────────────────────
echo "==> Enabling AES256 encryption..."
aws s3api put-bucket-encryption \
  --bucket "${BUCKET}" \
  --region "${REGION}" \
  --server-side-encryption-configuration '{
    "Rules": [{
      "ApplyServerSideEncryptionByDefault": {
        "SSEAlgorithm": "AES256"
      },
      "BucketKeyEnabled": true
    }]
  }'

# ── Block public access ───────────────────────────────────────────────────────
echo "==> Blocking public access..."
aws s3api put-public-access-block \
  --bucket "${BUCKET}" \
  --region "${REGION}" \
  --public-access-block-configuration \
    "BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true"

# ── Backend files, and a copy of the settings ─────────────────────────────────
# The copy is what self-deploy-destroy.sh restores env/ from if it's lost
# (lib/config.sh).
ROOT_BACKEND_FILE="${REPO_ROOT}/env/backend-${ENV}.tfbackend"
CICD_BACKEND_FILE="${REPO_ROOT}/env/backend-${ENV}-cicd.tfbackend"
cfg_write_backend "${ENV}" "${BUCKET}" "${REGION}" "${ENV_PREFIX}"
if ! cfg_backup "${BUCKET}" "${REGION}"; then
  echo "ERROR: couldn't copy ${CFG_FILE} into s3://${BUCKET}."
  exit 1
fi
echo "==> Settings copied to s3://${BUCKET}/${ENV_PREFIX}/settings/."

echo ""
echo "✓ Done. Backend files written to ${ROOT_BACKEND_FILE} and ${CICD_BACKEND_FILE}"
echo ""
echo "Apply, in order (the repo root and cicd/ are Terraform modules, not"
echo "applyable directly — examples/self-deploy/{root,cicd} are the actual"
echo "state-holding root configs that wrap them):"
echo "  cd examples/self-deploy/root"
echo "  terraform init -backend-config=../../../env/backend-${ENV}.tfbackend"
echo "  terraform apply -var-file=$(cfg_var_file)"
echo "  cd ../cicd"
echo "  terraform init -backend-config=../../../env/backend-${ENV}-cicd.tfbackend"
echo "  terraform apply -var-file=$(cfg_var_file)"
