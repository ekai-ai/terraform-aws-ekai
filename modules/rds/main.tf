resource "aws_security_group" "rds_sg" {
  name        = "${var.env}-rds-postgresql-sg"
  description = "Allow inbound traffic to PostgreSQL ${var.env}"
  vpc_id      = var.vpc_id

  ingress {
    from_port   = 5432
    to_port     = 5432
    protocol    = "tcp"
    cidr_blocks = var.ingress_cidrs
    description = "Allow PostgreSQL access from within the VPC only"
  }

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  # With network.vpc_id, scripts/self-deploy.sh allows ec2:DeleteTags only
  # on this Name: keep the two in step.
  tags = {
    Name    = "${var.env}-rds-postgresql-sg"
    managed = "Terraform"
  }
}
resource "aws_db_subnet_group" "rds_subnet_group" {
  name       = "${var.env}-rds-subnet-group"
  subnet_ids = var.private_subnet_ids

  tags = {
    Name    = "${var.env}-rds-subnet-group"
    managed = "Terraform"
  }

}
# Skipped for self_service, which generates its own credentials below.
data "aws_secretsmanager_secret_version" "ekai-db" {
  count     = var.self_service ? 0 : 1
  secret_id = var.secrets_name
}

resource "random_password" "backend_db" {
  count   = var.self_service ? 1 : 0
  length  = 24
  special = false
}

locals {
  backend_db_username = var.self_service ? "ekai_backend" : jsondecode(data.aws_secretsmanager_secret_version.ekai-db[0].secret_string)["backend_db_username"]
  backend_db_password = var.self_service ? random_password.backend_db[0].result : jsondecode(data.aws_secretsmanager_secret_version.ekai-db[0].secret_string)["backend_db_password"]
  backend_db_name     = var.self_service ? "ekai_backend" : jsondecode(data.aws_secretsmanager_secret_version.ekai-db[0].secret_string)["backend_db_name"]
}
resource "aws_db_instance" "ekai_postgresql" {
  allocated_storage   = var.allocated_storage
  engine              = "postgres"
  engine_version      = var.engine_version
  db_name             = local.backend_db_name
  instance_class      = var.db_instance_class
  username            = local.backend_db_username
  password            = local.backend_db_password
  port                = "5432"
  multi_az            = var.multi_az
  identifier          = "${var.env}-ekai-saas-db"
  publicly_accessible = "false"
  # AWS's default group for the engine's major version.
  parameter_group_name    = "default.postgres${split(".", var.engine_version)[0]}"
  storage_type            = var.storage_type
  vpc_security_group_ids  = [aws_security_group.rds_sg.id]
  db_subnet_group_name    = aws_db_subnet_group.rds_subnet_group.name
  backup_retention_period = var.backup_retention_period
  skip_final_snapshot     = true # No final snapshot needed

  tags = {
    Name    = "${var.env}-ekai-saas"
    managed = "terraform"

  }
}
