#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PROJECT=eafoods
export AWS_REGION="${AWS_REGION:-eu-west-1}"
export AWS_PAGER=""
export GH_SPINNER_DISABLED=1

usage() {
  cat <<'EOF'
usage: scripts/ops.sh <command> [environment] [argument]

set up and release
  bootstrap                    create the state bucket, ECR and the GitHub OIDC roles for this repository
  setup <zone> [email]         set the GitHub variables and environments, default branch and Pages
  deploy                       start the deploy workflow on main and follow it
  approve <env>                approve the run waiting for <env> and follow it
  push                         without the pipeline: build both images at this commit and push them to ECR
  release <env> [tag]          without the pipeline: apply <tag> (default: this commit), migrate, smoke test

look
  status <env>                 services, running image tag, alarms firing
  smoke <env>                  smoke test the public URL
  logs <env> [service]         last 30 minutes of logs (orders-api by default)
  query <env> "<SELECT ...>"   read-only SQL as the app user
  plan <env>                   terraform plan with the deploy variables
  tf <env> <terraform args>    any terraform command with the deploy variables

fix
  rollback <env> [tag]         rollback workflow to <tag> (default: newest image other than the running one)
  rollback-now <env>           emergency: previous task definitions, without the pipeline or Terraform
  rotate <env>                 rotate the app database password and restart orders-api
  migrate <env>                run the database migration task again
  unlock <env>                 remove a stale Terraform state lock
  recover-state <env>          after an interrupted apply: push infra/errored.tfstate and remove the lock

restore a database
  restore <env> <utc-time>     point-in-time restore into <db>-restore, prints row counts (time like 2026-12-01T09:15:00Z)
  cutover <env>                swap the restored copy in, restart orders-api, smoke test
  reconcile <env>              make Terraform adopt the restored database, apply, check for drift
  drop-old <env>               delete the pre-restore database <db>-old, keeping a final snapshot

tear down
  destroy <env>                destroy the environment and what Terraform leaves behind
  leftovers [env]              list anything of this project still in the account
  retire                       delete ECR, the state bucket and the bootstrap (after destroying both environments)

<env> is staging or production. Every command needs AWS credentials. bootstrap, setup, deploy,
approve, rollback and retire also drive GitHub and need the GitHub CLI (gh) logged in; the others only
need AWS. Commands that change or delete things ask you to type the environment name first;
add --yes to skip the question.
EOF
}

die() { echo "error: $*" >&2; exit 1; }
step() { echo "== $*"; }

YES=false
ARGS=()
for a in "$@"; do
  if [ "$a" = "--yes" ]; then YES=true; else ARGS+=("$a"); fi
done
set -- "${ARGS[@]+"${ARGS[@]}"}"

confirm() {
  $YES && return 0
  printf 'This will %s. Type %s to continue: ' "$2" "$1" >/dev/tty
  local answer
  read -r answer </dev/tty
  [ "$answer" = "$1" ] || die "cancelled"
}

repo_name() {
  command -v gh >/dev/null 2>&1 || die "this command drives GitHub; install the GitHub CLI (gh) and run gh auth login"
  gh repo view --json nameWithOwner -q .nameWithOwner
}

load() {
  case "${1:-}" in
    staging | production) ;;
    *) die "environment must be staging or production" ;;
  esac
  ENV="$1"
  AWS_ACCOUNT_ID="$(aws sts get-caller-identity --query Account --output text)" || die "no AWS credentials in this terminal"
  export AWS_ACCOUNT_ID
  export TF_STATE_BUCKET="${PROJECT}-tfstate-${AWS_ACCOUNT_ID}"
  local upper state
  upper="$(echo "$ENV" | tr '[:lower:]' '[:upper:]')"
  state="$(aws s3 cp "s3://${TF_STATE_BUCKET}/${PROJECT}/${ENV}/terraform.tfstate" - 2>/dev/null || true)"
  DOMAIN="$(echo "$state" | jq -r '.outputs.domain_name.value // empty' 2>/dev/null || true)"
  ZONE_ID="$(echo "$state" | jq -r '.outputs.route53_zone_id.value // empty' 2>/dev/null || true)"
  EMAIL="$(echo "$state" | jq -r '.outputs.alarm_email.value // empty' 2>/dev/null || true)"
  if [ -z "$DOMAIN" ] && command -v gh >/dev/null 2>&1; then
    DOMAIN="$(gh variable get "${upper}_DOMAIN_NAME" 2>/dev/null || true)"
    ZONE_ID="$(gh variable get "${upper}_ROUTE53_ZONE_ID" 2>/dev/null || true)"
    EMAIL="$(gh variable get "${upper}_ALARM_EMAIL" 2>/dev/null || true)"
  fi
  [ -n "$DOMAIN" ] && [ -n "$ZONE_ID" ] ||
    die "${ENV} is not deployed yet (no state in s3://${TF_STATE_BUCKET}) and the GitHub variables are not readable"
  export "${upper}_DOMAIN_NAME=${DOMAIN}" "${upper}_ROUTE53_ZONE_ID=${ZONE_ID}" "${upper}_ALARM_EMAIL=${EMAIL}"
  DB="${PROJECT}-${ENV}"
  URL="https://${DOMAIN}"
  local running
  running="$(aws ecs describe-services --cluster "$DB" --services orders-api \
    --query 'services[0].taskDefinition' --output text 2>/dev/null || true)"
  TAG=""
  if [ -n "$running" ] && [ "$running" != None ]; then
    TAG="$(aws ecs describe-task-definition --task-definition "$running" \
      --query 'taskDefinition.containerDefinitions[0].image' --output text | sed 's/.*://')"
  fi
  TFV=(-var-file="envs/${ENV}.tfvars" -var "region=${AWS_REGION}" -var "aws_account_id=${AWS_ACCOUNT_ID}"
    -var "domain_name=${DOMAIN}" -var "route53_zone_id=${ZONE_ID}"
    -var "orders_api_image_tag=${TAG:-none}" -var "notify_svc_image_tag=${TAG:-none}"
    -var "alarm_email=${EMAIL}")
}

