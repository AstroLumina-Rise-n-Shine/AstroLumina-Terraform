# AstroLumina-Terraform

Terraform environment roots for the AstroLumina RKE2 cluster on KVM/QEMU. The complete setup, environment, and operations documentation lives in the [project Wiki](https://github.com/AstroLumina-Rise-n-Shine/AstroLumina-Terraform/wiki).

- [Environments](https://github.com/AstroLumina-Rise-n-Shine/AstroLumina-Terraform/wiki/Environments)
- [Operations](https://github.com/AstroLumina-Rise-n-Shine/AstroLumina-Terraform/wiki/Operations)
- [Terragrunt overview](https://github.com/AstroLumina-Rise-n-Shine/AstroLumina-Terraform/wiki/Terragrunt)

## `tf.sh` — one-command pre-apply setup

`./tf.sh [local|remote] [development|staging|production] <command>` drives every
environment (run it with no args for the full command list). Before running
`apply`, use `prerequisite` (alias `prereq`) to idempotently prepare everything:

```bash
# local: packages + libvirt network 'local' + base image(s)
./tf.sh local development prerequisite
./tf.sh local development prerequisite --all-versions   # 24.04 + 26.04

# remote: PVE preflight + ISO download/upload + cloud-init template(s)
./tf.sh remote development prerequisite
./tf.sh remote development prerequisite --all-versions
```

Notes:

- Static IPs are pinned per VM in Terraform (`ipv4_address` + `ipv4_gateway`
  via cloud-init, values in `variables.tfvars` as `ip_cp`/`ip_w1`/`ip_w2`);
  there are **no** MAC→IP DHCP reservations — the libvirt DHCP pool only serves
  leftovers from `.213` upwards.
- Proxmox cloud-init templates are version-specific so both versions coexist on
  one node: `ubuntu-24.04-cloudinit-template` → VMID 9000 (backward
  compatible), `ubuntu-26.04-cloudinit-template` → VMID 9001.
- `init` runs the same bootstrap steps as `prerequisite` (plus S3 state bucket
  + `terraform init`) and fails loudly if any step errors.
