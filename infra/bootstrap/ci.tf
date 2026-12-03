variable "github_repository" {
  description = "GitHub repository allowed to plan and deploy, as owner/name. Empty skips the CI roles."
  type        = string
  default     = ""
}

variable "github_owner_id" {
  description = "Numeric GitHub owner id, for the immutable OIDC subject format."
  type        = string
  default     = ""
}

variable "github_repository_id" {
  description = "Numeric GitHub repository id, for the immutable OIDC subject format."
  type        = string
  default     = ""
}

variable "github_oidc_provider_arn" {
  description = "Existing GitHub OIDC provider ARN. Empty creates one."
  type        = string
  default     = ""
}

data "aws_caller_identity" "current" {}

locals {
  account_id    = data.aws_caller_identity.current.account_id
  ci_enabled    = var.github_repository != ""
  boundary_name = "${var.project}-workload-boundary"
  boundary_arn  = "arn:aws:iam::${local.account_id}:policy/${local.boundary_name}"

  github_owner = local.ci_enabled ? split("/", var.github_repository)[0] : ""
  github_repo  = local.ci_enabled ? split("/", var.github_repository)[1] : ""

  subject_prefixes = compact([
    local.ci_enabled ? "repo:${var.github_repository}" : "",
    local.ci_enabled && var.github_owner_id != "" && var.github_repository_id != "" ? "repo:${local.github_owner}@${var.github_owner_id}/${local.github_repo}@${var.github_repository_id}" : "",
  ])

  ci_subjects = {
    plan   = [for p in local.subject_prefixes : "${p}:pull_request"]
    deploy = flatten([for p in local.subject_prefixes : ["${p}:ref:refs/heads/main", "${p}:environment:staging", "${p}:environment:production"]])
  }

  workload_role_arns = [
    "arn:aws:iam::${local.account_id}:role/${var.project}-staging-*",
    "arn:aws:iam::${local.account_id}:role/${var.project}-production-*",
    "arn:aws:iam::${local.account_id}:role/serverlessrepo-${var.project}-*",
  ]

  oidc_provider_arn = var.github_oidc_provider_arn != "" ? var.github_oidc_provider_arn : try(aws_iam_openid_connect_provider.github[0].arn, "")
}

data "aws_iam_policy_document" "workload_boundary" {
  #checkov:skip=CKV_AWS_356:permissions boundary is a ceiling on actions; role policies scope resources
  #checkov:skip=CKV_AWS_108:permissions boundary is a ceiling on actions; role policies scope resources
  #checkov:skip=CKV_AWS_111:permissions boundary is a ceiling on actions; role policies scope resources
  statement {
    sid = "WorkloadCeiling"
    actions = [
      "ecr:GetAuthorizationToken",
      "ecr:BatchGetImage",
      "ecr:GetDownloadUrlForLayer",
      "ecr:BatchCheckLayerAvailability",
      "logs:CreateLogGroup",
      "logs:CreateLogStream",
      "logs:PutLogEvents",
      "secretsmanager:GetSecretValue",
      "secretsmanager:DescribeSecret",
      "secretsmanager:PutSecretValue",
      "secretsmanager:UpdateSecretVersionStage",
      "secretsmanager:GetRandomPassword",
      "kms:Decrypt",
      "kms:GenerateDataKey",
      "ec2:CreateNetworkInterface",
      "ec2:DescribeNetworkInterfaces",
      "ec2:DeleteNetworkInterface",
      "ec2:AssignPrivateIpAddresses",
      "ec2:UnassignPrivateIpAddresses",
      "ec2:DescribeSubnets",
      "ec2:DescribeSecurityGroups",
      "ec2:DescribeVpcs",
      "rds:DescribeDBInstances",
      "rds:DescribeDBClusters",
    ]
    resources = ["*"]
  }
}

resource "aws_iam_policy" "workload_boundary" {
  name        = local.boundary_name
  description = "Maximum permissions for any role the deploy pipeline creates"
  policy      = data.aws_iam_policy_document.workload_boundary.json
}

resource "aws_iam_openid_connect_provider" "github" {
  count          = local.ci_enabled && var.github_oidc_provider_arn == "" ? 1 : 0
  url            = "https://token.actions.githubusercontent.com"
  client_id_list = ["sts.amazonaws.com"]
}

