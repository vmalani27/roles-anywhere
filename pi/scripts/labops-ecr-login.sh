#!/usr/bin/env bash
set -euo pipefail

# Invoked by the `runner` user via sudoers rule as `labops-broker`.
# Uses aws_signing_helper credential-process (15-min STS session) and prints
# an ECR login password from ECR_REGION to stdout for `docker login --password-stdin`.
RUN_DIR="${RUN_DIR:-/run/labops}"
LEAF_CRT="${RUN_DIR}/ra.crt"
LEAF_KEY="${RUN_DIR}/ra.key"
HELPER_BIN="${HELPER_BIN:-/usr/local/bin/aws_signing_helper}"
RA_REGION="${RA_REGION:-ap-south-1}"
ECR_REGION="${ECR_REGION:-ap-south-1}"

: "${TRUST_ANCHOR_ARN:?TRUST_ANCHOR_ARN must be set}"
: "${PROFILE_ARN:?PROFILE_ARN must be set}"
: "${ROLE_ARN:?ROLE_ARN must be set}"

[ -f "$LEAF_CRT" ] || { echo "ERROR: Missing $LEAF_CRT — run labops-renew-leaf first." >&2; exit 1; }
[ -f "$LEAF_KEY" ] || { echo "ERROR: Missing $LEAF_KEY — run labops-renew-leaf first." >&2; exit 1; }

CREDS_JSON=$("$HELPER_BIN" credential-process \
    --certificate "$LEAF_CRT" \
    --private-key "$LEAF_KEY" \
    --trust-anchor-arn "$TRUST_ANCHOR_ARN" \
    --profile-arn "$PROFILE_ARN" \
    --role-arn "$ROLE_ARN" \
    --region "$RA_REGION")

AWS_ACCESS_KEY_ID=$(echo "$CREDS_JSON" | jq -r '.AccessKeyId') \
AWS_SECRET_ACCESS_KEY=$(echo "$CREDS_JSON" | jq -r '.SecretAccessKey') \
AWS_SESSION_TOKEN=$(echo "$CREDS_JSON" | jq -r '.SessionToken') \
aws ecr get-login-password --region "$ECR_REGION"
