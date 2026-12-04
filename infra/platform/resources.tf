data "aws_iam_policy_document" "eks_lbc" {
  statement {
    effect = "Allow"

    principals {
      type        = "Service"
      identifiers = ["pods.eks.amazonaws.com"]
    }

    actions = [
      "sts:AssumeRole",
      "sts:TagSession"
    ]

    condition {
      test     = "StringEquals"
      variable = "aws:RequestTag/eks-cluster-arn"
      values   = [data.aws_eks_cluster.reactor.arn]
    }

    condition {
      test     = "StringEquals"
      variable = "aws:RequestTag/kubernetes-namespace"
      values   = ["kube-system"]
    }

    condition {
      test     = "StringEquals"
      variable = "aws:RequestTag/kubernetes-service-account"
      values   = ["aws-load-balancer-controller"]
    }
  }
}

data "aws_iam_policy_document" "eks_lbc_tgb_discovery" {
  statement {
    effect = "Allow"
    actions = [
      "elasticloadbalancing:DescribeTargetGroups",
      "elasticloadbalancing:DescribeTargetHealth",
      "ec2:DescribeInstances",
      "ec2:DescribeSecurityGroups",
      "ec2:DescribeVpcs"
    ]
    resources = ["*"]
  }
}

data "aws_iam_policy_document" "eks_lbc_tgb_modification" {
  statement {
    effect = "Allow"
    actions = [
      "elasticloadbalancing:RegisterTargets",
      "elasticloadbalancing:DeregisterTargets",
      "elasticloadbalancing:ModifyTargetGroup",
      "elasticloadbalancing:ModifyTargetGroupAttributes"
    ]
    resources = [
      data.aws_lb_target_group.reactor.arn
    ]
  }
}

data "aws_iam_policy_document" "tgb_combined" {
  source_policy_documents = [
    data.aws_iam_policy_document.eks_lbc_tgb_discovery.json,
    data.aws_iam_policy_document.eks_lbc_tgb_modification.json
  ]
}

resource "aws_iam_role" "eks_lbc" {
  name               = "reactor-eks-lbc"
  assume_role_policy = data.aws_iam_policy_document.eks_lbc.json
}

resource "aws_iam_role_policy" "eks_lbc_tgb" {
  name   = "reactor-eks-lbc-tgb-permissions"
  role   = aws_iam_role.eks_lbc.id
  policy = data.aws_iam_policy_document.tgb_combined.json
}

resource "aws_eks_pod_identity_association" "reactor" {
  cluster_name    = data.aws_eks_cluster.reactor.name
  namespace       = "kube-system"
  service_account = "aws-load-balancer-controller"
  role_arn        = aws_iam_role.eks_lbc.arn
}

resource "helm_release" "lbc" {
  name       = "aws-load-balancer-controller"
  chart      = "aws-load-balancer-controller"
  version    = "3.6.3"
  repository = "https://aws.github.io/eks-charts"
  namespace  = "kube-system"

  set = [
    {
      name  = "clusterName"
      value = data.aws_eks_cluster.reactor.name
    },
    {
      name  = "region"
      value = data.aws_region.current.region
    },
    {
      name  = "vpcId"
      value = data.aws_eks_cluster.reactor.vpc_config[0].vpc_id
    },
    {
      name  = "serviceAccount.name"
      value = "aws-load-balancer-controller"
    },
    {
      name  = "enableServiceMutatorWebhook"
      value = "false"
    },
    {
      name  = "replicaCount"
      value = "2"
    }

  ]

  depends_on = [aws_eks_pod_identity_association.reactor]
}


# ExternalSecrets Operator

data "aws_iam_policy_document" "external_secrets_operator" {
  statement {
    effect = "Allow"

    principals {
      type        = "Service"
      identifiers = ["pods.eks.amazonaws.com"]
    }

    actions = [
      "sts:AssumeRole",
      "sts:TagSession"
    ]

    condition {
      test     = "StringEquals"
      variable = "aws:RequestTag/eks-cluster-arn"
      values   = [data.aws_eks_cluster.reactor.arn]
    }

    condition {
      test     = "StringEquals"
      variable = "aws:RequestTag/kubernetes-namespace"
      values   = ["external-secrets"]
    }

    condition {
      test     = "StringEquals"
      variable = "aws:RequestTag/kubernetes-service-account"
      values   = ["external-secrets-operator"]
    }
  }
}

resource "aws_iam_role" "external_secrets_operator" {
  name               = "reactor-external-secrets-operator"
  assume_role_policy = data.aws_iam_policy_document.external_secrets_operator.json
}

data "aws_iam_policy_document" "external_secrets_operator_pull_permissions" {
  statement {
    effect = "Allow"
    actions = [
      "ssm:GetParameter",
      "ssm:GetParameters"
    ]
    resources = [
      "arn:aws:ssm:${data.aws_region.current.region}:${data.aws_caller_identity.current.account_id}:parameter/reactor/production/*"
    ]
  }
}

resource "aws_iam_role_policy" "external_secrets_operator" {
  name   = "reactor-external-secrets-operator-permissions"
  role   = aws_iam_role.external_secrets_operator.id
  policy = data.aws_iam_policy_document.external_secrets_operator_pull_permissions.json
}

resource "aws_eks_pod_identity_association" "external_secrets_operator" {
  cluster_name    = data.aws_eks_cluster.reactor.name
  namespace       = "external-secrets"
  service_account = "external-secrets-operator"
  role_arn        = aws_iam_role.external_secrets_operator.arn
}

resource "helm_release" "external_secrets_operator" {
  name             = "external-secrets-operator"
  chart            = "external-secrets"
  version          = "2.15.0"
  repository       = "https://charts.external-secrets.io"
  namespace        = "external-secrets"
  create_namespace = true

  set = [
    {
      name  = "serviceAccount.name"
      value = "external-secrets-operator"
    },
    {
      name  = "replicaCount"
      value = "1"
    }
  ]

  depends_on = [aws_eks_pod_identity_association.external_secrets_operator]
}
