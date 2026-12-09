#!/bin/bash
# ================================================================================
# File: apply.sh
# ================================================================================
#
# Purpose:
#   Deploys the notes app behind an Application Load Balancer that signs
#   users in with Cognito.
#
#   Workflow:
#     - Validate tools, AWS credentials and the Route 53 zone (check_env.sh)
#     - Build the PyJWT Lambda layer (build_layer.sh)
#     - Apply 01-core: VPC, certificate, Cognito, DynamoDB, Lambdas, ALB
#     - Run validate.sh
#
# ================================================================================

export AWS_DEFAULT_REGION="us-east-1"

set -euo pipefail

cd "$(dirname "$0")"
source ./lab.env

# ================================================================================
# ENVIRONMENT PRE-CHECK
# ================================================================================
echo "NOTE: Running environment validation..."

./check_env.sh || {
  echo "ERROR: Environment validation failed. Exiting."
  exit 1
}

# ================================================================================
# LAMBDA LAYER
# ================================================================================
./build_layer.sh

# ================================================================================
# INFRASTRUCTURE
# ================================================================================
# The certificate waits for DNS validation, so the first apply takes a few
# minutes longer than later ones.
# --------------------------------------------------------------------------------
echo "NOTE: Building VPC, certificate, Cognito, Lambdas and ALB..."

cd 01-core
terraform init
terraform apply -auto-approve
cd ..

# ================================================================================
# POST-DEPLOYMENT VALIDATION
# ================================================================================
echo "NOTE: Running post-deployment validation..."
./validate.sh
