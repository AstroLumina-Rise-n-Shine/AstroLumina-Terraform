# Remote (Proxmox) — development sizing.
# Note: state lives in the shared Floci bucket (key remote/development/...)
# so apply here runs against the Proxmox host API, not against libvirt.

ssh_pub_key  = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOQIgh+H2AXLQyqOm5uVT0r0FhT9iAnF6k9d7UjrxUh5 AstroLumina Admin"
ssh_password = "ubuntu"

# VM sizing: CP = 4GB RAM / 2 vCPU, Workers = 3GB RAM / 2 vCPU
cp_vcpu      = 2
cp_memory_mb = 3072
cp_disk_gb   = 30

worker_vcpu      = 2
worker_memory_mb = 3072
worker_disk_gb   = 30

environment   = "remote-development"
tailscale_dns = "tarpan-mimosa.ts.net"

# Ubuntu version for base image / template (24.04 or 26.04)
ubuntu_version = "24.04"

# ============================================================
# Network configuration (static IPs via cloud-init)
# Development: 192.168.100.210/211/212
# ============================================================
lan_prefix  = 24
lan_gateway = "192.168.100.1"
nameservers = "1.1.1.1,8.8.8.8"

ip_cp = "192.168.100.210"
ip_w1 = "192.168.100.211"
ip_w2 = "192.168.100.212"

# -------------------------------------------------------
# Proxmox host pointers (match your lab)
# -------------------------------------------------------
pm_api_url        = "https://192.168.100.200:8006/"
pm_node           = "danel"
pm_storage        = "local"
pm_network_bridge = "vmbr0"
pm_ssh_user       = "root"
pm_password       = "" # set via PM_PASSWORD env var in tf.sh or fill in here
pm_template       = "ubuntu-24.04-cloudinit-template"