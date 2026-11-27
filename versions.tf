terraform {
  required_version = ">= 1.10"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.28.0"
    }
    null = {
      source  = "hashicorp/null"
      version = "~> 3.2"
    }
    # Used by modules/rag-pipeline to zip the start/evaluate Lambdas. Pinned
    # so a silent major-version bump cannot change the zip encoding and leave
    # the Lambda deployed with old code.
    archive = {
      source  = "hashicorp/archive"
      version = "~> 2.4"
    }
  }
}
