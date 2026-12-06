# Credentials come from CONFLUENT_CLOUD_API_KEY and CONFLUENT_CLOUD_API_SECRET.
provider "confluent" {}

provider "aws" {
  region = "us-east-2"
  default_tags {
    tags = {
      project    = "reactor"
      managed_by = "terraform"
      layer      = "confluent"
    }
  }
}
