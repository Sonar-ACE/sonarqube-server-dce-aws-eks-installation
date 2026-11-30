resource "random_password" "database" {
  length  = 40
  special = false
}

resource "random_password" "monitoring" {
  length  = 48
  special = false
}

resource "random_bytes" "jwt" {
  length = 32
}

resource "random_bytes" "agentic" {
  length = 48
}

resource "aws_kms_key" "secrets" {
  description             = "SonarQube bootstrap secret encryption"
  enable_key_rotation     = true
  deletion_window_in_days = 30
}

locals {
  secret_names = toset(["database", "jwt", "monitoring", "agentic"])
  secret_data = {
    database = {
      name = "sonarqube-db-secret"
      data = { "jdbc-password" = random_password.database.result }
    }
    jwt = {
      name = "sonarqube-jwt-secret"
      data = { SONAR_AUTH_JWTBASE64HS256SECRET = random_bytes.jwt.base64 }
    }
    monitoring = {
      name = "sonarqube-monitoring-secret"
      data = { "monitoring-passcode" = random_password.monitoring.result }
    }
    agentic = {
      name = "agentic-instance-secret"
      data = { "instance-secret" = random_bytes.agentic.base64 }
    }
  }
}

resource "aws_secretsmanager_secret" "sonarqube" {
  for_each                = local.secret_names
  name_prefix             = "${var.cluster_name}/${each.key}-"
  kms_key_id              = aws_kms_key.secrets.arn
  recovery_window_in_days = 30
}

resource "aws_secretsmanager_secret_version" "sonarqube" {
  for_each      = local.secret_names
  secret_id     = aws_secretsmanager_secret.sonarqube[each.key].id
  secret_string = jsonencode(local.secret_data[each.key].data)
}

resource "kubernetes_secret_v1" "sonarqube" {
  for_each = local.secret_names
  metadata {
    name      = local.secret_data[each.key].name
    namespace = kubernetes_namespace_v1.sonarqube.metadata[0].name
  }
  data       = local.secret_data[each.key].data
  type       = "Opaque"
  depends_on = [aws_secretsmanager_secret_version.sonarqube]
}