tf_init() {
  terraform -chdir="$ROOT/infra" init -input=false -reconfigure \
    -backend-config="envs/${ENV}.backend.hcl" -backend-config="bucket=${TF_STATE_BUCKET}" \
    -backend-config="region=${AWS_REGION}" >/dev/null
}

tfv() {
  local cmd="$1"
  shift
  terraform -chdir="$ROOT/infra" "$cmd" "${TFV[@]}" "$@"
}

db_status() {
  aws rds describe-db-instances --db-instance-identifier "$1" \
    --query 'DBInstances[0].DBInstanceStatus' --output text 2>/dev/null || echo missing
}

wait_db() {
  for _ in $(seq 1 240); do
    [ "$(db_status "$1")" = available ] && return 0
    sleep 15
  done
  die "$1 did not become available within an hour"
}

wait_run() {
  local id="$1" status
  echo "run: https://github.com/${REPO}/actions/runs/${id}"
  while true; do
    status="$(gh run view "$id" --repo "$REPO" --json status --jq .status 2>/dev/null)"
    case "$status" in completed | waiting) break ;; esac
    sleep 20
  done
  gh run view "$id" --repo "$REPO" --json status,conclusion,jobs \
    --jq '"result: " + .status + " " + (.conclusion // "") + "\n" + ([.jobs[] | "  " + .name + ": " + (.conclusion // .status)] | join("\n"))'
  if [ "$status" = waiting ]; then
    local env
    for env in $(gh api "repos/${REPO}/actions/runs/${id}/pending_deployments" --jq '.[].environment.name'); do
      echo "waiting for approval: scripts/ops.sh approve ${env}"
    done
  fi
}

last_run_id() {
  gh run list --repo "$REPO" --workflow "$1" --limit 1 --json databaseId --jq '.[0].databaseId // 0'
}

start_workflow() {
  local workflow="$1" before id
  shift
  before="$(last_run_id "$workflow")"
  gh workflow run "$workflow" --repo "$REPO" --ref main "$@" >/dev/null
  for _ in $(seq 1 30); do
    id="$(last_run_id "$workflow")"
    [ "$id" != "$before" ] && { echo "$id"; return 0; }
    sleep 3
  done
  die "the ${workflow} run did not start"
}

check_read_only() {
  case "$(echo "$1" | tr '[:upper:]' '[:lower:]' | sed 's/^[[:space:]]*//')" in
    select* | show* | describe* | explain*) ;;
    *) die "read-only statements only (SELECT, SHOW, DESCRIBE, EXPLAIN)" ;;
  esac
}

