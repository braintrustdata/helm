terraform {
  required_version = ">= 1.10.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
    kubernetes = {
      source  = "hashicorp/kubernetes"
      version = "~> 3.0"
    }
  }
}

variable "region" {
  description = "AWS region of the EKS cluster and signing key."
  type        = string
}

variable "cluster_name" {
  description = "Name of the existing EKS cluster with Pod Identity support."
  type        = string
}

variable "namespace" {
  description = "Existing Kubernetes namespace of the Braintrust Helm release."
  type        = string
  default     = "braintrust"
}

variable "gateway_service_account_name" {
  description = "Service account rendered by the Helm chart for the Gateway."
  type        = string
  default     = "braintrust-ai-gateway"
}

provider "aws" {
  region = var.region
}

data "aws_eks_cluster" "gateway" {
  name = var.cluster_name
}

provider "kubernetes" {
  host                   = data.aws_eks_cluster.gateway.endpoint
  cluster_ca_certificate = base64decode(data.aws_eks_cluster.gateway.certificate_authority[0].data)

  exec {
    api_version = "client.authentication.k8s.io/v1beta1"
    command     = "aws"
    args        = ["eks", "get-token", "--cluster-name", var.cluster_name, "--region", var.region]
  }
}

resource "aws_kms_key" "gateway_usage" {
  description              = "Signs Gateway usage credentials for ${var.cluster_name}/${var.namespace}"
  customer_master_key_spec = "RSA_2048"
  key_usage                = "SIGN_VERIFY"
  deletion_window_in_days  = 30

  tags = { Name = "${var.cluster_name}-${var.namespace}-gateway-usage" }
}

data "aws_kms_public_key" "gateway_usage" {
  key_id = aws_kms_key.gateway_usage.arn
}

resource "aws_iam_role" "gateway" {
  name_prefix = "braintrust-gateway-signing-"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "pods.eks.amazonaws.com" }
      Action    = ["sts:AssumeRole", "sts:TagSession"]
      Condition = {
        StringEquals = {
          "aws:RequestTag/eks-cluster-arn"            = data.aws_eks_cluster.gateway.arn
          "aws:RequestTag/kubernetes-namespace"       = var.namespace
          "aws:RequestTag/kubernetes-service-account" = var.gateway_service_account_name
        }
      }
    }]
  })
}

resource "aws_iam_role_policy" "gateway_usage_signing" {
  name = "GatewayUsageSigning"
  role = aws_iam_role.gateway.name

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = "kms:Sign"
      Resource = aws_kms_key.gateway_usage.arn
      Condition = {
        StringEquals = { "kms:SigningAlgorithm" = "RSASSA_PKCS1_V1_5_SHA_256" }
      }
    }]
  })
}

resource "aws_eks_pod_identity_association" "gateway" {
  cluster_name    = data.aws_eks_cluster.gateway.name
  namespace       = var.namespace
  service_account = var.gateway_service_account_name
  role_arn        = aws_iam_role.gateway.arn
}

resource "kubernetes_secret_v1" "gateway_usage" {
  metadata {
    name      = "braintrust-gateway-usage"
    namespace = var.namespace
  }

  data = {
    GATEWAY_USAGE_SIGNING_KEY_ARN    = aws_kms_key.gateway_usage.arn
    GATEWAY_USAGE_SIGNING_PUBLIC_KEY = data.aws_kms_public_key.gateway_usage.public_key
  }

  # A Secret lets the Gateway start. Publish it after signing permission and pod identity exist.
  depends_on = [aws_iam_role_policy.gateway_usage_signing, aws_eks_pod_identity_association.gateway]
}
