# ==============================================================================
# File: alb.tf
# ==============================================================================
#
# Purpose:
#   The Application Load Balancer that replaces API Gateway and the browser
#   sign-in code. Its HTTPS listener puts an authenticate-cognito action in
#   front of every forward that needs a user:
#
#     path                         sign-in                   target
#     ---------------------------  ------------------------  -----------
#     /favicon.ico, /signed-out,   none                      web
#     /logout
#     /whoami                      required, 401 if missing  web
#     POST /notes, GET /notes,     required, 401 if missing  one function
#     GET|PUT|DELETE /notes/*                                per route
#     anything else (the page)     required, redirect to     web
#                                  the Cognito Hosted UI
#
#   The API routes answer 401 instead of redirecting because a fetch() cannot
#   follow a redirect to another site's login page. The page reloads itself
#   on a 401, and the reload gets the redirect.
#
#   On a signed-in request the ALB adds three headers before invoking the
#   target: x-amzn-oidc-identity (the user's sub), x-amzn-oidc-accesstoken
#   (the Cognito access token) and x-amzn-oidc-data (the user's claims, in a
#   JWT the ALB signs with ES256).
# ==============================================================================

# ------------------------------------------------------------------------------
# Security group: HTTPS (and HTTP, which only redirects) from anywhere.
# Egress stays open; the ALB calls Cognito's token and userInfo endpoints.
# ------------------------------------------------------------------------------
resource "aws_security_group" "alb" {
  name        = "${var.name}-sg"
  description = "notes-alb load balancer"
  vpc_id      = aws_vpc.this.id

  ingress {
    description = "HTTPS"
    from_port   = 443
    to_port     = 443
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }

  ingress {
    description = "HTTP (redirects to HTTPS)"
    from_port   = 80
    to_port     = 80
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = {
    Name = "${var.name}-sg"
  }
}

resource "aws_lb" "this" {
  name               = var.name
  load_balancer_type = "application"
  internal           = false
  security_groups    = [aws_security_group.alb.id]
  subnets            = [aws_subnet.public_a.id, aws_subnet.public_b.id]

  tags = {
    Name = var.name
  }
}

# ------------------------------------------------------------------------------
# HTTP :80 only redirects to HTTPS.
# ------------------------------------------------------------------------------
resource "aws_lb_listener" "http" {
  load_balancer_arn = aws_lb.this.arn
  port              = 80
  protocol          = "HTTP"

  default_action {
    type = "redirect"

    redirect {
      protocol    = "HTTPS"
      port        = "443"
      status_code = "HTTP_301"
    }
  }
}

# ------------------------------------------------------------------------------
# HTTPS :443. The default action covers the page itself: sign in (redirecting
# to the Hosted UI when there is no session), then forward to the web function.
# ------------------------------------------------------------------------------
resource "aws_lb_listener" "https" {
  load_balancer_arn = aws_lb.this.arn
  port              = 443
  protocol          = "HTTPS"
  ssl_policy        = "ELBSecurityPolicy-TLS13-1-2-2021-06"
  certificate_arn   = aws_acm_certificate_validation.app.certificate_arn

  default_action {
    type  = "authenticate-cognito"
    order = 1

    authenticate_cognito {
      user_pool_arn              = aws_cognito_user_pool.this.arn
      user_pool_client_id        = aws_cognito_user_pool_client.alb.id
      user_pool_domain           = aws_cognito_user_pool_domain.this.domain
      scope                      = "openid email profile"
      session_timeout            = var.session_timeout
      on_unauthenticated_request = "authenticate"
    }
  }

  default_action {
    type             = "forward"
    order            = 2
    target_group_arn = aws_lb_target_group.fn["web"].arn
  }

  depends_on = [aws_lb_target_group_attachment.fn]
}

# ------------------------------------------------------------------------------
# Public paths: no sign-in.
# ------------------------------------------------------------------------------
resource "aws_lb_listener_rule" "public" {
  listener_arn = aws_lb_listener.https.arn
  priority     = 10

  condition {
    path_pattern {
      values = ["/favicon.ico", "/signed-out", "/logout"]
    }
  }

  action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.fn["web"].arn
  }
}

# ------------------------------------------------------------------------------
# Signed-in paths that answer 401 instead of redirecting.
# ------------------------------------------------------------------------------
locals {
  api_rules = {
    whoami = { priority = 20, target = "web", methods = ["GET"], path = "/whoami" }
    create = { priority = 30, target = "create", methods = ["POST"], path = "/notes" }
    list   = { priority = 31, target = "list", methods = ["GET"], path = "/notes" }
    get    = { priority = 32, target = "get", methods = ["GET"], path = "/notes/*" }
    update = { priority = 33, target = "update", methods = ["PUT"], path = "/notes/*" }
    delete = { priority = 34, target = "delete", methods = ["DELETE"], path = "/notes/*" }
  }
}

resource "aws_lb_listener_rule" "api" {
  for_each     = local.api_rules
  listener_arn = aws_lb_listener.https.arn
  priority     = each.value.priority

  condition {
    path_pattern {
      values = [each.value.path]
    }
  }

  condition {
    http_request_method {
      values = each.value.methods
    }
  }

  action {
    type  = "authenticate-cognito"
    order = 1

    authenticate_cognito {
      user_pool_arn              = aws_cognito_user_pool.this.arn
      user_pool_client_id        = aws_cognito_user_pool_client.alb.id
      user_pool_domain           = aws_cognito_user_pool_domain.this.domain
      scope                      = "openid email profile"
      session_timeout            = var.session_timeout
      on_unauthenticated_request = "deny"
    }
  }

  action {
    type             = "forward"
    order            = 2
    target_group_arn = aws_lb_target_group.fn[each.value.target].arn
  }
}
