data "aws_route53_zone" "existing" {
  name         = var.domain_name
  private_zone = false
}

resource "aws_acm_certificate" "sonarqube" {
  domain_name       = local.domain_fqdn
  validation_method = "DNS"
  lifecycle {
    create_before_destroy = true
  }
}

resource "aws_route53_record" "certificate_validation" {
  zone_id = data.aws_route53_zone.existing.zone_id
  name    = one(aws_acm_certificate.sonarqube.domain_validation_options).resource_record_name
  type    = one(aws_acm_certificate.sonarqube.domain_validation_options).resource_record_type
  records = [one(aws_acm_certificate.sonarqube.domain_validation_options).resource_record_value]
  ttl     = 60
  # ACM reuses this CNAME for certificates covering the same hostname.
  allow_overwrite = true
}

resource "aws_acm_certificate_validation" "sonarqube" {
  certificate_arn         = aws_acm_certificate.sonarqube.arn
  validation_record_fqdns = [aws_route53_record.certificate_validation.fqdn]
  timeouts {
    create = "45m"
  }
}
