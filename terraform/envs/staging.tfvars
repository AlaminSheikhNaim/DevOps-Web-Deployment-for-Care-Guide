environment        = "staging"
instance_type      = "t3.micro"
log_retention_days = 7
github_repo        = "OWNER/REPO"
# First environment applied in the account creates the OIDC provider:
create_github_oidc_provider = true
