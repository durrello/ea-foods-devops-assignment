#!/usr/bin/env bash
set -euo pipefail

env_name="${1:?usage: tf.sh staging|production plan|apply image-tag}"
action="${2:?usage: tf.sh staging|production plan|apply image-tag}"
tag="${3:?usage: tf.sh staging|production plan|apply image-tag}"

case "$env_name" in staging | production) ;; *) echo "unknown environment: $env_name" >&2; exit 2 ;; esac
case "$action" in plan | apply) ;; *) echo "unknown action: $action" >&2; exit 2 ;; esac

upper="$(echo "$env_name" | tr '[:lower:]' '[:upper:]')"
domain_var="${upper}_DOMAIN_NAME"
zone_var="${upper}_ROUTE53_ZONE_ID"
email_var="${upper}_ALARM_EMAIL"

: "${AWS_ACCOUNT_ID:?AWS_ACCOUNT_ID is not set}"
: "${TF_STATE_BUCKET:?TF_STATE_BUCKET is not set}"
: "${!domain_var:?$domain_var is not set}"
: "${!zone_var:?$zone_var is not set}"

cd "$(dirname "$0")/../infra"

region="${AWS_REGION:-eu-west-1}"
terraform init -input=false -reconfigure \
  -backend-config="envs/${env_name}.backend.hcl" \
  -backend-config="bucket=${TF_STATE_BUCKET}" \
  -backend-config="region=${region}"

args=(
  -input=false
  -var-file="envs/${env_name}.tfvars"
  -var "region=${region}"
  -var "aws_account_id=${AWS_ACCOUNT_ID}"
  -var "domain_name=${!domain_var}"
  -var "route53_zone_id=${!zone_var}"
  -var "orders_api_image_tag=${tag}"
  -var "notify_svc_image_tag=${tag}"
  -var "alarm_email=${!email_var:-}"
)

if [ "$action" = "plan" ]; then
  terraform plan -lock=false -no-color "${args[@]}"
else
  repo_prefix="eafoods"
  for svc in orders-api notify-svc; do
    aws ecr describe-images --repository-name "${repo_prefix}/${svc}" \
      --image-ids "imageTag=${tag}" --query 'imageDetails[0].imageTags' --output text >/dev/null
  done
  terraform apply -auto-approve "${args[@]}"
fi
