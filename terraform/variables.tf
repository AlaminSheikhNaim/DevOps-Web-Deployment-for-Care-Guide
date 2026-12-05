variable "project" {
  type    = string
  default = "devops-task"
}

variable "environment" {
  description = "staging or production"
  type        = string
  validation {
    condition     = contains(["staging", "production"], var.environment)
    error_message = "environment must be 'staging' or 'production'."
  }
}

variable "region" {
  type    = string
  default = "us-east-1"
}

variable "instance_type" {
  type    = string
  default = "t3.micro" # Free Tier eligible
}

variable "root_volume_gb" {
  type    = number
  default = 20
}

variable "http_allowed_cidrs" {
  description = "CIDRs allowed to reach the app on port 80. Narrow this for staging."
  type        = list(string)
  default     = ["0.0.0.0/0"]
}

variable "log_retention_days" {
  type    = number
  default = 14
}

variable "initial_image" {
  description = "Image started by user data before the first pipeline deploy."
  type        = string
  default     = "ghcr.io/alaminsheikhnaim/devops-web-deployment-for-care-guide:latest"
}

variable "github_repo" {
  description = "owner/repo allowed to assume the deploy role through OIDC"
  type        = string
}

variable "create_github_oidc_provider" {
  description = "The GitHub OIDC provider is one per AWS account: true only in the first environment you apply."
  type        = bool
  default     = false
}
