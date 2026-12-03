resource "aws_ecs_cluster" "main" {
  #checkov:skip=CKV_AWS_65:Container Insights is a cost trade off
  name = local.prefix

  setting {
    name  = "containerInsights"
    value = "disabled"
  }
}

module "orders_api" {
  source = "./modules/ecs-service"

  name                   = "orders-api"
  prefix                 = local.prefix
  region                 = var.region
  cluster_arn            = aws_ecs_cluster.main.arn
  cluster_name           = aws_ecs_cluster.main.name
  vpc_id                 = aws_vpc.main.id
  private_subnet_ids     = aws_subnet.private[*].id
  alb_security_group_id  = aws_security_group.alb.id
  alb_arn_suffix         = aws_lb.main.arn_suffix
  listener_arn           = aws_lb_listener.https.arn
  listener_rule_priority = 10
  path_patterns          = ["/orders", "/orders/*"]
  ecr_repository_arn     = "arn:aws:ecr:${var.region}:${var.aws_account_id}:repository/${var.project}/orders-api"

  image          = "${local.ecr_registry}/${var.project}/orders-api:${var.orders_api_image_tag}"
  container_port = 8000
  cpu            = var.task_cpu
  memory         = var.task_memory
  desired_count  = var.orders_api_desired_count
  max_count      = var.orders_api_max_count

  environment_vars = {
    DJANGO_ALLOWED_HOSTS = var.domain_name
    DB_NAME              = aws_db_instance.main.db_name
    DB_HOST              = aws_db_instance.main.address
    DB_PORT              = "3306"
    DB_SSL_MODE          = "REQUIRED"
  }
  secrets = {
    DB_USER           = { arn = aws_secretsmanager_secret.app_db.arn, key = "username" }
    DB_PASSWORD       = { arn = aws_secretsmanager_secret.app_db.arn, key = "password" }
    DJANGO_SECRET_KEY = { arn = aws_secretsmanager_secret.django.arn, key = "django_secret_key" }
  }

  log_retention_days       = var.log_retention_days
  permissions_boundary_arn = local.boundary_arn
  alarm_topic_arns         = { for k, t in aws_sns_topic.alarms : k => t.arn if k != "p4" }

  depends_on = [aws_secretsmanager_secret_version.app_db, aws_secretsmanager_secret_version.django]
}

module "notify_svc" {
  source = "./modules/ecs-service"

  name                   = "notify-svc"
  prefix                 = local.prefix
  region                 = var.region
  cluster_arn            = aws_ecs_cluster.main.arn
  cluster_name           = aws_ecs_cluster.main.name
  vpc_id                 = aws_vpc.main.id
  private_subnet_ids     = aws_subnet.private[*].id
  alb_security_group_id  = aws_security_group.alb.id
  alb_arn_suffix         = aws_lb.main.arn_suffix
  listener_arn           = aws_lb_listener.https.arn
  listener_rule_priority = 20
  path_patterns          = ["/notify", "/notify/*"]
  ecr_repository_arn     = "arn:aws:ecr:${var.region}:${var.aws_account_id}:repository/${var.project}/notify-svc"

  image          = "${local.ecr_registry}/${var.project}/notify-svc:${var.notify_svc_image_tag}"
  container_port = 3000
  cpu            = var.task_cpu
  memory         = var.task_memory
  desired_count  = var.notify_svc_desired_count
  max_count      = var.notify_svc_max_count

  read_only_root_filesystem = true

  log_retention_days       = var.log_retention_days
  permissions_boundary_arn = local.boundary_arn
  alarm_topic_arns         = { for k, t in aws_sns_topic.alarms : k => t.arn if k != "p4" }
}
