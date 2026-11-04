# backend.tf
terraform {
  backend "s3" {
    # ==================== BACKEND CONFIGURATION ====================
    bucket  = "my-terraform-states-398996574639-ap-southeast-4" # ← From your bootstrap output
    key     = "stockholm/terraform.tfstate"                           # ← CHANGE THIS PER PROJECT
    region  = "ap-southeast-4"
    encrypt = true

    # Optional but recommended:
    role_arn = null # Use if you set up cross-role assumption later
    # session_name   = "TerraformSession"
  }
}
