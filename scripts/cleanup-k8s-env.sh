#!/usr/bin/env bash
# Undo scripts/bootstrap-k8s-env.sh - removes ONLY what it creates.
#
#   bash scripts/cleanup-k8s-env.sh
#
# Keeps: the EKS cluster, the RDS instance, your Deployments, image pull
# secrets, other Pod Identity associations, and the eks-pod-identity-agent
# add-on (other workloads such as the autoscaler use it).
#
# The application database is kept unless DROP_DATABASE=true, because
# dropping it deletes all users and analyses permanently.
set -euo pipefail

# ======== same values as bootstrap-k8s-env.sh ========
REGION="${REGION:-ap-southeast-2}"
CLUSTER="${CLUSTER:-}"
RDS_INSTANCE_ID="${RDS_INSTANCE_ID:-}"   # only needed when DROP_DATABASE=true
# ======== optional ========
NS="${NS:-app}"
DB_NAME="${DB_NAME:-cost_analyzer}"
SECRET_NAME="${SECRET_NAME:-api-env}"
SA_NAME="${SA_NAME:-cloudcost-backend}"
ROLE_NAME="${ROLE_NAME:-CloudCostBackendRole}"
SERVICES="${SERVICES:-api-svc backend}"  # backend = name used by earlier versions
DROP_DATABASE="${DROP_DATABASE:-false}"
ENV_FILE="${ENV_FILE:-$HOME/cloudcost/backend.env}"
# ======================================================

step() { printf '\n\033[1;34m== %s\033[0m\n' "$*"; }
ok()   { printf '   \033[32mok\033[0m  %s\n' "$*"; }
die()  { printf '\n\033[31mERROR:\033[0m %s\n' "$*" >&2; exit 1; }

[ -n "$CLUSTER" ] || die "Set CLUSTER at the top of the script."
ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
BUCKET="${BUCKET:-cloudcosting-cfn-templates-$ACCOUNT_ID}"
aws eks update-kubeconfig --name "$CLUSTER" --region "$REGION" >/dev/null

cat <<EOF

This will DELETE from account $ACCOUNT_ID / cluster $CLUSTER:
  - k8s secret        $NS/$SECRET_NAME
  - k8s services      $SERVICES (namespace $NS)
  - k8s serviceaccount $NS/$SA_NAME
  - pod identity link $NS/$SA_NAME
  - IAM role          $ROLE_NAME
  - S3 bucket         $BUCKET (and its templates)
  - local file        $ENV_FILE
EOF
[ "$DROP_DATABASE" = "true" ] && echo "  - DATABASE          $DB_NAME on $RDS_INSTANCE_ID  (ALL DATA LOST)"
if [ "${YES:-}" != "1" ]; then
  read -rp $'\nType DELETE to continue: ' answer
  [ "$answer" = "DELETE" ] || die "Cancelled."
fi

step "1. Database"
if [ "$DROP_DATABASE" = "true" ]; then
  [ -n "$RDS_INSTANCE_ID" ] || die "Set RDS_INSTANCE_ID to drop the database."
  read -r DB_HOST DB_PORT SECRET_ARN < <(
    aws rds describe-db-instances --region "$REGION" --db-instance-identifier "$RDS_INSTANCE_ID" \
      --query 'DBInstances[0].[Endpoint.Address,Endpoint.Port,MasterUserSecret.SecretArn]' --output text)
  mapfile -t CREDS < <(
    aws secretsmanager get-secret-value --region "$REGION" --secret-id "$SECRET_ARN" \
      --query SecretString --output text |
    python3 -c 'import sys,json; d=json.load(sys.stdin); print(d["username"]); print(d["password"])')
  out=$(kubectl run "pgdrop-$RANDOM" -n "$NS" --rm -i --quiet --restart=Never \
          --image=postgres:16-alpine --pod-running-timeout=3m \
          --env="PGPASSWORD=${CREDS[1]}" --env=PGCONNECT_TIMEOUT=15 -- \
          psql "host=$DB_HOST port=$DB_PORT user=${CREDS[0]} dbname=postgres sslmode=require" \
          -c "DROP DATABASE IF EXISTS \"$DB_NAME\" WITH (FORCE);" 2>&1) || true
  grep -qE "DROP DATABASE|does not exist" <<<"$out" && ok "dropped $DB_NAME" || { echo "$out"; die "Drop failed."; }
else
  ok "kept $DB_NAME (set DROP_DATABASE=true to drop it)"
fi

step "2. Kubernetes objects"
kubectl delete secret "$SECRET_NAME" -n "$NS" --ignore-not-found
# shellcheck disable=SC2086
kubectl delete service $SERVICES -n "$NS" --ignore-not-found
kubectl delete serviceaccount "$SA_NAME" -n "$NS" --ignore-not-found

step "3. Pod Identity link"
for id in $(aws eks list-pod-identity-associations --region "$REGION" --cluster-name "$CLUSTER" \
              --namespace "$NS" --service-account "$SA_NAME" \
              --query 'associations[].associationId' --output text); do
  aws eks delete-pod-identity-association --region "$REGION" --cluster-name "$CLUSTER" \
    --association-id "$id" >/dev/null
  ok "deleted $id"
done

step "4. IAM role"
if aws iam get-role --role-name "$ROLE_NAME" >/dev/null 2>&1; then
  for p in $(aws iam list-role-policies --role-name "$ROLE_NAME" --query 'PolicyNames[]' --output text); do
    aws iam delete-role-policy --role-name "$ROLE_NAME" --policy-name "$p"
  done
  for p in $(aws iam list-attached-role-policies --role-name "$ROLE_NAME" \
               --query 'AttachedPolicies[].PolicyArn' --output text); do
    aws iam detach-role-policy --role-name "$ROLE_NAME" --policy-arn "$p"
  done
  aws iam delete-role --role-name "$ROLE_NAME"
  ok "deleted $ROLE_NAME"
else
  ok "role not found"
fi

step "5. S3 bucket"
if aws s3api head-bucket --bucket "$BUCKET" 2>/dev/null; then
  aws s3 rb "s3://$BUCKET" --force >/dev/null
  ok "deleted $BUCKET"
else
  ok "bucket not found"
fi

step "6. Local env file"
rm -f "$ENV_FILE"
ok "removed $ENV_FILE"

step "Done - run scripts/bootstrap-k8s-env.sh to set everything up again."
