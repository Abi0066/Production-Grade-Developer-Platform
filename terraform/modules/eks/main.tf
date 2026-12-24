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

  depends_on = [aws_iam_role_policy_attachment.cluster]
}

# 4. CNI : sans enableNetworkPolicy, les NetworkPolicy de gitops/ seraient
# acceptées par l'API mais jamais appliquées.
resource "aws_eks_addon" "vpc_cni" {
  cluster_name         = aws_eks_cluster.main.name
  addon_name           = "vpc-cni"
  configuration_values = jsonencode({ enableNetworkPolicy = "true" })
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
resource "aws_launch_template" "node" {
  name_prefix = "${var.name}-node-"

  # IMDSv2 obligatoire et un seul saut réseau : un pod ne peut pas lire les
  # identifiants IAM de son nœud.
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
