#!/usr/bin/env bash
# Bootstrap the CloudCost backend on a fresh EKS cluster + RDS instance.
#
#   1. Set the three variables below (or export them before running).
#   2. bash scripts/bootstrap-k8s-env.sh
#
# Safe to re-run: every step skips what already exists. Re-run it after the
# RDS master password rotates to refresh the Kubernetes Secret.
#
# What it does:
#   - points kubectl at the cluster
#   - reads the RDS endpoint and master credentials (from Secrets Manager)
#   - opens port 5432 from the EKS cluster security group to RDS
#   - creates the application database
#   - creates a public S3 bucket and uploads the CloudFormation templates
#   - creates the CloudCostBackendRole IAM role + EKS Pod Identity link
#   - writes backend.env and turns it into the Kubernetes Secret "api-env"
#   - applies your manifest (optional) and restarts the api Deployment
set -euo pipefail

# ================= EDIT THESE =================
REGION="${REGION:-ap-southeast-2}"
CLUSTER="${CLUSTER:-}"                  # EKS cluster name
RDS_INSTANCE_ID="${RDS_INSTANCE_ID:-}"  # RDS "DB identifier", not the endpoint
DOMAIN="${DOMAIN:-cloudcosting.tech}"   # public domain the app is served on
# ================= optional ===================
NS="${NS:-app}"
DEPLOYMENT="${DEPLOYMENT:-api}"
DB_NAME="${DB_NAME:-cost_analyzer}"
SECRET_NAME="${SECRET_NAME:-api-env}"
SA_NAME="${SA_NAME:-cloudcost-backend}"
ROLE_NAME="${ROLE_NAME:-CloudCostBackendRole}"
MANIFEST="${MANIFEST:-}"                # e.g. ~/k8s/api.yaml - applied at the end if set
OPEN_RDS_SG="${OPEN_RDS_SG:-true}"      # allow 5432 from the cluster SG to the RDS SG
ENV_FILE="${ENV_FILE:-$HOME/cloudcost/backend.env}"
# OPENROUTER_API_KEY: export it first, or you will be prompted (Enter = skip AI).
# ==============================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TEMPLATES_DIR="$SCRIPT_DIR/../backend/cloudformation"

step() { printf '\n\033[1;34m== %s\033[0m\n' "$*"; }
ok()   { printf '   \033[32mok\033[0m  %s\n' "$*"; }
warn() { printf '   \033[33m!!\033[0m  %s\n' "$*"; }
die()  { printf '\n\033[31mERROR:\033[0m %s\n' "$*" >&2; exit 1; }

# ---------- 0. checks ----------
step "0. Checks"
for cmd in aws kubectl python3 openssl curl; do
  command -v "$cmd" >/dev/null || die "'$cmd' is not installed."
done
[ -n "$CLUSTER" ]         || die "Set CLUSTER (EKS cluster name) at the top of the script."
[ -n "$RDS_INSTANCE_ID" ] || die "Set RDS_INSTANCE_ID (RDS DB identifier) at the top of the script."
[ -d "$TEMPLATES_DIR" ]   || die "CloudFormation templates not found at $TEMPLATES_DIR"

ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
BUCKET="${BUCKET:-cloudcosting-cfn-templates-$ACCOUNT_ID}"
ROLE_ARN="arn:aws:iam::$ACCOUNT_ID:role/$ROLE_NAME"
ok "AWS account $ACCOUNT_ID, region $REGION"

aws eks update-kubeconfig --name "$CLUSTER" --region "$REGION" >/dev/null
kubectl create namespace "$NS" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
ok "kubectl -> $CLUSTER, namespace $NS"

# ---------- 1. RDS details + credentials ----------
step "1. RDS details"
read -r DB_HOST DB_PORT DB_USER SECRET_ARN RDS_SG RDS_VPC < <(
  aws rds describe-db-instances --region "$REGION" --db-instance-identifier "$RDS_INSTANCE_ID" \
    --query 'DBInstances[0].[Endpoint.Address,Endpoint.Port,MasterUsername,MasterUserSecret.SecretArn,VpcSecurityGroups[0].VpcSecurityGroupId,DBSubnetGroup.VpcId]' \
    --output text)
