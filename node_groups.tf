locals {
  node_group_defaults = {
    ami_type                       = "AL2023_x86_64_STANDARD"
    capacity_type                  = "ON_DEMAND"
    create_launch_template         = true
    use_custom_launch_template     = true
    use_latest_ami_release_version = false
    create_security_group          = false
    iam_role_attach_cni_policy     = false
    iam_role_path                  = local.role_path
    iam_role_permissions_boundary  = local.permissions_boundary
    iam_role_additional_policies = {
      AmazonSSMManagedInstanceCore = "arn:${data.aws_partition.current.partition}:iam::aws:policy/AmazonSSMManagedInstanceCore"
    }
    metadata_options = {
      http_endpoint               = "enabled"
      http_tokens                 = "required"
      http_put_response_hop_limit = 1
    }
    update_config = { max_unavailable = 1 }
    tags = {
      "k8s.io/cluster-autoscaler/enabled"             = "true"
      "k8s.io/cluster-autoscaler/${var.cluster_name}" = "owned"
    }
  }
  root_disks = {
    search  = 100
    core    = 150
    runtime = 250
  }
  block_devices = {
    for tier, size in local.root_disks : tier => {
      root = {
        device_name = "/dev/xvda"
        ebs = {
          volume_size           = size
          volume_type           = "gp3"
          iops                  = 3000
          throughput            = tier == "runtime" ? 250 : 125
          encrypted             = true
          delete_on_termination = true
        }
      }
    }
  }
  node_groups = merge({
    for i, az in var.availability_zones : "search-${az}" => {
      name                  = "${var.cluster_name}-search-${i + 1}"
      instance_types        = var.search_instance_types
      subnet_ids            = [module.vpc.private_subnets[i]]
      min_size              = 1
      max_size              = 2
      desired_size          = 1
      labels                = { "sonar-role" = "search" }
      taints                = { search = { key = "sonar-role", value = "search", effect = "NO_SCHEDULE" } }
      block_device_mappings = local.block_devices.search
      cloudinit_pre_nodeadm = [{
        content_type = "text/x-shellscript"
        content      = file("${path.module}/templates/search-bootstrap.sh")
      }]
    }
    }, {
    core = {
      name                  = "${var.cluster_name}-core"
      instance_types        = var.node_instance_types
      subnet_ids            = module.vpc.private_subnets
      min_size              = var.core_scaling.min
      max_size              = var.core_scaling.max
      desired_size          = var.core_scaling.desired
      labels                = { "sonar-role" = "core" }
      block_device_mappings = local.block_devices.core
    }
    }, local.agents_enabled ? {
    runtime = {
      name                  = "${var.cluster_name}-runtime"
      instance_types        = var.agent_node_instance_types
      subnet_ids            = module.vpc.private_subnets
      min_size              = var.runtime_scaling.min
      max_size              = var.runtime_scaling.max
      desired_size          = coalesce(var.agent_node_desired_size, var.runtime_scaling.desired)
      labels                = { "sonar-role" = "agent-runtime", "gvisor.enabled" = "true" }
      taints                = { runtime = { key = "sonar-role", value = "agent-runtime", effect = "NO_SCHEDULE" } }
      block_device_mappings = local.block_devices.runtime
      cloudinit_pre_nodeadm = [{
        content_type = "text/x-shellscript"
        content      = file("${path.module}/templates/runtime-bootstrap.sh")
      }]
    }
  } : {})
}

resource "aws_autoscaling_group_tag" "discovery" {
  for_each = {
    for pair in setproduct(keys(local.node_groups), ["enabled", "cluster"]) :
    "${pair[0]}-${pair[1]}" => { group = pair[0], kind = pair[1] }
  }
  autoscaling_group_name = module.eks.eks_managed_node_groups[each.value.group].node_group_autoscaling_group_names[0]
  tag {
    key                 = each.value.kind == "enabled" ? "k8s.io/cluster-autoscaler/enabled" : "k8s.io/cluster-autoscaler/${var.cluster_name}"
    value               = each.value.kind == "enabled" ? "true" : "owned"
    propagate_at_launch = false
  }
}