run_query() {
  local taskdef="$1" container="$2" sql="$3" host="${4:-}"
  check_read_only "$sql"
  local network code overrides arn id exit_code stream
  network="$(aws ecs describe-services --cluster "$DB" --services orders-api \
    --query 'services[0].networkConfiguration' --output json)"
  code='import json, os
from django.db import connection
with connection.cursor() as c:
    c.execute("START TRANSACTION READ ONLY")
    c.execute(os.environ["QUERY"])
    cols = [d[0] for d in c.description or []]
    rows = [dict(zip(cols, r)) for r in c.fetchmany(100)]
    c.execute("ROLLBACK")
print("QUERY_RESULT " + json.dumps(rows, default=str))'
  overrides="$(jq -nc --arg q "$sql" --arg code "$code" --arg c "$container" --arg h "$host" \
    '{containerOverrides: [{name: $c, command: ["python", "manage.py", "shell", "-c", $code],
      environment: ([{name: "QUERY", value: $q}] + (if $h == "" then [] else [{name: "DB_HOST", value: $h}] end))}]}')"
  arn="$(aws ecs run-task --cluster "$DB" --launch-type FARGATE --task-definition "$taskdef" \
    --network-configuration "$network" --overrides "$overrides" --query 'tasks[0].taskArn' --output text)"
  id="${arn##*/}"
  aws ecs wait tasks-stopped --cluster "$DB" --tasks "$arn"
  exit_code="$(aws ecs describe-tasks --cluster "$DB" --tasks "$arn" --query 'tasks[0].containers[0].exitCode' --output text)"
  if [ "$container" = orders-api ]; then stream="orders-api/orders-api/${id}"; else stream="migrate/${container}/${id}"; fi
  local out
  out="$(aws logs get-log-events --log-group-name "/ecs/${DB}-orders-api" --log-stream-name "$stream" \
    --query 'events[].message' --output text | tr '\t' '\n')"
  if [ "$exit_code" != 0 ]; then
    echo "$out" | grep -E 'Error|error' | tail -3 >&2
    die "query failed (exit ${exit_code})"
  fi
  echo "$out" | sed -n 's/^QUERY_RESULT //p' | jq .
}

cmd_bootstrap() {
  REPO="$(repo_name)"
  step "bootstrap for ${REPO} in ${AWS_REGION}"
  terraform -chdir="$ROOT/infra/bootstrap" init -input=false >/dev/null
  local approve=()
  $YES && approve=(-auto-approve)
  terraform -chdir="$ROOT/infra/bootstrap" apply "${approve[@]+"${approve[@]}"}" -var "region=${AWS_REGION}" \
    -var "github_repository=${REPO}" \
    -var "github_owner_id=$(gh api "repos/${REPO}" --jq .owner.id)" \
    -var "github_repository_id=$(gh api "repos/${REPO}" --jq .id)"
}

cmd_setup() {
  local base="${1:?usage: scripts/ops.sh setup <route53-zone-name> [alarm-email]}" email="${2:-}"
  base="${base%.}"
  REPO="$(repo_name)"
  local account zone_id outputs bucket plan_role deploy_role me env body
  account="$(aws sts get-caller-identity --query Account --output text)"
  zone_id="$(aws route53 list-hosted-zones-by-name --dns-name "$base" \
    --query "HostedZones[?Name=='${base}.'].Id | [0]" --output text)"
  [ -n "$zone_id" ] && [ "$zone_id" != None ] || die "no Route 53 hosted zone named ${base} in account ${account}"
  zone_id="${zone_id##*/}"
  outputs="$(terraform -chdir="$ROOT/infra/bootstrap" output -json)"
  bucket="$(echo "$outputs" | jq -r '.state_bucket.value // empty')"
  plan_role="$(echo "$outputs" | jq -r '.ci_role_arns.value.plan // empty')"
  deploy_role="$(echo "$outputs" | jq -r '.ci_role_arns.value.deploy // empty')"
  [ -n "$plan_role" ] && [ -n "$deploy_role" ] || die "no CI roles in the bootstrap yet; run scripts/ops.sh bootstrap first"
  set_var() { gh variable set "$1" --repo "$REPO" --body "$2" >/dev/null; echo "variable  $1 = $2"; }
  set_var AWS_ACCOUNT_ID "$account"
  set_var AWS_REGION "$AWS_REGION"
  set_var TF_STATE_BUCKET "$bucket"
  set_var AWS_ROLE_ARN_PLAN "$plan_role"
  set_var AWS_ROLE_ARN_DEPLOY "$deploy_role"
  set_var STAGING_DOMAIN_NAME "staging.${base}"
  set_var STAGING_ROUTE53_ZONE_ID "$zone_id"
  set_var PRODUCTION_DOMAIN_NAME "api.${base}"
  set_var PRODUCTION_ROUTE53_ZONE_ID "$zone_id"
  set_var STATUS_TARGETS "orders-api=https://staging.${base}/orders,notify-svc=https://staging.${base}/notify"
  if [ -n "$email" ]; then
    set_var STAGING_ALARM_EMAIL "$email"
    set_var PRODUCTION_ALARM_EMAIL "$email"
  fi
  me="$(gh api user --jq .id)"
  for env in staging production; do
    if [ "$env" = production ]; then
      body="{\"reviewers\":[{\"type\":\"User\",\"id\":${me}}],\"deployment_branch_policy\":{\"protected_branches\":false,\"custom_branch_policies\":true}}"
    else
      body='{"deployment_branch_policy":{"protected_branches":false,"custom_branch_policies":true}}'
    fi
    echo "$body" | gh api -X PUT "repos/${REPO}/environments/${env}" --input - >/dev/null
    if ! gh api "repos/${REPO}/environments/${env}/deployment-branch-policies" --jq '.branch_policies[].name' | grep -qx main; then
      gh api -X POST "repos/${REPO}/environments/${env}/deployment-branch-policies" -f name=main -f type=branch >/dev/null
    fi
    echo "environment  ${env}: deployments from main only$([ "$env" = production ] && echo ', you are the required reviewer')"
  done
  gh api -X PATCH "repos/${REPO}" -f default_branch=main >/dev/null && echo "default branch  main"
  if gh api "repos/${REPO}/pages" >/dev/null 2>&1; then
    gh api -X PUT "repos/${REPO}/pages" -f build_type=workflow >/dev/null
  else
    gh api -X POST "repos/${REPO}/pages" -f build_type=workflow >/dev/null
  fi
  echo "pages  $(gh api "repos/${REPO}/pages" --jq .html_url)"
}

