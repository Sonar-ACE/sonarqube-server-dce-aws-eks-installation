mock_provider "aws" {
  mock_data "aws_caller_identity" {
    defaults = { account_id = "123456789012" }
  }
  mock_data "aws_partition" {
    defaults = { partition = "aws" }
  }
  mock_data "aws_eks_addon_version" {
    defaults = { version = "v1.0.0-eksbuild.1" }
  }
  mock_data "aws_route53_zone" {
    defaults = { zone_id = "Z1234567890" }
  }
}
mock_provider "kubernetes" {}
mock_provider "helm" {}
mock_provider "external" {
  mock_data "external" {
    defaults = { result = { hostname = "test.us-east-1.elb.amazonaws.com" } }
  }
}
mock_provider "http" {
  mock_data "http" {
    defaults = { response_body = "{\"Version\":\"2012-10-17\",\"Statement\":[]}" }
  }
}

override_data {
  target = data.http.sonarqube_chart_index
  values = {
    status_code = 200
    response_body = jsonencode({
      entries = {
        sonarqube-dce = [
          { version = "2026.2.1", appVersion = "2026.2.1" },
          { version = "2026.4.1", appVersion = "2026.4.1" },
          { version = "2026.5.1000", appVersion = "2026.5.0" },
          { version = "2026.5.1004", appVersion = "2026.5.4" },
          { version = "2026.5.1007", appVersion = "2026.5.5" },
          { version = "2027.1.0", appVersion = "2027.1.0" },
          { version = "2026.5.1999", appVersion = "2026.4.1" },
          { version = "2026.5.1998", appVersion = "unknown" }
        ]
      }
    })
  }
}

override_module {
  target = module.vpc
  outputs = {
    vpc_id                     = "vpc-0123456789abcdef0"
    private_subnets            = ["subnet-a", "subnet-b", "subnet-c"]
    private_route_table_ids    = ["rtb-a", "rtb-b", "rtb-c"]
    database_subnet_group_name = "test-database"
  }
}

override_module {
  target = module.eks
  outputs = {
    cluster_name                       = "sonarqube-dce"
    cluster_endpoint                   = "https://eks.example.test"
    cluster_certificate_authority_data = "Y2VydA=="
    cluster_oidc_issuer_url            = "https://oidc.eks.us-east-1.amazonaws.com/id/TEST"
    oidc_provider_arn                  = "arn:aws:iam::123456789012:oidc-provider/oidc.eks.us-east-1.amazonaws.com/id/TEST"
    node_security_group_id             = "sg-0123456789abcdef0"
    eks_managed_node_groups = {
      "search-us-east-1a" = { node_group_autoscaling_group_names = ["search-a"] }
      "search-us-east-1b" = { node_group_autoscaling_group_names = ["search-b"] }
      "search-us-east-1c" = { node_group_autoscaling_group_names = ["search-c"] }
      core                = { node_group_autoscaling_group_names = ["core"] }
      runtime             = { node_group_autoscaling_group_names = ["runtime"] }
    }
  }
}

variables {
  domain_name              = "example.test"
  host_name                = "sq"
  eks_public_access_cidrs  = ["198.51.100.10/32"]
  sonarqube_chart_version  = ""
  enable_mcp_server        = true
  enable_vortex_analysis   = true
  enable_hunter_agent      = true
  enable_remediation_agent = true
}

run "sonarqube_2026_2_rejects_agentic_features" {
  command = plan
  variables {
    sonarqube_chart_version = "2026.2.1"
  }
  expect_failures = [helm_release.sonarqube]
}

run "sonarqube_2026_4_rejects_agentic_features" {
  command = plan
  variables {
    sonarqube_chart_version = "2026.4.1"
  }
  expect_failures = [helm_release.sonarqube]
}

run "older_release_rejects_mcp_alone" {
  command = plan
  variables {
    sonarqube_chart_version  = "2026.4.1"
    enable_vortex_analysis   = false
    enable_hunter_agent      = false
    enable_remediation_agent = false
  }
  expect_failures = [helm_release.sonarqube]
}

run "older_release_rejects_vortex_alone" {
  command = plan
  variables {
    sonarqube_chart_version  = "2026.4.1"
    enable_mcp_server        = false
    enable_hunter_agent      = false
    enable_remediation_agent = false
  }
  expect_failures = [helm_release.sonarqube]
}

run "older_release_rejects_hunter_alone" {
  command = plan
  variables {
    sonarqube_chart_version  = "2026.4.1"
    enable_mcp_server        = false
    enable_vortex_analysis   = false
    enable_remediation_agent = false
  }
  expect_failures = [helm_release.sonarqube]
}

run "older_release_rejects_remediation_alone" {
  command = plan
  variables {
    sonarqube_chart_version = "2026.4.1"
    enable_mcp_server       = false
    enable_vortex_analysis  = false
    enable_hunter_agent     = false
  }
  expect_failures = [helm_release.sonarqube]
}

