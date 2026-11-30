resource "aws_kms_key" "database" {
  description             = "SonarQube DCE RDS encryption"
  enable_key_rotation     = true
  deletion_window_in_days = 30
}

resource "aws_security_group" "database" {
  name_prefix = "${var.cluster_name}-database-"
  description = "PostgreSQL only from private EKS workers"
  vpc_id      = module.vpc.vpc_id
}

resource "aws_vpc_security_group_ingress_rule" "database" {
  security_group_id            = aws_security_group.database.id
  referenced_security_group_id = module.eks.node_security_group_id
  from_port                    = 5432
  to_port                      = 5432
  ip_protocol                  = "tcp"
}

resource "aws_db_parameter_group" "sonarqube" {
  name_prefix = "${var.cluster_name}-"
  family      = "postgres${split(".", var.db_engine_version)[0]}"
  parameter {
    name  = "rds.force_ssl"
    value = "1"
  }
}

resource "random_id" "snapshot" {
  byte_length = 4
}

resource "aws_db_instance" "sonarqube" {
  identifier                      = "${var.cluster_name}-postgres"
  engine                          = "postgres"
  engine_version                  = var.db_engine_version
  instance_class                  = var.db_instance_class
  db_name                         = var.db_name
  username                        = var.db_username
  password                        = random_password.database.result
  multi_az                        = true
  publicly_accessible             = false
  db_subnet_group_name            = module.vpc.database_subnet_group_name
  vpc_security_group_ids          = [aws_security_group.database.id]
  parameter_group_name            = aws_db_parameter_group.sonarqube.name
  storage_type                    = "gp3"
  allocated_storage               = var.db_allocated_storage
  max_allocated_storage           = var.db_max_allocated_storage
  storage_encrypted               = true
  kms_key_id                      = aws_kms_key.database.arn
  backup_retention_period         = 14
  backup_window                   = "03:00-04:00"
  maintenance_window              = "sun:05:00-sun:06:00"
  auto_minor_version_upgrade      = true
  deletion_protection             = var.deletion_protection
  skip_final_snapshot             = false
  final_snapshot_identifier       = "${var.cluster_name}-final-${random_id.snapshot.hex}"
  copy_tags_to_snapshot           = true
  enabled_cloudwatch_logs_exports = ["postgresql", "upgrade"]

  lifecycle {
    precondition {
      condition     = var.db_allocated_storage >= 100 && var.db_max_allocated_storage >= var.db_allocated_storage * 1.1
      error_message = "RDS requires >=100 GiB initially and an autoscaling ceiling at least 10% larger."
    }
  }
}
