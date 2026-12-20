locals {
  env = "Production"
  region = "ap-southeast-2"
  zone1 = "ap-southeast-2a"
  zone2 = "ap-southeast-2b"
  zone3 = "ap-southeast-2c"
  vpc_cidr_block = "12.0.0.0/16"
  private_subnet_cidr_1 = "12.0.0.0/19"
  private_subnet_cidr_2 = "12.0.32.0/19"
  private_subnet_cidr_3 = "12.0.64.0/19"
  public_subnet_cidr_1 = "12.0.96.0/19"
  public_subnet_cidr_2 = "12.0.128.0/19"
  public_subnet_cidr_3 = "12.0.160.0/19"
  eks_name = "cloudcosting-capstone"
  eks_version = "1.35"
  purchase_option = "ON_DEMAND"
  instances_type = "m7i-flex.large" 
}









#aws ec2 describe-instance-types --region ap-southeast-2 --filters Name=free-tier-eligible,Values=true --query "InstanceTypes[].InstanceType"
#aws eks update-kubeconfig --region ap-southeast-2 --name cluster-1s
#kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath="{.data.password}" | base64 -d; echo
#kubectl -n argocd port-forward svc/argocd-server 8080:80
# #kubectl create secret docker-registry regcred \
#   --docker-server=https://docker.io \
#   --docker-username=<YOUR_DOCKER_USERNAME> \
#   --docker-password=<YOUR_ACCESS_TOKEN> \
#   --docker-email=<YOUR_EMAIL> \
#   --namespace=app


# cd /mnt/c/Users/Hp/Desktop/cloudcosting-capstone
# CLUSTER=my-new-cluster RDS_INSTANCE_ID=my-new-db MANIFEST=~/k8s/api.yaml bash scripts/bootstrap-k8s-env.sh

# CLUSTER=Production-cloudcosting-capstone RDS_INSTANCE_ID=production-cloudcosting-capstone-postgres MANIFEST=~/k8s/api.yaml bash scripts/bootstrap-k8s-env.sh