cmd_deploy() {
  REPO="$(repo_name)"
  wait_run "$(start_workflow deploy.yml)"
}

commit_tag() {
  git -C "$ROOT" rev-parse HEAD >/dev/null 2>&1 || die "not a git checkout with a commit; pass a tag or commit first"
  [ -z "$(git -C "$ROOT" status --porcelain)" ] || die "uncommitted changes; commit first so the image tag matches the code"
  git -C "$ROOT" rev-parse HEAD | cut -c1-12
}
cmd_push() {
  local tag registry image
  tag="$(commit_tag)"
  AWS_ACCOUNT_ID="$(aws sts get-caller-identity --query Account --output text)" || die "no AWS credentials in this terminal"
  registry="${AWS_ACCOUNT_ID}.dkr.ecr.${AWS_REGION}.amazonaws.com"
  aws ecr get-login-password | docker login --username AWS --password-stdin "$registry" >/dev/null
  for image in orders-api notify-svc; do
    if aws ecr describe-images --repository-name "${PROJECT}/${image}" --image-ids "imageTag=${tag}" >/dev/null 2>&1; then
      echo "${image}:${tag} is already in ECR"
    else
      step "build and push ${image}:${tag}"
      docker build --platform linux/amd64 -t "${registry}/${PROJECT}/${image}:${tag}" "$ROOT/apps/${image}"
      docker push "${registry}/${PROJECT}/${image}:${tag}"
    fi
  done
  echo "pushed ${tag}; release it with: scripts/ops.sh release staging"
}
cmd_release() {
  load "$1"
  local tag="${2:-}"
  [ -n "$tag" ] || tag="$(commit_tag)"
  confirm "$ENV" "apply image ${tag} to ${ENV} (running now: ${TAG:-nothing}) without the pipeline"
  step "terraform apply ${tag}"
  "$ROOT/scripts/tf.sh" "$ENV" apply "$tag"
  step "migrations"
  "$ROOT/scripts/run-migrations.sh" "$ENV"
  step "smoke test"
  "$ROOT/scripts/smoke-test.sh" "$URL"
}
cmd_approve() {
  load "$1"
  REPO="$(repo_name)"
  local id env_id
  for id in $(gh run list --repo "$REPO" --status waiting --limit 10 --json databaseId --jq '.[].databaseId'); do
    env_id="$(gh api "repos/${REPO}/actions/runs/${id}/pending_deployments" \
      --jq ".[] | select(.environment.name == \"${ENV}\") | .environment.id")"
    if [ -n "$env_id" ]; then
      gh api -X POST "repos/${REPO}/actions/runs/${id}/pending_deployments" -f state=approved \
        -f comment="approved with scripts/ops.sh" -F "environment_ids[]=${env_id}" >/dev/null
      echo "approved ${ENV} for run ${id}"
      wait_run "$id"
      return 0
    fi
  done
  die "no run is waiting for ${ENV}"
}

cmd_status() {
  load "$1"
  echo "environment ${ENV}  ${URL}  image ${TAG:-not deployed}"
  aws ecs describe-services --cluster "$DB" --services orders-api notify-svc \
    --query 'services[].{service: serviceName, running: runningCount, desired: desiredCount, rollout: deployments[0].rolloutState, taskdef: taskDefinition}' \
    --output table 2>/dev/null | sed 's#arn:aws:ecs:[^/]*/##' || echo "no ECS cluster ${DB}"
  local alarms
  alarms="$(aws cloudwatch describe-alarms --alarm-name-prefix "$DB" --state-value ALARM --query 'MetricAlarms[].AlarmName' --output text)"
  echo "alarms firing: ${alarms:-none}"
}

cmd_smoke() { load "$1"; "$ROOT/scripts/smoke-test.sh" "$URL"; }

