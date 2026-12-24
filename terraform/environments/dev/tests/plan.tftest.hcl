# `terraform plan` vérifié sans compte AWS (phase 8).
#
# mock_provider remplace AWS : Terraform construit le vrai plan de ce code
# (count, conditions, validations, dépendances), sans identifiants ni appel
# réseau. Il ne prouve pas ce que seul AWS sait : quotas, droits IAM, types
# d'instance disponibles dans la région.
#
#   terraform -chdir=terraform/environments/dev test

mock_provider "aws" {
  mock_data "aws_availability_zones" {
    defaults = {
      names = ["us-west-2a", "us-west-2b", "us-west-2c"]
    }
  }
}

run "default_has_no_eks" {
  command = plan

  assert {
    condition     = length(module.eks) == 0
    error_message = "EKS coûte de l'argent : il ne doit pas être créé par défaut."
  }
  assert {
    condition     = length(module.vpc.private_subnet_ids) == 2 && length(module.vpc.public_subnet_ids) == 2
    error_message = "Attendu : un sous-réseau public et un privé dans chacune des deux zones."
  }
}

run "eks_is_private_by_default" {
  command = plan
  variables {
    enable_eks = true
  }

  assert {
    condition     = length(module.eks) == 1 && module.eks[0].api_is_public == false
    error_message = "L'API d'EKS doit être privée tant qu'aucune adresse n'est autorisée."
  }
  assert {
    condition     = module.eks[0].node_count >= 2
    error_message = "Il faut deux nœuds pour en vider un sans coupure."
  }
}

run "eks_public_for_named_addresses" {
  command = plan
  variables {
    enable_eks              = true
    eks_public_access_cidrs = ["203.0.113.10/32"]
  }

  assert {
    condition     = module.eks[0].api_is_public
    error_message = "L'API doit être joignable depuis les adresses autorisées."
  }
}

run "eks_refuses_the_whole_internet" {
  command = plan
  variables {
    enable_eks              = true
    eks_public_access_cidrs = ["0.0.0.0/0"]
  }
  expect_failures = [var.eks_public_access_cidrs]
}

# Deux moitiés d'Internet valent Internet entier.
run "eks_refuses_wide_ranges" {
  command = plan
  variables {
    enable_eks              = true
    eks_public_access_cidrs = ["0.0.0.0/1", "128.0.0.0/1"]
  }
  expect_failures = [var.eks_public_access_cidrs]
}
