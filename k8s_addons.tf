locals {
  controller_accounts = {
    alb        = { namespace = "kube-system", name = "aws-load-balancer-controller" }
    autoscaler = { namespace = "kube-system", name = "cluster-autoscaler" }
  }
}

resource "aws_iam_role" "controller" {
  for_each             = local.controller_accounts
  name_prefix          = "${var.cluster_name}-${each.key}-"
  path                 = local.role_path
  permissions_boundary = local.permissions_boundary
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Federated = module.eks.oidc_provider_arn }
      Action    = "sts:AssumeRoleWithWebIdentity"
      Condition = { StringEquals = {
        "${local.oidc_issuer}:sub" = "system:serviceaccount:${each.value.namespace}:${each.value.name}"
        "${local.oidc_issuer}:aud" = "sts.amazonaws.com"
      } }
    }]
  })
}

data "http" "alb_chart_index" {
  count = var.alb_controller_chart_version != "" ? 1 : 0
  url   = "https://aws.github.io/eks-charts/index.yaml"
  lifecycle {
    postcondition {
      condition     = contains([for chart in yamldecode(self.response_body).entries["aws-load-balancer-controller"] : chart.version], var.alb_controller_chart_version)
      error_message = "The requested ALB controller chart version is not published in the AWS EKS chart repository."
    }
  }
}

locals {
  alb_controller_app_version = var.alb_controller_chart_version == "" ? "v2.14.0" : one([
    for chart in yamldecode(data.http.alb_chart_index[0].response_body).entries["aws-load-balancer-controller"] :
    chart.appVersion if chart.version == var.alb_controller_chart_version
  ])
}

data "http" "alb_policy" {
  url = "https://raw.githubusercontent.com/kubernetes-sigs/aws-load-balancer-controller/v${trimprefix(local.alb_controller_app_version, "v")}/docs/install/iam_policy.json"
}

resource "aws_iam_role_policy" "alb" {
  role   = aws_iam_role.controller["alb"].id
  policy = data.http.alb_policy.response_body
}

resource "aws_iam_role_policy" "autoscaler" {
  role = aws_iam_role.controller["autoscaler"].id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect = "Allow"
        Action = [
          "autoscaling:DescribeAutoScalingGroups", "autoscaling:DescribeAutoScalingInstances",
          "autoscaling:DescribeLaunchConfigurations", "autoscaling:DescribeScalingActivities",
          "autoscaling:DescribeTags", "ec2:DescribeImages", "ec2:DescribeInstanceTypes",
          "ec2:DescribeLaunchTemplateVersions", "ec2:GetInstanceTypesFromInstanceRequirements",
          "eks:DescribeNodegroup"
        ]
        Resource = "*"
      },
      {
        Effect   = "Allow"
        Action   = ["autoscaling:SetDesiredCapacity", "autoscaling:TerminateInstanceInAutoScalingGroup"]
        Resource = "*"
        Condition = { StringEquals = {
          "autoscaling:ResourceTag/k8s.io/cluster-autoscaler/enabled"             = "true"
          "autoscaling:ResourceTag/k8s.io/cluster-autoscaler/${var.cluster_name}" = "owned"
        } }
      }
    ]
  })
}

# VPC CNI strict mode needs explicit policies even for CoreDNS and controllers.
resource "kubernetes_network_policy_v1" "system" {
  metadata {
    name      = "platform-connectivity"
    namespace = "kube-system"
  }
  spec {
    pod_selector {}
    policy_types = ["Ingress", "Egress"]
    ingress {}
    egress {}
  }
  depends_on = [module.eks]
}

resource "helm_release" "alb" {
  name       = "aws-load-balancer-controller"
  namespace  = "kube-system"
  repository = "https://aws.github.io/eks-charts"
  chart      = "aws-load-balancer-controller"
  version    = var.alb_controller_chart_version != "" ? var.alb_controller_chart_version : local.chart_versions.alb
  atomic     = true
  wait       = true
  timeout    = 900
  values = [yamlencode({
    clusterName  = module.eks.cluster_name
    region       = var.aws_region
    vpcId        = module.vpc.vpc_id
    replicaCount = 2
    nodeSelector = { "sonar-role" = "core" }
    serviceAccount = {
      create      = true
      name        = local.controller_accounts.alb.name
      annotations = { "eks.amazonaws.com/role-arn" = aws_iam_role.controller["alb"].arn }
    }
    defaultTags = local.tags
  })]
  # Ingress finalizers need AWS API access before the controller and NAT routing are removed.
  depends_on = [
    aws_iam_role_policy.alb, aws_eks_addon.platform,
    kubernetes_network_policy_v1.system, module.vpc
  ]
}

