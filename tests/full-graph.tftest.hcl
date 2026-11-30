mock_provider "aws" {
  mock_data "aws_caller_identity" {
    defaults = { account_id = "123456789012", arn = "arn:aws:iam::123456789012:user/test" }
  }
  mock_data "aws_partition" {
    defaults = { partition = "aws", dns_suffix = "amazonaws.com" }
  }
  mock_data "aws_eks_addon_version" {
    defaults = { version = "v1.0.0-eksbuild.1" }
  }
  mock_data "aws_iam_policy_document" {
    defaults = { json = "{\"Version\":\"2012-10-17\",\"Statement\":[]}" }
  }
  mock_data "aws_iam_session_context" {
    defaults = { issuer_arn = "arn:aws:iam::123456789012:user/test" }
  }
}
mock_provider "kubernetes" {}
mock_provider "helm" {}
mock_provider "tls" {}
mock_provider "http" {
  mock_data "http" {
    defaults = { response_body = "{\"Version\":\"2012-10-17\",\"Statement\":[]}" }
  }

  override_data {
    target = data.http.sonarqube_chart_index
    values = {
      status_code = 200
      response_body = jsonencode({
        entries = { sonarqube-dce = [{ version = "2026.5.1004", appVersion = "2026.5.4" }] }
      })
    }
  }
}
mock_provider "external" {
  mock_data "external" {
    defaults = { result = { hostname = "test.us-east-1.elb.amazonaws.com" } }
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

run "real_modules_plan" {
  command = plan
  assert {
    condition     = length(module.eks.eks_managed_node_groups) == 5
    error_message = "The real EKS module must plan all five managed groups without dependency cycles."
  }
}

run "reference_options_reach_resources" {
  command = plan
  variables {
    private_subnets              = ["10.40.10.0/24", "10.40.11.0/24", "10.40.12.0/24"]
    public_subnets               = ["10.40.110.0/24", "10.40.111.0/24", "10.40.112.0/24"]
    node_instance_types          = ["m7i.4xlarge"]
    agent_node_instance_types    = ["m7i.8xlarge"]
    agent_node_desired_size      = 3
    eks_admin_role_name          = "platform-admin"
    role_path                    = "/approles/"
    policy_path                  = "/apppolicies/"
    iam_permissions_boundary     = "arn:aws:iam::123456789012:policy/boundary"
    db_name                      = "sq_custom"
    db_username                  = "sq_admin"
    agentic_bucket_name          = "dce-custom-artifacts"
    sonarqube_chart_version      = "2026.5.1004"
    alb_controller_chart_version = "1.14.0"
  }
  override_data {
    target = data.http.alb_chart_index[0]
    values = {
      response_body = jsonencode({
        entries = {
          aws-load-balancer-controller = [{ version = "1.14.0", appVersion = "v2.14.0" }]
        }
      })
    }
  }
  assert {
    condition = (
      module.vpc.private_subnets_cidr_blocks == var.private_subnets &&
      module.vpc.public_subnets_cidr_blocks == var.public_subnets &&
      local.node_groups.core.instance_types == var.node_instance_types &&
      local.node_groups.runtime.instance_types == var.agent_node_instance_types &&
      local.node_groups.runtime.desired_size == 3
    )
    error_message = "Subnet and node options must reach the VPC and DCE node groups."
  }
  assert {
    condition = (
      alltrue([for role in concat(
        [aws_iam_role.eks_admin, aws_iam_role.cni, aws_iam_role.ebs],
        values(aws_iam_role.controller), values(aws_iam_role.storage)
      ) : role.path == "/approles/" && role.permissions_boundary == var.iam_permissions_boundary]) &&
      aws_iam_role.eks_admin.name == "${var.cluster_name}-platform-admin"
    )
    error_message = "Custom IAM paths/boundaries must reach all root-managed IAM roles."
  }
  assert {
    condition = (
      aws_db_instance.sonarqube.db_name == "sq_custom" &&
      aws_db_instance.sonarqube.username == "sq_admin" &&
      aws_s3_bucket.artifacts.bucket == "dce-custom-artifacts" &&
      helm_release.sonarqube.version == var.sonarqube_chart_version &&
      helm_release.alb.version == var.alb_controller_chart_version &&
      data.http.alb_policy.url == "https://raw.githubusercontent.com/kubernetes-sigs/aws-load-balancer-controller/v2.14.0/docs/install/iam_policy.json"
    )
    error_message = "Database, bucket and chart overrides must reach their resources, including the controller's matching IAM policy."
  }
}
