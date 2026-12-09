# ==============================================================================
# File: dynamodb.tf
# ==============================================================================
#
# Purpose:
#   The notes table. Same shape as aws-cognito-app: the partition key is the
#   user's Cognito "sub", so each user's notes sit in their own partition
#   and a user can only ever address their own items.
#
#   Item shape:
#     { "owner": "<sub>", "id": "<uuid>", "title": "...", "note": "...",
#       "created_at": "...", "updated_at": "..." }
# ==============================================================================

resource "aws_dynamodb_table" "notes" {
  name         = var.name
  billing_mode = "PAY_PER_REQUEST"
  hash_key     = "owner"
  range_key    = "id"

  attribute {
    name = "owner"
    type = "S"
  }

  attribute {
    name = "id"
    type = "S"
  }

  tags = {
    Name = var.name
  }
}
