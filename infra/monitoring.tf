locals {
  severities = {
    p1 = "critical, customer impact, page immediately"
    p2 = "urgent, degraded, respond within the hour"
    p3 = "warning, ticket, fix within a working day"
    p4 = "information, deployments and changes"
  }
}

data "aws_iam_policy_document" "alarm_topic_key" {
  #checkov:skip=CKV_AWS_356:KMS key policy: * means this key
  #checkov:skip=CKV_AWS_111:KMS key policy: * means this key
  #checkov:skip=CKV_AWS_109:KMS key policy: * means this key
  statement {
    sid       = "AccountAdmin"
    actions   = ["kms:*"]
    resources = ["*"]
    principals {
      type        = "AWS"
      identifiers = ["arn:aws:iam::${var.aws_account_id}:root"]
    }
  }

  statement {
    sid       = "AllowAlarmsAndEvents"
    actions   = ["kms:Decrypt", "kms:GenerateDataKey*"]
    resources = ["*"]
    principals {
      type        = "Service"
      identifiers = ["cloudwatch.amazonaws.com", "events.amazonaws.com"]
    }
  }
}

resource "aws_kms_key" "alarms" {
  description         = "${local.prefix} alarm topics"
  enable_key_rotation = true
  policy              = data.aws_iam_policy_document.alarm_topic_key.json
}

resource "aws_sns_topic" "alarms" {
  for_each          = local.severities
  name              = "${local.prefix}-${each.key}"
  display_name      = upper(each.key)
  kms_master_key_id = aws_kms_key.alarms.id
}

resource "aws_sns_topic_subscription" "email" {
  for_each  = var.alarm_email == "" ? {} : local.severities
  topic_arn = aws_sns_topic.alarms[each.key].arn
  protocol  = "email"
  endpoint  = var.alarm_email
}

data "aws_iam_policy_document" "events_to_p4" {
  statement {
    sid       = "AllowEventBridgePublish"
    actions   = ["sns:Publish"]
    resources = [aws_sns_topic.alarms["p4"].arn]
    principals {
      type        = "Service"
      identifiers = ["events.amazonaws.com"]
    }
  }
}

resource "aws_sns_topic_policy" "p4" {
  arn    = aws_sns_topic.alarms["p4"].arn
  policy = data.aws_iam_policy_document.events_to_p4.json
}

resource "aws_cloudwatch_event_rule" "ecs_deployments" {
  name        = "${local.prefix}-ecs-deployments"
  description = "ECS deployment state changes for ${local.prefix}"

  event_pattern = jsonencode({
    source        = ["aws.ecs"]
    "detail-type" = ["ECS Deployment State Change"]
    resources     = [{ prefix = "arn:aws:ecs:${var.region}:${var.aws_account_id}:service/${aws_ecs_cluster.main.name}/" }]
  })
}

resource "aws_cloudwatch_event_target" "ecs_deployments" {
  rule = aws_cloudwatch_event_rule.ecs_deployments.name
  arn  = aws_sns_topic.alarms["p4"].arn

  input_transformer {
    input_paths = {
      event    = "$.detail.eventName"
      resource = "$.resources[0]"
      time     = "$.time"
    }
    input_template = "\"<event> for <resource> at <time>\""
  }

  depends_on = [aws_sns_topic_policy.p4]
}

resource "aws_cloudwatch_metric_alarm" "db_cpu" {
  alarm_name          = "${local.prefix}-db-P3-cpu-high"
  alarm_description   = "P3: database CPU above 80% for 10 minutes"
  namespace           = "AWS/RDS"
  metric_name         = "CPUUtilization"
  dimensions          = { DBInstanceIdentifier = aws_db_instance.main.identifier }
  statistic           = "Average"
  period              = 300
  evaluation_periods  = 2
  threshold           = 80
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "notBreaching"
  alarm_actions       = [aws_sns_topic.alarms["p3"].arn]
  ok_actions          = [aws_sns_topic.alarms["p3"].arn]
}

resource "aws_cloudwatch_metric_alarm" "db_storage_low" {
  alarm_name          = "${local.prefix}-db-P2-storage-low"
  alarm_description   = "P2: less than 2 GiB of free database storage"
  namespace           = "AWS/RDS"
  metric_name         = "FreeStorageSpace"
  dimensions          = { DBInstanceIdentifier = aws_db_instance.main.identifier }
  statistic           = "Minimum"
  period              = 300
  evaluation_periods  = 1
  threshold           = 2147483648
  comparison_operator = "LessThanThreshold"
  treat_missing_data  = "notBreaching"
  alarm_actions       = [aws_sns_topic.alarms["p2"].arn]
}

resource "aws_cloudwatch_metric_alarm" "db_connections_high" {
  alarm_name          = "${local.prefix}-db-P3-connections-high"
  alarm_description   = "P3: more than 80 database connections for 10 minutes"
  namespace           = "AWS/RDS"
  metric_name         = "DatabaseConnections"
  dimensions          = { DBInstanceIdentifier = aws_db_instance.main.identifier }
  statistic           = "Average"
  period              = 300
  evaluation_periods  = 2
  threshold           = 80
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "notBreaching"
  alarm_actions       = [aws_sns_topic.alarms["p3"].arn]
}
