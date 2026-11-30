output "security_group_id" {
  value = aws_security_group.task.id
}

output "service_name" {
  value = aws_ecs_service.this.name
}

output "task_definition_arn" {
  value = aws_ecs_task_definition.this.arn
}

output "log_group_name" {
  value = aws_cloudwatch_log_group.this.name
}

output "target_group_arn_suffix" {
  value = aws_lb_target_group.this.arn_suffix
}

output "alarm_arns" {
  value = [
    aws_cloudwatch_metric_alarm.no_healthy_targets.arn,
    aws_cloudwatch_metric_alarm.http_5xx_rate.arn,
    aws_cloudwatch_metric_alarm.unhealthy_targets.arn,
    aws_cloudwatch_metric_alarm.cpu_high.arn,
    aws_cloudwatch_metric_alarm.latency_high.arn,
  ]
}
