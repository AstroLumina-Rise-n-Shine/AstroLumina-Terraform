# RKE2 cluster on Proxmox (QM) — remote development backend & provider configuration.
# Only the `key` differs across environments (dev/staging/prod).

terraform {
  required_version = ">= 1.0"

  required_providers {
    proxmox = {
      source = "telmate/proxmox"
      # Pinned: 2.9.12+ require VM.Monitor, removed in Proxmox VE 9.
      version = "= 2.9.11"
    }
  }

  backend "s3" {
    bucket       = "astrolumina-terraform-state"
    key          = "remote/production/terraform.tfstate"
    region       = "us-east-1"
    use_lockfile = true

    endpoints = {
      s3       = "http://192.168.100.50:4566"
      dynamodb = "http://192.168.100.50:4566"
    }
    access_key                  = "test"
    secret_key                  = "test"
    skip_credentials_validation = true
    skip_metadata_api_check     = true
    skip_region_validation      = true
    skip_requesting_account_id  = true
    use_path_style              = true
  }
}

provider "proxmox" {
  # Credentials come from environment variables at runtime, not hardcoded:
  #   PM_API_URL       -> e.g. https://192.168.100.200:8006/
  #   PM_USER          -> root@pam
  #   PM_PASSWD        -> PVE account password
  #   PM_OTP           -> OTP token (optional, for 2FA)
  #
  # tf.sh sets them automatically when invoking terraform for remote.
  # telmate/proxmox 2.x expects the full API base (…/api2/json), not just
  # the host root. Accept the user-friendly form from tfvars/env and normalize.
  pm_api_url      = "${trimsuffix(var.pm_api_url, "/")}/api2/json"
  pm_tls_insecure = true
  # Maximum timeout for long-running operations (VM creation + cloud-init).
  pm_timeout = 600
}