run "sonarqube_2026_5_enables_agentic_features" {
  command = plan
  variables {
    sonarqube_chart_version = "2026.5.1000"
  }
  assert {
    condition     = local.sonarqube_supports_agentic && output.sonarqube_app_version == "2026.5.0"
    error_message = "The 2026.5 application-version boundary must allow MCP and agentic features."
  }
}

run "later_year_allows_agentic_features" {
  command = plan
  variables {
    sonarqube_chart_version = "2027.1.0"
  }
  assert {
    condition     = local.sonarqube_supports_agentic
    error_message = "A later release year must not require its minor version to be >=5."
  }
}

run "older_release_allows_explicitly_disabled_features" {
  command = plan
  variables {
    sonarqube_chart_version  = "2026.2.1"
    enable_mcp_server        = false
    enable_vortex_analysis   = false
    enable_hunter_agent      = false
    enable_remediation_agent = false
  }
  assert {
    condition     = !local.sonarqube_supports_agentic && !contains(keys(local.node_groups), "runtime")
    error_message = "Older releases may be planned only with every MCP/agentic feature disabled."
  }
}

run "application_metadata_not_chart_number_controls_compatibility" {
  command = plan
  variables {
    sonarqube_chart_version = "2026.5.1999"
  }
  expect_failures = [helm_release.sonarqube]
}

run "unrecognized_application_metadata_fails_closed" {
  command = plan
  variables {
    sonarqube_chart_version = "2026.5.1998"
  }
  expect_failures = [data.http.sonarqube_chart_index]
}

run "unpublished_chart_fails_closed" {
  command = plan
  variables {
    sonarqube_chart_version = "2026.5.1997"
  }
  expect_failures = [data.http.sonarqube_chart_index]
}

run "chart_index_failure_blocks_compatibility_checks" {
  command = plan
  override_data {
    target = data.http.sonarqube_chart_index
    values = {
      status_code = 503
      response_body = jsonencode({
        entries = { sonarqube-dce = [{ version = "2026.5.1004", appVersion = "2026.5.4" }] }
      })
    }
  }
  expect_failures = [data.http.sonarqube_chart_index]
}

run "automatic_dns_tls_and_autoscaler" {
  command = plan
  variables {
    kubernetes_version = "1.33"
  }
  override_resource {
    target          = aws_iam_role.controller["autoscaler"]
    override_during = plan
    values          = { arn = "arn:aws:iam::123456789012:role/autoscaler" }
  }
  assert {
    condition = (
      aws_acm_certificate.sonarqube.domain_name == "sq.example.test" &&
      aws_acm_certificate.sonarqube.validation_method == "DNS" &&
      aws_route53_record.certificate_validation.zone_id == "Z1234567890" &&
      data.aws_route53_zone.existing.name == "example.test" &&
      !data.aws_route53_zone.existing.private_zone &&
      aws_route53_record.sonarqube.name == "sq.example.test" &&
      aws_route53_record.sonarqube.zone_id == "Z1234567890" &&
      output.sonarqube_url == "https://sq.example.test"
    )
    error_message = "The hostname, generated certificate and DNS alias must use the existing hosted zone consistently."
  }
  assert {
    condition     = startswith(yamldecode(helm_release.autoscaler.values[0]).image.tag, "v1.33.")
    error_message = "Changing Kubernetes minor must automatically select a matching autoscaler without another input."
  }
}

run "private_three_tier_architecture" {
  command = plan

  assert {
    condition = (
      length(local.node_groups) == 5 &&
      alltrue([for i, az in var.availability_zones :
        local.node_groups["search-${az}"].subnet_ids == [module.vpc.private_subnets[i]]
      ]) &&
      local.node_groups.core.subnet_ids == module.vpc.private_subnets &&
      local.node_groups.runtime.subnet_ids == module.vpc.private_subnets
    )
    error_message = "Search must have one single-AZ group per zone; core and runtimes must share the private subnets."
  }
  assert {
    condition = (
      local.node_groups.core.block_device_mappings.root.ebs.volume_size == 150 &&
      local.node_groups.runtime.block_device_mappings.root.ebs.volume_size == 250 &&
      local.node_groups.runtime.labels["gvisor.enabled"] == "true" &&
      local.node_groups.runtime.taints.runtime.effect == "NO_SCHEDULE"
    )
    error_message = "Core/runtime disk sizing and the sandbox scheduling boundary must not regress."
  }
  assert {
    condition     = length(aws_iam_role.storage) == 3 && !contains(keys(aws_iam_role.storage), "runtime")
    error_message = "Only app, orchestrator and Vortex receive S3 IRSA roles."
  }
  assert {
    condition     = aws_db_instance.sonarqube.multi_az && !aws_db_instance.sonarqube.publicly_accessible
    error_message = "The database must stay Multi-AZ and private."
  }
  assert {
    condition     = length(helm_release.istiod) == 0 && length(helm_release.istio_cni) == 0
    error_message = "Istio must remain opt-in."
  }
}

