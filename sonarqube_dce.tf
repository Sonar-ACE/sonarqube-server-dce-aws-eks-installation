resource "kubernetes_namespace_v1" "sonarqube" {
  metadata {
    name = local.namespace
    labels = {
      "pod-security.kubernetes.io/enforce"         = "restricted"
      "pod-security.kubernetes.io/enforce-version" = "v${var.kubernetes_version}"
      "pod-security.kubernetes.io/audit"           = "restricted"
      "pod-security.kubernetes.io/warn"            = "restricted"
    }
  }
  # Namespace-owned ALB resources must finalize while the controller still exists.
  depends_on = [module.eks, helm_release.alb]
}

resource "kubernetes_network_policy_v1" "trusted" {
  metadata {
    name      = "trusted-workload-connectivity"
    namespace = kubernetes_namespace_v1.sonarqube.metadata[0].name
  }
  spec {
    pod_selector {
      match_expressions {
        key      = "sonarqube.agent/component"
        operator = "NotIn"
        values   = ["runtime", "egress-proxy"]
      }
    }
    policy_types = ["Ingress", "Egress"]
    ingress {}
    egress {}
  }
}

data "http" "sonarqube_chart_index" {
  url = "https://SonarSource.github.io/helm-chart-sonarqube/index.yaml"

  lifecycle {
    postcondition {
      condition     = self.status_code == 200
      error_message = "Could not retrieve the SonarQube chart index to validate application-version compatibility."
    }
    postcondition {
      condition = try(
        length([
          for chart in yamldecode(self.response_body).entries["sonarqube-dce"] :
          chart if chart.version == local.sonarqube_chart_version
        ]) == 1 &&
        can(regex("^[0-9]{4}\\.[0-9]+(\\.[0-9]+)*$", one([
          for chart in yamldecode(self.response_body).entries["sonarqube-dce"] :
          chart if chart.version == local.sonarqube_chart_version
        ]).appVersion)),
        false
      )
      error_message = "DCE chart ${local.sonarqube_chart_version} must be published with a valid SonarQube appVersion; compatibility could not be verified."
    }
  }
}

locals {
  sonarqube_chart_version = var.sonarqube_chart_version != "" ? var.sonarqube_chart_version : local.chart_versions.sonarqube
  sonarqube_app_version = one([
    for chart in yamldecode(data.http.sonarqube_chart_index.response_body).entries["sonarqube-dce"] :
    chart.appVersion if chart.version == local.sonarqube_chart_version
  ])
  sonarqube_release = [for part in slice(split(".", local.sonarqube_app_version), 0, 2) : tonumber(part)]
  sonarqube_supports_agentic = (
    local.sonarqube_release[0] > 2026 ||
    (local.sonarqube_release[0] == 2026 && local.sonarqube_release[1] >= 5)
  )
  sonarqube_values = templatefile("${path.module}/templates/sonarqube-dce-values.yaml.tftpl", {
    region               = var.aws_region
    namespace            = local.namespace
    domain               = local.domain_fqdn
    certificate          = aws_acm_certificate_validation.sonarqube.certificate_arn
    alb_scheme           = var.alb_scheme
    database_host        = aws_db_instance.sonarqube.address
    database_name        = var.db_name
    database_username    = var.db_username
    bucket               = aws_s3_bucket.artifacts.id
    app_role             = aws_iam_role.storage["app"].arn
    orchestrator_role    = aws_iam_role.storage["orchestrator"].arn
    vortex_role          = aws_iam_role.storage["vortex"].arn
    app_service_account  = local.service_accounts.app
    application_replicas = var.application_replicas
    enable_istio         = var.enable_istio
    enable_mcp           = var.enable_mcp_server
    enable_orchestrator  = local.agents_enabled
    enable_vortex        = local.vortex_enabled
    enable_hunter        = var.enable_hunter_agent
    enable_remediation   = var.enable_remediation_agent
    allowed_domains      = distinct(concat(var.agent_egress_allowed_domains, ["${aws_s3_bucket.artifacts.id}.s3.${var.aws_region}.amazonaws.com"]))
  })
}

resource "terraform_data" "search_upgrade" {
  triggers_replace = [
    module.eks.cluster_name,
    var.aws_region,
    local.sonarqube_chart_version,
    sha256(local.sonarqube_values),
    filesha256("${path.module}/scripts/prepare-search-upgrade.sh")
  ]
  provisioner "local-exec" {
    command = "bash \"${path.module}/scripts/prepare-search-upgrade.sh\""
    environment = {
      SEARCH_CLUSTER            = module.eks.cluster_name
      SEARCH_REGION             = var.aws_region
      SEARCH_NAMESPACE          = local.namespace
      SEARCH_RELEASE            = local.release
      SEARCH_FULLNAME           = local.fullname
      SEARCH_TARGET_APP_VERSION = local.sonarqube_app_version
    }
  }
  depends_on = [
    kubernetes_namespace_v1.sonarqube,
    helm_release.alb, helm_release.autoscaler, helm_release.keda, helm_release.istiod,
    aws_eks_addon.platform, kubernetes_storage_class_v1.gp3, kubernetes_secret_v1.sonarqube,
    kubernetes_network_policy_v1.trusted, aws_vpc_security_group_ingress_rule.database,
    aws_iam_role_policy.storage, aws_s3_bucket_server_side_encryption_configuration.artifacts,
    aws_s3_bucket_policy.artifacts, aws_s3_bucket_versioning.artifacts, aws_vpc_endpoint.s3
  ]
}

resource "helm_release" "sonarqube" {
  name          = local.release
  namespace     = kubernetes_namespace_v1.sonarqube.metadata[0].name
  repository    = "https://SonarSource.github.io/helm-chart-sonarqube"
  chart         = "sonarqube-dce"
  version       = local.sonarqube_chart_version
  values        = [local.sonarqube_values]
  timeout       = 2400
  wait          = true
  wait_for_jobs = true
  # Retain failed workloads for diagnosis rather than deleting their logs/PVC references.
  atomic = false
  lifecycle {
    precondition {
      condition = (
        !(var.enable_mcp_server || local.agents_enabled || local.vortex_enabled) ||
        local.sonarqube_supports_agentic
      )
      error_message = "Chart ${local.sonarqube_chart_version} runs SonarQube ${local.sonarqube_app_version}. MCP and agentic features require SonarQube 2026.5 or newer. For older releases, set enable_mcp_server, enable_vortex_analysis, enable_hunter_agent and enable_remediation_agent to false."
    }
  }
  depends_on = [terraform_data.search_upgrade]
}

data "external" "alb" {
  program = ["bash", "${path.module}/scripts/alb-address.sh"]
  query = {
    cluster   = module.eks.cluster_name
    region    = var.aws_region
    namespace = local.namespace
    ingress   = local.fullname
  }
  depends_on = [helm_release.sonarqube]
}

data "aws_lb" "sonarqube" {
  tags = {
    "ingress.k8s.aws/stack" = "${local.namespace}/${local.fullname}"
  }
  # A direct managed-resource dependency defers the first lookup until deployment.
  depends_on = [helm_release.sonarqube, data.external.alb]
}

resource "aws_route53_record" "sonarqube" {
  zone_id = data.aws_route53_zone.existing.zone_id
  name    = local.domain_fqdn
  type    = "A"
  alias {
    name                   = data.aws_lb.sonarqube.dns_name
    zone_id                = data.aws_lb.sonarqube.zone_id
    evaluate_target_health = true
  }
}
