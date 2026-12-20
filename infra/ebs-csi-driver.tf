data "aws_iam_policy_document" "ebs_csi_driver" {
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
  }
}

resource "aws_iam_role" "ebs_csi_driver" {
  name               = "${aws_eks_cluster.eks.name}-ebs-csi-driver"
  assume_role_policy = data.aws_iam_policy_document.ebs_csi_driver.json
}

resource "aws_iam_role_policy_attachment" "ebs_csi_driver" {
  policy_arn = "arn:aws:iam::aws:policy/service-role/AmazonEBSCSIDriverPolicy"
  role       = aws_iam_role.ebs_csi_driver.name
}

resource "aws_eks_pod_identity_association" "ebs_csi_driver" {
  cluster_name    = aws_eks_cluster.eks.name
  namespace       = "kube-system"
  service_account = "ebs-csi-controller-sa"
  role_arn        = aws_iam_role.ebs_csi_driver.arn
}

resource "aws_eks_addon" "ebs_csi_driver" {
  cluster_name   = aws_eks_cluster.eks.name
  addon_name     = "aws-ebs-csi-driver"
  addon_version  = "v1.53.0-eksbuild.1"

  # Credentials come from the Pod Identity association above.
  # service_account_role_arn is for IRSA (OIDC), and this role does not trust OIDC.

  # The controller pods need nodes to run on, or the add-on stays DEGRADED.
  depends_on = [
    aws_eks_node_group.general,
    aws_eks_addon.pod_identity,
    aws_eks_pod_identity_association.ebs_csi_driver,
  ]
}


