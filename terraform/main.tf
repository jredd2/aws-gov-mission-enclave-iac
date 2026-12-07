terraform {
  required_version = ">= 1.5.0"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
  }
}

provider "aws" {
  region = "us-east-1"
}

# Fetch latest Rocky Linux 9 AMI (RHEL 9 binary-compatible)
data "aws_ami" "rocky9" {
  most_recent = true
  owners      = ["792107900819"]

  filter {
    name   = "name"
    values = ["Rocky-9-EC2-Base-9.*x86_64*"]
  }
}

# 1. VPC & Subnet
resource "aws_vpc" "enclave_vpc" {
  cidr_block           = "10.10.0.0/16"
  enable_dns_support   = true
  enable_dns_hostnames = true
  tags                 = { Name = "gov-mission-enclave-vpc" }
}

resource "aws_internet_gateway" "igw" {
  vpc_id = aws_vpc.enclave_vpc.id
  tags   = { Name = "gov-enclave-igw" }
}

resource "aws_subnet" "enclave_subnet" {
  vpc_id                  = aws_vpc.enclave_vpc.id
  cidr_block              = "10.10.1.0/24"
  map_public_ip_on_launch = true
  availability_zone       = "us-east-1a"
  tags                    = { Name = "gov-enclave-subnet-1" }
}

resource "aws_route_table" "rt" {
  vpc_id = aws_vpc.enclave_vpc.id
  route {
    cidr_block = "0.0.0.0/0"
    gateway_id = aws_internet_gateway.igw.id
  }
}

resource "aws_route_table_association" "rta" {
  subnet_id      = aws_subnet.enclave_subnet.id
  route_table_id = aws_route_table.rt.id
}

# 2. Zero-Inbound Security Group (NIST SC-7)
resource "aws_security_group" "zero_trust_sg" {
  name        = "gov-enclave-zero-inbound-sg"
  description = "Zero inbound ports; outbound HTTPS only for SSM and OS updates"
  vpc_id      = aws_vpc.enclave_vpc.id

  egress {
    from_port   = 443
    to_port     = 443
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
    description = "Allow outbound HTTPS for SSM Agent and DNF repositories"
  }

  tags = { Name = "gov-enclave-zero-inbound-sg" }
}

# 3. IAM Role for AWS Systems Manager (Eliminates SSH keys - NIST AC-17)
resource "aws_iam_role" "ssm_role" {
  name = "gov-enclave-ec2-ssm-role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Action    = "sts:AssumeRole"
      Effect    = "Allow"
      Principal = { Service = "ssm.amazonaws.com" }
    }]
  })
}

resource "aws_iam_role_policy_attachment" "ssm_policy" {
  role       = aws_iam_role.ssm_role.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

resource "aws_iam_instance_profile" "ssm_profile" {
  name = "gov-enclave-ssm-profile"
  role = aws_iam_role.ssm_role.name
}

# 4. Rocky Linux 9 Node with Encrypted Storage (NIST SC-28) & SSM Bootstrap
resource "aws_instance" "mission_node" {
  ami                    = data.aws_ami.rocky9.id
  instance_type          = "t3.micro"
  subnet_id              = aws_subnet.enclave_subnet.id
  vpc_security_group_ids = [aws_security_group.zero_trust_sg.id]
  iam_instance_profile   = aws_iam_instance_profile.ssm_profile.name

  # Enforce IMDSv2 (Required by DISA/CIS AWS Benchmarks)
  metadata_options {
    http_endpoint = "enabled"
    http_tokens   = "required"
  }

  root_block_device {
    volume_size = 20
    volume_type = "gp3"
    encrypted   = true
  }

  # Install SSM Agent on boot so you can connect via browser without SSH
  user_data = <<-EOF
              #!/bin/bash
              sudo dnf install -y https://s3.amazonaws.com/ec2-downloads-windows/SSMAgent/latest/linux_amd64/amazon-ssm-agent.rpm
              systemctl enable --now amazon-ssm-agent
              systemctl status amazon-ssm-agent
              EOF

  tags = {
    Name       = "gov-enclave-rhel9-node01"
    Compliance = "DISA-STIG"
    Framework  = "NIST-800-53"
  }
}

# 5. Secondary Encrypted EBS Volume for RHCSA LVM Ansible Lab
resource "aws_ebs_volume" "audit_storage" {
  availability_zone = "us-east-1a"
  size              = 10
  type              = "gp3"
  encrypted         = true
  tags              = { Name = "gov-enclave-lvm-audit-vol" }
}

resource "aws_volume_attachment" "audit_attach" {
  device_name = "/dev/sdf"
  volume_id   = aws_ebs_volume.audit_storage.id
  instance_id = aws_instance.mission_node.id
}

output "ssm_connect_command" {
  value = "aws ssm start-session --target ${aws_instance.mission_node.id}"
}