cmd_logs() {
  load "$1"
  aws logs tail "/ecs/${DB}-${2:-orders-api}" --since 30m --format short
}

cmd_query() {
  [ -n "${2:-}" ] || die 'usage: scripts/ops.sh query <env> "SELECT ..."'
  check_read_only "$2"
  load "$1"
  run_query "$(aws ecs describe-services --cluster "$DB" --services orders-api --query 'services[0].taskDefinition' --output text)" orders-api "$2"
}

cmd_plan() { load "$1"; tf_init; tfv plan; }

cmd_tf() {
  load "$1"
  shift
  [ $# -gt 0 ] || die "usage: scripts/ops.sh tf <env> <terraform command> [args]"
  tf_init
  case "$1" in
    plan | apply | destroy | import | refresh | console) tfv "$@" ;;
    *) terraform -chdir="$ROOT/infra" "$@" ;;
  esac
}

cmd_rollback() {
  load "$1"
  REPO="$(repo_name)"
  local good="${2:-}"
  if [ -z "$good" ]; then
    good="$(aws ecr describe-images --repository-name "${PROJECT}/orders-api" \
      --query 'sort_by(imageDetails,&imagePushedAt)[].imageTags[0]' --output text | tr '\t' '\n' |
      grep -v '^None$' | grep -vx "${TAG:-none}" | tail -1 || true)"
  fi
  [ -n "$good" ] || die "no earlier image found in ECR"
  echo "running ${TAG:-nothing}, rolling ${ENV} back to ${good}"
  wait_run "$(start_workflow rollback.yml -f environment="$ENV" -f tag="$good")"
}

cmd_rollback_now() {
  load "$1"
  confirm "$ENV" "point ${DB} at the previous task definitions without Terraform"
  local svc cur prev
  for svc in orders-api notify-svc; do
    cur="$(aws ecs describe-services --cluster "$DB" --services "$svc" --query 'services[0].taskDefinition' --output text)"
    prev="${cur%:*}:$((${cur##*:} - 1))"
    echo "${svc}: ${cur##*/} -> ${prev##*/}"
    aws ecs update-service --cluster "$DB" --service "$svc" --task-definition "$prev" >/dev/null
  done
  aws ecs wait services-stable --cluster "$DB" --services orders-api notify-svc
  "$ROOT/scripts/smoke-test.sh" "$URL"
  echo "the next deploy or rollback through the pipeline puts Terraform back in charge"
}

cmd_rotate() {
  load "$1"
  local secret="${DB}/orders-api/db-app"
  aws secretsmanager rotate-secret --secret-id "$secret" >/dev/null
  echo "rotation started"
  for _ in $(seq 1 30); do
    sleep 10
    aws secretsmanager describe-secret --secret-id "$secret" --query 'VersionIdsToStages' --output json |
      jq -e 'to_entries | map(.value) | flatten | index("AWSPENDING") == null' >/dev/null && break
  done
  echo "rotated, database user is now $(aws secretsmanager get-secret-value --secret-id "$secret" --query SecretString --output text | jq -r .username)"
  aws ecs update-service --cluster "$DB" --service orders-api --force-new-deployment >/dev/null
  aws ecs wait services-stable --cluster "$DB" --services orders-api
  echo "orders-api restarted with the new credentials"
}

cmd_migrate() {
  load "$1"
  tf_init
  "$ROOT/scripts/run-migrations.sh" "$ENV"
}

cmd_unlock() {
  load "$1"
  local running=""
  if command -v gh >/dev/null 2>&1; then
    running="$(gh run list --status in_progress --json workflowName --jq '[.[].workflowName] | join(", ")' 2>/dev/null || true)"
  fi
  [ -z "$running" ] || echo "warning: these workflow runs are in progress: ${running}"
  confirm "$ENV" "remove the Terraform lock for ${ENV}; make sure no apply is running"
  aws s3 rm "s3://${TF_STATE_BUCKET}/${PROJECT}/${ENV}/terraform.tfstate.tflock"
}

cmd_recover_state() {
  load "$1"
  [ -f "$ROOT/infra/errored.tfstate" ] || die "no infra/errored.tfstate to recover"
  confirm "$ENV" "push infra/errored.tfstate as the ${ENV} state and remove the lock"
  aws s3 rm "s3://${TF_STATE_BUCKET}/${PROJECT}/${ENV}/terraform.tfstate.tflock" 2>/dev/null || true
  tf_init
  terraform -chdir="$ROOT/infra" state push errored.tfstate
  mv "$ROOT/infra/errored.tfstate" "/tmp/errored.tfstate.$(date +%s)"
  step "plan after recovery"
  tfv plan -no-color | grep -E 'is tainted|must be replaced|^Plan:|No changes' || true
  echo "if a healthy resource is tainted (for the database: scripts/ops.sh status shows it serving),"
  echo "clear the mark with: scripts/ops.sh tf ${ENV} untaint <address>, then deploy again"
}

