###############################################################################
# BOOTSTRAP STACK
#
# This creates the S3 bucket + DynamoDB table used to store/lock Terraform
# state for the MAIN stack (terraform/environments/prod).
#
# This stack intentionally uses LOCAL state, not remote state — you can't
# store this stack's state in a bucket that doesn't exist yet (chicken/egg).
#
# Run this ONCE per AWS account/environment. After it succeeds, commit the
# generated terraform.tfstate is fine to keep local/private (or move it to
# an existing "ops" bucket later) — it rarely needs to change again.
###############################################################################

terraform {
  required_version = ">= 1.6.0"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
  }
}

provider "aws" {
  region = var.aws_region
}

resource "aws_s3_bucket" "terraform_state" {
  bucket = var.state_bucket_name

  lifecycle {
    prevent_destroy = true
  }
}

resource "aws_s3_bucket_versioning" "terraform_state" {
  bucket = aws_s3_bucket.terraform_state.id
  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "terraform_state" {
  bucket = aws_s3_bucket.terraform_state.id

  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
    bucket_key_enabled = true
  }
}

resource "aws_s3_bucket_public_access_block" "terraform_state" {
  bucket = aws_s3_bucket.terraform_state.id

  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

# DynamoDB table for state locking (classic S3 backend lock mechanism).
#
# LEGACY / OPTIONAL as of this project's current setup: terraform/environments
# /prod now uses Terraform's native S3 lockfile locking (use_lockfile = true
# in backend-prod.hcl) instead, which needs no separate table. This resource
# is kept here only because it was already provisioned in your AWS account —
# removing it isn't necessary and isn't required by anything anymore. If
# you're starting a brand-new project from this template, you can delete
# this resource entirely and skip straight to native locking.
resource "aws_dynamodb_table" "terraform_locks" {
  name         = var.lock_table_name
  billing_mode = "PAY_PER_REQUEST"
  hash_key     = "LockID"

  attribute {
    name = "LockID"
    type = "S"
  }

  lifecycle {
    prevent_destroy = true
  }

  tags = {
    Purpose = "terraform-state-locking"
  }
}
