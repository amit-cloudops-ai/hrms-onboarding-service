#!/usr/bin/env bash
# Non-interactive bootstrap of the HRMS team-dev environment into an EMPTY account/region.
# Production-hardening sprint: recreates the stacks removed after evaluation.
# For updates of an existing environment keep using infra/deploy-team-dev.sh.
#
#   HR_ADMIN_EMAIL=you@example.com COMPLETION_EMAIL_SOURCE=verified@example.com \
#     bash infra/bootstrap-team-dev.sh
set -euo pipefail
cd "$(dirname "$0")/.."
REGION="${AWS_REGION:-us-east-1}"
ACCOUNT_ID="$(aws sts get-caller-identity --query Account --output text)"
HR_ADMIN_EMAIL="${HR_ADMIN_EMAIL:?Set HR_ADMIN_EMAIL}"
COMPLETION_EMAIL_SOURCE="${COMPLETION_EMAIL_SOURCE:?Set COMPLETION_EMAIL_SOURCE to a verified SES identity}"
COGNITO_DOMAIN_PREFIX="${COGNITO_DOMAIN_PREFIX:-hrms-team-$ACCOUNT_ID}"
HOSTING_STACK="${HOSTING_STACK:-hrms-team-hosting}"

out(){ aws cloudformation describe-stacks --stack-name "$1" --region "$REGION" --query "Stacks[0].Outputs[?OutputKey=='$2'].OutputValue | [0]" --output text; }
sam_stack(){ local template="$1" dir="$2" stack="$3"; shift 3
  sam build --template-file "$template" --build-dir "$dir" >/dev/null
  sam deploy --template-file "$dir/template.yaml" --stack-name "$stack" --region "$REGION" --resolve-s3 \
    --capabilities CAPABILITY_IAM --no-fail-on-empty-changeset --tags Project=hrms-onboarding Environment=team \
    --parameter-overrides "$@"; }

echo "== hosting ($HOSTING_STACK)"
aws cloudformation deploy --template-file infra/team-dev-hosting.yaml --stack-name "$HOSTING_STACK" --region "$REGION" \
  --no-fail-on-empty-changeset --tags Project=hrms-onboarding Environment=team
PORTAL_ORIGIN="$(out "$HOSTING_STACK" PortalUrl)"; DASHBOARD_ORIGIN="$(out "$HOSTING_STACK" DashboardUrl)"
CALLBACK_URLS="$PORTAL_ORIGIN/,$DASHBOARD_ORIGIN/"

echo "== foundation"
aws cloudformation deploy --template-file infra/team-dev-foundation.yaml --stack-name hrms-team-foundation --region "$REGION" \
  --no-fail-on-empty-changeset --tags Project=hrms-onboarding Environment=team --parameter-overrides Environment=team \
  EnablePointInTimeRecovery=false CognitoDomainPrefix="$COGNITO_DOMAIN_PREFIX" \
  CognitoCallbackUrls="$CALLBACK_URLS" CognitoLogoutUrls="$CALLBACK_URLS"
EMPLOYEES_TABLE="$(out hrms-team-foundation EmployeesTableName)"; STAGES_TABLE="$(out hrms-team-foundation OnboardingStagesTableName)"
DOCUMENTS_TABLE="$(out hrms-team-foundation DocumentsTableName)"; USER_POOL_ID="$(out hrms-team-foundation UserPoolId)"
USER_POOL_CLIENT_ID="$(out hrms-team-foundation UserPoolClientId)"

echo "== services"
sam_stack services/stages/template.yaml .aws-sam/team-wp4 hrms-team-wp4 Mode=simulated StagesTableName="$STAGES_TABLE"
STAGES_FUNCTION_NAME="$(out hrms-team-wp4 StagesFunctionName)"
sam_stack services/workflow/template.yaml .aws-sam/team-wp2 hrms-team-wp2 Mode=simulated StagesTableName="$STAGES_TABLE" \
  EmployeesTableName="$EMPLOYEES_TABLE" StagesFunctionName="$STAGES_FUNCTION_NAME" NotificationEmail="$HR_ADMIN_EMAIL" \
  CompletionEmailSource="$COMPLETION_EMAIL_SOURCE"
STATE_MACHINE_ARN="$(out hrms-team-wp2 StateMachineArn)"; WORKFLOW_FUNCTION_NAME="$(out hrms-team-wp2 WorkflowFunctionName)"
sam_stack services/documents/template.yaml .aws-sam/team-wp3 hrms-team-wp3 EmployeesTableName="$EMPLOYEES_TABLE" \
  DocumentsTableName="$DOCUMENTS_TABLE" WorkflowFunctionName="$WORKFLOW_FUNCTION_NAME" UploadAllowedOrigin="$PORTAL_ORIGIN" \
  NotificationEmail="$HR_ADMIN_EMAIL"
DOCUMENTS_FUNCTION_NAME="$(out hrms-team-wp3 DocumentsFunctionName)"
sam_stack services/api/template.yaml .aws-sam/team-api hrms-team-api CognitoUserPoolId="$USER_POOL_ID" \
  CognitoAppClientId="$USER_POOL_CLIENT_ID" EmployeesTableName="$EMPLOYEES_TABLE" StagesTableName="$STAGES_TABLE" \
  DocumentsTableName="$DOCUMENTS_TABLE" StateMachineArn="$STATE_MACHINE_ARN" DocumentsFunctionName="$DOCUMENTS_FUNCTION_NAME" \
  StagesFunctionName="$STAGES_FUNCTION_NAME" PortalOrigin="$PORTAL_ORIGIN" DashboardOrigin="$DASHBOARD_ORIGIN"

printf '\nHRMS TEAM-DEV BOOTSTRAPPED\nAPI: %s\nPortal: %s\nDashboard: %s\nUser pool: %s\n' \
  "$(out hrms-team-api ApiEndpoint)" "$PORTAL_ORIGIN" "$DASHBOARD_ORIGIN" "$USER_POOL_ID"

# Publish both SPAs to the hosting stack created above (single stack owns buckets + distributions).
# Skip with PUBLISH_FRONTENDS=0 (for example when only the backend changed).
if [[ "${PUBLISH_FRONTENDS:-1}" == "1" ]]; then
  API_URL="$(out hrms-team-api ApiEndpoint)"; COGNITO_DOMAIN="$(out hrms-team-foundation CognitoHostedUiDomain)"
  for app in portal hr-dashboard; do
    if [[ "$app" == portal ]]; then origin="$PORTAL_ORIGIN"; prefix=Portal; else origin="$DASHBOARD_ORIGIN"; prefix=Dashboard; fi
    printf 'VITE_USE_MOCK=false\nVITE_API_BASE_URL=%s\nVITE_COGNITO_DOMAIN=%s\nVITE_COGNITO_CLIENT_ID=%s\nVITE_COGNITO_REDIRECT_URI=%s/\nVITE_COGNITO_LOGOUT_URI=%s/\n' \
      "$API_URL" "$COGNITO_DOMAIN" "$USER_POOL_CLIENT_ID" "$origin" "$origin" > "frontend/$app/.env.production"
    (cd "frontend/$app" && npm ci && npm run build)
    aws s3 sync "frontend/$app/dist" "s3://$(out "$HOSTING_STACK" "${prefix}BucketName")" --delete --region "$REGION"
    aws cloudfront create-invalidation --distribution-id "$(out "$HOSTING_STACK" "${prefix}DistributionId")" --paths "/*" >/dev/null
    echo "$app published to $origin"
  done
fi
