variable "name" {
  description = "Nom du cluster EKS"
  type        = string
}

variable "private_subnet_ids" {
  description = "Sous-réseaux privés du cluster et de ses nœuds (au moins deux zones)"
  type        = list(string)
}

variable "kubernetes_version" {
  description = "Version mineure de Kubernetes (ex. \"1.35\"). null : la version par défaut d'EKS à la création"
  type        = string
  default     = null
}

variable "public_access_cidrs" {
  description = "Adresses autorisées à joindre l'API depuis Internet. Vide : API privée seulement"
  type        = list(string)
  default     = []

  validation {
    condition     = alltrue([for c in var.public_access_cidrs : can(cidrnetmask(c)) && try(tonumber(split("/", c)[1]) >= 24, false)])
    error_message = "Chaque entrée doit être un CIDR IPv4 de /24 à /32 : une plage plus large ouvrirait trop l'API."
  }
}

variable "node_instance_types" {
  description = "Types d'instance des nœuds"
  type        = list(string)
  default     = ["t3.large"]
}

variable "node_count" {
  description = "Nombre de nœuds. Au moins 2, pour qu'un drain laisse un nœud en service (phase 7)"
  type        = number
  default     = 2

  validation {
    condition     = var.node_count >= 2
    error_message = "node_count doit valoir au moins 2."
  }
}

variable "node_disk_size" {
  description = "Taille du disque des nœuds, en Gio"
  type        = number
  default     = 50
}
