# ==============================================================================
# File: outputs.tf
# ==============================================================================

output "app_url" {
  value = local.app_url
}

output "alb_arn" {
  value = aws_lb.this.arn
}

output "alb_dns_name" {
  value = aws_lb.this.dns_name
}

output "user_pool_id" {
  value = aws_cognito_user_pool.this.id
}

output "app_client_id" {
  value = aws_cognito_user_pool_client.alb.id
}

output "cognito_domain" {
  value = local.cognito_domain
}
