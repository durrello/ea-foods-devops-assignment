locals {
  services = {
    orders-api = module.orders_api
    notify-svc = module.notify_svc
  }

  alb_dim = ["LoadBalancer", aws_lb.main.arn_suffix]

  dashboard_widgets = [
    {
      type   = "alarm"
      x      = 0
      y      = 0
      width  = 24
      height = 4
      properties = {
        title = "Alarm status"
        alarms = concat(
          module.orders_api.alarm_arns,
          module.notify_svc.alarm_arns,
          [
            aws_cloudwatch_metric_alarm.db_cpu.arn,
            aws_cloudwatch_metric_alarm.db_storage_low.arn,
            aws_cloudwatch_metric_alarm.db_connections_high.arn,
          ]
        )
      }
    },
    {
      type   = "metric"
      x      = 0
      y      = 4
      width  = 12
      height = 6
      properties = {
        title  = "Load balancer requests and errors"
        region = var.region
        stat   = "Sum"
        period = 60
        metrics = [
          concat(["AWS/ApplicationELB", "RequestCount"], local.alb_dim),
          concat(["AWS/ApplicationELB", "HTTPCode_Target_2XX_Count"], local.alb_dim),
          concat(["AWS/ApplicationELB", "HTTPCode_Target_4XX_Count"], local.alb_dim),
          concat(["AWS/ApplicationELB", "HTTPCode_Target_5XX_Count"], local.alb_dim),
          concat(["AWS/ApplicationELB", "HTTPCode_ELB_5XX_Count"], local.alb_dim),
        ]
      }
    },
    {
      type   = "metric"
      x      = 12
      y      = 4
      width  = 12
      height = 6
      properties = {
        title  = "Response time p95 (seconds)"
        region = var.region
        stat   = "p95"
        period = 60
        metrics = [
          for name, svc in local.services :
          ["AWS/ApplicationELB", "TargetResponseTime", "LoadBalancer", aws_lb.main.arn_suffix, "TargetGroup", svc.target_group_arn_suffix, { label = name }]
        ]
      }
    },
    {
      type   = "metric"
      x      = 0
      y      = 10
      width  = 12
      height = 6
      properties = {
        title  = "Healthy and unhealthy targets"
        region = var.region
        stat   = "Minimum"
        period = 60
        metrics = concat(
          [for name, svc in local.services : ["AWS/ApplicationELB", "HealthyHostCount", "LoadBalancer", aws_lb.main.arn_suffix, "TargetGroup", svc.target_group_arn_suffix, { label = "${name} healthy" }]],
          [for name, svc in local.services : ["AWS/ApplicationELB", "UnHealthyHostCount", "LoadBalancer", aws_lb.main.arn_suffix, "TargetGroup", svc.target_group_arn_suffix, { label = "${name} unhealthy", stat = "Maximum" }]],
        )
      }
    },
    {
      type   = "metric"
      x      = 12
      y      = 10
      width  = 12
      height = 6
      properties = {
        title  = "ECS CPU and memory (percent)"
        region = var.region
        stat   = "Average"
        period = 60
        metrics = concat(
          [for name, svc in local.services : ["AWS/ECS", "CPUUtilization", "ClusterName", aws_ecs_cluster.main.name, "ServiceName", svc.service_name, { label = "${name} cpu" }]],
          [for name, svc in local.services : ["AWS/ECS", "MemoryUtilization", "ClusterName", aws_ecs_cluster.main.name, "ServiceName", svc.service_name, { label = "${name} memory" }]],
        )
      }
    },
    {
      type   = "metric"
      x      = 0
      y      = 16
      width  = 8
      height = 6
      properties = {
        title  = "Database CPU and connections"
        region = var.region
        stat   = "Average"
        period = 60
        metrics = [
          ["AWS/RDS", "CPUUtilization", "DBInstanceIdentifier", aws_db_instance.main.identifier],
          ["AWS/RDS", "DatabaseConnections", "DBInstanceIdentifier", aws_db_instance.main.identifier, { yAxis = "right" }],
        ]
      }
    },
    {
      type   = "metric"
      x      = 8
      y      = 16
      width  = 8
      height = 6
      properties = {
        title  = "Database storage and memory (bytes)"
        region = var.region
        stat   = "Minimum"
        period = 300
        metrics = [
          ["AWS/RDS", "FreeStorageSpace", "DBInstanceIdentifier", aws_db_instance.main.identifier],
          ["AWS/RDS", "FreeableMemory", "DBInstanceIdentifier", aws_db_instance.main.identifier],
        ]
      }
    },
    {
      type   = "metric"
      x      = 16
      y      = 16
      width  = 8
      height = 6
      properties = {
        title  = "Database read and write latency (seconds)"
        region = var.region
        stat   = "Average"
        period = 60
        metrics = [
          ["AWS/RDS", "ReadLatency", "DBInstanceIdentifier", aws_db_instance.main.identifier],
          ["AWS/RDS", "WriteLatency", "DBInstanceIdentifier", aws_db_instance.main.identifier],
        ]
      }
    },
    {
      type   = "log"
      x      = 0
      y      = 22
      width  = 24
      height = 6
      properties = {
        title  = "Latest errors from both services"
        region = var.region
        view   = "table"
        query  = "SOURCE '${module.orders_api.log_group_name}' | SOURCE '${module.notify_svc.log_group_name}' | fields @timestamp, @log, @message | filter @message like /(?i)error|exception|traceback/ | sort @timestamp desc | limit 20"
      }
    },
  ]
}

resource "aws_cloudwatch_dashboard" "main" {
  dashboard_name = local.prefix
  dashboard_body = jsonencode({ widgets = local.dashboard_widgets })
}
