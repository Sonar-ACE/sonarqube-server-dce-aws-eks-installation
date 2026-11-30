data "http" "runner_ip" {
  count              = length(var.eks_public_access_cidrs) == 0 ? 1 : 0
  url                = "https://checkip.amazonaws.com"
  request_timeout_ms = 10000
  lifecycle {
    postcondition {
      condition     = self.status_code == 200 && can(cidrnetmask("${trimspace(self.response_body)}/32"))
      error_message = "Could not discover a public IPv4 address from checkip.amazonaws.com. Set eks_public_access_cidrs explicitly."
    }
  }
}

locals {
  eks_public_access_cidrs = length(var.eks_public_access_cidrs) > 0 ? var.eks_public_access_cidrs : ["${trimspace(data.http.runner_ip[0].response_body)}/32"]
}

module "eks" {
  source  = "terraform-aws-modules/eks/aws"
  version = "21.30.2"

  name               = var.cluster_name
  kubernetes_version = var.kubernetes_version
  vpc_id             = module.vpc.vpc_id
  subnet_ids         = module.vpc.private_subnets

  endpoint_private_access                  = true
  endpoint_public_access                   = true
  endpoint_public_access_cidrs             = local.eks_public_access_cidrs
  enable_irsa                              = true
  enable_cluster_creator_admin_permissions = true
  iam_role_path                            = local.role_path
  iam_role_permissions_boundary            = local.permissions_boundary
  encryption_policy_path                   = local.policy_path
  enabled_log_types                        = ["api", "audit", "authenticator", "controllerManager", "scheduler"]
  cloudwatch_log_group_retention_in_days   = 90
  encryption_config = {
    resources = ["secrets"]
  }

  access_entries = merge({
    admin = {
      principal_arn = aws_iam_role.eks_admin.arn
      policy_associations = {
        admin = {
          policy_arn   = "arn:${data.aws_partition.current.partition}:eks::aws:cluster-access-policy/AmazonEKSClusterAdminPolicy"
          access_scope = { type = "cluster" }
        }
      }
    }
    }, {
    for arn in var.eks_admin_principal_arns : arn => {
      principal_arn = arn
      policy_associations = {
        admin = {
          policy_arn   = "arn:${data.aws_partition.current.partition}:eks::aws:cluster-access-policy/AmazonEKSClusterAdminPolicy"
          access_scope = { type = "cluster" }
        }
      }
    }
  })

  node_security_group_enable_recommended_rules = true
  node_security_group_additional_rules = {
    ingress_istio_injector = {
      description                   = "Kubernetes API to the optional Istio sidecar injector"
      protocol                      = "tcp"
      from_port                     = 15017
      to_port                       = 15017
      type                          = "ingress"
      source_cluster_security_group = true
    }
    ingress_nodes_all = {
      description = "Private cross-node pod traffic; runtime isolation is enforced by VPC CNI NetworkPolicy"
      protocol    = "-1"
      from_port   = 0
      to_port     = 0
      type        = "ingress"
      self        = true
    }
  }

  addons = {
    vpc-cni = {
      most_recent                 = true
      before_compute              = true
      resolve_conflicts_on_create = "OVERWRITE"
      service_account_role_arn    = aws_iam_role.cni.arn
      configuration_values = jsonencode({
        enableNetworkPolicy = "true"
        env = {
          NETWORK_POLICY_ENFORCING_MODE = "strict"
        }
      })
    }
  }

  eks_managed_node_groups = {
    for name, group in local.node_groups : name => merge(local.node_group_defaults, group)
  }
  tags = local.tags
}

data "aws_eks_addon_version" "platform" {
  for_each           = toset(["coredns", "kube-proxy", "aws-ebs-csi-driver", "metrics-server"])
  addon_name         = each.key
  kubernetes_version = var.kubernetes_version
  most_recent        = true
}

# Install non-host-network add-ons only after their strict-mode network policy exists.
resource "aws_eks_addon" "platform" {
  for_each                    = data.aws_eks_addon_version.platform
  cluster_name                = module.eks.cluster_name
  addon_name                  = each.key
  addon_version               = each.value.version
  resolve_conflicts_on_update = "OVERWRITE"
  service_account_role_arn    = each.key == "aws-ebs-csi-driver" ? aws_iam_role.ebs.arn : null
  configuration_values = each.key == "coredns" ? jsonencode({
    nodeSelector = { "sonar-role" = "core" }
  }) : null
  depends_on = [module.eks, kubernetes_network_policy_v1.system, aws_iam_role_policy_attachment.ebs]
}

resource "aws_iam_role" "cni" {
  name_prefix          = "${var.cluster_name}-cni-"
  path                 = local.role_path
  permissions_boundary = local.permissions_boundary
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Federated = module.eks.oidc_provider_arn }
      Action    = "sts:AssumeRoleWithWebIdentity"
      Condition = { StringEquals = {
        "${local.oidc_issuer}:sub" = "system:serviceaccount:kube-system:aws-node"
        "${local.oidc_issuer}:aud" = "sts.amazonaws.com"
      } }
    }]
  })
}

resource "aws_iam_role_policy_attachment" "cni" {
  role       = aws_iam_role.cni.name
  policy_arn = "arn:${data.aws_partition.current.partition}:iam::aws:policy/AmazonEKS_CNI_Policy"
}

resource "aws_iam_role" "ebs" {
  name_prefix          = "${var.cluster_name}-ebs-"
  path                 = local.role_path
  permissions_boundary = local.permissions_boundary
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Federated = module.eks.oidc_provider_arn }
      Action    = "sts:AssumeRoleWithWebIdentity"
      Condition = { StringEquals = {
        "${local.oidc_issuer}:sub" = "system:serviceaccount:kube-system:ebs-csi-controller-sa"
        "${local.oidc_issuer}:aud" = "sts.amazonaws.com"
      } }
    }]
  })
}

resource "aws_iam_role" "eks_admin" {
  name                 = "${var.cluster_name}-${var.eks_admin_role_name}"
  path                 = local.role_path
  permissions_boundary = local.permissions_boundary
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { AWS = "arn:${data.aws_partition.current.partition}:iam::${data.aws_caller_identity.current.account_id}:root" }
      Action    = "sts:AssumeRole"
    }]
  })
}

resource "aws_iam_role_policy" "eks_admin" {
  name = "eks-cluster-access"
  role = aws_iam_role.eks_admin.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = ["eks:DescribeCluster"]
      Resource = "arn:${data.aws_partition.current.partition}:eks:${var.aws_region}:${data.aws_caller_identity.current.account_id}:cluster/${var.cluster_name}"
    }]
  })
}

resource "aws_iam_role_policy_attachment" "ebs" {
  role       = aws_iam_role.ebs.name
  policy_arn = "arn:${data.aws_partition.current.partition}:iam::aws:policy/service-role/AmazonEBSCSIDriverPolicy"
}

resource "kubernetes_storage_class_v1" "gp3" {
  metadata {
    name        = "gp3"
    annotations = { "storageclass.kubernetes.io/is-default-class" = "true" }
  }
  storage_provisioner    = "ebs.csi.aws.com"
  reclaim_policy         = "Retain"
  volume_binding_mode    = "WaitForFirstConsumer"
  allow_volume_expansion = true
  parameters = {
    type                        = "gp3"
    encrypted                   = "true"
    iops                        = "3000"
    throughput                  = "125"
    "csi.storage.k8s.io/fstype" = "ext4"
  }
  depends_on = [aws_eks_addon.platform]
}
