# Module EKS (phase 8), optionnel : même niveau de durcissement que le cluster
# kind, avec ce qu'AWS prend en charge.
#
#   - API privée par défaut ; publique seulement pour des adresses nommées ;
#   - Secrets chiffrés dans etcd avec une clé KMS du projet ;
#   - nœuds dans les sous-réseaux privés, disque chiffré, IMDSv2 obligatoire ;
#   - NetworkPolicy appliquées par le CNI d'AWS, comme par kindnet en local.

# 1. Clé KMS des Secrets Kubernetes
resource "aws_kms_key" "secrets" {
  description             = "Chiffrement des Secrets du cluster ${var.name}"
  enable_key_rotation     = true
  deletion_window_in_days = 7
}

# 2. Rôle du plan de contrôle
resource "aws_iam_role" "cluster" {
  name = "${var.name}-cluster"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Action    = "sts:AssumeRole"
      Principal = { Service = "eks.amazonaws.com" }
    }]
  })
}

resource "aws_iam_role_policy_attachment" "cluster" {
  role       = aws_iam_role.cluster.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonEKSClusterPolicy"
}

# 3. Plan de contrôle
# Sans cette ressource, EKS crée lui-même le groupe de logs : gardé sans limite
# de durée, et toujours là après un `terraform destroy`.
resource "aws_cloudwatch_log_group" "cluster" {
  name              = "/aws/eks/${var.name}/cluster"
  retention_in_days = 30
}

resource "aws_eks_cluster" "main" {
  name     = var.name
  role_arn = aws_iam_role.cluster.arn
  version  = var.kubernetes_version

  enabled_cluster_log_types = ["api", "audit", "authenticator", "controllerManager", "scheduler"]

  vpc_config {
    subnet_ids              = var.private_subnet_ids
    endpoint_private_access = true
    endpoint_public_access  = length(var.public_access_cidrs) > 0
    public_access_cidrs     = length(var.public_access_cidrs) > 0 ? var.public_access_cidrs : null
  }

  # Accès géré par l'API d'EKS (access entries), pas par le ConfigMap aws-auth.
  access_config {
    authentication_mode                         = "API"
    bootstrap_cluster_creator_admin_permissions = true
  }

  encryption_config {
    resources = ["secrets"]
    provider {
      key_arn = aws_kms_key.secrets.arn
    }
  }

  lifecycle {
    precondition {
      condition     = length(var.private_subnet_ids) >= 2
      error_message = "EKS exige des sous-réseaux dans au moins deux zones de disponibilité (az_count >= 2)."
    }
  }

  depends_on = [
    aws_iam_role_policy_attachment.cluster,
    aws_cloudwatch_log_group.cluster,
  ]
}

# 4. CNI : sans enableNetworkPolicy, les NetworkPolicy de gitops/ seraient
# acceptées par l'API mais jamais appliquées.
resource "aws_eks_addon" "vpc_cni" {
  cluster_name         = aws_eks_cluster.main.name
  addon_name           = "vpc-cni"
  configuration_values = jsonencode({ enableNetworkPolicy = "true" })

  # EKS installe déjà ce CNI à la création du cluster : l'add-on reprend sa
  # configuration au lieu d'échouer sur un conflit.
  resolve_conflicts_on_create = "OVERWRITE"
}

# 5. Rôle des nœuds : rejoindre le cluster, réseau, lecture des images
resource "aws_iam_role" "node" {
  name = "${var.name}-node"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Action    = "sts:AssumeRole"
      Principal = { Service = "ec2.amazonaws.com" }
    }]
  })
}

resource "aws_iam_role_policy_attachment" "node" {
  for_each = toset([
    "AmazonEKSWorkerNodePolicy",
    "AmazonEKS_CNI_Policy",
    "AmazonEC2ContainerRegistryPullOnly",
  ])
  role       = aws_iam_role.node.name
  policy_arn = "arn:aws:iam::aws:policy/${each.value}"
}

# 6. Nœuds
# default_tags du provider ne descend pas jusqu'aux instances et aux disques
# créés par le node group : le launch template les étiquette.
data "aws_default_tags" "current" {}

resource "aws_launch_template" "node" {
  name_prefix = "${var.name}-node-"

  # IMDSv2 obligatoire et un seul saut réseau : un pod ordinaire ne peut pas
  # lire les identifiants IAM de son nœud. Un pod en hostNetwork le peut encore
  # (le niveau « restricted » les interdit dans aiops et orders).
  metadata_options {
    http_endpoint               = "enabled"
    http_tokens                 = "required"
    http_put_response_hop_limit = 1
  }

  block_device_mappings {
    device_name = "/dev/xvda"
    ebs {
      volume_size = var.node_disk_size
      volume_type = "gp3"
      encrypted   = true
    }
  }

  dynamic "tag_specifications" {
    for_each = toset(["instance", "volume"])
    content {
      resource_type = tag_specifications.value
      tags          = merge(data.aws_default_tags.current.tags, { Name = "${var.name}-node" })
    }
  }
}

resource "aws_eks_node_group" "main" {
  cluster_name    = aws_eks_cluster.main.name
  node_group_name = "main"
  node_role_arn   = aws_iam_role.node.arn
  subnet_ids      = var.private_subnet_ids
  instance_types  = var.node_instance_types

  launch_template {
    id      = aws_launch_template.node.id
    version = aws_launch_template.node.latest_version
  }

  scaling_config {
    min_size     = var.node_count
    desired_size = var.node_count
    max_size     = var.node_count + 1
  }

  # Un nœud à la fois : les PodDisruptionBudget de la phase 7 font le reste.
  update_config {
    max_unavailable = 1
  }

  depends_on = [
    aws_iam_role_policy_attachment.node,
    aws_eks_addon.vpc_cni,
  ]
}

# 7. Disques persistants : Ollama, Loki et Tempo demandent des volumes. Sans ce
# pilote ni StorageClass par défaut, leurs pods resteraient Pending.
#
# Le pilote reçoit son propre rôle IAM par EKS Pod Identity : il n'emprunte pas
# celui du nœud, que le saut réseau unique d'IMDS lui interdit.
resource "aws_iam_role" "ebs_csi" {
  name = "${var.name}-ebs-csi"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Action    = ["sts:AssumeRole", "sts:TagSession"]
      Principal = { Service = "pods.eks.amazonaws.com" }
    }]
  })
}

resource "aws_iam_role_policy_attachment" "ebs_csi" {
  role       = aws_iam_role.ebs_csi.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AmazonEBSCSIDriverPolicy"
}

resource "aws_eks_addon" "pod_identity" {
  cluster_name = aws_eks_cluster.main.name
  addon_name   = "eks-pod-identity-agent"
  depends_on   = [aws_eks_node_group.main]
}

resource "aws_eks_addon" "ebs_csi" {
  cluster_name         = aws_eks_cluster.main.name
  addon_name           = "aws-ebs-csi-driver"
  configuration_values = jsonencode({ defaultStorageClass = { enabled = true } })

  pod_identity_association {
    role_arn        = aws_iam_role.ebs_csi.arn
    service_account = "ebs-csi-controller-sa"
  }

  depends_on = [
    aws_eks_addon.pod_identity,
    aws_iam_role_policy_attachment.ebs_csi,
  ]
}
