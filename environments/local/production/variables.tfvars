# Production values: distinct IPs and labels from development/staging.
ssh_pub_key  = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOQIgh+H2AXLQyqOm5uVT0r0FhT9iAnF6k9d7UjrxUh5 AstroLumina Admin"
ssh_password = "ubuntu"

# VM sizing: CP = 4GB RAM / 2 vCPU, Workers = 3GB RAM / 2 vCPU
cp_vcpu      = 2
cp_memory_mb = 4096
cp_disk_gb   = 30

worker_vcpu      = 2
worker_memory_mb = 3072
worker_disk_gb   = 30

# Labeling: stamped on every VM at /etc/astrolumina-environment.
environment   = "local-production"
tailscale_dns = "tarpan-mimosa.ts.net"

# ============================================================
# Network configuration (static IPs via cloud-init)
# Local Production: 192.168.200.230/231/232
# ============================================================
lan_prefix  = 24
lan_gateway = "192.168.200.1"
nameservers = "1.1.1.1,8.8.8.8"

ip_cp = "192.168.200.230"
ip_w1 = "192.168.200.231"
ip_w2 = "192.168.200.232"

# Ubuntu version for base image (24.04 or 26.04)
ubuntu_version = "24.04"