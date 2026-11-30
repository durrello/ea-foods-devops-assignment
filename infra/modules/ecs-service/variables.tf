variable "name" {
  description = "Service name, e.g. orders-api. Used as a prefix for every resource."
  type        = string
}

variable "prefix" {
  description = "Environment prefix, e.g. eafoods-staging."
  type        = string
}

variable "region" {
  type = string
}

variable "cluster_arn" {
  type = string
}

variable "cluster_name" {
  type = string
}

variable "vpc_id" {
  type = string
}

variable "private_subnet_ids" {
  type = list(string)
}

variable "alb_security_group_id" {
  type = string
}

variable "alb_arn_suffix" {
  description = "ALB arn_suffix, used for CloudWatch metric dimensions."
  type        = string
}

variable "listener_arn" {
  type = string
}

variable "listener_rule_priority" {
  type = number
}

variable "path_patterns" {
  description = "ALB path patterns routed to this service."
  type        = list(string)
}

variable "image" {
  description = "Full image reference including tag."
  type        = string
}

variable "container_port" {
  type = number
}

variable "health_check_path" {
  type    = string
  default = "/health"
}

variable "cpu" {
  type = number
}

variable "memory" {
  type = number
}

variable "desired_count" {
  type = number
}

variable "environment_vars" {
  description = "Plain (non-secret) environment variables."
  type        = map(string)
  default     = {}
}

variable "secrets" {
  description = "Env var name to a Secrets Manager secret ARN and the JSON key to read from it."
  type = map(object({
    arn = string
    key = string
  }))
  default = {}
}

variable "kms_key_arn" {
  description = "CMK that encrypts the secret, if a customer managed key is used. Null for the AWS managed key."
  type        = string
  default     = null
}

variable "read_only_root_filesystem" {
  type    = bool
  default = false
}

variable "log_retention_days" {
  type = number
}

variable "alarm_topic_arns" {
  description = "SNS topic per severity. P1 pages, P2 is urgent, P3 is a ticket."
  type = object({
    p1 = string
    p2 = string
    p3 = string
  })
}

variable "max_count" {
  description = "Autoscaling ceiling. desired_count is the floor."
  type        = number
}

variable "autoscaling_cpu_target" {
  description = "Average CPU percent that autoscaling holds the service at."
  type        = number
  default     = 60
}

variable "ecr_repository_arn" {
  description = "ECR repository the task execution role may pull from."
  type        = string
}

variable "permissions_boundary_arn" {
  description = "Permissions boundary attached to every role this module creates."
  type        = string
}
