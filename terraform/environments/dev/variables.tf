variable "aws_region" {
  description = "Région AWS de l'environnement dev"
  type        = string
  default     = "us-west-2"
}

variable "vpc_cidr" {
  description = "Plage CIDR du VPC pour l'environnement dev"
  type        = string
  default     = "10.0.0.0/16"
}

variable "environment" {
  description = "Nom de l'environnement"
  type        = string
  default     = "dev"
}

variable "az_count" {
  description = "Nombre de zones de disponibilité (une NAT Gateway par AZ, ~32 $/mois chacune)"
  type        = number
  default     = 2
}

variable "enable_eks" {
  description = "Créer aussi un cluster EKS dans le VPC. Facturé à l'heure : false par défaut"
  type        = bool
  default     = false
}

variable "eks_kubernetes_version" {
  description = "Version mineure de Kubernetes pour EKS. null : la version par défaut d'AWS"
  type        = string
  default     = null
}

variable "eks_public_access_cidrs" {
  description = "Adresses autorisées à joindre l'API d'EKS depuis Internet (ex. [\"203.0.113.10/32\"]). Vide : API privée"
  type        = list(string)
  default     = []

  validation {
    condition     = alltrue([for c in var.eks_public_access_cidrs : can(cidrnetmask(c)) && try(tonumber(split("/", c)[1]) >= 24, false)])
    error_message = "Chaque entrée doit être un CIDR IPv4 de /24 à /32 : une plage plus large ouvrirait trop l'API."
  }
}