[ -n "${DB_HOST:-}" ] || die "RDS instance '$RDS_INSTANCE_ID' not found in $REGION."
[ "$DB_HOST" != "None" ] || die "RDS instance has no endpoint yet (still creating?)."
ok "endpoint $DB_HOST:$DB_PORT"

if [ "$SECRET_ARN" != "None" ]; then
  mapfile -t CREDS < <(
    aws secretsmanager get-secret-value --region "$REGION" --secret-id "$SECRET_ARN" \
      --query SecretString --output text |
    python3 -c 'import sys,json; d=json.load(sys.stdin); print(d["username"]); print(d["password"])')
  DB_USER="${CREDS[0]}"; DB_PASSWORD="${CREDS[1]}"
  ok "credentials for '$DB_USER' read from Secrets Manager"
else
  read -rsp "   RDS password for '$DB_USER': " DB_PASSWORD; echo
fi

# ---------- 2. network: EKS -> RDS ----------
step "2. Network EKS -> RDS (port $DB_PORT)"
read -r CLUSTER_SG CLUSTER_VPC < <(
  aws eks describe-cluster --region "$REGION" --name "$CLUSTER" \
    --query 'cluster.resourcesVpcConfig.[clusterSecurityGroupId,vpcId]' --output text)
[ "$CLUSTER_VPC" = "$RDS_VPC" ] || warn "RDS ($RDS_VPC) and EKS ($CLUSTER_VPC) are in different VPCs - you need peering."
if [ "$OPEN_RDS_SG" = "true" ]; then
  if aws ec2 authorize-security-group-ingress --region "$REGION" --group-id "$RDS_SG" \
       --protocol tcp --port "$DB_PORT" --source-group "$CLUSTER_SG" >/dev/null 2>"/tmp/sg.err.$$"; then
    ok "added rule: $RDS_SG allows $DB_PORT from $CLUSTER_SG"
  elif grep -q "InvalidPermission.Duplicate" "/tmp/sg.err.$$"; then
    ok "rule already exists"
  else
    cat "/tmp/sg.err.$$"; rm -f "/tmp/sg.err.$$"; die "Could not update the RDS security group."
  fi
  rm -f "/tmp/sg.err.$$"
fi

# ---------- 3. database ----------
step "3. Database '$DB_NAME'"
out=$(kubectl run "pgsetup-$RANDOM" -n "$NS" --rm -i --quiet --restart=Never \
        --image=postgres:16-alpine --pod-running-timeout=3m \
        --env="PGPASSWORD=$DB_PASSWORD" --env=PGCONNECT_TIMEOUT=15 -- \
        psql "host=$DB_HOST port=$DB_PORT user=$DB_USER dbname=postgres sslmode=require" \
        -c "CREATE DATABASE \"$DB_NAME\";" 2>&1) || true
if grep -q "already exists" <<<"$out"; then
  ok "already exists"
elif grep -q "CREATE DATABASE" <<<"$out"; then
  ok "created"
else
  echo "$out"
  die "Could not reach/create the database. Timeout = security group/VPC; auth error = credentials."
fi

# ---------- 4. S3 bucket with CloudFormation templates ----------
step "4. S3 bucket $BUCKET"
if aws s3api head-bucket --bucket "$BUCKET" 2>/dev/null; then
  ok "bucket exists"
else
  if [ "$REGION" = "us-east-1" ]; then
    aws s3api create-bucket --bucket "$BUCKET" --region "$REGION" >/dev/null
  else
    aws s3api create-bucket --bucket "$BUCKET" --region "$REGION" \
      --create-bucket-configuration LocationConstraint="$REGION" >/dev/null
  fi
  ok "bucket created"
