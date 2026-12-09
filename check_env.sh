#!/bin/bash
# ================================================================================
# File: check_env.sh
# ================================================================================
#
# Purpose:
#   Checks the tools apply.sh needs, the AWS credentials, and that the Route 53
#   zone named in lab.env exists in this account.
# ================================================================================

source "$(dirname "$0")/lab.env"

echo "NOTE: Validating that required commands are found in your PATH."
commands=("aws" "terraform" "jq" "curl" "python3")

all_found=true

for cmd in "${commands[@]}"; do
  if ! command -v "$cmd" &> /dev/null; then
    echo "ERROR: $cmd is not found in the current PATH."
    all_found=false
  else
    echo "NOTE: $cmd is found in the current PATH."
  fi
done

# pip builds the PyJWT layer the Lambda functions use.
if ! python3 -m pip --version &> /dev/null; then
  echo "ERROR: pip is not available (python3 -m pip)."
  all_found=false
else
  echo "NOTE: pip is available."
fi

if [ "$all_found" = true ]; then
  echo "NOTE: All required commands are available."
else
  echo "ERROR: One or more commands are missing."
  exit 1
fi

echo "NOTE: Checking AWS cli connection."

if ! aws sts get-caller-identity --query "Account" --output text > /dev/null; then
  echo "ERROR: Failed to connect to AWS. Please check your credentials and environment variables."
  exit 1
fi
echo "NOTE: Successfully logged into AWS."

echo "NOTE: Checking Route 53 hosted zone ${ZONE_NAME}."

ZONE_ID=$(aws route53 list-hosted-zones-by-name \
  --dns-name "${ZONE_NAME}." \
  --query "HostedZones[?Name=='${ZONE_NAME}.' && Config.PrivateZone==\`false\`].Id | [0]" \
  --output text)

if [[ -z "${ZONE_ID}" || "${ZONE_ID}" == "None" ]]; then
  echo "ERROR: No public hosted zone named ${ZONE_NAME} in this account."
  echo "       Set ZONE_NAME in lab.env to a zone you own."
  exit 1
fi
echo "NOTE: Found zone ${ZONE_NAME} (${ZONE_ID##*/}); app will be https://${HOST_NAME}.${ZONE_NAME}"
