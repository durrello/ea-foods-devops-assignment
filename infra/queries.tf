locals {
  rds_error_log_group = "/aws/rds/instance/${local.prefix}/error"
  rds_slow_log_group  = "/aws/rds/instance/${local.prefix}/slowquery"
}

resource "aws_cloudwatch_log_group" "rds" {
  #checkov:skip=CKV_AWS_158:encrypted with the AWS managed key; customer managed key is a cost trade off
  for_each          = toset(["error", "slowquery"])
  name              = "/aws/rds/instance/${local.prefix}/${each.key}"
  retention_in_days = var.log_retention_days
}

resource "aws_cloudwatch_query_definition" "errors_all" {
  name            = "${local.prefix}/errors in both services"
  log_group_names = [module.orders_api.log_group_name, module.notify_svc.log_group_name]
  query_string    = <<-EOQ
    fields @timestamp, @log, @message
    | filter @message like /(?i)error|exception|traceback/
    | sort @timestamp desc
    | limit 100
  EOQ
}

resource "aws_cloudwatch_query_definition" "orders_status_codes" {
  name            = "${local.prefix}/orders-api responses by status over time"
  log_group_names = [module.orders_api.log_group_name]
  query_string    = <<-EOQ
    parse @message /"(?<method>[A-Z]+) (?<path>\S+) HTTP\/[0-9.]+" (?<status>[0-9]{3})/
    | filter ispresent(status)
    | stats count() as requests by status, bin(5m)
    | sort bin(5m) desc
  EOQ
}

resource "aws_cloudwatch_query_definition" "orders_failed_requests" {
  name            = "${local.prefix}/orders-api 4xx and 5xx requests"
  log_group_names = [module.orders_api.log_group_name]
  query_string    = <<-EOQ
    parse @message /"(?<method>[A-Z]+) (?<path>\S+) HTTP\/[0-9.]+" (?<status>[0-9]{3})/
    | filter status >= 400
    | fields @timestamp, method, path, status
    | sort @timestamp desc
    | limit 100
  EOQ
}

resource "aws_cloudwatch_query_definition" "orders_python_errors" {
  name            = "${local.prefix}/orders-api python tracebacks"
  log_group_names = [module.orders_api.log_group_name]
  query_string    = <<-EOQ
    fields @timestamp, @logStream, @message
    | filter @message like /Traceback|Error|CRITICAL/
    | sort @timestamp desc
    | limit 50
  EOQ
}

resource "aws_cloudwatch_query_definition" "notify_requests_by_path" {
  name            = "${local.prefix}/notify-svc requests by path"
  log_group_names = [module.notify_svc.log_group_name]
  query_string    = <<-EOQ
    fields @timestamp, method, path
    | filter msg = "request received"
    | stats count() as requests by path, bin(5m)
    | sort bin(5m) desc
  EOQ
}

resource "aws_cloudwatch_query_definition" "notify_recent" {
  name            = "${local.prefix}/notify-svc latest requests"
  log_group_names = [module.notify_svc.log_group_name]
  query_string    = <<-EOQ
    fields @timestamp, level, method, path, msg
    | sort @timestamp desc
    | limit 50
  EOQ
}

resource "aws_cloudwatch_query_definition" "task_restarts" {
  name            = "${local.prefix}/container starts and shutdowns"
  log_group_names = [module.orders_api.log_group_name, module.notify_svc.log_group_name]
  query_string    = <<-EOQ
    fields @timestamp, @log, @logStream, @message
    | filter @message like /Starting gunicorn|Booting worker|listening|shutting down|Shutting down|SIGTERM/
    | sort @timestamp desc
    | limit 100
  EOQ
}

resource "aws_cloudwatch_query_definition" "rds_slow_queries" {
  name            = "${local.prefix}/database slow queries"
  log_group_names = [local.rds_slow_log_group]
  query_string    = <<-EOQ
    fields @timestamp, @message
    | sort @timestamp desc
    | limit 50
  EOQ
}

resource "aws_cloudwatch_query_definition" "rds_errors" {
  name            = "${local.prefix}/database errors"
  log_group_names = [local.rds_error_log_group]
  query_string    = <<-EOQ
    fields @timestamp, @message
    | sort @timestamp desc
    | limit 50
  EOQ
}
