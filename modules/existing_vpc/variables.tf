variable "vpc_id" {
  description = "The client's VPC"
  type        = string
}

variable "private_subnet_ids" {
  description = "Private subnets for EKS nodes, RDS and EFS, one per AZ"
  type        = list(string)
}

variable "public_subnet_ids" {
  description = "Public subnets for the internet-facing ALBs, in the same AZs as the private ones"
  type        = list(string)
}

variable "node_instance" {
  description = "Worker node instance type, for the address estimate"
  type        = string
}

variable "max_nodes" {
  description = "The node group's maximum size, for the address estimate"
  type        = number
}

variable "multi_az" {
  description = "Whether RDS is Multi-AZ (one more address), for the address estimate"
  type        = bool
}
