environment = "staging"
vpc_cidr    = "10.10.0.0/16"

nat_gateway_count = 1

orders_api_desired_count = 1
orders_api_max_count     = 2
notify_svc_desired_count = 1
notify_svc_max_count     = 2
task_cpu                 = 256
task_memory              = 512

db_instance_class        = "db.t4g.micro"
db_allocated_storage     = 20
db_multi_az              = false
db_backup_retention_days = 7
db_deletion_protection   = false

log_retention_days = 14
