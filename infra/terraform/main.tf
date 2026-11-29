# Recreates every MiniStack resource from zero (B4). Parallel path to infra/init/init.sh:
# `docker compose --profile iac run --rm infra-tf`. Endpoint, region and credentials come from TF_VAR_*.
terraform {
  required_providers {
    aws    = { source = "hashicorp/aws", version = "6.74.0" }
    random = { source = "hashicorp/random", version = "3.9.1" }
  }
}

variable "endpoint" { type = string } # TF_VAR_endpoint, e.g. http://ministack:4566
variable "region" {
  type    = string
  default = "us-east-1"
}
variable "access_key" {
  type    = string
  default = "test"
}
variable "secret_key" {
  type    = string
  default = "test"
}

provider "aws" {
  region                      = var.region
  access_key                  = var.access_key
  secret_key                  = var.secret_key
  skip_credentials_validation = true
  skip_requesting_account_id  = true
  skip_metadata_api_check     = true
  s3_use_path_style           = true
  endpoints {
    sqs            = var.endpoint
    sns            = var.endpoint
    dynamodb       = var.endpoint
    s3             = var.endpoint
    secretsmanager = var.endpoint
    sts            = var.endpoint
  }
}
