# ==============================================================================
# File: main.tf
# ==============================================================================
#
# Purpose:
#   Provider, inputs and shared values for the notes app behind an
#   Application Load Balancer that does the Cognito sign-in itself.
#
#   Everything lives in this one stage: the VPC the ALB needs, the ACM
#   certificate and DNS name (ALB authentication only works on an HTTPS
#   listener), the Cognito user pool, the DynamoDB table, the Lambda
#   targets and the ALB with its listener rules.
# ==============================================================================

terraform {
  required_providers {
    aws = {
      source = "hashicorp/aws"
    }
    archive = {
      source = "hashicorp/archive"
    }
    random = {
      source = "hashicorp/random"
    }
  }
}

provider "aws" {
  region = "us-east-1"
}

data "aws_caller_identity" "current" {}
data "aws_region" "current" {}

# ==============================================================================
# INPUTS
# ==============================================================================

variable "zone_name" {
  description = "Existing public Route 53 hosted zone. Set in lab.env (TF_VAR_zone_name)."
  type        = string
}

variable "host_name" {
  description = "Host label for the app inside the zone. Set in lab.env (TF_VAR_host_name)."
  type        = string
  default     = "cognito-alb"
}

variable "name" {
  description = "Prefix for resource names."
  type        = string
  default     = "notes-alb"
}

variable "session_timeout" {
  description = "Seconds the ALB keeps a signed-in session before sending the user back to Cognito."
  type        = number
  default     = 3600
}

# ==============================================================================
# SHARED VALUES
# ==============================================================================

data "aws_route53_zone" "zone" {
  name         = var.zone_name
  private_zone = false
}

locals {
  fqdn    = "${var.host_name}.${var.zone_name}"
  app_url = "https://${local.fqdn}"

  # Issuer the ALB writes into the x-amzn-oidc-data header ("iss").
  cognito_issuer = "https://cognito-idp.${data.aws_region.current.region}.amazonaws.com/${aws_cognito_user_pool.this.id}"

  # Full Hosted UI host name, used by the /logout redirect.
  cognito_domain = "${aws_cognito_user_pool_domain.this.domain}.auth.${data.aws_region.current.region}.amazoncognito.com"
}