fi
aws s3api put-public-access-block --bucket "$BUCKET" --region "$REGION" --public-access-block-configuration \
  BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=false,RestrictPublicBuckets=false
aws s3api put-bucket-policy --bucket "$BUCKET" --region "$REGION" --policy \
  "{\"Version\":\"2012-10-17\",\"Statement\":[{\"Sid\":\"PublicReadTemplates\",\"Effect\":\"Allow\",\"Principal\":\"*\",\"Action\":\"s3:GetObject\",\"Resource\":\"arn:aws:s3:::$BUCKET/*.yaml\"}]}"
aws s3 cp "$TEMPLATES_DIR/" "s3://$BUCKET/" --recursive --exclude "*" --include "*.yaml" \
  --region "$REGION" --only-show-errors
TEMPLATE_URL="https://$BUCKET.s3.$REGION.amazonaws.com/cloudcost-template-readonly-policy-v4.yaml"
sleep 2
code=$(curl -s -o /dev/null -w '%{http_code}' "$TEMPLATE_URL")
[ "$code" = "200" ] && ok "template public: $TEMPLATE_URL" || warn "template returned HTTP $code: $TEMPLATE_URL"

# ---------- 5. IAM role + Pod Identity ----------
step "5. IAM role $ROLE_NAME + Pod Identity"
TRUST='{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"Service":"pods.eks.amazonaws.com"},"Action":["sts:AssumeRole","sts:TagSession"]}]}'
PERMS='{"Version":"2012-10-17","Statement":[{"Sid":"AssumeCustomerReadOnlyRoles","Effect":"Allow","Action":"sts:AssumeRole","Resource":"arn:aws:iam::*:role/CloudCost*"}]}'
if aws iam get-role --role-name "$ROLE_NAME" >/dev/null 2>&1; then
  aws iam update-assume-role-policy --role-name "$ROLE_NAME" --policy-document "$TRUST"
  ok "role exists (trust policy refreshed)"
else
  aws iam create-role --role-name "$ROLE_NAME" --assume-role-policy-document "$TRUST" >/dev/null
  ok "role created"
fi
aws iam put-role-policy --role-name "$ROLE_NAME" --policy-name AssumeCustomerRoles --policy-document "$PERMS"

if ! aws eks describe-addon --region "$REGION" --cluster-name "$CLUSTER" \
       --addon-name eks-pod-identity-agent >/dev/null 2>&1; then
  aws eks create-addon --region "$REGION" --cluster-name "$CLUSTER" \
    --addon-name eks-pod-identity-agent >/dev/null
  ok "installing eks-pod-identity-agent..."
fi
aws eks wait addon-active --region "$REGION" --cluster-name "$CLUSTER" --addon-name eks-pod-identity-agent
ok "eks-pod-identity-agent active"

kubectl create serviceaccount "$SA_NAME" -n "$NS" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
ASSOC_ID=$(aws eks list-pod-identity-associations --region "$REGION" --cluster-name "$CLUSTER" \
  --namespace "$NS" --service-account "$SA_NAME" --query 'associations[0].associationId' --output text)
if [ "$ASSOC_ID" = "None" ] || [ -z "$ASSOC_ID" ]; then
  aws eks create-pod-identity-association --region "$REGION" --cluster-name "$CLUSTER" \
    --namespace "$NS" --service-account "$SA_NAME" --role-arn "$ROLE_ARN" >/dev/null
  ok "linked $NS/$SA_NAME -> $ROLE_NAME"
else
  aws eks update-pod-identity-association --region "$REGION" --cluster-name "$CLUSTER" \
    --association-id "$ASSOC_ID" --role-arn "$ROLE_ARN" >/dev/null
  ok "link exists ($NS/$SA_NAME -> $ROLE_NAME)"
fi

# ---------- 6. backend.env -> Kubernetes Secret ----------
step "6. Secret $SECRET_NAME"
JWT_SECRET=""
if [ -f "$ENV_FILE" ]; then   # keep the old JWT secret so users stay logged in
  JWT_SECRET=$(grep -E '^JWT_SECRET=' "$ENV_FILE" | head -1 | cut -d= -f2- || true)
