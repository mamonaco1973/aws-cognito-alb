#!/bin/bash
# ================================================================================
# File: validate.sh
# ================================================================================
#
# Purpose:
#   Checks, without signing in, that the load balancer guards the app:
#
#     1. http://  redirects to https://
#     2. GET /           redirects to the Cognito Hosted UI (no session)
#     3. GET /notes      401 (API routes deny instead of redirecting)
#     4. GET /whoami     401
#     5. GET /signed-out 200 (the one public page)
#     6. A hand-made request with a forged x-amzn-oidc-data header, sent
#        straight to list-notes-alb with "aws lambda invoke", is rejected
#        with 401 by the function's own signature check.
#
#   Then prints the URL to open in a browser.
# ================================================================================

export AWS_DEFAULT_REGION="us-east-1"

set -uo pipefail

cd "$(dirname "$0")"
source ./lab.env

# One terraform call for every output: each call costs a provider start-up.
TF_OUT=$(terraform -chdir=01-core output -json 2>/dev/null || echo '{}')
tf_out() { jq -r --arg k "$1" '.[$k].value // empty' <<< "${TF_OUT}"; }

APP_URL=$(tf_out app_url)
COGNITO_DOMAIN=$(tf_out cognito_domain)
ALB_ARN=$(tf_out alb_arn)
POOL_ID=$(tf_out user_pool_id)
CLIENT_ID=$(tf_out app_client_id)
ISSUER="https://cognito-idp.${AWS_DEFAULT_REGION}.amazonaws.com/${POOL_ID}"

if [[ -z "${APP_URL}" || -z "${COGNITO_DOMAIN}" ]]; then
  echo "ERROR: Could not read Terraform outputs from 01-core. Run ./apply.sh first."
  exit 1
fi

HOST="${APP_URL#https://}"
PASS=0
FAIL=0

result() {
  # result <ok 0|1> <label> <detail>
  if [[ "$1" -eq 0 ]]; then
    PASS=$((PASS + 1)); printf "  PASS  %-28s %s\n" "$2" "$3"
  else
    FAIL=$((FAIL + 1)); printf "  FAIL  %-28s %s\n" "$2" "$3"
  fi
}

# --------------------------------------------------------------------------------
# Wait for the new DNS name and the ALB to answer (a fresh ALB can take a
# minute or two after Terraform finishes).
# --------------------------------------------------------------------------------
echo "NOTE: Waiting for ${APP_URL} to answer..."
for i in $(seq 1 36); do
  code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "${APP_URL}/signed-out" || true)
  [[ "${code}" == "200" ]] && break
  sleep 5
done

# status_and_location <url> -> "<code> <location>"
probe() {
  curl -s -o /dev/null --max-time 10 -w '%{http_code} %{redirect_url}' "$1" || echo "000 "
}

read -r code loc <<< "$(probe "http://${HOST}/")"
[[ "${code}" == "301" && "${loc}" == https://${HOST}* ]]
result $? "http -> https" "${code} ${loc}"

read -r code loc <<< "$(probe "${APP_URL}/")"
[[ "${code}" == "302" && "${loc}" == "https://${COGNITO_DOMAIN}/oauth2/authorize"* ]]
result $? "GET / -> Hosted UI" "${code} ${loc%%\?*}"

read -r code loc <<< "$(probe "${APP_URL}/notes")"
[[ "${code}" == "401" ]]
result $? "GET /notes denied" "${code}"

read -r code loc <<< "$(probe "${APP_URL}/whoami")"
[[ "${code}" == "401" ]]
result $? "GET /whoami denied" "${code}"

read -r code loc <<< "$(probe "${APP_URL}/signed-out")"
[[ "${code}" == "200" ]]
result $? "GET /signed-out public" "${code}"

# --------------------------------------------------------------------------------
# Forged identity sent straight to a function. Every unsigned field is right
# (this ALB as signer, the real issuer and client), but no one outside AWS
# holds the ALB's signing key, so the signature cannot be; the function must
# refuse it.
# --------------------------------------------------------------------------------
b64url() { base64 -w0 | tr '+/' '-_' | tr -d '='; }

FORGED_HDR=$(printf '{"alg":"ES256","kid":"00000000-0000-0000-0000-000000000000","signer":"%s","iss":"%s","client":"%s","exp":9999999999}' "${ALB_ARN}" "${ISSUER}" "${CLIENT_ID}" | b64url)
FORGED_PAY=$(printf '{"sub":"someone-else","email":"attacker@example.com","exp":9999999999}' | b64url)
FORGED="${FORGED_HDR}.${FORGED_PAY}.AAAA"

EVENT=$(jq -n --arg tok "${FORGED}" '{
  httpMethod: "GET", path: "/notes", isBase64Encoded: false, body: "",
  headers: { "x-amzn-oidc-identity": "someone-else", "x-amzn-oidc-data": $tok }
}')

OUT=$(mktemp)
if aws lambda invoke --function-name list-notes-alb \
     --cli-binary-format raw-in-base64-out \
     --payload "${EVENT}" "${OUT}" > /dev/null 2>&1; then
  status=$(jq -r '.statusCode' "${OUT}")
  reason=$(jq -r '.body | fromjson | .error' "${OUT}" 2>/dev/null)
  [[ "${status}" == "401" ]]
  result $? "forged header rejected" "${status} ${reason}"
else
  result 1 "forged header rejected" "aws lambda invoke failed"
fi
rm -f "${OUT}"

# --------------------------------------------------------------------------------
# Summary
# --------------------------------------------------------------------------------
echo ""
echo "========================================================================"
echo "BUILD VALIDATION RESULTS"
echo "========================================================================"
echo "  Checks passed : ${PASS}"
echo "  Checks failed : ${FAIL}"
echo "  App           : ${APP_URL}"
echo "  Hosted UI     : https://${COGNITO_DOMAIN}"
echo "========================================================================"
echo "Open the app URL, choose Sign up on the"
echo "Cognito page, and confirm your email."
echo "========================================================================"

[[ "${FAIL}" -eq 0 ]]