data "aws_iam_policy_document" "ci_trust" {
  for_each = local.ci_enabled ? local.ci_subjects : {}

  statement {
    actions = ["sts:AssumeRoleWithWebIdentity"]
    principals {
      type        = "Federated"
      identifiers = [local.oidc_provider_arn]
    }
    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:aud"
      values   = ["sts.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:sub"
      values   = each.value
    }
  }
}

resource "aws_iam_role" "ci" {
  for_each             = data.aws_iam_policy_document.ci_trust
  name                 = "${var.project}-ci-${each.key}"
  assume_role_policy   = each.value.json
  max_session_duration = 3600
}

resource "aws_iam_role_policy_attachment" "plan_read_only" {
  count      = local.ci_enabled ? 1 : 0
  role       = aws_iam_role.ci["plan"].name
  policy_arn = "arn:aws:iam::aws:policy/ReadOnlyAccess"
}

data "aws_iam_policy_document" "plan_extra" {
  statement {
    sid       = "RefreshSecretVersions"
    actions   = ["secretsmanager:GetSecretValue"]
    resources = ["arn:aws:secretsmanager:${var.region}:${local.account_id}:secret:${var.project}-*"]
  }
}

resource "aws_iam_role_policy" "plan_extra" {
  count  = local.ci_enabled ? 1 : 0
  name   = "refresh-secrets"
  role   = aws_iam_role.ci["plan"].id
  policy = data.aws_iam_policy_document.plan_extra.json
}

resource "aws_iam_role_policy_attachment" "deploy_power_user" {
  count      = local.ci_enabled ? 1 : 0
  role       = aws_iam_role.ci["deploy"].name
  policy_arn = "arn:aws:iam::aws:policy/PowerUserAccess"
}

data "aws_iam_policy_document" "deploy_iam" {
  statement {
    sid = "ChangeWorkloadRolesOnlyWithBoundary"
    actions = [
      "iam:CreateRole",
      "iam:PutRolePolicy",
      "iam:AttachRolePolicy",
      "iam:DetachRolePolicy",
      "iam:DeleteRolePolicy",
      "iam:PutRolePermissionsBoundary",
    ]
    resources = local.workload_role_arns
    condition {
      test     = "StringEquals"
      variable = "iam:PermissionsBoundary"
      values   = [local.boundary_arn]
    }
  }

  statement {
    sid = "ManageWorkloadRoles"
    actions = [
      "iam:GetRole",
      "iam:DeleteRole",
      "iam:UpdateRole",
      "iam:UpdateAssumeRolePolicy",
      "iam:TagRole",
      "iam:UntagRole",
      "iam:ListRoleTags",
      "iam:GetRolePolicy",
      "iam:ListRolePolicies",
      "iam:ListAttachedRolePolicies",
      "iam:ListInstanceProfilesForRole",
    ]
    resources = local.workload_role_arns
  }

  statement {
    sid       = "PassWorkloadRoles"
    actions   = ["iam:PassRole"]
    resources = local.workload_role_arns
    condition {
      test     = "StringEquals"
      variable = "iam:PassedToService"
      values   = ["ecs-tasks.amazonaws.com", "lambda.amazonaws.com"]
    }
  }

  statement {
    sid       = "ReadBoundary"
    actions   = ["iam:GetPolicy", "iam:GetPolicyVersion"]
    resources = [local.boundary_arn]
  }

  statement {
    sid       = "ProtectCiRoles"
    effect    = "Deny"
    actions   = ["iam:*"]
    resources = ["arn:aws:iam::${local.account_id}:role/${var.project}-ci-*"]
  }

  statement {
    sid    = "ProtectBoundary"
    effect = "Deny"
    actions = [
      "iam:CreatePolicyVersion",
      "iam:DeletePolicy",
      "iam:DeletePolicyVersion",
      "iam:SetDefaultPolicyVersion",
    ]
    resources = [local.boundary_arn]
  }

  statement {
    sid       = "NeverDropBoundary"
    effect    = "Deny"
    actions   = ["iam:DeleteRolePermissionsBoundary"]
    resources = ["*"]
  }
}

resource "aws_iam_role_policy" "deploy_iam" {
  count  = local.ci_enabled ? 1 : 0
  name   = "workload-iam-with-boundary"
  role   = aws_iam_role.ci["deploy"].id
  policy = data.aws_iam_policy_document.deploy_iam.json
}

output "workload_boundary_arn" {
  value = aws_iam_policy.workload_boundary.arn
}

output "ci_role_arns" {
  value = { for k, r in aws_iam_role.ci : k => r.arn }
}

output "github_oidc_subjects" {
  value = local.ci_subjects
}