cmd_restore() {
  load "$1"
  local when="${2:-}"
  echo "$when" | grep -Eq '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$' ||
    die "give the time in UTC like 2026-12-01T09:15:00Z"
  local latest sg
  latest="$(aws rds describe-db-instances --db-instance-identifier "$DB" --query 'DBInstances[0].LatestRestorableTime' --output text)"
  echo "latest restorable time: ${latest}"
  [[ "$when" < "${latest:0:19}Z" || "$when" == "${latest:0:19}Z" ]] || die "${when} is later than the latest restorable time; wait a few minutes"
  [ "$(db_status "${DB}-restore")" = missing ] || die "${DB}-restore already exists"
  sg="$(aws rds describe-db-instances --db-instance-identifier "$DB" \
    --query 'DBInstances[0].VpcSecurityGroups[0].VpcSecurityGroupId' --output text)"
  step "restoring ${DB} to ${when} as ${DB}-restore (about 10 minutes for 20 GB)"
  aws rds restore-db-instance-to-point-in-time --source-db-instance-identifier "$DB" \
    --target-db-instance-identifier "${DB}-restore" --restore-time "$when" \
    --db-subnet-group-name "$DB" --vpc-security-group-ids "$sg" --db-parameter-group-name "${DB}-mysql84" \
    --no-publicly-accessible --no-multi-az --tags "Key=Project,Value=${PROJECT}" "Key=Environment,Value=${ENV}" >/dev/null
  wait_db "${DB}-restore"
  local endpoint
  endpoint="$(aws rds describe-db-instances --db-instance-identifier "${DB}-restore" --query 'DBInstances[0].Endpoint.Address' --output text)"
  step "orders in the restored copy"
  run_query "${DB}-orders-api-migrate" orders-api-migrate "SELECT COUNT(*) AS orders FROM orders_order" "$endpoint"
  step "orders in the live database"
  run_query "${DB}-orders-api-migrate" orders-api-migrate "SELECT COUNT(*) AS orders FROM orders_order"
  echo "if the restored copy is right: scripts/ops.sh cutover ${ENV}"
}

cmd_cutover() {
  load "$1"
  [ "$(db_status "${DB}-restore")" = available ] || die "${DB}-restore is not available; run scripts/ops.sh restore first"
  [ "$(db_status "${DB}-old")" = missing ] || die "${DB}-old already exists; run scripts/ops.sh drop-old first"
  confirm "$ENV" "rename ${DB} to ${DB}-old and put ${DB}-restore in its place (about 5 minutes of errors on /orders)"
  step "renaming ${DB} to ${DB}-old"
  aws rds modify-db-instance --db-instance-identifier "$DB" --new-db-instance-identifier "${DB}-old" --apply-immediately >/dev/null
  wait_db "${DB}-old"
  step "renaming ${DB}-restore to ${DB}"
  aws rds modify-db-instance --db-instance-identifier "${DB}-restore" --new-db-instance-identifier "$DB" --apply-immediately >/dev/null
  wait_db "$DB"
  step "restarting orders-api"
  aws ecs update-service --cluster "$DB" --service orders-api --force-new-deployment >/dev/null
  aws ecs wait services-stable --cluster "$DB" --services orders-api
  "$ROOT/scripts/smoke-test.sh" "$URL"
  echo "next: scripts/ops.sh reconcile ${ENV}"
}

cmd_reconcile() {
  load "$1"
  local secret_arn
  secret_arn="$(aws rds describe-db-instances --db-instance-identifier "$DB" --query 'DBInstances[0].MasterUserSecret.SecretArn' --output text)"
  if [ "$secret_arn" = None ]; then
    step "giving ${DB} an RDS managed admin password"
    aws rds modify-db-instance --db-instance-identifier "$DB" --manage-master-user-password --apply-immediately >/dev/null
    sleep 30
    wait_db "$DB"
    secret_arn="$(aws rds describe-db-instances --db-instance-identifier "$DB" --query 'DBInstances[0].MasterUserSecret.SecretArn' --output text)"
  fi
  step "pointing the app secret's rotation at the new admin secret"
  aws secretsmanager get-secret-value --secret-id "${DB}/orders-api/db-app" --query SecretString --output text |
    jq --arg m "$secret_arn" '.masterarn = $m' >"$ROOT/infra/.app-secret.json"
  aws secretsmanager put-secret-value --secret-id "${DB}/orders-api/db-app" --secret-string "file://${ROOT}/infra/.app-secret.json" >/dev/null
  rm -f "$ROOT/infra/.app-secret.json"
  step "re-adopting ${DB} in Terraform"
  tf_init
  terraform -chdir="$ROOT/infra" state rm aws_db_instance.main >/dev/null
  tfv import -input=false aws_db_instance.main "$DB" >/dev/null
  step "applying the running image ${TAG}"
  "$ROOT/scripts/tf.sh" "$ENV" apply "$TAG" >/dev/null
  step "drift check"
  if tfv plan -detailed-exitcode -input=false >/dev/null; then
    echo "no drift: Terraform matches the restored database"
  else
    die "the plan still shows changes; run scripts/ops.sh plan ${ENV} and read it"
  fi
}

