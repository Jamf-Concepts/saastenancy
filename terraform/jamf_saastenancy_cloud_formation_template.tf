# Variables
variable "KeyName" {
  description = "Optional EC2 KeyPair name. Leave empty (recommended); the security group does not open SSH, use SSM Session Manager for shell access."
  type        = string
  default     = ""
}
variable "InstanceType" {
  description = "EC2 instance type"
  type        = string
  default     = "t4g.micro"
}
variable "TenantDomain" {
  description = "Tenant domain(s) to restrict sign-in to, injected into the SaaS tenant-restriction header; space separated if multiple"
  type        = string
  default     = "example.com"

  validation {
    condition     = can(regex("^[A-Za-z0-9._,-]+( [A-Za-z0-9._,-]+)*$", var.TenantDomain))
    error_message = "TenantDomain must be one or more values separated by single spaces, using only letters, digits, dots, hyphens, underscores and commas."
  }

  # A SaaS login hostname here would be injected as an allowed tenant, so reject it
  validation {
    condition = !anytrue([
      for d in split(" ", var.TenantDomain) :
      contains(flatten(values(local.saas_login_hostnames)), lower(d))
    ])
    error_message = "TenantDomain must not be a SaaS login hostname (for example accounts.google.com or login.microsoftonline.com)."
  }
}
variable "SaaSApplication" {
  description = "Choose which application to allow for the domain"
  type        = string
  default     = "Google"

  validation {
    condition     = contains(keys(local.saas_login_hostnames), var.SaaSApplication)
    error_message = "SaaSApplication must be one of: ${join(", ", keys(local.saas_login_hostnames))}."
  }
}

data "aws_vpc" "default" {
  default = true
}

data "aws_caller_identity" "current" {}

resource "random_id" "ssm_suffix" {
  byte_length = 8
}


variable "VPCId" {
  description = "VPC Id where the instance will be launched"
  type        = string
}
variable "SubnetId" {
  description = "Subnet Id where the instance will be launched"
  type        = string
}

# Define local mappings for AMI IDs based on region
locals {
  region_amis = {
    "us-east-1"      = "ami-0eb01a520e67f7f20"
    "us-east-2"      = "ami-07a5db12eede6ff87"
    "us-west-1"      = "ami-05f45e0f5aeac9a24"
    "us-west-2"      = "ami-00a0b62a1660255c0"
    "ap-southeast-2" = "ami-01b5f7a30f320f409"
    "ap-northeast-1" = "ami-09ff6f432d0ee628e"
    "eu-central-1"   = "ami-00068b9d3a9643636"
    "eu-west-2"      = "ami-05e77069ed898709c"
  }

  saas_login_hostnames = {
    Google    = ["accounts.google.com"]
    Microsoft = ["login.microsoftonline.com", "login.microsoft.com", "login.windows.net", "login.live.com"]
    Slack     = ["slack.com"]
    Dropbox   = ["www.dropbox.com"]
  }

  profile_bucket = "saastenancy-profile-${random_id.ssm_suffix.hex}"
  profile_key    = "JSCP_Proxy_Cert.mobileconfig"

  init_script = templatefile("${path.module}/script.sh", {
    SaaSApplication = var.SaaSApplication
    TenantDomain    = var.TenantDomain
    ProfileBucket   = local.profile_bucket
    ProfileKey      = local.profile_key
    AwsRegion       = var.aws_region
  })

  domain_array = local.saas_login_hostnames[var.SaaSApplication]
}



# Resources
resource "aws_security_group" "InstanceSecurityGroup" {
  name        = "InstanceSecurityGroup"
  description = "Allow access to port 443 and 80"
  # Use the VPC ID from the variable if it's provided, otherwise fall back to the default VPC
  vpc_id = var.VPCId != "" ? var.VPCId : data.aws_vpc.default.id

  ingress {
    from_port   = 443
    to_port     = 443
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }

  ingress {
    from_port   = 80
    to_port     = 80
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }

  # Optional: Define egress rules (default allows all outbound traffic)
  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = {
    Name = "InstanceSecurityGroup"
  }
}

