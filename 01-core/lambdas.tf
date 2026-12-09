# ==============================================================================
# File: lambdas.tf
# ==============================================================================
#
# Purpose:
#   The six Lambda functions the ALB forwards to, each with its own IAM role
#   and its own Lambda target group:
#
#     notes-web-alb        page, favicon, /whoami, /logout, /signed-out
#     create-note-alb      POST   /notes          dynamodb:PutItem
#     list-notes-alb       GET    /notes          dynamodb:Query
#     get-note-alb         GET    /notes/{id}     dynamodb:GetItem
#     update-note-alb      PUT    /notes/{id}     dynamodb:UpdateItem
#     delete-note-alb      DELETE /notes/{id}     dynamodb:DeleteItem
#
#   All six run from one zip of code/ plus a layer with PyJWT and
#   cryptography, which the functions use to check the signature on the
#   ALB's x-amzn-oidc-data header. apply.sh builds the layer into
#   build/layer with pip before Terraform runs.
# ==============================================================================

locals {
  # One entry per function. "action" is the single DynamoDB action its role
  # allows (null for the web function, which never touches the table).
  functions = {
    web = {
      function_name = "notes-web-alb"
      handler       = "web.handler"
      action        = null
      multi_value   = true # /logout sets two cookies
    }
    create = {
      function_name = "create-note-alb"
      handler       = "notes.create_handler"
      action        = "dynamodb:PutItem"
      multi_value   = false
    }
    list = {
      function_name = "list-notes-alb"
      handler       = "notes.list_handler"
      action        = "dynamodb:Query"
      multi_value   = false
    }
    get = {
      function_name = "get-note-alb"
      handler       = "notes.get_handler"
      action        = "dynamodb:GetItem"
      multi_value   = false
    }
    update = {
      function_name = "update-note-alb"
      handler       = "notes.update_handler"
      action        = "dynamodb:UpdateItem"
      multi_value   = false
    }
    delete = {
      function_name = "delete-note-alb"
      handler       = "notes.delete_handler"
      action        = "dynamodb:DeleteItem"
      multi_value   = false
    }
  }
}

# ==============================================================================
# PACKAGES
# ==============================================================================

data "archive_file" "code_zip" {
  type        = "zip"
  source_dir  = "${path.module}/code"
  output_path = "${path.module}/build/code.zip"
  excludes    = ["__pycache__"]
}

# build/layer/python/ is filled by apply.sh (pip install pyjwt[crypto]).
data "archive_file" "layer_zip" {
  type        = "zip"
  source_dir  = "${path.module}/build/layer"
  output_path = "${path.module}/build/layer.zip"
}

resource "aws_lambda_layer_version" "jwt" {
  layer_name          = "${var.name}-pyjwt"
  description         = "PyJWT + cryptography for checking ALB-signed headers"
  filename            = data.archive_file.layer_zip.output_path
  source_code_hash    = data.archive_file.layer_zip.output_base64sha256
  compatible_runtimes = ["python3.14"]
}

# ==============================================================================
# IAM: one role per function
# ==============================================================================

resource "aws_iam_role" "fn" {
  for_each = local.functions
  name     = "${var.name}-${each.key}-role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Action    = "sts:AssumeRole"
      Principal = { Service = "lambda.amazonaws.com" }
      Effect    = "Allow"
    }]
  })
}

resource "aws_iam_role_policy_attachment" "fn_basic" {
  for_each   = local.functions
  role       = aws_iam_role.fn[each.key].name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AWSLambdaBasicExecutionRole"
}

resource "aws_iam_role_policy" "fn_dynamo" {
  for_each = { for k, v in local.functions : k => v if v.action != null }
  name     = "${var.name}-${each.key}-dynamo"
  role     = aws_iam_role.fn[each.key].id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = [each.value.action]
      Resource = aws_dynamodb_table.notes.arn
    }]
  })
}

# ==============================================================================
# FUNCTIONS
# ==============================================================================

resource "aws_lambda_function" "fn" {
  for_each = local.functions

  function_name    = each.value.function_name
  role             = aws_iam_role.fn[each.key].arn
  runtime          = "python3.14"
  handler          = each.value.handler
  filename         = data.archive_file.code_zip.output_path
  source_code_hash = data.archive_file.code_zip.output_base64sha256
  layers           = [aws_lambda_layer_version.jwt.arn]
  timeout          = 15
  memory_size      = 256

  environment {
    variables = {
      NOTES_TABLE_NAME  = aws_dynamodb_table.notes.name
      ALB_ARN           = aws_lb.this.arn
      COGNITO_ISSUER    = local.cognito_issuer
      COGNITO_CLIENT_ID = aws_cognito_user_pool_client.alb.id
      COGNITO_DOMAIN    = local.cognito_domain
      APP_URL           = local.app_url
    }
  }
}

# ==============================================================================
# TARGET GROUPS: a Lambda target group per function
# ==============================================================================
#
#   Lambda target groups have no port, protocol or VPC. Health checks are off
#   by default; with them off the ALB treats the function as healthy.
# ==============================================================================

resource "aws_lb_target_group" "fn" {
  for_each    = local.functions
  name        = "${var.name}-${each.key}"
  target_type = "lambda"

  lambda_multi_value_headers_enabled = each.value.multi_value
}

# Only this target group may invoke the function: the ALB is the sole caller.
resource "aws_lambda_permission" "alb" {
  for_each      = local.functions
  statement_id  = "AllowExecutionFromALB"
  action        = "lambda:InvokeFunction"
  function_name = aws_lambda_function.fn[each.key].function_name
  principal     = "elasticloadbalancing.amazonaws.com"
  source_arn    = aws_lb_target_group.fn[each.key].arn
}

resource "aws_lb_target_group_attachment" "fn" {
  for_each         = local.functions
  target_group_arn = aws_lb_target_group.fn[each.key].arn
  target_id        = aws_lambda_function.fn[each.key].arn
  depends_on       = [aws_lambda_permission.alb]
}