resource "helm_release" "autoscaler" {
  name       = "cluster-autoscaler"
  namespace  = "kube-system"
  repository = "https://kubernetes.github.io/autoscaler"
  chart      = "cluster-autoscaler"
  version    = local.chart_versions.autoscaler
  atomic     = true
  timeout    = 900
  values = [yamlencode({
    autoDiscovery = { clusterName = module.eks.cluster_name }
    awsRegion     = var.aws_region
    cloudProvider = "aws"
    image         = { tag = local.autoscaler_images[var.kubernetes_version] }
    nodeSelector  = { "sonar-role" = "core" }
    rbac = { serviceAccount = {
      create      = true
      name        = local.controller_accounts.autoscaler.name
      annotations = { "eks.amazonaws.com/role-arn" = aws_iam_role.controller["autoscaler"].arn }
    } }
    extraArgs = {
      "balance-similar-node-groups"      = "true"
      "skip-nodes-with-system-pods"      = "false"
      "scale-down-utilization-threshold" = tostring(var.autoscaler_scale_down_utilization_threshold)
      "max-graceful-termination-sec"     = "44430"
    }
  })]
  depends_on = [aws_iam_role_policy.autoscaler, aws_autoscaling_group_tag.discovery, aws_eks_addon.platform, helm_release.alb]
}

resource "kubernetes_namespace_v1" "keda" {
  metadata {
    name = "keda"
  }
  depends_on = [module.eks]
}

resource "kubernetes_network_policy_v1" "keda" {
  metadata {
    name      = "platform-connectivity"
    namespace = kubernetes_namespace_v1.keda.metadata[0].name
  }
  spec {
    pod_selector {}
    policy_types = ["Ingress", "Egress"]
    ingress {}
    egress {}
  }
}

resource "helm_release" "keda" {
  name       = "keda"
  namespace  = kubernetes_namespace_v1.keda.metadata[0].name
  repository = "https://kedacore.github.io/charts"
  chart      = "keda"
  version    = local.chart_versions.keda
  atomic     = true
  timeout    = 900
  values = [yamlencode({
    nodeSelector = { "sonar-role" = "core" }
    # Only the operator scrapes the meshed orchestrator/Vortex. Admission and metrics
    # webhooks remain reachable by the non-mesh Kubernetes API server.
    podAnnotations = {
      keda           = { "sidecar.istio.io/inject" = tostring(var.enable_istio) }
      metricsAdapter = { "sidecar.istio.io/inject" = "false" }
      webhooks       = { "sidecar.istio.io/inject" = "false" }
    }
    podLabels = {
      keda           = { "sidecar.istio.io/inject" = tostring(var.enable_istio) }
      metricsAdapter = { "sidecar.istio.io/inject" = "false" }
      webhooks       = { "sidecar.istio.io/inject" = "false" }
    }
  })]
  depends_on = [kubernetes_network_policy_v1.keda, aws_eks_addon.platform, helm_release.alb, helm_release.istiod]
}

resource "kubernetes_namespace_v1" "istio" {
  count = var.enable_istio ? 1 : 0
  metadata {
    name = "istio-system"
  }
  depends_on = [module.eks]
}

resource "kubernetes_network_policy_v1" "istio" {
  count = var.enable_istio ? 1 : 0
  metadata {
    name      = "platform-connectivity"
    namespace = kubernetes_namespace_v1.istio[0].metadata[0].name
  }
  spec {
    pod_selector {}
    policy_types = ["Ingress", "Egress"]
    ingress {}
    egress {}
  }
}

resource "helm_release" "istio_base" {
  count      = var.enable_istio ? 1 : 0
  name       = "istio-base"
  namespace  = kubernetes_namespace_v1.istio[0].metadata[0].name
  repository = "https://istio-release.storage.googleapis.com/charts"
  chart      = "base"
  version    = "1.30.4"
  atomic     = true
  depends_on = [kubernetes_network_policy_v1.istio, helm_release.alb]
}

resource "helm_release" "istio_cni" {
  count      = var.enable_istio ? 1 : 0
  name       = "istio-cni"
  namespace  = "kube-system"
  repository = "https://istio-release.storage.googleapis.com/charts"
  chart      = "cni"
  version    = "1.30.4"
  atomic     = true
  timeout    = 900
  values = [yamlencode({
    excludeNamespaces = ["kube-system", "istio-system"]
    tolerations       = [{ operator = "Exists" }]
  })]
  depends_on = [helm_release.istio_base, aws_eks_addon.platform]
}

resource "helm_release" "istiod" {
  count      = var.enable_istio ? 1 : 0
  name       = "istiod"
  namespace  = kubernetes_namespace_v1.istio[0].metadata[0].name
  repository = "https://istio-release.storage.googleapis.com/charts"
  chart      = "istiod"
  version    = "1.30.4"
  atomic     = true
  timeout    = 900
  values = [yamlencode({
    autoscaleMin = 2
    nodeSelector = { "sonar-role" = "core" }
    cni          = { enabled = true }
    global = {
      proxy = {
        seccompProfile = { type = "RuntimeDefault" }
      }
    }
    meshConfig = {
      defaultConfig = { holdApplicationUntilProxyStarts = true }
    }
  })]
  depends_on = [helm_release.istio_cni]
}
