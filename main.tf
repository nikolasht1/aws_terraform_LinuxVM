# Configure the AWS Provider
provider "aws" {
  region = "us-east-1"
}

# -----------------------------------------------------------------
# 1. SSH KEY GENERATION & NETWORK DATA FETCHING
# -----------------------------------------------------------------

# Generate a secure private key
resource "tls_private_key" "ec2_key" {
  algorithm = "RSA"
  rsa_bits  = 4096
}

# Create an AWS Key Pair using the generated public key
resource "aws_key_pair" "deployer_key" {
  key_name   = "linux-ec2-keypair"
  public_key = tls_private_key.ec2_key.public_key_openssh
}

# Save the private key locally for SSH access
resource "local_file" "ssh_key" {
  filename        = "${path.module}/linux-ec2-keypair.pem"
  content         = tls_private_key.ec2_key.private_key_pem
  file_permission = "0400"
}

# Get the default VPC data
data "aws_vpc" "default" {
  default = true
}

# Get default subnets data for the Load Balancer (ALB requires at least two subnets)
data "aws_subnets" "default" {
  filter {
    name   = "vpc-id"
    values = [data.aws_vpc.default.id]
  }
}

# Get the latest Amazon Linux 2023 AMI
data "aws_ami" "amazon_linux_2023" {
  most_recent = true
  owners      = ["amazon"]

  filter {
    name   = "name"
    values = ["al2023-ami-2023.*-x86_64"]
  }

  filter {
    name   = "virtualization-type"
    values = ["hvm"]
  }
}

# -----------------------------------------------------------------
# 2. SSL/TLS CERTIFICATE GENERATION (Self-Signed for ACM)
# -----------------------------------------------------------------

# Generate a private key for the SSL Certificate
resource "tls_private_key" "cert_key" {
  algorithm = "RSA"
  rsa_bits  = 2048
}

# Create a self-signed certificate
resource "tls_self_signed_cert" "app_cert" {
  private_key_pem = tls_private_key.cert_key.private_key_pem

  subject {
    common_name  = "example.com"
    organization = "DevOps Sandbox"
  }

  validity_period_hours = 8760 # Valid for 1 year

  allowed_uses = [
    "key_encipherment",
    "digital_signature",
    "server_auth",
  ]
}

# Upload the self-signed certificate to AWS Certificate Manager (ACM)
resource "aws_acm_certificate" "alb_cert" {
  private_key      = tls_private_key.cert_key.private_key_pem
  certificate_body = tls_self_signed_cert.app_cert.cert_pem
}

# -----------------------------------------------------------------
# 3. FIREWALL / SECURITY GROUPS
# -----------------------------------------------------------------

# Security Group for the Instance (Allows SSH from anywhere and HTTP from the Load Balancer)
resource "aws_security_group" "instance_sg" {
  name        = "allow_ssh_and_alb"
  description = "Allow inbound SSH and traffic from ALB"
  vpc_id      = data.aws_vpc.default.id

  ingress {
    description = "SSH from anywhere"
    from_port   = 22
    to_port     = 22
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }

  ingress {
    description     = "HTTP from ALB"
    from_port       = 80
    to_port         = 80
    protocol        = "tcp"
    security_groups = [aws_security_group.alb_sg.id]
  }

  egress {
    description = "Allow all outbound traffic"
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }
}

# Security Group for the Application Load Balancer (Allows public HTTP and HTTPS traffic)
resource "aws_security_group" "alb_sg" {
  name        = "allow_public_web"
  description = "Allow public HTTP and HTTPS traffic to ALB"
  vpc_id      = data.aws_vpc.default.id

  ingress {
    description = "Public HTTP"
    from_port   = 80
    to_port     = 80
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }

  ingress {
    description = "Public HTTPS"
    from_port   = 443
    to_port     = 443
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }

  egress {
    description = "Allow all outbound traffic"
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }
}

# -----------------------------------------------------------------
# 4. EC2 INSTANCE & STATIC PUBLIC IP (ELASTIC IP)
# -----------------------------------------------------------------

# Launch the Amazon Linux EC2 Instance
resource "aws_instance" "web_server" {
  ami           = data.aws_ami.amazon_linux_2023.id
  instance_type = "t3.micro" 

  key_name               = aws_key_pair.deployer_key.key_name
  vpc_security_group_ids = [aws_security_group.instance_sg.id]

  user_data = <<-EOF
              #!/bin/bash
              dnf install -y httpd
              systemctl start httpd
              systemctl enable httpd
              echo "<h1>Hello from Amazon Linux via Secure ALB!</h1>" > /var/www/html/index.html
              EOF

  tags = {
    Name = "Amazon-Linux-EC2"
  }
}

# Allocate a Static Public IP (Elastic IP) and bind it directly to the EC2 Instance
resource "aws_eip" "instance_eip" {
  instance = aws_instance.web_server.id
  domain   = "vpc"

  tags = {
    Name = "EC2-Static-IP"
  }
}

# -----------------------------------------------------------------
# 5. APPLICATION LOAD BALANCER & ROUTING
# -----------------------------------------------------------------

# Create an Application Load Balancer
resource "aws_lb" "public_alb" {
  name               = "public-load-balancer"
  internal           = false
  load_balancer_type = "application"
  security_groups    = [aws_security_group.alb_sg.id]
  subnets            = data.aws_subnets.default.ids
}

# Create a Target Group for the Load Balancer (ALB speaks HTTP to the instance internal port 80)
resource "aws_lb_target_group" "alb_tg" {
  name     = "alb-target-group"
  port     = 80
  protocol = "HTTP"
  vpc_id   = data.aws_vpc.default.id

  health_check {
    path                = "/"
    port                = "80"
    protocol            = "HTTP"
    healthy_threshold   = 3
    unhealthy_threshold = 3
    timeout             = 5
    interval            = 30
  }
}

# Register the EC2 instance with the Target Group
resource "aws_lb_target_group_attachment" "tg_attachment" {
  target_group_arn = aws_lb_target_group.alb_tg.arn
  target_id        = aws_instance.web_server.id
  port             = 80
}

# Inbound HTTP (Port 80) Listener: Automatically redirects traffic to secure HTTPS (Port 443)
resource "aws_lb_listener" "http_redirect" {
  load_balancer_arn = aws_lb.public_alb.arn
  port              = "80"
  protocol          = "HTTP"

  default_action {
    type = "redirect"

    redirect {
      port        = "443"
      protocol    = "HTTPS"
      status_code = "HTTP_301"
    }
  }
}

# Inbound HTTPS (Port 443) Listener: Terminates SSL and forwards traffic to the Target Group
resource "aws_lb_listener" "https_listener" {
  load_balancer_arn = aws_lb.public_alb.arn
  port              = "443"
  protocol          = "HTTPS"
  ssl_policy        = "ELBSecurityPolicy-2016-08"
  certificate_arn   = aws_acm_certificate.alb_cert.arn

  default_action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.alb_tg.arn
  }
}

# -----------------------------------------------------------------
# 6. OUTPUTS
# -----------------------------------------------------------------

output "instance_static_public_ip" {
  description = "The static Elastic IP address directly attached to the EC2 instance"
  value       = aws_eip.instance_eip.public_ip
}

output "load_balancer_secure_url" {
  description = "The secure HTTPS entry point for your application load balancer"
  value       = "https://${aws_lb.public_alb.dns_name}"
}

