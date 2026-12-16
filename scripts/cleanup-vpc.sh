#!/bin/bash
# ============================================================================
# VPC Orphan Cleanup Script
# ============================================================================
# Deletes what Kubernetes controllers (ALB controller, EKS CNI, VPC
# endpoints) left in the VPC, outside Terraform, when a destroy fails with
#   DependencyViolation: The subnet '...' has dependencies
#   DependencyViolation: Network ... has some mapped public address(es)
#
# Usage:  ./scripts/cleanup-vpc.sh <vpc-id> <region> [<env>]
#   <env>: the settings' env value; when given, the VPC must be tagged
#   Name=<env>-vpc exactly, not just any Name=*-vpc.
# ============================================================================

set -euo pipefail

VPC_ID="${1:?Usage: $0 <vpc-id> <region> [<env>]}"
REGION="${2:?Usage: $0 <vpc-id> <region> [<env>]}"
ENV_NAME="${3:-}"

# Only for a VPC this repo created (tagged Name=<env>-vpc,
# ManagedBy=Terraform): everything below is VPC-wide, and in a client's own
# VPC would delete their load balancers and security groups too.
VPC_TAGS=$(aws ec2 describe-vpcs --vpc-ids "$VPC_ID" --region "$REGION" \
  --query 'Vpcs[0].Tags' --output json 2>/dev/null || echo "null")
if ! echo "$VPC_TAGS" | jq -e --arg name "${ENV_NAME:+${ENV_NAME}-vpc}" 'any(.[]?; .Key == "ManagedBy" and .Value == "Terraform")
    and any(.[]?; .Key == "Name" and (if $name == "" then (.Value | endswith("-vpc")) else .Value == $name end))' >/dev/null 2>&1; then
  echo "ERROR: $VPC_ID doesn't look like a VPC this repo created (no Name=${ENV_NAME:-<env>}-vpc and"
  echo "ManagedBy=Terraform tags, or it couldn't be read). Not touching it: this script"
  echo "deletes every load balancer and security group in the VPC."
  exit 1
fi

echo "==========================================="
echo "  K8s Orphan Cleanup: $VPC_ID ($REGION)"
echo "==========================================="

# ── Step 1: Delete ALBs/NLBs created by ALB Controller ───────────────────────
echo ""
echo "[1/4] Deleting Load Balancers in VPC..."
LBS=$(aws elbv2 describe-load-balancers \
  --query "LoadBalancers[?VpcId=='$VPC_ID'].LoadBalancerArn" \
  --output text --region "$REGION" 2>/dev/null || true)

if [ -n "$LBS" ]; then
  for ARN in $LBS; do
    echo "  Deleting: $ARN"
    aws elbv2 delete-load-balancer --load-balancer-arn "$ARN" --region "$REGION" 2>/dev/null || true
  done
  echo "  Waiting 90s for ALB deletion and ENI release..."
  sleep 90
else
  echo "  No load balancers found."
fi

# ── Step 2: Delete VPC Interface Endpoints ────────────────────────────────────
echo ""
echo "[2/4] Deleting VPC Interface Endpoints..."

# 'deleting' too: one from an earlier failed destroy can still hold ENIs.
ENDPOINTS=$(aws ec2 describe-vpc-endpoints \
  --filters "Name=vpc-id,Values=$VPC_ID" \
  --query 'VpcEndpoints[?State!=`deleted`].VpcEndpointId' \
  --output text --region "$REGION" 2>/dev/null || true)

if [ -n "$ENDPOINTS" ]; then
  echo "  Found endpoints: $ENDPOINTS"
  DELETABLE=$(aws ec2 describe-vpc-endpoints \
    --filters "Name=vpc-id,Values=$VPC_ID" \
    --query 'VpcEndpoints[?State==`available` || State==`pending`].VpcEndpointId' \
    --output text --region "$REGION" 2>/dev/null || true)
  for EP in $DELETABLE; do
    echo "  Deleting: $EP"
    aws ec2 delete-vpc-endpoints --vpc-endpoint-ids "$EP" --region "$REGION" 2>/dev/null || true
  done
  echo "  Waiting 90s for endpoint ENIs to release..."
  sleep 90
  REMAINING=$(aws ec2 describe-network-interfaces \
    --filters "Name=vpc-id,Values=$VPC_ID" \
              "Name=interface-type,Values=vpc_endpoint" \
    --query 'NetworkInterfaces[*].NetworkInterfaceId' \
    --output text --region "$REGION" 2>/dev/null || true)
  if [ -n "$REMAINING" ]; then
    echo "  Endpoint ENIs still present, waiting 60s more..."
    sleep 60
  fi
else
  echo "  No VPC Interface Endpoints found."
fi

