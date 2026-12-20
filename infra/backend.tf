terraform {
  backend "s3" {
    bucket = "cloudcosting-prod-iac-state-615452419162-ap-southeast-2-an"
    key    = "eks-terraform/terraform.tfstate"
    region = "ap-southeast-2"
  }
}
