#!/bin/bash
# ================================================================================
# File: destroy.sh
# ================================================================================
#
# Purpose:
#   Tears down everything apply.sh built. Cognito users, notes in DynamoDB
#   and the Route 53 records the lab added all go with it; the hosted zone
#   itself is left alone.
#
# ================================================================================

export AWS_DEFAULT_REGION="us-east-1"

set -euo pipefail

cd "$(dirname "$0")"
source ./lab.env

# Terraform reads the layer archive even on destroy; rebuild it if a fresh
# clone or a cleanup removed it.
if [[ ! -d 01-core/build/layer/python ]]; then
  ./build_layer.sh
fi

echo "NOTE: Destroying ALB, Lambdas, Cognito, certificate and VPC..."

cd 01-core
terraform init
terraform destroy -auto-approve
cd ..

echo "NOTE: Infrastructure teardown complete."
