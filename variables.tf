variable "aws_region" {
  type    = string
  default = "us-east-1"
}

variable "environment" {
  type    = string
  default = "production"
}

variable "owner_tag" {
  type        = string
  description = "Owner applied to AWS resource tags."
  default     = "Platform Team"
}

variable "cluster_name" {
  type    = string
  default = "sonarqube-dce"
  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{2,30}$", var.cluster_name))
    error_message = "Use 3-31 lowercase letters, digits or hyphens, starting with a letter."
  }
}

variable "kubernetes_version" {
  type        = string
  default     = "1.36"
  description = "EKS Kubernetes minor for new clusters. Existing clusters must upgrade one minor at a time; review upgrade insights and add-on compatibility before each step."
  validation {
    condition     = contains(keys(local.autoscaler_images), var.kubernetes_version)
    error_message = "Choose a Kubernetes minor from 1.31 through 1.37 with a verified matching Cluster Autoscaler image."
  }
}

variable "availability_zones" {
  type    = list(string)
  default = ["us-east-1a", "us-east-1b", "us-east-1c"]
  validation {
    condition     = length(var.availability_zones) == 3 && length(distinct(var.availability_zones)) == 3
    error_message = "Provide exactly three different availability zones in region."
  }
}

variable "vpc_cidr" {
  type    = string
  default = "10.40.0.0/16"
  validation {
    condition     = can(cidrsubnet(var.vpc_cidr, 8, 255))
    error_message = "Provide an IPv4 CIDR large enough for nine /<prefix+8> subnets."
  }
}

variable "private_subnets" {
  type        = list(string)
  default     = []
  description = "Three private worker subnet CIDRs, in availability_zones order. Empty preserves the CIDRs derived from vpc_cidr."
  validation {
    condition     = length(var.private_subnets) == 0 || (length(var.private_subnets) == 3 && alltrue([for cidr in var.private_subnets : can(cidrnetmask(cidr))]))
    error_message = "Supply three IPv4 private subnet CIDRs, or leave empty for derived subnets."
  }
}

variable "public_subnets" {
  type        = list(string)
  default     = []
  description = "Three public ALB/NAT subnet CIDRs, in availability_zones order. Empty preserves the CIDRs derived from vpc_cidr."
  validation {
    condition     = length(var.public_subnets) == 0 || (length(var.public_subnets) == 3 && alltrue([for cidr in var.public_subnets : can(cidrnetmask(cidr))]))
    error_message = "Supply three IPv4 public subnet CIDRs, or leave empty for derived subnets."
  }
}

variable "eks_public_access_cidrs" {
  type        = list(string)
  default     = []
  description = "Administrator/CI IPv4 CIDRs for the EKS API only. Empty automatically allows the current runner's public IPv4 address as /32. Workers use the private endpoint."
  validation {
    condition     = alltrue([for cidr in var.eks_public_access_cidrs : can(cidrnetmask(cidr)) && can(regex("/([1-9]|[12][0-9]|3[0-2])$", cidr))])
    error_message = "Use administrator/CI IPv4 CIDRs, or leave empty for automatic /32 discovery. Do not expose the EKS API to 0.0.0.0/0."
  }
}

variable "eks_admin_principal_arns" {
  type        = set(string)
  default     = []
  description = "Additional IAM user/role ARNs granted cluster-admin; the Terraform creator also receives admin access."
}

variable "eks_admin_role_name" {
  type        = string
  default     = "eks-cluster-admin"
  description = "Suffix of the cluster administration IAM role: <cluster_name>-<eks_admin_role_name>."
  validation {
    condition     = can(regex("^[A-Za-z0-9_+=,.@-]{1,32}$", var.eks_admin_role_name))
    error_message = "Use an IAM role suffix of 1-32 letters, digits or _+=,.@-."
  }
}

variable "role_path" {
  type    = string
  default = "/"
  validation {
    condition     = var.role_path == "" || (length(var.role_path) <= 512 && can(regex("^/([!-~]+/)?$", var.role_path)))
    error_message = "role_path must be empty or an IAM path starting and ending with /."
  }
}

variable "policy_path" {
  type    = string
  default = "/"
  validation {
    condition     = var.policy_path == "" || (length(var.policy_path) <= 512 && can(regex("^/([!-~]+/)?$", var.policy_path)))
    error_message = "policy_path must be empty or an IAM path starting and ending with /."
  }
}

variable "iam_permissions_boundary" {
  type        = string
  default     = ""
  description = "Optional managed-policy ARN used as the permissions boundary on every created IAM role."
  validation {
    condition     = var.iam_permissions_boundary == "" || can(regex("^arn:[a-z0-9-]+:iam::[0-9]{12}:policy/[A-Za-z0-9/+=,.@_-]+$", var.iam_permissions_boundary))
    error_message = "Supply an IAM managed-policy ARN, or leave empty."
  }
}

variable "domain_name" {
  type        = string
  description = "Existing public Route53 hosted-zone domain, for example example.com."
  validation {
    condition     = can(regex("^[a-zA-Z0-9][a-zA-Z0-9.-]+\\.[a-zA-Z]{2,}$", var.domain_name))
    error_message = "Provide the hosted-zone domain, not a URL."
  }
}

variable "host_name" {
  type        = string
  description = "SonarQube host label within domain_name."
  default     = "sonarqube"
  validation {
    condition     = can(regex("^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$", var.host_name))
    error_message = "Use a DNS label of 1-63 lowercase letters, digits or hyphens, without leading/trailing hyphens."
  }
}

variable "alb_scheme" {
  type    = string
  default = "internet-facing"
  validation {
    condition     = contains(["internet-facing", "internal"], var.alb_scheme)
    error_message = "Use internet-facing or internal."
  }
}

