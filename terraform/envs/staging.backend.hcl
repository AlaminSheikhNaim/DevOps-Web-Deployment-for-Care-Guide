# Create the bucket once (see README), then: terraform init -backend-config=envs/staging.backend.hcl
bucket       = "REPLACE-ME-tfstate"
key          = "devops-task/staging/terraform.tfstate"
region       = "us-east-1"
encrypt      = true
use_lockfile = true # S3-native locking, no DynamoDB table needed