fi
[ "${#JWT_SECRET}" -ge 32 ] || JWT_SECRET=$(openssl rand -base64 48 | tr -d '\n')

if [ -z "${OPENROUTER_API_KEY:-}" ]; then
  read -rsp "   OpenRouter API key (Enter to skip): " OPENROUTER_API_KEY; echo
fi

mkdir -p "$(dirname "$ENV_FILE")"
umask 077
{
  echo "APP_ENV=production"
  echo "FRONTEND_URL=https://$DOMAIN"
  echo "ALLOWED_HOSTS=$DOMAIN,www.$DOMAIN,api-svc,backend,localhost,127.0.0.1"
  echo "JWT_SECRET=$JWT_SECRET"
  echo "JWT_EXPIRES_MINUTES=720"
  echo "DB_HOST=$DB_HOST"
  echo "DB_PORT=$DB_PORT"
  echo "DB_NAME=$DB_NAME"
  echo "DB_USER=$DB_USER"
  echo "DB_PASSWORD=$DB_PASSWORD"
  echo "DB_SSLMODE=require"
  [ -n "$OPENROUTER_API_KEY" ] && echo "OPENROUTER_API_KEY=$OPENROUTER_API_KEY"
  echo "OPENROUTER_MODEL=openrouter/free"
  echo "OPENROUTER_SITE_URL=https://$DOMAIN"
  echo "AWS_DEFAULT_REGION=$REGION"
  echo "CLOUDCOST_BACKEND_ROLE_ARN=$ROLE_ARN"
  echo "AWS_CLOUDFORMATION_TEMPLATE_V4_URL=$TEMPLATE_URL"
} > "$ENV_FILE"
ok "wrote $ENV_FILE"

kubectl create secret generic "$SECRET_NAME" -n "$NS" --from-env-file="$ENV_FILE" \
  --dry-run=client -o yaml | kubectl apply -f - >/dev/null
ok "secret $NS/$SECRET_NAME updated"

# ---------- 7. deploy ----------
step "7. Deploy"
if [ -n "$MANIFEST" ]; then
  kubectl apply -f "$MANIFEST"
fi
if kubectl get deployment "$DEPLOYMENT" -n "$NS" >/dev/null 2>&1; then
  # The UI's nginx proxies to http://api-svc:8000 and will not start without it.
  if ! kubectl get service api-svc -n "$NS" >/dev/null 2>&1; then
    kubectl expose deployment "$DEPLOYMENT" -n "$NS" --name=api-svc --port=8000 --target-port=8000 >/dev/null
    ok "created service api-svc:8000 -> $DEPLOYMENT"
  fi
  kubectl rollout restart deployment/"$DEPLOYMENT" -n "$NS" >/dev/null
  if kubectl rollout status deployment/"$DEPLOYMENT" -n "$NS" --timeout=180s; then
    arn=$(kubectl exec -n "$NS" deploy/"$DEPLOYMENT" -- python -c \
      "import boto3;print(boto3.client('sts').get_caller_identity()['Arn'])" 2>/dev/null || true)
    case "$arn" in
      *"assumed-role/$ROLE_NAME/"*) ok "pods run as $ROLE_NAME" ;;
      *) warn "pods are not using $ROLE_NAME yet (got: ${arn:-nothing}). Is serviceAccountName: $SA_NAME set?" ;;
    esac
  else
    warn "rollout not ready - check: kubectl logs deploy/$DEPLOYMENT -n $NS"
  fi
else
  warn "deployment/$DEPLOYMENT not found - apply your manifest (or set MANIFEST=...) and re-run."
fi

step "Done"
echo "   Env file : $ENV_FILE"
echo "   Template : $TEMPLATE_URL"
echo "   Role     : $ROLE_ARN"
echo "   Next     : kubectl rollout restart deployment/ui -n $NS"
