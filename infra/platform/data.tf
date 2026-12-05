data "aws_caller_identity" "current" {}

# Created by the ephemeral layer, which must be applied first.
data "aws_eks_cluster" "reactor" {
  name = "reactor"
}

data "aws_region" "current" {}

data "aws_lb_target_group" "reactor" {
  name = "reactor-eks-lb-target-group"
}
