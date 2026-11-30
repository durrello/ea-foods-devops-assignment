#!/usr/bin/env bash
set -euo pipefail

env_name="${1:?usage: plan-offline.sh staging|production}"
root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$root/infra"

override="offline_override.tf"
trap 'rm -f "$root/infra/$override"' EXIT

cat > "$override" <<'TF'
terraform {
  backend "local" {
    path = "/tmp/eafoods-offline-plan.tfstate"
  }
}

provider "aws" {
  region                      = "eu-west-1"
  access_key                  = "offline"
  secret_key                  = "offline"
  skip_credentials_validation = true
  skip_requesting_account_id  = true
  skip_metadata_api_check     = true
  skip_region_validation      = true
}
TF

terraform init -reconfigure -input=false >/dev/null
mkdir -p "$root/docs"
terraform plan -input=false -no-color -lock=false \
  -var-file="envs/${env_name}.tfvars" \
  -var 'aws_account_id=123456789012' \
  -var 'domain_name=offline-plan-host' \
  -var 'route53_zone_id=Z0000000000000000000' \
  -var 'orders_api_image_tag=example' \
  -var 'notify_svc_image_tag=example' \
  | tee "$root/docs/plan-${env_name}.txt" | tail -n 5
