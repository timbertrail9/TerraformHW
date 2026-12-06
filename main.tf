terraform {
  required_version = ">= 1.2.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 4.16"
    }
  }
}

provider "aws" {
  region = "us-west-2"

  default_tags {
    tags = { Project = "seis616-terraform" }
  }
}

data "aws_availability_zones" "available" {
  state = "available"

  filter {
    name   = "zone-type"
    values = ["availability-zone"]
  }
}

data "aws_ssm_parameter" "amazon_linux" {
  name = "/aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-x86_64"
}

variable "instance1_name" {
  type        = string
  description = "Name tag for the first web server."
  default     = "web-1"
}

variable "instance2_name" {
  type        = string
  description = "Name tag for the second web server."
  default     = "web-2"
}

locals {
  servers = {
    web1 = { name = var.instance1_name, index = 0 }
    web2 = { name = var.instance2_name, index = 1 }
  }
}

resource "aws_vpc" "lab" {
  cidr_block           = "10.20.0.0/16"
  enable_dns_hostnames = true
  enable_dns_support   = true
}

resource "aws_internet_gateway" "lab" {
  vpc_id = aws_vpc.lab.id
}

resource "aws_subnet" "public" {
  for_each = local.servers

  vpc_id                  = aws_vpc.lab.id
  availability_zone       = data.aws_availability_zones.available.names[each.value.index]
  cidr_block              = cidrsubnet(aws_vpc.lab.cidr_block, 8, each.value.index)
  map_public_ip_on_launch = true
  tags                    = { Name = "public-${each.key}" }
}

resource "aws_subnet" "private" {
  for_each = local.servers

  vpc_id            = aws_vpc.lab.id
  availability_zone = data.aws_availability_zones.available.names[each.value.index]
  cidr_block        = cidrsubnet(aws_vpc.lab.cidr_block, 8, each.value.index + 10)
  tags              = { Name = "private-${each.key}" }
}

resource "aws_route_table" "public" {
  vpc_id = aws_vpc.lab.id

  route {
    cidr_block = "0.0.0.0/0"
    gateway_id = aws_internet_gateway.lab.id
  }
}

resource "aws_route_table_association" "public" {
  for_each = aws_subnet.public

  subnet_id      = each.value.id
  route_table_id = aws_route_table.public.id
}

resource "aws_route_table" "private" {
  vpc_id = aws_vpc.lab.id
}

resource "aws_route_table_association" "private" {
  for_each = aws_subnet.private

  subnet_id      = each.value.id
  route_table_id = aws_route_table.private.id
}

resource "aws_security_group" "http" {
  for_each = toset(["web", "alb"])

  name_prefix = "seis616-${each.key}-"
  description = "Public HTTP for the ${each.key} tier"
  vpc_id      = aws_vpc.lab.id

  ingress {
    protocol    = "tcp"
    from_port   = 80
    to_port     = 80
    cidr_blocks = ["0.0.0.0/0"]
  }

  egress {
    protocol    = "-1"
    from_port   = 0
    to_port     = 0
    cidr_blocks = ["0.0.0.0/0"]
  }
}

resource "aws_security_group" "database" {
  name_prefix = "seis616-db-"
  description = "MySQL from web servers only"
  vpc_id      = aws_vpc.lab.id

  ingress {
    protocol        = "tcp"
    from_port       = 3306
    to_port         = 3306
    security_groups = [aws_security_group.http["web"].id]
  }
}

resource "aws_instance" "web" {
  for_each = local.servers

  ami                    = data.aws_ssm_parameter.amazon_linux.value
  instance_type          = "t3.micro"
  subnet_id              = aws_subnet.public[each.key].id
  vpc_security_group_ids = [aws_security_group.http["web"].id]
  tags                   = { Name = each.value.name }

  credit_specification {
    cpu_credits = "standard"
  }

  metadata_options {
    http_endpoint = "enabled"
    http_tokens   = "required"
  }

  root_block_device {
    encrypted = true
  }

  user_data = <<-SCRIPT
    #!/bin/bash
    set -eu
    dnf install -y httpd
    printf 'SEIS 616 Terraform lab: %s\n' '${each.key}' > /var/www/html/index.html
    systemctl enable --now httpd
  SCRIPT

  depends_on = [aws_route_table_association.public]
}

resource "aws_lb" "web" {
  name_prefix        = "seis-"
  internal           = false
  load_balancer_type = "application"
  subnets            = [for subnet in aws_subnet.public : subnet.id]
  security_groups    = [aws_security_group.http["alb"].id]

  depends_on = [aws_route_table_association.public]
}

resource "aws_lb_target_group" "web" {
  name_prefix          = "seis-"
  vpc_id               = aws_vpc.lab.id
  port                 = 80
  protocol             = "HTTP"
  deregistration_delay = 15
}

resource "aws_lb_target_group_attachment" "web" {
  for_each = aws_instance.web

  target_group_arn = aws_lb_target_group.web.arn
  target_id        = each.value.id
  port             = 80
}

resource "aws_lb_listener" "http" {
  load_balancer_arn = aws_lb.web.arn
  port              = 80
  protocol          = "HTTP"

  default_action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.web.arn
  }
}

resource "aws_db_subnet_group" "private" {
  name_prefix = "seis616-"
  subnet_ids  = [for subnet in aws_subnet.private : subnet.id]
}

resource "aws_db_instance" "mysql" {
  identifier_prefix           = "seis616-"
  engine                      = "mysql"
  instance_class              = "db.t3.micro"
  allocated_storage           = 20
  storage_type                = "gp3"
  storage_encrypted           = true
  username                    = "labadmin"
  manage_master_user_password = true
  port                        = 3306
  db_subnet_group_name        = aws_db_subnet_group.private.name
  vpc_security_group_ids      = [aws_security_group.database.id]
  publicly_accessible         = false
  multi_az                    = false
  skip_final_snapshot         = true
}

output "instance1_public_ip" {
  value = aws_instance.web["web1"].public_ip
}

output "instance2_public_ip" {
  value = aws_instance.web["web2"].public_ip
}

output "load_balancer_endpoint" {
  value = "http://${aws_lb.web.dns_name}"
}

output "rds_endpoint" {
  value = aws_db_instance.mysql.endpoint
}
