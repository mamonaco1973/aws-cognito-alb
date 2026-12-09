# ==============================================================================
# File: cert.tf
# ==============================================================================
#
# Purpose:
#   A public ACM certificate for the app's host name, validated through a
#   Route 53 DNS record, and the alias record that points the name at the
#   ALB.
#
#   ALB authentication actions are only allowed on HTTPS listeners, and
#   Cognito only accepts https:// callback URLs, so the lab needs a real
#   name and certificate rather than the *.elb.amazonaws.com address.
# ==============================================================================

resource "aws_acm_certificate" "app" {
  domain_name       = local.fqdn
  validation_method = "DNS"

  tags = {
    Name = "${var.name}-cert"
  }

  lifecycle {
    create_before_destroy = true
  }
}

resource "aws_route53_record" "cert_validation" {
  for_each = {
    for dvo in aws_acm_certificate.app.domain_validation_options :
    dvo.domain_name => {
      name   = dvo.resource_record_name
      type   = dvo.resource_record_type
      record = dvo.resource_record_value
    }
  }

  zone_id         = data.aws_route53_zone.zone.zone_id
  name            = each.value.name
  type            = each.value.type
  ttl             = 60
  records         = [each.value.record]
  allow_overwrite = true
}

# Waits until ACM reports the certificate ISSUED; the HTTPS listener needs that.
resource "aws_acm_certificate_validation" "app" {
  certificate_arn         = aws_acm_certificate.app.arn
  validation_record_fqdns = [for r in aws_route53_record.cert_validation : r.fqdn]
}

resource "aws_route53_record" "app" {
  zone_id = data.aws_route53_zone.zone.zone_id
  name    = local.fqdn
  type    = "A"

  alias {
    name                   = aws_lb.this.dns_name
    zone_id                = aws_lb.this.zone_id
    evaluate_target_health = false
  }
}
