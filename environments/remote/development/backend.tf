# RKE2 cluster on Proxmox (QM) — remote development backend & provider configuration.
# Only the `key` differs across environments (dev/staging/prod).

terraform {
  required_version = ">= 1.6"

  required_providers {
    proxmox = {
      source  = "bpg/proxmox"
      version = "~> 0.125"
    }
  }

  backend "s3" {
    bucket       = "astrolumina-terraform-state"
    key          = "remote/development/terraform.tfstate"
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
  # The API token is supplied by tf.sh via PROXMOX_VE_API_TOKEN.
  # Endpoint and SSH credentials come from the environment tfvars.
  #
  # SSH is only used to upload cloud-init snippets to the node.
  endpoint = var.pm_api_url
  insecure = true

  ssh {
    agent    = true
    username = var.pm_ssh_user
    password = var.pm_password
  }
}