cmd_drop_old() {
  load "$1"
  [ "$(db_status "${DB}-old")" != missing ] || die "there is no ${DB}-old"
  confirm "$ENV" "delete ${DB}-old (a final snapshot ${DB}-old-final is kept)"
  aws rds modify-db-instance --db-instance-identifier "${DB}-old" --no-deletion-protection --apply-immediately >/dev/null
  wait_db "${DB}-old"
  aws rds delete-db-instance --db-instance-identifier "${DB}-old" --final-db-snapshot-identifier "${DB}-old-final" >/dev/null
  echo "deleting ${DB}-old; snapshot ${DB}-old-final will remain until you delete it"
}

cmd_destroy() {
  load "$1"
  confirm "$ENV" "destroy everything in ${ENV}"
  if [ "$ENV" = production ]; then
    step "turning off deletion protection"
    aws rds modify-db-instance --db-instance-identifier "$DB" --no-deletion-protection --apply-immediately >/dev/null 2>&1 || true
    local alb
    alb="$(aws elbv2 describe-load-balancers --names "$DB" --query 'LoadBalancers[0].LoadBalancerArn' --output text 2>/dev/null || true)"
    [ -z "$alb" ] || aws elbv2 modify-load-balancer-attributes --load-balancer-arn "$alb" \
      --attributes Key=deletion_protection.enabled,Value=false >/dev/null
  fi
  step "terraform destroy (5 to 30 minutes)"
  tf_init
  tfv destroy -auto-approve -input=false
  step "removing what Terraform leaves behind"
  local f st arns
  arns="$(for f in "${DB}-orders-api" "${DB}-notify-svc" "${DB}-orders-api-migrate"; do
    for st in ACTIVE INACTIVE; do
      aws ecs list-task-definitions --family-prefix "$f" --status "$st" --query 'taskDefinitionArns[]' --output text
    done
  done | tr '\t' '\n' | grep arn | sort -u || true)"
  if [ -n "$arns" ]; then
    for f in $arns; do aws ecs deregister-task-definition --task-definition "$f" >/dev/null; done
    echo "$arns" | xargs -n 10 aws ecs delete-task-definitions --query 'length(taskDefinitions)' --output text --task-definitions >/dev/null
  fi
  aws logs delete-log-group --log-group-name "/aws/lambda/${DB}-db-rotation" 2>/dev/null || true
  echo "removed $(echo "$arns" | grep -c arn || true) task definition revisions and the rotation log group"
  [ "$ENV" != production ] || echo "kept the final snapshot ${DB}-final; delete it with: aws rds delete-db-snapshot --db-snapshot-identifier ${DB}-final"
  cmd_leftovers "$ENV"
}

cmd_leftovers() {
  local prefix="${PROJECT}${1:+-$1}"
  count() {
    local items n
    items="$(echo "$1" | grep -v '^[[:space:]]*$' || true)"
    n="$(echo "$items" | grep -c . || true)"
    printf '  %-24s %s%s\n' "$2" "$n" "$([ "$n" -gt 0 ] && echo ": $(echo "$items" | awk '{print $NF}' | paste -sd ' ' -)")"
    total=$((total + n))
  }
  local total=0
  echo "left in the account for ${prefix}:"
  count "$(aws rds describe-db-instances --query "DBInstances[?starts_with(DBInstanceIdentifier, '${prefix}')].DBInstanceIdentifier" --output text | tr '\t' '\n')" "databases"
  count "$(aws rds describe-db-snapshots --query "DBSnapshots[?starts_with(DBSnapshotIdentifier, '${prefix}') || starts_with(DBSnapshotIdentifier, 'rds:${prefix}')].DBSnapshotIdentifier" --output text | tr '\t' '\n')" "database snapshots"
  count "$(aws ecs list-clusters --query 'clusterArns' --output text | tr '\t' '\n' | grep "/${prefix}" || true)" "ECS clusters"
  count "$(aws ecs list-task-definition-families --family-prefix "$prefix" --status ACTIVE --query 'families' --output text | tr '\t' '\n')" "task definition families"
  count "$(aws elbv2 describe-load-balancers --query "LoadBalancers[?starts_with(LoadBalancerName, '${prefix}')].LoadBalancerName" --output text | tr '\t' '\n')" "load balancers"
  count "$(aws ec2 describe-nat-gateways --filter "Name=tag:Project,Values=${PROJECT}" Name=state,Values=available,pending --query 'NatGateways[].NatGatewayId' --output text | tr '\t' '\n')" "NAT gateways"
  count "$(aws secretsmanager list-secrets --query "SecretList[?starts_with(Name, '${prefix}')].Name" --output text | tr '\t' '\n')" "secrets"
  count "$(aws cloudwatch describe-alarms --alarm-name-prefix "$prefix" --query 'MetricAlarms[].AlarmName' --output text | tr '\t' '\n')" "alarms"
  if [ -z "${1:-}" ]; then
    count "$(aws ecr describe-repositories --query "repositories[?starts_with(repositoryName, '${PROJECT}/')].repositoryName" --output text 2>/dev/null | tr '\t' '\n')" "ECR repositories"
    count "$(aws s3 ls | grep "${PROJECT}-tfstate" || true)" "state buckets"
    count "$(aws iam list-roles --query "Roles[?starts_with(RoleName, '${PROJECT}-')].RoleName" --output text | tr '\t' '\n')" "IAM roles"
  fi
  [ "$total" -eq 0 ] && echo "nothing left" || echo "${total} item(s) left (KMS keys pending deletion are not listed and are not billed)"
}

