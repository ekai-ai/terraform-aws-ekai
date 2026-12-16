variable "namespace" {
  description = "Kubernetes namespace for Neo4j."
  type        = string
  default     = "neo4j"
}

variable "chart_version" {
  description = "Neo4j Helm chart version."
  type        = string
  default     = "5.26.0"
}

variable "neo4j_password" {
  description = "Password for the neo4j user. Empty generates a random one."
  type        = string
  default     = ""
  sensitive   = true
}

variable "storage_size" {
  description = "PVC size for Neo4j's data volume."
  type        = string
  default     = "20Gi"
}

variable "storage_class" {
  description = "StorageClass for the Neo4j PVC (provisioned by the EBS CSI driver addon in the cluster submodule)."
  type        = string
  default     = "gp3"
}

variable "memory_request" {
  description = "Memory request for the Neo4j pod."
  type        = string
  default     = "2Gi"
}

variable "memory_limit" {
  description = "Memory limit for the Neo4j pod."
  type        = string
  default     = "4Gi"
}

variable "cpu_request" {
  description = "CPU request for the Neo4j pod."
  type        = string
  default     = "500m"
}

variable "cpu_limit" {
  description = "CPU limit for the Neo4j pod."
  type        = string
  default     = "2"
}
