# Exemple : le même environnement avec un cluster EKS. Payant dès l'apply.
#
#   terraform plan -var-file=example.tfvars
#
# scripts/validate.sh s'en sert aussi pour le scan Trivy : EKS désactivé, le
# module n'a aucune ressource et le scan réussirait sans rien regarder.
enable_eks = true
