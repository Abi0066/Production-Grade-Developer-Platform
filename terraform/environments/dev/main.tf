# Environnement dev : un VPC multi-AZ et, si enable_eks = true, un cluster EKS.
#
# Les outputs sont déclarés dans outputs.tf (et seulement là : Terraform
# refuse deux blocs `output` du même nom dans un module).

terraform {
  # 1.7 : mock_provider, pour tests/plan.tftest.hcl.
  required_version = ">= 1.7.0"

  # `domain = "vpc"` sur aws_eip n'existe qu'à partir du provider AWS 5.0.
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = ">= 5.0, < 7.0"
    }
  }
}

provider "aws" {
  region = var.aws_region

  # Tags appliqués à TOUTES les ressources : on retrouve d'un coup d'œil ce
  # qui appartient au projet dans la console AWS (et dans la facture).
  default_tags {
    tags = {
      Project     = "production-grade-developer-platform"
      Environment = var.environment
      ManagedBy   = "terraform"
    }
  }
}

module "vpc" {
  source      = "../../modules/vpc"
  vpc_cidr    = var.vpc_cidr
  environment = var.environment
  az_count    = var.az_count
}

# Désactivé par défaut : le plan de contrôle et les nœuds sont facturés à
# l'heure, même sans trafic. Aucun `apply` sans accord explicite (CLAUDE.md).
module "eks" {
  source = "../../modules/eks"
  count  = var.enable_eks ? 1 : 0

  name                = "${var.environment}-platform"
  private_subnet_ids  = module.vpc.private_subnet_ids
  kubernetes_version  = var.eks_kubernetes_version
  public_access_cidrs = var.eks_public_access_cidrs
}
