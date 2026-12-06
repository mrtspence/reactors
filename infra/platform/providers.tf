provider "aws" {
  region = "us-east-2"
  default_tags {
    tags = {
      project    = "reactor"
      managed_by = "terraform"
      layer      = "platform"
    }
  }
}

provider "helm" {
  kubernetes = {
    host                   = data.aws_eks_cluster.reactor.endpoint
    cluster_ca_certificate = base64decode(data.aws_eks_cluster.reactor.certificate_authority[0].data)
    exec = {
      api_version = "client.authentication.k8s.io/v1beta1"
      command     = "aws"
      args        = ["eks", "get-token", "--cluster-name", data.aws_eks_cluster.reactor.name]
    }
  }
}
