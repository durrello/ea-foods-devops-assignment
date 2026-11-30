locals {
  prefix       = "${var.project}-${var.environment}"
  ecr_registry = "${var.aws_account_id}.dkr.ecr.${var.region}.amazonaws.com"
  boundary_arn = "arn:aws:iam::${var.aws_account_id}:policy/${var.project}-workload-boundary"
  azs          = length(var.azs) > 0 ? var.azs : ["${var.region}a", "${var.region}b"]
}