cmd_retire() {
  REPO="$(repo_name)"
  local account bucket repos versions
  account="$(aws sts get-caller-identity --query Account --output text)"
  bucket="${PROJECT}-tfstate-${account}"
  if aws ecs list-clusters --query 'clusterArns' --output text | tr '\t' '\n' | grep -q "/${PROJECT}-"; then
    die "an environment still exists; run scripts/ops.sh destroy staging and destroy production first"
  fi
  confirm retire "delete the ECR repositories, the state bucket and the bootstrap (CI roles, OIDC trust)"
  repos="$(aws ecr describe-repositories --query "repositories[?starts_with(repositoryName, '${PROJECT}/')].repositoryName" --output text 2>/dev/null || true)"
  for r in $repos; do aws ecr delete-repository --repository-name "$r" --force >/dev/null && echo "deleted ECR ${r}"; done
  versions="$(aws s3api list-object-versions --bucket "$bucket" --output json \
    --query '{Objects: [Versions, DeleteMarkers][][].{Key: Key, VersionId: VersionId}}' 2>/dev/null || echo '{"Objects":[]}')"
  if [ "$(echo "$versions" | jq '.Objects | length')" -gt 0 ]; then
    aws s3api delete-objects --bucket "$bucket" --delete "$versions" >/dev/null && echo "emptied ${bucket}"
  fi
  terraform -chdir="$ROOT/infra/bootstrap" init -input=false >/dev/null
  terraform -chdir="$ROOT/infra/bootstrap" destroy -auto-approve -var "region=${AWS_REGION}" \
    -var "github_repository=${REPO}" \
    -var "github_owner_id=$(gh api "repos/${REPO}" --jq .owner.id)" \
    -var "github_repository_id=$(gh api "repos/${REPO}" --jq .id)"
  cmd_leftovers
}

command="${1:-help}"
[ $# -gt 0 ] && shift
case "$command" in
  bootstrap) cmd_bootstrap ;;
  setup) cmd_setup "$@" ;;
  deploy) cmd_deploy ;;
  approve) cmd_approve "${1:-}" ;;
  push) cmd_push ;;
  release) cmd_release "${1:-}" "${2:-}" ;;
  status) cmd_status "${1:-}" ;;
  smoke) cmd_smoke "${1:-}" ;;
  logs) cmd_logs "${1:-}" "${2:-}" ;;
  query) cmd_query "${1:-}" "${2:-}" ;;
  plan) cmd_plan "${1:-}" ;;
  tf) cmd_tf "$@" ;;
  rollback) cmd_rollback "${1:-}" "${2:-}" ;;
  rollback-now) cmd_rollback_now "${1:-}" ;;
  rotate) cmd_rotate "${1:-}" ;;
  migrate) cmd_migrate "${1:-}" ;;
  unlock) cmd_unlock "${1:-}" ;;
  recover-state) cmd_recover_state "${1:-}" ;;
  restore) cmd_restore "${1:-}" "${2:-}" ;;
  cutover) cmd_cutover "${1:-}" ;;
  reconcile) cmd_reconcile "${1:-}" ;;
  drop-old) cmd_drop_old "${1:-}" ;;
  destroy) cmd_destroy "${1:-}" ;;
  leftovers) cmd_leftovers "${1:-}" ;;
  retire) cmd_retire ;;
  help | -h | --help) usage ;;
  *) usage >&2; exit 2 ;;
esac
