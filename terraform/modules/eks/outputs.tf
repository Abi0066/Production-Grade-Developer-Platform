output "cluster_name" {
  description = "Nom du cluster"
  value       = aws_eks_cluster.main.name
}

output "cluster_endpoint" {
  description = "Adresse de l'API Kubernetes"
  value       = aws_eks_cluster.main.endpoint
}

output "api_is_public" {
  description = "Vrai si l'API est joignable depuis Internet (adresses de public_access_cidrs)"
  value       = aws_eks_cluster.main.vpc_config[0].endpoint_public_access
}

output "node_count" {
  description = "Nombre de nœuds demandés"
  value       = aws_eks_node_group.main.scaling_config[0].desired_size
}
