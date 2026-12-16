variable "env" {
  description = "Environment name (e.g., dev, test, prod)"
  type        = string
}

variable "region" {
  description = "AWS region — used as a suffix in IAM role names to ensure uniqueness"
  type        = string
}

variable "ecr_mirror_repository_arn" {
  description = "ARN pattern of the private ECR repositories the pull-through cache creates (e.g. arn:aws:ecr:<region>:<account>:repository/<prefix>/*). Empty disables the node permissions for the mirror."
  type        = string
  default     = ""
}
