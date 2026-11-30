environment = "production"
vpc_cidr    = "10.20.0.0/16"

nat_gateway_count = 2

orders_api_desired_count = 2
orders_api_max_count     = 6
notify_svc_desired_count = 2
notify_svc_max_count     = 6
task_cpu                 = 512
task_memory              = 1024

db_instance_class        = "db.t4g.small"
db_allocated_storage     = 50
db_multi_az              = true
db_backup_retention_days = 14
db_deletion_protection   = true

log_retention_days = 90
