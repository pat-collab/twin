terraform {
  required_version = ">= 1.0"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
  }
}

provider "aws" {
  region = "us-west-2"
}

# Only add this if you need ACM certificates for CloudFront (custom domain)
provider "aws" {
  alias  = "us_east_1"
  region = "us-east-1"
}