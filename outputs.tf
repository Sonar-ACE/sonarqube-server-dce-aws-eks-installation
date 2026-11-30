output "cluster_name" {
  value = module.eks.cluster_name
}

output "eks_admin_role_arn" {
  value = aws_iam_role.eks_admin.arn
}

output "rds_endpoint" {
  value = aws_db_instance.sonarqube.endpoint
}

output "agentic_bucket_name" {
  value = aws_s3_bucket.artifacts.id
}

output "alb_hostname" {
  value = data.external.alb.result.hostname
}

output "sonarqube_url" {
  value = "https://${local.domain_fqdn}"
}

output "sonarqube_app_version" {
  value = local.sonarqube_app_version
}

output "verification_commands" {
  value = [
    "aws eks update-kubeconfig --region ${var.aws_region} --name ${module.eks.cluster_name}",
    "kubectl get nodes -L sonar-role,topology.kubernetes.io/zone,gvisor.enabled",
    "kubectl get runtimeclass gvisor",
    "kubectl get pods,pvc,svc,ingress,hpa,scaledobjects,networkpolicies -n ${local.namespace}",
    "kubectl get endpointslices -n ${local.namespace}",
    "curl --fail https://${local.domain_fqdn}/api/system/status"
  ]
}
