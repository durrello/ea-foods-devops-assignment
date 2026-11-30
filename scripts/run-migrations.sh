#!/usr/bin/env bash
set -euo pipefail

env_name="${1:?usage: run-migrations.sh staging|production}"
prefix="eafoods-${env_name}"
cluster="${prefix}"

cd "$(dirname "$0")/../infra"
subnets="$(terraform output -json private_subnet_ids | jq -r 'join(",")')"
sg="$(terraform output -raw orders_api_security_group_id)"
taskdef="$(terraform output -raw orders_api_migrate_task_definition)"

task_arn="$(aws ecs run-task \
  --cluster "$cluster" \
  --launch-type FARGATE \
  --task-definition "$taskdef" \
  --network-configuration "awsvpcConfiguration={subnets=[${subnets}],securityGroups=[${sg}],assignPublicIp=DISABLED}" \
  --query 'tasks[0].taskArn' --output text)"

echo "migration task started: ${task_arn##*/}"
aws ecs wait tasks-stopped --cluster "$cluster" --tasks "$task_arn"

exit_code="$(aws ecs describe-tasks --cluster "$cluster" --tasks "$task_arn" \
  --query 'tasks[0].containers[0].exitCode' --output text)"
if [ "$exit_code" != "0" ]; then
  echo "migration failed with exit code ${exit_code}. Logs: /ecs/${prefix}-orders-api" >&2
  exit 1
fi
echo "migrations applied"