variable "agent_egress_allowed_domains" {
  type    = list(string)
  default = ["api.anthropic.com"]
  validation {
    condition     = length(var.agent_egress_allowed_domains) > 0 && alltrue([for domain in var.agent_egress_allowed_domains : can(regex("^[A-Za-z0-9][A-Za-z0-9.-]*$", domain))])
    error_message = "Use explicit provider hostnames without schemes, ports or wildcards."
  }
}

variable "enable_istio" {
  type    = bool
  default = false
}

variable "node_instance_types" {
  type    = list(string)
  default = ["m7i.2xlarge"]
}

variable "search_instance_types" {
  type    = list(string)
  default = ["m7i.2xlarge"]
}

variable "agent_node_instance_types" {
  type    = list(string)
  default = ["m7i.4xlarge"]
}

variable "agent_node_desired_size" {
  type        = number
  default     = null
  description = "Initial sandbox node count. Null uses runtime_scaling.desired; must fit runtime_scaling min/max."
  validation {
    condition = var.agent_node_desired_size == null ? true : (
      floor(var.agent_node_desired_size) == var.agent_node_desired_size &&
      var.agent_node_desired_size >= var.runtime_scaling.min &&
      var.agent_node_desired_size <= var.runtime_scaling.max
    )
    error_message = "agent_node_desired_size must be an integer within runtime_scaling min/max (default 2-15)."
  }
}

variable "enable_mcp_server" {
  type        = bool
  default     = true
  description = "Deploy the chart's hosted MCP server and connect all DCE application nodes to its internal Kubernetes Service."
}

variable "enable_vortex_analysis" {
  type        = bool
  default     = true
  description = "Deploy Vortex. Remediation always enables Vortex because it needs it to verify fixes."
}

variable "enable_hunter_agent" {
  type    = bool
  default = true
}

variable "enable_remediation_agent" {
  type    = bool
  default = true
}

variable "agentic_bucket_name" {
  type        = string
  default     = ""
  description = "Name of the S3 bucket to create for agentic storage. Empty preserves the generated cluster/account bucket name."
  validation {
    condition     = var.agentic_bucket_name == "" || can(regex("^[a-z0-9][a-z0-9-]{1,61}[a-z0-9]$", var.agentic_bucket_name))
    error_message = "Use a 3-63 character lowercase bucket name without dots, or leave empty."
  }
}

variable "sonarqube_chart_version" {
  type        = string
  default     = ""
  description = "DCE chart version override. Empty uses the tested default. The chart's appVersion must be >=2026.5 when any MCP/agentic feature is enabled; revalidate the chart contract when overriding."
}

variable "alb_controller_chart_version" {
  type        = string
  default     = ""
  description = "AWS Load Balancer Controller chart version override. Empty uses the tested default."
}

variable "core_scaling" {
  type    = object({ min = number, max = number, desired = number })
  default = { min = 3, max = 10, desired = 4 }
  validation {
    condition     = var.core_scaling.min >= 3 && var.core_scaling.min <= var.core_scaling.desired && var.core_scaling.desired <= var.core_scaling.max
    error_message = "Require 3 <= min <= desired <= max for core nodes."
  }
}

variable "runtime_scaling" {
  type    = object({ min = number, max = number, desired = number })
  default = { min = 2, max = 15, desired = 2 }
  validation {
    condition     = var.runtime_scaling.min >= 2 && var.runtime_scaling.min <= var.runtime_scaling.desired && var.runtime_scaling.desired <= var.runtime_scaling.max
    error_message = "Require 2 <= min <= desired <= max for runtime nodes."
  }
}

variable "application_replicas" {
  type    = number
  default = 3
  validation {
    condition     = var.application_replicas >= 2 && floor(var.application_replicas) == var.application_replicas
    error_message = "DCE requires at least two application replicas."
  }
}

variable "db_instance_class" {
  type    = string
  default = "db.m7g.xlarge"
  validation {
    condition     = can(regex("^db\\.(m|r)[0-9][a-z]*\\.", var.db_instance_class))
    error_message = "Use fixed-performance db.m* or db.r* instances, not burstable db.t*."
  }
}

variable "db_name" {
  type    = string
  default = "sonarqube"
  validation {
    condition     = can(regex("^[A-Za-z][A-Za-z0-9_]{0,62}$", var.db_name))
    error_message = "Use a PostgreSQL database name of 1-63 letters, digits or underscores, starting with a letter."
  }
}

variable "db_username" {
  type    = string
  default = "sonarqube"
  validation {
    condition     = can(regex("^[A-Za-z][A-Za-z0-9_]{0,62}$", var.db_username)) && lower(var.db_username) != "rdsadmin"
    error_message = "Use a PostgreSQL username of 1-63 letters, digits or underscores, starting with a letter; rdsadmin is reserved."
  }
}

variable "db_engine_version" {
  type    = string
  default = "17"
  validation {
    condition     = contains(["17", "18"], split(".", var.db_engine_version)[0])
    error_message = "Use PostgreSQL 17 or 18."
  }
}

variable "db_allocated_storage" {
  type    = number
  default = 100
}

variable "db_max_allocated_storage" {
  type    = number
  default = 1000
}

variable "deletion_protection" {
  type        = bool
  default     = true
  description = "RDS deletion protection: true blocks deletion; false permits it. Apply a change to false before running destroy; destroy does not apply configuration changes. Final snapshots and S3 retention remain enabled."
}

variable "autoscaler_scale_down_utilization_threshold" {
  type    = number
  default = 0.5
  validation {
    condition     = var.autoscaler_scale_down_utilization_threshold > 0 && var.autoscaler_scale_down_utilization_threshold < 1
    error_message = "Use a utilization threshold between zero and one."
  }
}
