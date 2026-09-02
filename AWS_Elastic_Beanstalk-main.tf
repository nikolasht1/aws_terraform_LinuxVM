# Configure the AWS Provider
provider "aws" {
  region = "us-east-1"
}

# -----------------------------------------------------------------
# 1. IAM, NETWORK, AND SECURITY SETTINGS
# -----------------------------------------------------------------
data "aws_vpc" "default" {
  default = true
}

resource "aws_security_group" "spree_shared_sg" {
  name        = "spree-local-and-external-db-sg"
  description = "Allows communication between local Beanstalk instance and external Master"
  vpc_id      = data.aws_vpc.default.id

  # Allow external DB node to accept sync replication from local Beanstalk host
  ingress {
    from_port   = 5432
    to_port     = 5432
    protocol    = "tcp"
    self        = true
  }

  ingress {
    from_port   = 80
    to_port     = 80
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }

  ingress {
    from_port   = 22
    to_port     = 22
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }
}

resource "aws_iam_role" "eb_ec2_role" {
  name = "spree-single-instance-db-role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Action = "sts:AssumeRole"
      Effect = "Allow"
      Principal = { Service = "://amazonaws.com" }
    }]
  })
}

resource "aws_iam_role_policy_attachment" "eb_web_tier" {
  role       = aws_iam_role.eb_ec2_role.name
  policy_arn = "arn:aws:iam::aws:policy/AWSElasticBeanstalkWebTier"
}

resource "aws_iam_instance_profile" "eb_instance_profile" {
  name = "spree-single-instance-profile"
  role = aws_iam_role.eb_ec2_role.name
}

# -----------------------------------------------------------------
# 2. EXTERNAL DATABASE MASTER (SECONDARY REPLICA/NODE)
# -----------------------------------------------------------------
resource "aws_db_instance" "external_master" {
  identifier             = "spree-external-master-node"
  allocated_storage      = 20
  engine                 = "postgres"
  engine_version         = "16.1"
  instance_class         = "db.t4g.micro"
  db_name                = "spree_production"
  username               = "spree_admin"
  password               = "SecureExternalMasterPassword123!"
  skip_final_snapshot    = true
  vpc_security_group_ids = [aws_security_group.spree_shared_sg.id]
}

# -----------------------------------------------------------------
# 3. ELASTIC BEANSTALK CONFIGURATION (SINGLE-INSTANCE WITH LOCAL DB)
# -----------------------------------------------------------------
resource "aws_elastic_beanstalk_application" "spree_app" {
  name = "spree-dual-db-app"
}

resource "aws_elastic_beanstalk_environment" "spree_env" {
  name                = "spree-dual-db-env"
  application         = aws_elastic_beanstalk_application.spree_app.name
  solution_stack_name = "64bit Amazon Linux 2023 v4.1.1 running Ruby 3.3"

  # --- CRITICAL: Turn OFF Auto-Scaling to prevent local database data loss ---
  setting {
    namespace = "aws:elasticbeanstalk:environment"
    name      = "EnvironmentType"
    value     = "SingleInstance" # Disables Load Balancers; binds public IP directly to instance
  }

  setting {
    namespace = "aws:autoscaling:launchconfiguration"
    name      = "IamInstanceProfile"
    value     = aws_iam_instance_profile.eb_instance_profile.name
  }

  setting {
    namespace = "aws:autoscaling:launchconfiguration"
    name      = "InstanceType"
    value     = "t3.medium" # Needs overhead to run Spree, Puma, and a local PostgreSQL cluster
  }

  setting {
    namespace = "aws:autoscaling:launchconfiguration"
    name      = "SecurityGroups"
    value     = aws_security_group.spree_shared_sg.name
  }

  # --- Connection strings for both local and external database endpoints ---
  setting {
    namespace = "aws:elasticbeanstalk:application:environment"
    name      = "RAILS_ENV"
    value     = "production"
  }

  # Primary database pointer pointing locally to localhost loopback
  setting {
    namespace = "aws:elasticbeanstalk:application:environment"
    name      = "DATABASE_URL"
    value     = "postgresql://spree_local_user:LocalPassword123!@127.0.0.1:5432/spree_production"
  }

  # Secondary database master pointer used by your app/Bucardo to sync multi-master state
  setting {
    namespace = "aws:elasticbeanstalk:application:environment"
    name      = "EXTERNAL_MASTER_DATABASE_URL"
    value     = "postgresql://${aws_db_instance.external_master.username}:${aws_db_instance.external_master.password}@${aws_db_instance.external_master.endpoint}/${aws_db_instance.external_master.db_name}"
  }
}

# -----------------------------------------------------------------
# 4. OUTPUTS
# -----------------------------------------------------------------
output "beanstalk_public_url" {
  value = "http://${aws_elastic_beanstalk_environment.spree_env.cname}"
}

output "external_master_endpoint" {
  value = aws_db_instance.external_master.endpoint
}

