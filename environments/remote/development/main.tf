# RKE2 cluster on Proxmox (QM) — remote development module calls only.
# All provider/backend config is in backend.tf
# All variable definitions are in variables.tf
# All variable values are in variables.tfvars
# All outputs are in outputs.tf

locals {
  # Template name derived from ubuntu_version (e.g., ubuntu-24.04-cloudinit-template)
  pm_template = "ubuntu-${var.ubuntu_version}-cloudinit-template"
}

# ============================================================
# Module calls – QEMU/Proxmox path via modules/qm_vm
# VM names include environment suffix (dev/stg/prd) for uniqueness
# ============================================================
module "rke2_cp_01" {
  source = "git::https://github.com/AstroLumina-Rise-n-Shine/AstroLumina-Terraform-Library.git//modules/qm_vm?ref=1.0.8"

  vm_name            = "rke2-qm-dev-cp-01"
  vcpu               = var.cp_vcpu
  memory_mb          = var.cp_memory_mb
  disk_gb            = var.cp_disk_gb
  ssh_username       = "ubuntu"
  ssh_pub_key        = var.ssh_pub_key
  ssh_password       = var.ssh_password
  tailscale_auth_key = var.tailscale_auth_key

  pm_api_url        = var.pm_api_url
  pm_node           = var.pm_node
  pm_storage        = var.pm_storage
  pm_network_bridge = var.pm_network_bridge
  pm_ssh_user       = var.pm_ssh_user
  pm_password       = var.pm_password
  pm_template       = local.pm_template

  ipv4_address = "${var.ip_cp}/${var.lan_prefix}"
  ipv4_gateway = var.lan_gateway
  nameservers  = var.nameservers

  environment = var.environment

  tags = {
    role    = "control-plane"
    cluster = "rke2"
  }
}

module "rke2_wk_01" {
  source = "git::https://github.com/AstroLumina-Rise-n-Shine/AstroLumina-Terraform-Library.git//modules/qm_vm?ref=1.0.8"

  vm_name            = "rke2-qm-dev-wk-01"
  vcpu               = var.worker_vcpu
  memory_mb          = var.worker_memory_mb
  disk_gb            = var.worker_disk_gb
  ssh_username       = "ubuntu"
  ssh_pub_key        = var.ssh_pub_key
  ssh_password       = var.ssh_password
  tailscale_auth_key = var.tailscale_auth_key

  pm_api_url        = var.pm_api_url
  pm_node           = var.pm_node
  pm_storage        = var.pm_storage
  pm_network_bridge = var.pm_network_bridge
  pm_ssh_user       = var.pm_ssh_user
  pm_password       = var.pm_password
  pm_template       = local.pm_template

  ipv4_address = "${var.ip_w1}/${var.lan_prefix}"
  ipv4_gateway = var.lan_gateway
  nameservers  = var.nameservers

  environment = var.environment

  tags = {
    role    = "worker"
    cluster = "rke2"
  }
}

module "rke2_wk_02" {
  source = "git::https://github.com/AstroLumina-Rise-n-Shine/AstroLumina-Terraform-Library.git//modules/qm_vm?ref=1.0.8"

  vm_name            = "rke2-qm-dev-wk-02"
  vcpu               = var.worker_vcpu
  memory_mb          = var.worker_memory_mb
  disk_gb            = var.worker_disk_gb
  ssh_username       = "ubuntu"
  ssh_pub_key        = var.ssh_pub_key
  ssh_password       = var.ssh_password
  tailscale_auth_key = var.tailscale_auth_key

  pm_api_url        = var.pm_api_url
  pm_node           = var.pm_node
  pm_storage        = var.pm_storage
  pm_network_bridge = var.pm_network_bridge
  pm_ssh_user       = var.pm_ssh_user
  pm_password       = var.pm_password
  pm_template       = local.pm_template

  ipv4_address = "${var.ip_w2}/${var.lan_prefix}"
  ipv4_gateway = var.lan_gateway
  nameservers  = var.nameservers

  environment = var.environment

  tags = {
    role    = "worker"
    cluster = "rke2"
  }
}