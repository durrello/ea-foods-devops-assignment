variable "project" {
  description = "Short project name used in resource names (max 10 characters)."
  type        = string
  default     = "eafoods"
  validation {
    condition     = length(var.project) <= 10
    error_message = "project must be 10 characters or fewer (target group names are limited to 32)."
  }
}

variable "environment" {
  type = string
  validation {
    condition     = contains(["staging", "production"], var.environment)
    error_message = "environment must be staging or production."
  }
}

variable "region" {
  type    = string
  default = "eu-west-1"
}

variable "aws_account_id" {
  description = "12 digit account id. Supplied by the pipeline; used to build the ECR registry host."
  type        = string
  validation {
    condition     = can(regex("^[0-9]{12}$", var.aws_account_id))
    error_message = "aws_account_id must be 12 digits."
  }
}

variable "azs" {
  description = "Two availability zones. Empty uses <region>a and <region>b."
  type        = list(string)
  default     = []
}

variable "vpc_cidr" {
  type = string
}

variable "nat_gateway_count" {
  description = "1 is cheaper (one AZ outage cuts outbound traffic). 2 gives one per AZ."
  type        = number
  validation {
    condition     = contains([1, 2], var.nat_gateway_count)
    error_message = "nat_gateway_count must be 1 or 2."
  }
}

variable "domain_name" {
  description = "Fully qualified host name for the ALB, e.g. the value your pipeline injects for this environment."
  type        = string
}

variable "route53_zone_id" {
  description = "Hosted zone that contains domain_name. Used for ACM validation and the alias record."
  type        = string
}

variable "orders_api_image_tag" {
  type = string
}

variable "notify_svc_image_tag" {
  type = string
}

variable "orders_api_desired_count" {
  type = number
}

variable "notify_svc_desired_count" {
  type = number
}

variable "orders_api_max_count" {
  type = number
}

variable "notify_svc_max_count" {
  type = number
}

variable "task_cpu" {
  type = number
}

variable "task_memory" {
  type = number
}

variable "db_instance_class" {
  type = string
}

variable "db_allocated_storage" {
  type = number
}

variable "db_multi_az" {
  type = bool
}

variable "db_backup_retention_days" {
  description = "Automated backup retention, 1-35 days. Also sets the point-in-time restore window."
  type        = number
  validation {
    condition     = var.db_backup_retention_days >= 1 && var.db_backup_retention_days <= 35
    error_message = "RDS allows 1 to 35 days."
  }
}

variable "db_deletion_protection" {
  type = bool
}

variable "log_retention_days" {
  type = number
}

variable "alarm_email" {
  description = "Optional e-mail subscribed to the alarm topic. The recipient must confirm the subscription."
  type        = string
  default     = ""
}

variable "db_app_password_rotation_days" {
  description = "How often Secrets Manager rotates the application database password."
  type        = number
  default     = 30
}
