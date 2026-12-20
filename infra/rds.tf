# RDS PostgreSQL in the private subnets, sized for the AWS Free Plan.
# Only the EKS nodes/pods (EKS cluster security group) can reach it.

resource "aws_db_subnet_group" "postgres" {
  name = lower("${local.env}-${local.eks_name}-postgres")

  subnet_ids = [
    aws_subnet.private_zone1.id,
    aws_subnet.private_zone2.id,
    aws_subnet.private_zone3.id,
  ]

  tags = {
    Name = "${local.env}-${local.eks_name}-postgres"
  }
}

resource "aws_security_group" "postgres" {
  name        = "${local.env}-${local.eks_name}-postgres"
  description = "PostgreSQL access from EKS nodes only"
  vpc_id      = aws_vpc.main.id

  ingress {
    description     = "PostgreSQL from EKS nodes and pods"
    from_port       = 5432
    to_port         = 5432
    protocol        = "tcp"
    security_groups = [aws_eks_cluster.eks.vpc_config[0].cluster_security_group_id]
  }

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = {
    Name = "${local.env}-${local.eks_name}-postgres"
  }
}

resource "aws_db_instance" "postgres" {
  identifier = lower("${local.env}-${local.eks_name}-postgres")

  engine         = "postgres"
  engine_version = "17"

  # Free Plan limits: micro instance, Single-AZ, small gp2 volume
  instance_class    = "db.t4g.micro"
  allocated_storage = 20
  storage_type      = "gp2"
  storage_encrypted = true
  multi_az          = false

  db_name  = "appdb"
  username = "dbadmin"
  # Password is generated and stored in AWS Secrets Manager (~$0.40/month)
  manage_master_user_password = true

  db_subnet_group_name   = aws_db_subnet_group.postgres.name
  vpc_security_group_ids = [aws_security_group.postgres.id]
  publicly_accessible    = false

  # Free Plan accounts can be refused longer retention periods
  backup_retention_period = 1

  # Easy teardown while testing. For real production data set
  # skip_final_snapshot = false and deletion_protection = true.
  skip_final_snapshot = true
  deletion_protection = false

  tags = {
    Name = "${local.env}-${local.eks_name}-postgres"
  }
}

output "rds_endpoint" {
  description = "PostgreSQL host to use from pods"
  value       = aws_db_instance.postgres.address
}

output "rds_master_secret_arn" {
  description = "Secrets Manager secret holding the master username/password"
  value       = aws_db_instance.postgres.master_user_secret[0].secret_arn
}
