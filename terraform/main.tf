locals {
  name = "${var.project}-${var.environment}"
}

data "aws_vpc" "default" {
  default = true
}

data "aws_subnets" "default" {
  filter {
    name   = "vpc-id"
    values = [data.aws_vpc.default.id]
  }
}

# Latest Amazon Linux 2023 AMI via the public SSM parameter (always current, no hard-coded AMI id).
data "aws_ssm_parameter" "al2023" {
  name = "/aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-x86_64"
}

resource "aws_security_group" "app" {
  name_prefix = "${local.name}-"
  description = "App access for ${local.name}"
  vpc_id      = data.aws_vpc.default.id

  # Only port 80 is open. No SSH: administration goes through SSM Session Manager.
  ingress {
    description = "HTTP to app"
    from_port   = 80
    to_port     = 80
    protocol    = "tcp"
    cidr_blocks = var.http_allowed_cidrs
  }

  egress {
    description = "Outbound (image pulls, SSM, CloudWatch)"
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  lifecycle {
    create_before_destroy = true
  }
}

resource "aws_cloudwatch_log_group" "app" {
  name              = "/${var.project}/${var.environment}/app"
  retention_in_days = var.log_retention_days
}

resource "aws_instance" "app" {
  ami                    = data.aws_ssm_parameter.al2023.value
  instance_type          = var.instance_type
  subnet_id              = sort(data.aws_subnets.default.ids)[0]
  vpc_security_group_ids = [aws_security_group.app.id]
  iam_instance_profile   = aws_iam_instance_profile.app.name

  user_data = templatefile("${path.module}/templates/user_data.sh.tpl", {
    environment    = var.environment
    region         = var.region
    log_group      = aws_cloudwatch_log_group.app.name
    initial_image  = var.initial_image
    deploy_script  = file("${path.module}/../scripts/deploy-app.sh")
    health_script  = file("${path.module}/../scripts/system_health.sh")
    health_service = file("${path.module}/../systemd/system-health.service")
    health_timer   = file("${path.module}/../systemd/system-health.timer")
  })
  user_data_replace_on_change = false # deploys go through SSM; don't recreate the box for script edits

  metadata_options {
    http_tokens                 = "required" # IMDSv2 only
    http_put_response_hop_limit = 1
  }

  root_block_device {
    volume_size = var.root_volume_gb
    volume_type = "gp3"
    encrypted   = true
  }

  tags = {
    Name = local.name
  }
}
