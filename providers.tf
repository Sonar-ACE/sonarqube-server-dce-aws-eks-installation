provider "aws" {
  region = var.aws_region
  default_tags {
    tags = local.tags
  }
}

provider "kubernetes" {
  host                   = module.eks.cluster_endpoint
  cluster_ca_certificate = base64decode(module.eks.cluster_certificate_authority_data)
  exec {
    api_version = "client.authentication.k8s.io/v1beta1"
    command     = "aws"
    args        = ["eks", "get-token", "--cluster-name", module.eks.cluster_name, "--region", var.aws_region]
  }
}

provider "helm" {
  kubernetes {
    host                   = module.eks.cluster_endpoint
    cluster_ca_certificate = base64decode(module.eks.cluster_certificate_authority_data)
    exec {
      api_version = "client.authentication.k8s.io/v1beta1"
      command     = "aws"
      args        = ["eks", "get-token", "--cluster-name", module.eks.cluster_name, "--region", var.aws_region]
    }
  }
}

data "aws_caller_identity" "current" {}
data "aws_partition" "current" {}

locals {
  namespace            = "sonarqube-dce"
  release              = "sonarqube"
  fullname             = "sonarqube-sonarqube-dce"
  domain_fqdn          = "${var.host_name}.${lower(var.domain_name)}"
  role_path            = var.role_path != "" ? var.role_path : "/"
  policy_path          = var.policy_path != "" ? var.policy_path : "/"
  permissions_boundary = var.iam_permissions_boundary != "" ? var.iam_permissions_boundary : null
  agents_enabled       = var.enable_hunter_agent || var.enable_remediation_agent
  vortex_enabled       = var.enable_vortex_analysis || var.enable_remediation_agent
  chart_versions = {
    sonarqube  = "2026.5.1004"
    autoscaler = "9.46.6"
    keda       = "2.20.0"
    alb        = "1.14.0"
  }
  autoscaler_images = {
    "1.31" = "v1.31.5"
    "1.32" = "v1.32.7"
    "1.33" = "v1.33.6"
    "1.34" = "v1.34.6"
    "1.35" = "v1.35.3"
    "1.36" = "v1.36.2"
    "1.37" = "v1.37.0"
  }
  tags = {
    Environment = var.environment
    Project     = var.cluster_name
    ManagedBy   = "Terraform"
    Owner       = var.owner_tag
  }
  service_accounts = {
    app          = local.fullname
    orchestrator = "sonarqube-agent-orchestrator"
    vortex       = "sonarqube-vortex-analysis"
  }
  oidc_issuer = replace(module.eks.cluster_oidc_issuer_url, "https://", "")
}
