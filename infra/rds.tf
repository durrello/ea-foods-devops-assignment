locals {
  app_db_user = "orders_app"
}

resource "random_password" "django_secret_key" {
  length  = 64
  special = false
}

resource "random_password" "app_db" {
  length  = 32
  special = false
}

resource "aws_secretsmanager_secret" "django" {
  #checkov:skip=CKV_AWS_149:encrypted with the AWS managed key; customer managed key is a cost trade off
  #checkov:skip=CKV2_AWS_57:the app has no sessions or signed data, so rotating this key protects nothing
  name                    = "${local.prefix}/orders-api/django"
  description             = "Django secret key for orders-api"
  recovery_window_in_days = var.environment == "production" ? 30 : 0
}

resource "aws_secretsmanager_secret_version" "django" {
  secret_id     = aws_secretsmanager_secret.django.id
  secret_string = jsonencode({ django_secret_key = random_password.django_secret_key.result })
}

resource "aws_secretsmanager_secret" "app_db" {
  #checkov:skip=CKV_AWS_149:encrypted with the AWS managed key; customer managed key is a cost trade off
  name                    = "${local.prefix}/orders-api/db-app"
  description             = "Least-privilege database user for orders-api, rotated by Secrets Manager"
  recovery_window_in_days = var.environment == "production" ? 30 : 0
}

resource "aws_secretsmanager_secret_version" "app_db" {
  secret_id = aws_secretsmanager_secret.app_db.id
  secret_string = jsonencode({
    engine    = "mysql"
    host      = aws_db_instance.main.address
    port      = 3306
    dbname    = aws_db_instance.main.db_name
    username  = local.app_db_user
    password  = random_password.app_db.result
    masterarn = aws_db_instance.main.master_user_secret[0].secret_arn
  })

  lifecycle {
    ignore_changes = [secret_string]
  }
}

resource "aws_security_group" "rotation" {
  #checkov:skip=CKV2_AWS_5:attached through the rotation CloudFormation stack, which Checkov cannot see
  name        = "${local.prefix}-db-rotation"
  description = "Secrets Manager rotation function for the app database user"
  vpc_id      = aws_vpc.main.id

  lifecycle {
    create_before_destroy = true
  }
}

resource "aws_vpc_security_group_egress_rule" "rotation_to_db" {
  security_group_id            = aws_security_group.rotation.id
  description                  = "MySQL to the database"
  referenced_security_group_id = aws_security_group.db.id
  from_port                    = 3306
  to_port                      = 3306
  ip_protocol                  = "tcp"
}

resource "aws_vpc_security_group_egress_rule" "rotation_https" {
  security_group_id = aws_security_group.rotation.id
  description       = "HTTPS to the Secrets Manager API"
  cidr_ipv4         = "0.0.0.0/0"
  from_port         = 443
  to_port           = 443
  ip_protocol       = "tcp"
}

resource "aws_vpc_security_group_ingress_rule" "db_from_rotation" {
  security_group_id            = aws_security_group.db.id
  description                  = "MySQL from the rotation function"
  referenced_security_group_id = aws_security_group.rotation.id
  from_port                    = 3306
  to_port                      = 3306
  ip_protocol                  = "tcp"
}

resource "aws_serverlessapplicationrepository_cloudformation_stack" "rotation" {
  name             = "${local.prefix}-db-rotation"
  application_id   = "arn:aws:serverlessrepo:us-east-1:297356227824:applications/SecretsManagerRDSMySQLRotationMultiUser"
  semantic_version = "1.1.759"
  capabilities     = ["CAPABILITY_IAM", "CAPABILITY_RESOURCE_POLICY"]

  parameters = {
    endpoint               = "https://secretsmanager.${var.region}.amazonaws.com"
    functionName           = "${local.prefix}-db-rotation"
    vpcSubnetIds           = join(",", aws_subnet.private[*].id)
    vpcSecurityGroupIds    = aws_security_group.rotation.id
    masterSecretArn        = aws_db_instance.main.master_user_secret[0].secret_arn
    permissionsBoundaryArn = local.boundary_arn
  }
}

resource "aws_secretsmanager_secret_rotation" "app_db" {
  secret_id           = aws_secretsmanager_secret.app_db.id
  rotation_lambda_arn = aws_serverlessapplicationrepository_cloudformation_stack.rotation.outputs["RotationLambdaARN"]

  rotate_immediately = false

  rotation_rules {
    automatically_after_days = var.db_app_password_rotation_days
  }

  depends_on = [
    aws_secretsmanager_secret_version.app_db,
    aws_vpc_security_group_ingress_rule.db_from_rotation,
    aws_vpc_security_group_egress_rule.rotation_to_db,
    aws_vpc_security_group_egress_rule.rotation_https,
  ]
}

resource "aws_security_group" "db" {
  name        = "${local.prefix}-db"
  description = "MySQL: inbound only from orders-api tasks"
  vpc_id      = aws_vpc.main.id

  lifecycle {
    create_before_destroy = true
  }
}

resource "aws_vpc_security_group_ingress_rule" "db_from_orders" {
  security_group_id            = aws_security_group.db.id
  description                  = "MySQL from orders-api tasks"
  referenced_security_group_id = module.orders_api.security_group_id
  from_port                    = 3306
  to_port                      = 3306
  ip_protocol                  = "tcp"
}

resource "aws_vpc_security_group_egress_rule" "orders_to_db" {
  security_group_id            = module.orders_api.security_group_id
  description                  = "MySQL to the database"
  referenced_security_group_id = aws_security_group.db.id
  from_port                    = 3306
  to_port                      = 3306
  ip_protocol                  = "tcp"
}

resource "aws_db_subnet_group" "main" {
  name       = local.prefix
  subnet_ids = aws_subnet.private[*].id
}

resource "aws_db_parameter_group" "main" {
  name   = "${local.prefix}-mysql84"
  family = "mysql8.4"

  parameter {
    name  = "require_secure_transport"
    value = "1"
  }

  parameter {
    name  = "slow_query_log"
    value = "1"
  }

  parameter {
    name  = "long_query_time"
    value = "2"
  }
}

resource "aws_db_instance" "main" {
  #checkov:skip=CKV_AWS_118:enhanced monitoring is a cost trade off
  #checkov:skip=CKV_AWS_161:IAM database auth left for later; the app user secret rotates every 30 days
  #checkov:skip=CKV_AWS_353:Performance Insights is a cost trade off
  identifier     = local.prefix
  engine         = "mysql"
  engine_version = "8.4"
  instance_class = var.db_instance_class

  db_name                     = "orders"
  username                    = "orders_admin"
  manage_master_user_password = true

  allocated_storage     = var.db_allocated_storage
  max_allocated_storage = var.db_allocated_storage * 2
  storage_type          = "gp3"
  storage_encrypted     = true

  multi_az               = var.db_multi_az
  db_subnet_group_name   = aws_db_subnet_group.main.name
  vpc_security_group_ids = [aws_security_group.db.id]
  publicly_accessible    = false
  parameter_group_name   = aws_db_parameter_group.main.name

  backup_retention_period = var.db_backup_retention_days
  backup_window           = "02:00-03:00"
  maintenance_window      = "sun:03:30-sun:04:30"
  copy_tags_to_snapshot   = true

  auto_minor_version_upgrade      = true
  deletion_protection             = var.db_deletion_protection
  skip_final_snapshot             = var.environment != "production"
  final_snapshot_identifier       = var.environment == "production" ? "${local.prefix}-final" : null
  enabled_cloudwatch_logs_exports = ["error", "slowquery"]

  depends_on = [aws_cloudwatch_log_group.rds]
}