resource "aws_iam_role" "SaaSTenancyInstanceRole" {
  name = "SaaSTenancyInstanceRole-${random_id.ssm_suffix.hex}"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Action = "sts:AssumeRole"
        Effect = "Allow"
        Principal = {
          Service = "ec2.amazonaws.com"
        }
      }
    ]
  })
}

# Private bucket the instance uploads the mobileconfig to; the operator reads it with their own credentials
resource "aws_s3_bucket" "ProfileBucket" {
  bucket        = local.profile_bucket
  force_destroy = true
}

resource "aws_s3_bucket_public_access_block" "ProfileBucket" {
  bucket                  = aws_s3_bucket.ProfileBucket.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_server_side_encryption_configuration" "ProfileBucket" {
  bucket = aws_s3_bucket.ProfileBucket.id

  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

# Session Manager access in place of SSH: AmazonSSMManagedInstanceCore minus ssm:GetParameter(s) on *,
# so a compromised proxy cannot read account parameters
resource "aws_iam_role_policy" "SaaSTenancyInstanceSessionManager" {
  name = "SaaSTenancyInstanceSessionManager-${random_id.ssm_suffix.hex}"
  role = aws_iam_role.SaaSTenancyInstanceRole.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect = "Allow"
        Action = [
          "ssm:DescribeAssociation",
          "ssm:DescribeDocument",
          "ssm:GetDocument",
          "ssm:ListAssociations",
          "ssm:ListInstanceAssociations",
          "ssm:UpdateAssociationStatus",
          "ssm:UpdateInstanceAssociationStatus",
          "ssm:UpdateInstanceInformation",
          "ssmmessages:CreateControlChannel",
          "ssmmessages:CreateDataChannel",
          "ssmmessages:OpenControlChannel",
          "ssmmessages:OpenDataChannel",
          "ec2messages:AcknowledgeMessage",
          "ec2messages:DeleteMessage",
          "ec2messages:FailMessage",
          "ec2messages:GetEndpoint",
          "ec2messages:GetMessages",
          "ec2messages:SendReply",
        ]
        Resource = "*"
      }
    ]
  })
}

resource "aws_iam_role_policy" "SaaSTenancyInstanceProfilePolicy" {
  name = "SaaSTenancyInstanceProfilePolicy-${random_id.ssm_suffix.hex}"
  role = aws_iam_role.SaaSTenancyInstanceRole.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Action   = "s3:PutObject"
        Effect   = "Allow"
        Resource = "${aws_s3_bucket.ProfileBucket.arn}/${local.profile_key}"
      }
    ]
  })
}

resource "aws_iam_instance_profile" "SaaSTenancyInstanceProfile" {
  name = "SaaSTenancyInstanceProfile-${random_id.ssm_suffix.hex}"
  role = aws_iam_role.SaaSTenancyInstanceRole.name
}

resource "aws_instance" "SaaSTenancyNginx" {
  instance_type          = var.InstanceType
  vpc_security_group_ids = [aws_security_group.InstanceSecurityGroup.id]
  key_name               = var.KeyName != "" ? var.KeyName : null
  ami                    = local.region_amis[var.aws_region]
  subnet_id              = var.SubnetId
  user_data_base64       = base64gzip(local.init_script)
  iam_instance_profile   = aws_iam_instance_profile.SaaSTenancyInstanceProfile.name

  metadata_options {
    http_tokens = "required"
  }

  tags = {
    Name = "SaaSTenancyNginx"
  }

  # Add any other required configurations here.
}

resource "aws_eip" "ElasticIP" {
  domain   = "vpc"
  instance = aws_instance.SaaSTenancyNginx.id
}

# Outputs
output "InstanceId" {
  description = "The Instance ID"
  value       = aws_instance.SaaSTenancyNginx.id
}

output "PublicIP" {
  description = "The Public IP address of the instance please add this as your JSC custom gateway address"
  value       = aws_eip.ElasticIP.public_ip
}
