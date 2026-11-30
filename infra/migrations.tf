locals {
  migrate_secrets = {
    DB_USER           = { arn = aws_db_instance.main.master_user_secret[0].secret_arn, key = "username" }
    DB_PASSWORD       = { arn = aws_db_instance.main.master_user_secret[0].secret_arn, key = "password" }
    APP_DB_USER       = { arn = aws_secretsmanager_secret.app_db.arn, key = "username" }
    APP_DB_PASSWORD   = { arn = aws_secretsmanager_secret.app_db.arn, key = "password" }
    DJANGO_SECRET_KEY = { arn = aws_secretsmanager_secret.django.arn, key = "django_secret_key" }
  }
}

data "aws_iam_policy_document" "migrate_assume" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["ecs-tasks.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "migrate_execution" {
  name                 = "${local.prefix}-orders-api-migrate-exec"
  assume_role_policy   = data.aws_iam_policy_document.migrate_assume.json
  permissions_boundary = local.boundary_arn
}

data "aws_iam_policy_document" "migrate_execution" {
  statement {
    sid       = "EcrAuthToken"
    actions   = ["ecr:GetAuthorizationToken"]
    resources = ["*"]
  }

  statement {
    sid       = "EcrPull"
    actions   = ["ecr:BatchGetImage", "ecr:GetDownloadUrlForLayer", "ecr:BatchCheckLayerAvailability"]
    resources = ["arn:aws:ecr:${var.region}:${var.aws_account_id}:repository/${var.project}/orders-api"]
  }

  statement {
    sid       = "WriteLogs"
    actions   = ["logs:CreateLogStream", "logs:PutLogEvents"]
    resources = ["arn:aws:logs:${var.region}:${var.aws_account_id}:log-group:${module.orders_api.log_group_name}:*"]
  }

  statement {
    sid       = "ReadAdminAndAppSecrets"
    actions   = ["secretsmanager:GetSecretValue"]
    resources = distinct([for s in values(local.migrate_secrets) : s.arn])
  }
}

resource "aws_iam_role_policy" "migrate_execution" {
  name   = "least-privilege"
  role   = aws_iam_role.migrate_execution.id
  policy = data.aws_iam_policy_document.migrate_execution.json
}

resource "aws_ecs_task_definition" "orders_api_migrate" {
  family                   = "${local.prefix}-orders-api-migrate"
  requires_compatibilities = ["FARGATE"]
  skip_destroy             = true
  network_mode             = "awsvpc"
  cpu                      = 256
  memory                   = 512
  execution_role_arn       = aws_iam_role.migrate_execution.arn

  runtime_platform {
    operating_system_family = "LINUX"
    cpu_architecture        = "X86_64"
  }

  container_definitions = jsonencode([{
    name      = "orders-api-migrate"
    image     = "${local.ecr_registry}/${var.project}/orders-api:${var.orders_api_image_tag}"
    essential = true
    command   = ["sh", "-c", "python manage.py migrate --noinput && python manage.py ensure_app_user"]
    environment = [
      { name = "DJANGO_ALLOWED_HOSTS", value = var.domain_name },
      { name = "DB_NAME", value = aws_db_instance.main.db_name },
      { name = "DB_HOST", value = aws_db_instance.main.address },
      { name = "DB_PORT", value = "3306" },
      { name = "DB_SSL_MODE", value = "REQUIRED" },
    ]
    secrets = [for env_name, s in local.migrate_secrets : {
      name      = env_name
      valueFrom = "${s.arn}:${s.key}::"
    }]
    logConfiguration = {
      logDriver = "awslogs"
      options = {
        awslogs-group         = module.orders_api.log_group_name
        awslogs-region        = var.region
        awslogs-stream-prefix = "migrate"
      }
    }
  }])
}
