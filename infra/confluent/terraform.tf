terraform {
  required_version = "~> 1.15"
  required_providers {
    confluent = {
      source  = "confluentinc/confluent"
      version = "~> 2.94"
    }
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.23"
    }
  }
}