run "older_chart_keeps_normal_search_without_manual_maintenance" {
  command = plan
  variables {
    sonarqube_chart_version  = "2026.2.1"
    enable_mcp_server        = false
    enable_vortex_analysis   = false
    enable_hunter_agent      = false
    enable_remediation_agent = false
  }
  assert {
    condition = (
      helm_release.sonarqube.wait &&
      helm_release.sonarqube.version == "2026.2.1"
    )
    error_message = "Ordinary old-chart deployments must retain their chart and readiness waiting."
  }
}

run "target_upgrade_restores_search_and_health_waiting" {
  command = plan
  variables {
    sonarqube_chart_version = "2026.5.1007"
  }
  assert {
    condition = (
      helm_release.sonarqube.wait &&
      helm_release.sonarqube.version == "2026.5.1007" &&
      terraform_data.search_upgrade.triggers_replace[2] == "2026.5.1007"
    )
    error_message = "The target stage must trigger preparation for its chart and retain normal Helm readiness checks."
  }
}

run "rds_deletion_protection_enabled" {
  command = plan
  variables {
    deletion_protection = true
  }
  assert {
    condition     = aws_db_instance.sonarqube.deletion_protection
    error_message = "Enabling the customer-facing protection option must protect the RDS instance."
  }
}

run "rds_deletion_protection_disabled_preserves_data_safeguards" {
  command = plan
  variables {
    deletion_protection = false
  }
  assert {
    condition = (
      !aws_db_instance.sonarqube.deletion_protection &&
      !aws_db_instance.sonarqube.skip_final_snapshot &&
      !aws_s3_bucket.artifacts.force_destroy
    )
    error_message = "Disabling RDS deletion protection must permit DB deletion without disabling final snapshots or purging S3."
  }
}

run "secret_recreation_avoids_reserved_names" {
  command = plan
  assert {
    condition = alltrue([
      for key, secret in aws_secretsmanager_secret.sonarqube :
      secret.name_prefix == "${var.cluster_name}/${key}-" &&
      secret.recovery_window_in_days == 30
    ])
    error_message = "New secrets must use generated names so destroy/reapply works without removing recovery protection."
  }
}

run "istio_requires_cni" {
  command = plan
  variables {
    enable_istio = true
  }

  assert {
    condition     = length(helm_release.istiod) == 1 && length(helm_release.istio_cni) == 1 && length(helm_release.istio_base) == 1
    error_message = "Restricted workloads require Istio CNI when the mesh is enabled."
  }
  assert {
    condition = (
      yamldecode(helm_release.istiod[0].values[0]).cni.enabled &&
      yamldecode(helm_release.istiod[0].values[0]).global.proxy.seccompProfile.type == "RuntimeDefault" &&
      yamldecode(helm_release.keda.values[0]).podLabels.keda["sidecar.istio.io/inject"] == "true"
    )
    error_message = "Injected sidecars need CNI/seccomp and the KEDA operator must be meshed for mTLS scrapes."
  }
}

run "disabled_agents_remove_runtime_nodes" {
  command = plan
  variables {
    enable_vortex_analysis   = false
    enable_hunter_agent      = false
    enable_remediation_agent = false
  }
  assert {
    condition     = !local.agents_enabled && !local.vortex_enabled && length(local.node_groups) == 4 && !contains(keys(local.node_groups), "runtime")
    error_message = "Disabling all features must not leave the agent runtime node group enabled."
  }
}

run "remediation_enables_dependencies" {
  command = plan
  variables {
    enable_vortex_analysis   = false
    enable_hunter_agent      = false
    enable_remediation_agent = true
  }
  assert {
    condition     = local.agents_enabled && local.vortex_enabled && contains(keys(local.node_groups), "runtime")
    error_message = "Remediation must bring the orchestrator, Vortex and sandbox nodes with it."
  }
}

run "automatic_administrator_ip" {
  command = plan
  variables {
    eks_public_access_cidrs = []
  }
  override_data {
    target = data.http.runner_ip[0]
    values = { status_code = 200, response_body = "198.51.100.10\n" }
  }
  assert {
    condition     = local.eks_public_access_cidrs == tolist(["198.51.100.10/32"])
    error_message = "An empty administrator CIDR list must discover only the current runner's /32."
  }
}

run "explicit_administrator_cidrs" {
  command = plan
  variables {
    eks_public_access_cidrs = ["198.51.100.0/24", "203.0.113.10/32"]
  }
  assert {
    condition     = local.eks_public_access_cidrs == var.eks_public_access_cidrs && length(data.http.runner_ip) == 0
    error_message = "Explicit approved administrator CIDRs must override discovery and avoid an IP lookup."
  }
}

run "invalid_ip_discovery_fails_closed" {
  command = plan
  variables {
    eks_public_access_cidrs = []
  }
  override_data {
    target = data.http.runner_ip[0]
    values = { status_code = 200, response_body = "not an IPv4 address" }
  }
  expect_failures = [data.http.runner_ip[0]]
}

run "world_open_administration_is_rejected" {
  command = plan
  variables {
    eks_public_access_cidrs = ["0.0.0.1/0"]
  }
  expect_failures = [var.eks_public_access_cidrs]
}
