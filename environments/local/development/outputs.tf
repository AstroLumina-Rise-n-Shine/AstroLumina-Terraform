# RKE2 cluster on KVM — local development outputs.
# Same output names as the old single-root layout for backward compatibility.

output "vm_ips" {
  description = "VM IP addresses"
  value = {
    control_plane = module.rke2_cp_01.ip_address
    worker_1      = module.rke2_wk_01.ip_address
    worker_2      = module.rke2_wk_02.ip_address
  }
}

output "vm_details" {
  description = "VM details"
  value = [
    {
      name        = module.rke2_cp_01.vm_name
      vcpu        = module.rke2_cp_01.vcpu
      memory_mb   = module.rke2_cp_01.memory_mb
      disk_gb     = module.rke2_cp_01.disk_gb
      role        = "control-plane"
      environment = var.environment
    },
    {
      name        = module.rke2_wk_01.vm_name
      vcpu        = module.rke2_wk_01.vcpu
      memory_mb   = module.rke2_wk_01.memory_mb
      disk_gb     = module.rke2_wk_01.disk_gb
      role        = "worker"
      environment = var.environment
    },
    {
      name        = module.rke2_wk_02.vm_name
      vcpu        = module.rke2_wk_02.vcpu
      memory_mb   = module.rke2_wk_02.memory_mb
      disk_gb     = module.rke2_wk_02.disk_gb
      role        = "worker"
      environment = var.environment
    }
  ]
}

output "ssh_connection_info" {
  description = "How to connect over SSH"
  value = [
    "ssh ubuntu@${module.rke2_cp_01.ip_address}",
    "ssh ubuntu@${module.rke2_wk_01.ip_address}",
    "ssh ubuntu@${module.rke2_wk_02.ip_address}"
  ]
}

output "tailscale_hostnames" {
  # Stable MagicDNS names (survive VM rebuilds as long as vm_name is unchanged); null when tailscale_dns is not set
  description = "Stable Tailscale MagicDNS hostnames for SSH access"
  value = var.tailscale_dns != "" ? {
    control_plane = "${module.rke2_cp_01.vm_name}.${var.tailscale_dns}"
    worker_1      = "${module.rke2_wk_01.vm_name}.${var.tailscale_dns}"
    worker_2      = "${module.rke2_wk_02.vm_name}.${var.tailscale_dns}"
  } : null
}
output "k8s_share_path" {
  # Guard evaluated at plan/apply time: the 9p source directory must exist when
  # sharing is enabled, otherwise QEMU fails to start the domain with an opaque
  # fsdev error after the disks are already created. Empty string = sharing off.
  description = "Host directory shared read-only into the VMs via 9p (empty = disabled)"
  value       = local.k8s_share_path

  precondition {
    condition     = local.k8s_share_path == "" || can(fileset(local.k8s_share_path, "*"))
    error_message = "k8s_share_path '${local.k8s_share_path}' is not a readable directory. Set k8s_repo_host_path in variables.tfvars (or TF_VAR_k8s_repo_host_path) to your AstroLumina-Kubernetes checkout, or set it to \"\" to disable 9p sharing."
  }
}
