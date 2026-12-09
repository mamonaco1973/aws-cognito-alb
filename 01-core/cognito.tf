# ==============================================================================
# File: cognito.tf
# ==============================================================================
#
# Purpose:
#   The user pool, its Hosted UI domain and the app client the ALB signs
#   users in with.
#
#   The difference from aws-cognito-app is the client: here the ALB, not the
#   browser, runs the authorization code flow and exchanges the code for
#   tokens on the server side, so the client is confidential (it has a
#   secret) and its callback is the ALB's fixed /oauth2/idpresponse path.
#   The browser never sees a token.
# ==============================================================================

resource "random_id" "suffix" {
  byte_length = 3
}

# ------------------------------------------------------------------------------
# User pool: email sign-in, self sign-up through the Hosted UI
# ------------------------------------------------------------------------------
resource "aws_cognito_user_pool" "this" {
  name = "${var.name}-user-pool"

  username_attributes      = ["email"]
  auto_verified_attributes = ["email"]

  password_policy {
    minimum_length    = 12
    require_lowercase = true
    require_uppercase = true
    require_numbers   = true
    require_symbols   = false
  }

  schema {
    name                = "email"
    attribute_data_type = "String"
    required            = true
    mutable             = true
  }

  account_recovery_setting {
    recovery_mechanism {
      name     = "verified_email"
      priority = 1
    }
  }
}

# ------------------------------------------------------------------------------
# Hosted UI domain (AWS-provided prefix)
# ------------------------------------------------------------------------------
resource "aws_cognito_user_pool_domain" "this" {
  domain       = "${var.name}-auth-${random_id.suffix.hex}"
  user_pool_id = aws_cognito_user_pool.this.id
}

# ------------------------------------------------------------------------------
# App client used by the ALB
# ------------------------------------------------------------------------------
#   generate_secret : required by the ALB, which authenticates to the token
#                     endpoint as a confidential client.
#   callback_urls   : the ALB always receives the code on /oauth2/idpresponse.
#   logout_urls     : where Cognito's /logout sends the browser afterwards;
#                     /signed-out is the one page the ALB serves without a
#                     session.
# ------------------------------------------------------------------------------
resource "aws_cognito_user_pool_client" "alb" {
  name         = "${var.name}-client"
  user_pool_id = aws_cognito_user_pool.this.id

  generate_secret = true

  explicit_auth_flows = [
    "ALLOW_USER_SRP_AUTH",
    "ALLOW_REFRESH_TOKEN_AUTH"
  ]

  allowed_oauth_flows_user_pool_client = true
  allowed_oauth_flows                  = ["code"]
  allowed_oauth_scopes                 = ["openid", "email", "profile"]
  supported_identity_providers         = ["COGNITO"]

  callback_urls = ["${local.app_url}/oauth2/idpresponse"]
  logout_urls   = ["${local.app_url}/signed-out"]
}
