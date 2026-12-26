terraform {
  required_version = ">= 1.11"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.59"
    }
  }
  backend "s3" {
    bucket       = "shipguard-tfstate-520701146276"
    key          = "platform/terraform.tfstate"
    region       = "ap-south-1"
    use_lockfile = true
  }
}

provider "aws" {
  region = "ap-south-1"
}

variable "my_ip" {
  description = "Your public IP as a /32"
  type        = string
}

data "aws_caller_identity" "me" {}

data "aws_availability_zones" "available" {
  state = "available"
}

module "vpc" {
  source  = "terraform-aws-modules/vpc/aws"
  version = "6.9.0"

  name            = "shipguard"
  cidr            = "10.0.0.0/16"
  azs             = slice(data.aws_availability_zones.available.names, 0, 2)
  private_subnets = ["10.0.1.0/24", "10.0.2.0/24"]
  public_subnets  = ["10.0.101.0/24", "10.0.102.0/24"]

  enable_nat_gateway = true
  single_nat_gateway = true

  public_subnet_tags  = { "kubernetes.io/role/elb" = 1 }
  private_subnet_tags = { "kubernetes.io/role/internal-elb" = 1 }
}

module "eks" {
  source  = "terraform-aws-modules/eks/aws"
  version = "21.31.0"

  name               = "shipguard"
  kubernetes_version = "1.36"
  vpc_id             = module.vpc.vpc_id
  subnet_ids         = module.vpc.private_subnets

  endpoint_public_access                   = true
  endpoint_public_access_cidrs             = [var.my_ip]
  enable_cluster_creator_admin_permissions = true

  addons = {
    coredns                = {}
    kube-proxy             = {}
    vpc-cni                = { before_compute = true }
    eks-pod-identity-agent = { before_compute = true }
  }

  eks_managed_node_groups = {
    default = {
      instance_types = ["m7i-flex.large"]
      min_size       = 2
      max_size       = 3
      desired_size   = 2
    }
  }
}

# Roles that pods assume through EKS Pod Identity
data "aws_iam_policy_document" "pods" {
  statement {
    actions = ["sts:AssumeRole", "sts:TagSession"]
    principals {
      type        = "Service"
      identifiers = ["pods.eks.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "lbc" {
  name               = "shipguard-lbc"
  assume_role_policy = data.aws_iam_policy_document.pods.json
}

resource "aws_iam_role_policy" "lbc" {
  name   = "load-balancer-controller"
  role   = aws_iam_role.lbc.id
  policy = file("${path.module}/lbc-policy.json")
}

resource "aws_eks_pod_identity_association" "lbc" {
  cluster_name    = module.eks.cluster_name
  namespace       = "kube-system"
  service_account = "aws-load-balancer-controller"
  role_arn        = aws_iam_role.lbc.arn
}

resource "aws_iam_role" "kyverno" {
  name               = "shipguard-kyverno"
  assume_role_policy = data.aws_iam_policy_document.pods.json
}

resource "aws_iam_role_policy_attachment" "kyverno_ecr" {
  role       = aws_iam_role.kyverno.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonEC2ContainerRegistryReadOnly"
}

resource "aws_eks_pod_identity_association" "kyverno" {
  for_each        = toset(["kyverno-admission-controller", "kyverno-reports-controller"])
  cluster_name    = module.eks.cluster_name
  namespace       = "kyverno"
  service_account = each.value
  role_arn        = aws_iam_role.kyverno.arn
}

# Scanner instance: no SSH key, no inbound rules, reached through SSM
data "aws_ssm_parameter" "al2023" {
  name = "/aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-x86_64"
}

resource "aws_iam_role" "scanner" {
  name = "shipguard-scanner"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Action    = "sts:AssumeRole"
      Principal = { Service = "ec2.amazonaws.com" }
    }]
  })
}

resource "aws_iam_role_policy_attachment" "scanner_ssm" {
  role       = aws_iam_role.scanner.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

resource "aws_iam_role_policy" "scanner_reports" {
  name = "write-reports"
  role = aws_iam_role.scanner.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = "s3:PutObject"
      Resource = "arn:aws:s3:::shipguard-reports-${data.aws_caller_identity.me.account_id}/*"
    }]
  })
}

resource "aws_iam_instance_profile" "scanner" {
  name = "shipguard-scanner"
  role = aws_iam_role.scanner.name
}

resource "aws_security_group" "scanner" {
  name   = "shipguard-scanner"
  vpc_id = module.vpc.vpc_id
  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }
}

resource "aws_instance" "scanner" {
  ami                    = data.aws_ssm_parameter.al2023.value
  instance_type          = "c7i-flex.large"
  subnet_id              = module.vpc.private_subnets[0]
  vpc_security_group_ids = [aws_security_group.scanner.id]
  iam_instance_profile   = aws_iam_instance_profile.scanner.name

  metadata_options {
    http_tokens = "required"
  }

  root_block_device {
    volume_size = 30
    encrypted   = true
  }

  user_data = <<-SCRIPT
    #!/bin/bash
    dnf install -y docker
    systemctl enable --now docker
  SCRIPT

  tags = { Name = "shipguard-scanner" }

  depends_on = [module.vpc]
}

output "vpc_id" {
  value = module.vpc.vpc_id
}

output "scanner_id" {
  value = aws_instance.scanner.id
}