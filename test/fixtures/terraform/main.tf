terraform {
  required_version = ">= 1.6"
}

variable "name" {
  description = "Name to greet."
  type        = string
  default     = "ci-steps"
}

resource "terraform_data" "greeting" {
  input = "hello ${var.name}"
}

output "greeting" {
  description = "The greeting."
  value       = terraform_data.greeting.output
}
