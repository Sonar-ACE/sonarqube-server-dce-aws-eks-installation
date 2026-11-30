module "vpc" {
  source  = "terraform-aws-modules/vpc/aws"
  version = "5.21.0"

  name = var.cluster_name
  cidr = var.vpc_cidr
  azs  = var.availability_zones

  private_subnets  = length(var.private_subnets) > 0 ? var.private_subnets : [for i in range(3) : cidrsubnet(var.vpc_cidr, 8, i)]
  public_subnets   = length(var.public_subnets) > 0 ? var.public_subnets : [for i in range(3) : cidrsubnet(var.vpc_cidr, 8, i + 100)]
  database_subnets = [for i in range(3) : cidrsubnet(var.vpc_cidr, 8, i + 200)]

  enable_dns_hostnames                   = true
  enable_dns_support                     = true
  enable_nat_gateway                     = true
  single_nat_gateway                     = false
  one_nat_gateway_per_az                 = true
  create_database_subnet_group           = true
  create_database_nat_gateway_route      = false
  create_database_internet_gateway_route = false

  public_subnet_tags = {
    "kubernetes.io/role/elb" = "1"
  }
  private_subnet_tags = {
    "kubernetes.io/role/internal-elb" = "1"
  }
  tags = local.tags
}

resource "aws_vpc_endpoint" "s3" {
  vpc_id            = module.vpc.vpc_id
  service_name      = "com.amazonaws.${var.aws_region}.s3"
  vpc_endpoint_type = "Gateway"
  route_table_ids   = module.vpc.private_route_table_ids
}
