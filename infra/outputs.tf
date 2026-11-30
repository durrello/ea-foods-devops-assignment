output "url" {
  value = "https://${var.domain_name}"
}

output "alb_dns_name" {
  value = aws_lb.main.dns_name
}

output "cluster_name" {
  value = aws_ecs_cluster.main.name
}

output "private_subnet_ids" {
  value = aws_subnet.private[*].id
}

output "orders_api_security_group_id" {
  value = module.orders_api.security_group_id
}

output "orders_api_task_definition" {
  value = module.orders_api.task_definition_arn
}

output "db_identifier" {
  value = aws_db_instance.main.identifier
}

output "alarm_topic_arns" {
  value = { for k, t in aws_sns_topic.alarms : k => t.arn }
}

output "dashboard_name" {
  value = aws_cloudwatch_dashboard.main.dashboard_name
}

output "orders_api_migrate_task_definition" {
  value = aws_ecs_task_definition.orders_api_migrate.arn
}

output "app_db_secret_arn" {
  value = aws_secretsmanager_secret.app_db.arn
}

output "domain_name" {
  value = var.domain_name
}

output "route53_zone_id" {
  value = var.route53_zone_id
}
output "alarm_email" {
  value = var.alarm_email
}