# ── Step 3: Delete K8s-created Security Groups ───────────────────────────────
# The ALB controller's frontend and backend SGs reference each other, so
# neither deletes until the SG-to-SG rules are revoked.
echo ""
echo "[3/4] Deleting K8s-created Security Groups (tagged kubernetes.io/cluster/*)..."
K8S_SGS=$(aws ec2 describe-security-groups \
  --filters "Name=vpc-id,Values=$VPC_ID" \
             "Name=tag-key,Values=kubernetes.io/cluster/*" \
  --query 'SecurityGroups[*].GroupId' \
  --output text --region "$REGION" 2>/dev/null || true)

ALB_SGS=$(aws ec2 describe-security-groups \
  --filters "Name=vpc-id,Values=$VPC_ID" \
             "Name=tag-key,Values=elbv2.k8s.aws/cluster" \
  --query 'SecurityGroups[*].GroupId' \
  --output text --region "$REGION" 2>/dev/null || true)

ALL_K8S_SGS="$K8S_SGS $ALB_SGS"

for SG in $ALL_K8S_SGS; do
  [ -z "$SG" ] && continue
  INGRESS=$(aws ec2 describe-security-groups --group-ids "$SG" --region "$REGION" \
    --query 'SecurityGroups[0].IpPermissions[?UserIdGroupPairs!=`[]`]' \
    --output json 2>/dev/null || echo "[]")
  if [ "$INGRESS" != "[]" ] && [ "$INGRESS" != "null" ] && [ -n "$INGRESS" ]; then
    aws ec2 revoke-security-group-ingress \
      --group-id "$SG" --ip-permissions "$INGRESS" \
      --region "$REGION" 2>/dev/null || true
  fi
  EGRESS=$(aws ec2 describe-security-groups --group-ids "$SG" --region "$REGION" \
    --query 'SecurityGroups[0].IpPermissionsEgress[?UserIdGroupPairs!=`[]`]' \
    --output json 2>/dev/null || echo "[]")
  if [ "$EGRESS" != "[]" ] && [ "$EGRESS" != "null" ] && [ -n "$EGRESS" ]; then
    aws ec2 revoke-security-group-egress \
      --group-id "$SG" --ip-permissions "$EGRESS" \
      --region "$REGION" 2>/dev/null || true
  fi
done

for SG in $ALL_K8S_SGS; do
  [ -z "$SG" ] && continue
  echo "  Deleting: $SG"
  aws ec2 delete-security-group --group-id "$SG" --region "$REGION" 2>/dev/null || true
done

if [ -z "$(echo "$ALL_K8S_SGS" | tr -d ' ')" ]; then
  echo "  No K8s-created security groups found."
fi

# ── Step 4: Delete any remaining non-default security groups ─────────────────
# AWS-managed SGs (e.g. GuardDutyManagedSecurityGroup) block VPC deletion too.
echo ""
echo "[4/5] Deleting remaining non-default security groups..."
REMAINING_SGS=$(aws ec2 describe-security-groups \
  --filters "Name=vpc-id,Values=$VPC_ID" \
  --query 'SecurityGroups[?GroupName!=`default`].GroupId' \
  --output text --region "$REGION" 2>/dev/null || true)

for SG in $REMAINING_SGS; do
  [ -z "$SG" ] && continue
  INGRESS=$(aws ec2 describe-security-groups --group-ids "$SG" --region "$REGION" \
    --query 'SecurityGroups[0].IpPermissions[?UserIdGroupPairs!=`[]`]' \
    --output json 2>/dev/null || echo "[]")
  if [ "$INGRESS" != "[]" ] && [ "$INGRESS" != "null" ] && [ -n "$INGRESS" ]; then
    aws ec2 revoke-security-group-ingress \
      --group-id "$SG" --ip-permissions "$INGRESS" \
      --region "$REGION" 2>/dev/null || true
  fi
  echo "  Deleting: $SG"
  aws ec2 delete-security-group --group-id "$SG" --region "$REGION" 2>/dev/null || true
done

if [ -z "$(echo "$REMAINING_SGS" | tr -d ' \t')" ]; then
  echo "  No remaining security groups found."
fi

# ── Step 5: Delete orphan ENIs (available, not attached to anything) ──────────
echo ""
echo "[5/5] Deleting orphan ENIs in 'available' state..."
ENIS=$(aws ec2 describe-network-interfaces \
  --filters "Name=vpc-id,Values=$VPC_ID" \
            "Name=status,Values=available" \
  --query 'NetworkInterfaces[*].NetworkInterfaceId' \
  --output text --region "$REGION" 2>/dev/null || true)

if [ -n "$ENIS" ]; then
  for ENI in $ENIS; do
    echo "  Deleting: $ENI"
    aws ec2 delete-network-interface --network-interface-id "$ENI" --region "$REGION" 2>/dev/null || true
  done
else
  echo "  No orphan ENIs found."
fi

echo ""
echo "==========================================="
echo "  Cleanup complete."
echo "==========================================="
