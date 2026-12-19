#!/bin/bash

# ============================================================
# Terraform KVM/QEMU + Proxmox VM Helper Script
# ============================================================
# Dual-platform manager:
#   PLATFORM=local  (default) — runs against libvirt on this laptop
#   PLATFORM=remote — talks to Proxmox VE API at PM_API_URL
#
# Each environment has its own Terraform root under environments/<platform>/<env>.
# A leading argument matching an environment name selects it; explicit TF_ENV /
# TF_PLATFORM picks silently (automation/CI). Interactive terminal falls back
# to prompts.
#
# 6 Environment combinations (platform × env):
#   local  development (dev)  — IPs 192.168.200.210/211/212, VMs rke2-lbvrt-dev-*
#   local  staging     (stg)  — IPs 192.168.200.220/221/222, VMs rke2-lbvrt-stg-*
#   local  production  (prd)  — IPs 192.168.200.230/231/232, VMs rke2-lbvrt-prd-*
#   remote development (dev)  — IPs 192.168.100.210/211/212, VMs rke2-qm-dev-*
#   remote staging     (stg)  — IPs 192.168.100.220/221/222, VMs rke2-qm-stg-*
#   remote production  (prd)  — IPs 192.168.100.230/231/232, VMs rke2-qm-prd-*
#
# Rule: one platform × one environment at a time (destroy before switching).
# ============================================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR" || exit 1

# -------------------------------------------------------
# Platform selection (local | remote)
# -------------------------------------------------------
PLATFORM="${TF_PLATFORM:-}"
if [[ "${1:-}" == "local" || "${1:-}" == "remote" ]]; then
    PLATFORM="$1"
    shift
fi
if [[ -z "$PLATFORM" ]]; then
    if [[ -t 0 ]]; then
        while true; do
            read -rp "Platform [local/remote] (default: local): " PLATFORM
            PLATFORM="${PLATFORM,,}"
            PLATFORM="${PLATFORM:-local}"
            if [[ "$PLATFORM" == "local" || "$PLATFORM" == "remote" ]]; then
                break
            fi
            echo "Unknown platform: '$PLATFORM' -- expected local or remote." >&2
            PLATFORM=""
        done
    else
        echo "No platform given and stdin is not a terminal; using default: local." >&2
        PLATFORM="local"
    fi
fi
ENVIRONMENTS_DIR="$SCRIPT_DIR/environments/$PLATFORM"
if [[ ! -d "$ENVIRONMENTS_DIR" ]]; then
    echo "ERROR: environments/$PLATFORM does not exist." >&2
    exit 1
fi

# -------------------------------------------------------
# Environment selection (development / staging / production)
# -------------------------------------------------------
ENV="${TF_ENV:-}"
if [[ "${1:-}" == "development" || "${1:-}" == "staging" || "${1:-}" == "production" ]]; then
    ENV="$1"
    shift
fi
if [[ -z "$ENV" ]]; then
    if [[ -t 0 ]]; then
        while true; do
            read -rp "Environment [development/staging/production] (default: development): " ENV
            ENV="${ENV,,}"
            ENV="${ENV:-development}"
            if [[ "$ENV" == "development" || "$ENV" == "staging" || "$ENV" == "production" ]]; then
                break
            fi
            echo "Unknown environment: '$ENV' -- expected development, staging or production." >&2
            ENV=""
        done
    else
        echo "No environment given and stdin is not a terminal; using default: development." >&2
        ENV="development"
    fi
fi
if [[ ! -d "$ENVIRONMENTS_DIR/$ENV" ]]; then
    echo "Unknown environment: '$ENV' (no $ENVIRONMENTS_DIR/$ENV directory)." >&2
    exit 1
fi
TF_DIR="$ENVIRONMENTS_DIR/$ENV"

# -------------------------------------------------------
# Ubuntu version selection (24.04 | 26.04)
# Priority: --ubuntu-version CLI arg > TF_UBUNTU_VERSION env var > tfvars file > default (24.04)
# The `prerequisite` command additionally accepts --all-versions to prepare
# 24.04 AND 26.04 in one run; all other commands operate on a single version.
# -------------------------------------------------------
# Read ubuntu_version from tfvars file if it exists (for current platform/env)
read_tfvars_ubuntu_version() {
    local tfvars_file="$TF_DIR/variables.tfvars"
    if [[ -f "$tfvars_file" ]]; then
        # Extract ubuntu_version = "X.YY" from tfvars (handles spaces, quotes)
        local val
        val=$(grep -E '^\s*ubuntu_version\s*=' "$tfvars_file" | head -1 | sed -E 's/.*=\s*"?([^"#]+)"?.*/\1/' | xargs)
        if [[ -n "$val" && ("$val" == "24.04" || "$val" == "26.04") ]]; then
            echo "$val"
            return 0
        fi
    fi
    return 1
}

TFVARS_UBUNTU_VERSION=$(read_tfvars_ubuntu_version) || TFVARS_UBUNTU_VERSION=""
UBUNTU_VERSION="${TF_UBUNTU_VERSION:-${TFVARS_UBUNTU_VERSION:-24.04}}"

# Parse --ubuntu-version / --all-versions flags early and remove them from args
ALL_VERSIONS="false"
UBUNTU_ARGS=()
i=1
while [[ $i -le $# ]]; do
    arg="${!i}"
    case "$arg" in
        --ubuntu-version=*)
            UBUNTU_VERSION="${arg#*=}"
            ;;
        --ubuntu-version)
            i=$((i+1))
            if [[ $i -le $# ]]; then
                UBUNTU_VERSION="${!i}"
            else
                echo "ERROR: --ubuntu-version requires a value" >&2
                exit 1
            fi
            ;;
        --all-versions)
            ALL_VERSIONS="true"
            ;;
        *)
            UBUNTU_ARGS+=("$arg")
            ;;
    esac
    i=$((i+1))
done

# Restore positional parameters without the --ubuntu-version flag
set -- "${UBUNTU_ARGS[@]}"

# Validate version
if [[ "$UBUNTU_VERSION" != "24.04" && "$UBUNTU_VERSION" != "26.04" ]]; then
    echo "ERROR: Unsupported Ubuntu version: '$UBUNTU_VERSION'. Supported: 24.04, 26.04" >&2
    exit 1
fi

# -------------------------------------------------------
# Per-environment tfvars = single source of truth for values.
# Terraform only auto-loads terraform.tfvars / *.auto.tfvars, so
# variables.tfvars must be passed explicitly to every command that
# evaluates variables (plan / apply / destroy).
# -------------------------------------------------------
TFVARS_FILE="$TF_DIR/variables.tfvars"
TFVARS_ARGS=()
if [[ -f "$TFVARS_FILE" ]]; then
    TFVARS_ARGS+=("-var-file=$TFVARS_FILE")
else
    echo "WARNING: $TFVARS_FILE not found — Terraform will prompt for values." >&2
fi

# The resolved Ubuntu version always wins over the tfvars value
# (priority: --ubuntu-version / TF_UBUNTU_VERSION > variables.tfvars > 24.04).
# Both root modules derive the base image / template name from var.ubuntu_version,
# so this is the only version input Terraform needs.
VERSION_VAR_ARGS=("-var=ubuntu_version=${UBUNTU_VERSION}")

# VM names (kept in sync with main.tf) — distinct per platform and environment
# local:  rke2-lbvrt-dev-cp-01 / rke2-lbvrt-dev-wk-01 / rke2-lbvrt-dev-wk-02 (dev)
# local:  rke2-lbvrt-stg-cp-01 / rke2-lbvrt-stg-wk-01 / rke2-lbvrt-stg-wk-02 (staging)
# local:  rke2-lbvrt-prd-cp-01 / rke2-lbvrt-prd-wk-01 / rke2-lbvrt-prd-wk-02 (production)
# remote: rke2-qm-dev-cp-01   / rke2-qm-dev-wk-01   / rke2-qm-dev-wk-02   (dev)
# remote: rke2-qm-stg-cp-01   / rke2-qm-stg-wk-01   / rke2-qm-stg-wk-02   (staging)
# remote: rke2-qm-prd-cp-01   / rke2-qm-prd-wk-01   / rke2-qm-prd-wk-02   (production)

# Environment short codes for VM names and inventory files
case "$ENV" in
    development) ENV_SHORT="dev" ;;
    staging)     ENV_SHORT="stg" ;;
    production)  ENV_SHORT="prd" ;;
    *)           ENV_SHORT="dev" ;;
esac

if [[ "$PLATFORM" == "local" ]]; then
    VM_CP_01="rke2-lbvrt-${ENV_SHORT}-cp-01"
    VM_WK_01="rke2-lbvrt-${ENV_SHORT}-wk-01"
    VM_WK_02="rke2-lbvrt-${ENV_SHORT}-wk-02"
else
    VM_CP_01="rke2-qm-${ENV_SHORT}-cp-01"
    VM_WK_01="rke2-qm-${ENV_SHORT}-wk-01"
    VM_WK_02="rke2-qm-${ENV_SHORT}-wk-02"
fi

# -------------------------------------------------------
# Shared credentials / constants (read from .env when present, never committed)
# -------------------------------------------------------

# Validate Tailscale variables are set (no defaults, no auto-creation)
# Idempotent: safe to call multiple times; caches success state.
ensure_tailscale_vars() {
    # Fast path: already validated this session
    if [[ "${_TS_VARS_VALIDATED:-0}" == "1" ]]; then
        return 0
    fi

    local missing=()

    # Resolve the MagicDNS suffix: TAILSCALE_DNS > TAILSCALE_SUFFIX > tfvars.
    if [[ -z "${TAILSCALE_DNS:-}" && -n "${TAILSCALE_SUFFIX:-}" ]]; then
        TAILSCALE_DNS="${TAILSCALE_SUFFIX}"
    fi
    if [[ -z "${TAILSCALE_DNS:-}" ]]; then
        TAILSCALE_DNS="$(read_tfvars_var tailscale_dns "")"
    fi

    [[ -z "${TAILSCALE_AUTH_KEY:-}" ]]    && missing+=("TAILSCALE_AUTH_KEY")
    [[ -z "${TAILSCALE_DNS:-}" ]]         && missing+=("TAILSCALE_DNS")

    if [[ ${#missing[@]} -gt 0 ]]; then
        echo "ERROR: Missing required Tailscale environment variables (no defaults):" >&2
        for v in "${missing[@]}"; do
            echo "  - $v" >&2
        done
        echo "" >&2
        echo "Set them before running, e.g.:" >&2
        echo "  export TAILSCALE_AUTH_KEY=\"...\"" >&2
        echo "  export TAILSCALE_DNS=\"...\"     # or TAILSCALE_SUFFIX; falls back to tfvars" >&2
        return 1
    fi

    # Export for Terraform (reads TF_VAR_* automatically)
    export TF_VAR_tailscale_auth_key="${TAILSCALE_AUTH_KEY}"
    export TF_VAR_tailscale_dns="${TAILSCALE_DNS}"

    _TS_VARS_VALIDATED=1
    return 0
}

SSH_USER="ubuntu"
WAIT_INTERVAL=10
WAIT_TIMEOUT_DEFAULT=600

# Per-platform LAN addressing ground truth
# For all environments: read from tfvars (with fallback to defaults matching network config)

read_tfvars_ip() {
    local tfvars_file="$TF_DIR/variables.tfvars"
    local var_name="$1"
    local default_val="$2"
    if [[ -f "$tfvars_file" ]]; then
        local val
        val=$(grep -E "^\s*${var_name}\s*=" "$tfvars_file" | head -1 | sed -E 's/.*=\s*"?([^"#]+)"?.*/\1/' | xargs)
        if [[ -n "$val" ]]; then
            echo "$val"
            return 0
        fi
    fi
    echo "$default_val"
}

# Generic tfvars reader (same parsing rules as read_tfvars_ip).
read_tfvars_var() {
    read_tfvars_ip "$1" "$2"
}

# Proxmox connection defaults: environment variables win, then tfvars.
PM_API_URL="${PM_API_URL:-$(read_tfvars_var pm_api_url "")}"
PM_NODE="${PM_NODE:-$(read_tfvars_var pm_node "")}"
PM_STORAGE="${PM_STORAGE:-$(read_tfvars_var pm_storage local)}"
PM_SSH_USER="${PM_SSH_USER:-$(read_tfvars_var pm_ssh_user root)}"
PM_NETWORK_BRIDGE="${PM_NETWORK_BRIDGE:-$(read_tfvars_var pm_network_bridge vmbr0)}"

# Host part of PM_API_URL (e.g. https://192.168.100.200:8006/ -> 192.168.100.200)
pve_ssh_host() {
    echo "${PM_SSH_HOST:-$(echo "${PM_API_URL:-}" | sed -E 's|https?://||; s|:.*$||; s|/.*$||')}"
}

# SSH to the Proxmox host: prefer existing key auth, fall back to sshpass
# when a password is available. Returns 255 when neither works.
_PVE_SSH_MODE=""
pve_ssh() {
    local host user pass
    host="$(pve_ssh_host)"
    user="${PM_SSH_USER:-root}"
    pass="${PM_PASSWORD:-${PM_PASSWD:-}}"
    if [[ -z "${_PVE_SSH_MODE}" ]]; then
        if ssh -o BatchMode=yes -o ConnectTimeout=5 -o StrictHostKeyChecking=no "${user}@${host}" true 2>/dev/null; then
            _PVE_SSH_MODE="key"
        elif [[ -n "$pass" ]] && command -v sshpass >/dev/null 2>&1; then
            _PVE_SSH_MODE="pass"
        else
            _PVE_SSH_MODE="none"
        fi
    fi
    case "$_PVE_SSH_MODE" in
        key)  ssh -o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=no "${user}@${host}" "$@" ;;
        # -e reads the password from SSHPASS so it never appears in argv/process listings.
        pass) SSHPASS="$pass" sshpass -e ssh -o ConnectTimeout=10 -o StrictHostKeyChecking=no "${user}@${host}" "$@" ;;
        *)    return 255 ;;
    esac
}

# Default IPs per platform/environment (matching the tfvars files)
# Local Dev:    192.168.200.210/211/212
# Local Staging: 192.168.200.220/221/222
# Local Prod:   192.168.200.230/231/232
# Remote Dev:   192.168.100.210/211/212
# Remote Staging: 192.168.100.220/221/222
# Remote Prod:  192.168.100.230/231/232

if [[ "$PLATFORM" == "local" ]]; then
    case "$ENV" in
        development)  DEF_CP="192.168.200.210"; DEF_W1="192.168.200.211"; DEF_W2="192.168.200.212" ;;
        staging)      DEF_CP="192.168.200.220"; DEF_W1="192.168.200.221"; DEF_W2="192.168.200.222" ;;
        production)   DEF_CP="192.168.200.230"; DEF_W1="192.168.200.231"; DEF_W2="192.168.200.232" ;;
        *)            DEF_CP="192.168.200.210"; DEF_W1="192.168.200.211"; DEF_W2="192.168.200.212" ;;
    esac
else
    case "$ENV" in
        development)  DEF_CP="192.168.100.210"; DEF_W1="192.168.100.211"; DEF_W2="192.168.100.212" ;;
        staging)      DEF_CP="192.168.100.220"; DEF_W1="192.168.100.221"; DEF_W2="192.168.100.222" ;;
        production)   DEF_CP="192.168.100.230"; DEF_W1="192.168.100.231"; DEF_W2="192.168.100.232" ;;
        *)            DEF_CP="192.168.100.210"; DEF_W1="192.168.100.211"; DEF_W2="192.168.100.212" ;;
    esac
fi

# Read from tfvars (which contain the source of truth), fallback to defaults above
VM_CP_01_IP=$(read_tfvars_ip "ip_cp" "$DEF_CP")
VM_WK_01_IP=$(read_tfvars_ip "ip_w1" "$DEF_W1")
VM_WK_02_IP=$(read_tfvars_ip "ip_w2" "$DEF_W2")

# -------------------------------------------------------
# Proxmox credentials (remote platform only)
# Set via env vars or .env file; never hard-coded.
# tf.sh maps PM_* onto the bpg/proxmox provider environment:
#   PROXMOX_VE_ENDPOINT, PROXMOX_VE_API_TOKEN, PROXMOX_VE_INSECURE
# and the SSH credentials used for cloud-init snippet uploads.
# ALL variables are REQUIRED — no defaults, no auto-creation.
# Token creation is user's responsibility in Proxmox UI.
# -------------------------------------------------------
# Idempotent: safe to call multiple times; caches success state.
ensure_pm_creds() {
    if [[ "$PLATFORM" != "remote" ]]; then
        return 0
    fi

    # Fast path: already validated this session
    if [[ "${_PM_CREDS_VALIDATED:-0}" == "1" ]]; then
        return 0
    fi

    local missing=()

    [[ -z "${PM_API_URL:-}" ]]       && missing+=("PM_API_URL")
    [[ -z "${PM_USER:-}" ]]          && missing+=("PM_USER")
    [[ -z "${PM_PASSWD:-}" ]]        && missing+=("PM_PASSWD")
    [[ -z "${PM_NODE:-}" ]]          && missing+=("PM_NODE")
    [[ -z "${PM_API_TOKEN_ID:-}" ]]  && missing+=("PM_API_TOKEN_ID")
    [[ -z "${PM_API_TOKEN_SECRET:-}" ]] && missing+=("PM_API_TOKEN_SECRET")

    if [[ ${#missing[@]} -gt 0 ]]; then
        echo "ERROR: Missing required environment variables for remote platform (no defaults):" >&2
        for v in "${missing[@]}"; do
            echo "  - $v" >&2
        done
        echo "" >&2
        echo "Set them before running, e.g.:" >&2
        echo "  export PM_API_URL=\"...\"" >&2
        echo "  export PM_USER=\"...\"" >&2
        echo "  export PM_PASSWD=\"...\"" >&2
        echo "  export PM_NODE=\"...\"" >&2
        echo "  export PM_API_TOKEN_ID=\"...\"" >&2
        echo "  export PM_API_TOKEN_SECRET=\"...\"" >&2
        echo "" >&2
        echo "Create the API token in Proxmox UI: Datacenter → Permissions → API Tokens → Add" >&2
        return 1
    fi

    # Map the API token onto the bpg/proxmox provider environment.
    export PM_API_URL
    export PM_USER
    export PM_PASSWD
    export PROXMOX_VE_API_TOKEN="${PM_API_TOKEN_ID}=${PM_API_TOKEN_SECRET}"

    # Root module variables consumed by the provider block.
    export TF_VAR_pm_ssh_user="${PM_SSH_USER:-root}"
    export TF_VAR_pm_password="${PM_PASSWD}"

    _PM_CREDS_VALIDATED=1
    return 0
}

# -------------------------------------------------------
# SSH agent preflight (remote/Proxmox only)
#
# The bpg/proxmox provider ignores ~/.ssh/config and key files: it
# authenticates to the PVE node through ssh-agent only. A missing agent fails
# mid-apply (when cloud-init snippets are uploaded), so verify it up front and
# start a reusable agent on a stable socket when needed.
# -------------------------------------------------------
_SSH_AGENT_SOCK_NAME="astrolumina-ssh-agent.sock"

_ssh_agent_add_local_keys() {
    local added=0 key
    for key in "${PM_SSH_KEY:-}" "$HOME/.ssh/id_ed25519" "$HOME/.ssh/id_ecdsa" "$HOME/.ssh/id_rsa"; do
        [[ -n "$key" && -f "$key" ]] || continue
        if ssh-add "$key" >/dev/null 2>&1; then
            added=1
        fi
    done
    (( added == 1 ))
}

# True only when the agent's keys authenticate to the PVE node. The provider
# ignores ~/.ssh/config and identity files, so clear them for this probe:
# -F /dev/null drops user config, IdentityFile=none drops default key files.
_ssh_agent_auths_pve() {
    ssh -F /dev/null -o IdentityFile=none -o BatchMode=yes \
        -o ConnectTimeout=5 -o StrictHostKeyChecking=accept-new \
        "${1}@${2}" true >/dev/null 2>&1
}

ensure_ssh_agent() {
    if [[ "$PLATFORM" != "remote" ]]; then
        return 0
    fi

    if [[ "${_SSH_AGENT_VALIDATED:-0}" == "1" ]]; then
        return 0
    fi

    local sock="${XDG_RUNTIME_DIR:-/tmp}/${_SSH_AGENT_SOCK_NAME}"
    local rc=2

    # Prefer the caller's agent, then the socket left by an earlier tf.sh run.
    if [[ -n "${SSH_AUTH_SOCK:-}" ]]; then
        ssh-add -l >/dev/null 2>&1
        rc=$?
    fi
    if [[ $rc -ne 0 && -S "$sock" ]]; then
        export SSH_AUTH_SOCK="$sock"
        ssh-add -l >/dev/null 2>&1
        rc=$?
    fi

    # rc 2: no reachable agent (socket unset, or stale) — start a persistent one.
    if [[ $rc -eq 2 ]]; then
        if [[ -S "$sock" ]]; then
            rm -f "$sock" # stale socket from a dead agent
        fi
        local agent_out
        if ! agent_out="$(ssh-agent -a "$sock" -s 2>&1)"; then
            echo "ERROR: could not start ssh-agent on $sock" >&2
            echo "$agent_out" >&2
            return 1
        fi
        eval "$agent_out" >/dev/null 2>&1
        export SSH_AUTH_SOCK="$sock"
        rc=1
    fi

    # rc 1: agent reachable but empty — load the standard local keys.
    if [[ $rc -eq 1 ]]; then
        if ! _ssh_agent_add_local_keys; then
            echo "ERROR: ssh-agent is running but has no identities, and no local" >&2
            echo "key was found (looked for ~/.ssh/id_ed25519, id_ecdsa, id_rsa)." >&2
            echo "Load the key authorized on the PVE node, then re-run:" >&2
            echo "  ssh-add ~/.ssh/id_ed25519" >&2
            return 1
        fi
    fi

    local pve_host pve_user
    pve_host="$(pve_ssh_host)"
    pve_user="${PM_SSH_USER:-root}"

    if ! _ssh_agent_auths_pve "$pve_user" "$pve_host"; then
        # The agent may only hold unrelated keys (desktop keyring): retry after
        # loading the standard local key files.
        _ssh_agent_add_local_keys || true
        if ! _ssh_agent_auths_pve "$pve_user" "$pve_host"; then
            echo "ERROR: no ssh-agent identity can authenticate ${pve_user}@${pve_host}." >&2
            echo "The Proxmox provider ignores ~/.ssh/config and key files; the key" >&2
            echo "must be loaded in the agent and authorized on the PVE node." >&2
            echo "  ssh-add -L                            # keys currently in the agent" >&2
            echo "  ssh-add ~/.ssh/id_ed25519             # load a local key" >&2
            echo "  ssh-copy-id ${pve_user}@${pve_host}   # authorize it on Proxmox" >&2
            return 1
        fi
    fi

    echo "ssh-agent OK — ${pve_user}@${pve_host} authenticated via agent"
    _SSH_AGENT_VALIDATED=1
    return 0
}

# Node inventory used by tailscale_start / wait_one_vm. Format:
#   name:mac:static-ip:family:id:expected-hostname
# MACs pin DHCP reservations for local/libvirt only; for remote they are ignored
# by the module but kept here so the inventory shape stays identical across paths.
# expected-hostname matches the VM name (rke2-lbvrt-* or rke2-qm-*)
NODES=(
    "${VM_CP_01}:52:54:00:a1:b2:c3:${VM_CP_01_IP}:rke2-cp:CP_01:${VM_CP_01}-${USER}-01"
    "${VM_WK_01}:52:54:00:d1:e2:f3:${VM_WK_01_IP}:rke2-wk:WK_01:${VM_WK_01}-${USER}-01"
    "${VM_WK_02}:52:54:00:aa:bb:cc:${VM_WK_02_IP}:rke2-wk:WK_02:${VM_WK_02}-${USER}-02"
)

# -------------------------------------------------------
# Package checks
# -------------------------------------------------------
check_packages() {
    echo "==> platform=$PLATFORM environment=$ENV"
    if ! command -v terraform &> /dev/null; then
        echo "Terraform not found" >&2
        return 1
    fi
    terraform -v | head -1
    if [[ "$PLATFORM" == "local" ]]; then
        local missing=()
        for pkg in qemu-system-x86 libvirt-daemon-system bridge-utils; do
            if ! dpkg -l 2>/dev/null | grep -q "^ii.*$pkg"; then
                missing+=("$pkg")
            fi
        done
        if [[ ${#missing[@]} -gt 0 ]]; then
            echo "Missing packages for local platform: ${missing[*]}"
            echo "Install with: sudo apt-get install -y ${missing[*]}" >&2
        fi
    else
        # Remote needs the Terraform proxmox provider; no extra OS packages required.
        echo "Remote (Proxmox) mode — checks provider auth at 'terraform init' time."
    fi
}

# -------------------------------------------------------
# Platform-specific bootstrap helpers
# -------------------------------------------------------
# Validate that a libvirt network XML file is well-formed (no sudo needed).
# Uses xmllint when available, otherwise falls back to python3's ElementTree.
# Prints a clear error and returns 1 when the file is missing or invalid.
validate_network_xml() {
    local net_xml="${1:-$SCRIPT_DIR/configs/local/network.xml}"
    if [[ ! -f "$net_xml" ]]; then
        echo "ERROR: network XML not found: $net_xml" >&2
        return 1
    fi
    if command -v xmllint >/dev/null 2>&1; then
        if ! xmllint --noout "$net_xml"; then
            echo "ERROR: network XML is not well-formed: $net_xml" >&2
            return 1
        fi
    else
        if ! python3 -c 'import sys, xml.etree.ElementTree as ET; ET.parse(sys.argv[1])' "$net_xml"; then
            echo "ERROR: network XML is not well-formed: $net_xml" >&2
            return 1
        fi
    fi
    return 0
}

# Idempotent: safe to call multiple times; checks existence before action.
# Fails with a non-zero status when define/start/autostart cannot complete.
ensure_network() {
    if [[ "$PLATFORM" != "local" ]]; then
        echo "network: N/A on remote (Proxmox uses vmbr0 directly)."
        return 0
    fi

    local net_xml="$SCRIPT_DIR/configs/local/network.xml"

    # Fast path: already ensured this session
    if [[ "${_NETWORK_ENSURED:-0}" == "1" ]]; then
        echo "network: already ensured earlier this session (skipped)."
        return 0
    fi

    echo "Ensuring libvirt network 'local'..."

    # Validate the XML before relying on it (catches bad MAC etc. early).
    if ! validate_network_xml "$net_xml"; then
        echo "ERROR: cannot proceed — fix the network XML first." >&2
        return 1
    fi

    # Is the network defined?
    if sudo virsh net-info local &>/dev/null; then
        echo "network: 'local' already defined (skipped define)."
    else
        echo "network: 'local' not defined — defining from $net_xml ..."
        if ! sudo virsh net-define "$net_xml"; then
            echo "ERROR: failed to define libvirt network 'local' from $net_xml." >&2
            return 1
        fi
        echo "network: 'local' defined."
    fi

    # Is the network active?
    if sudo virsh net-info local 2>/dev/null | grep -q "Active:.*yes"; then
        echo "network: 'local' already active (skipped start)."
    else
        echo "network: starting 'local' ..."
        if ! sudo virsh net-start local; then
            echo "ERROR: failed to start libvirt network 'local'." >&2
            return 1
        fi
        echo "network: 'local' started."
    fi

    # Ensure autostart (independent of how the network became active — a
    # manually started network after a reboot may not be autostart-enabled).
    if sudo virsh net-info local 2>/dev/null | grep -q "Autostart:.*yes"; then
        echo "network: 'local' autostart already enabled."
    else
        echo "network: enabling autostart for 'local' ..."
        if ! sudo virsh net-autostart local; then
            echo "ERROR: failed to enable autostart for libvirt network 'local'." >&2
            return 1
        fi
        echo "network: 'local' autostart enabled."
    fi

    _NETWORK_ENSURED=1
    return 0
}

# Idempotent: downloads base image and converts to qcow2 only if missing or
# invalid. Existence alone is not enough: a failed/truncated download leaves a
# 0-byte or corrupt file behind, and converting that produces a 0-byte qcow2
# whose VM disks fail to boot ("not a bootable disk"). Both artifacts are
# validated by content (base size / qcow2 virtual size) before being skipped.
# Uses cached success state per Ubuntu version to avoid redundant checks.
# Optional argument: Ubuntu version to prepare (default: $UBUNTU_VERSION).
init_images() {
    if [[ "$PLATFORM" != "local" ]]; then
        echo "images: N/A on remote (Proxmox manages templates/storage pools)."
        return 0
    fi

    local ubuntu_ver="${1:-$UBUNTU_VERSION}"

    # Fast path: already ensured this version this session
    local cache_key="_IMAGES_ENSURED_${ubuntu_ver//./_}"
    if [[ "${!cache_key:-0}" == "1" ]]; then
        echo "images: ubuntu ${ubuntu_ver} already prepared this session (skipped)."
        return 0
    fi

    local libvirt_img_path="/var/lib/libvirt/images"
    local base_image="${libvirt_img_path}/ubuntu-${ubuntu_ver}-server-cloudimg-amd64.img"
    local base_image_url="https://cloud-images.ubuntu.com/releases/${ubuntu_ver}/release/ubuntu-${ubuntu_ver}-server-cloudimg-amd64.img"
    local qcow2_image="${libvirt_img_path}/ubuntu-${ubuntu_ver}.qcow2"

    # Ensure directory exists with correct permissions
    if [[ ! -d "$libvirt_img_path" ]]; then
        echo "Creating libvirt images directory..."
        sudo mkdir -p "$libvirt_img_path"
        sudo chown libvirt-qemu:kvm "$libvirt_img_path"
    fi

    # A real Ubuntu cloud image is hundreds of MB; anything smaller is a
    # failed/truncated download and must be fetched again.
    local min_base_bytes=$((100 * 1024 * 1024))

    # Download base image if missing or invalid.
    local base_ok=false
    if [[ -f "$base_image" ]]; then
        local base_size
        base_size=$(sudo stat -c '%s' "$base_image" 2>/dev/null || echo 0)
        if (( base_size >= min_base_bytes )); then
            base_ok=true
        else
            echo "Base image is invalid (${base_size} bytes, expected >= ${min_base_bytes}) — re-downloading."
        fi
    fi

    if [[ "$base_ok" != "true" ]]; then
        echo "Downloading Ubuntu ${ubuntu_ver} to $base_image ..."
        sudo rm -f "$base_image"
        sudo wget -O "$base_image" "$base_image_url" || {
            echo "ERROR: Failed to download Ubuntu ${ubuntu_ver}" >&2
            return 1
        }
        local downloaded_size
        downloaded_size=$(sudo stat -c '%s' "$base_image" 2>/dev/null || echo 0)
        if (( downloaded_size < min_base_bytes )); then
            echo "ERROR: Downloaded base image is too small (${downloaded_size} bytes) — download failed." >&2
            return 1
        fi
        sudo chmod 644 "$base_image"
        sudo chown libvirt-qemu:kvm "$base_image"
        echo "...Download complete ($(( downloaded_size / 1024 / 1024 )) MB)"
    else
        echo "Base image already exists and is valid: $base_image (skipped download)"
    fi

    # Convert to qcow2 if missing or invalid (virtual size must be > 0).
    local qcow2_ok=false
    if [[ -f "$qcow2_image" ]]; then
        local qcow2_virtual_size
        qcow2_virtual_size=$(sudo qemu-img info --output=json "$qcow2_image" 2>/dev/null \
            | python3 -c 'import json,sys; print(json.load(sys.stdin).get("virtual-size", 0))' 2>/dev/null \
            || echo 0)
        if (( ${qcow2_virtual_size:-0} > 0 )); then
            qcow2_ok=true
        else
            echo "QCOW2 image is invalid (virtual size ${qcow2_virtual_size:-0} bytes) — re-converting."
        fi
    fi

    if [[ "$qcow2_ok" != "true" ]]; then
        echo "Converting IMG to QCOW2: $qcow2_image ..."
        sudo rm -f "$qcow2_image"
        sudo qemu-img convert -O qcow2 "$base_image" "$qcow2_image" || {
            echo "ERROR: Failed to convert image" >&2
            return 1
        }
        local converted_size
        converted_size=$(sudo qemu-img info --output=json "$qcow2_image" 2>/dev/null \
            | python3 -c 'import json,sys; print(json.load(sys.stdin).get("virtual-size", 0))' 2>/dev/null \
            || echo 0)
        if (( ${converted_size:-0} <= 0 )); then
            echo "ERROR: Converted qcow2 image is invalid (virtual size 0)." >&2
            return 1
        fi
        sudo chmod 644 "$qcow2_image"
        sudo chown libvirt-qemu:kvm "$qcow2_image"
        echo "...Done (virtual size $(( converted_size / 1024 / 1024 / 1024 )) GB)"
    else
        echo "QCOW2 image already exists and is valid: $qcow2_image (skipped convert)"
    fi

    # Mark as done for this version
    declare -g "$cache_key=1"
    return 0
}

recreate_network() {
    if [[ "$PLATFORM" != "local" ]]; then
        echo "recreate-network: not applicable on remote (Proxmox bridges are managed externally)." >&2
        return 1
    fi

    local net_xml="$SCRIPT_DIR/configs/local/network.xml"

    echo "Recreating libvirt network 'local' ..."

    # Validate the XML before relying on it.
    if ! validate_network_xml "$net_xml"; then
        echo "ERROR: aborting recreate — fix the network XML first." >&2
        return 1
    fi

    # Best-effort teardown: a missing network is not an error here.
    sudo virsh net-destroy local 2>/dev/null || true
    sudo virsh net-undefine local 2>/dev/null || true

    # From here on, every step must succeed.
    if ! sudo virsh net-define "$net_xml"; then
        echo "ERROR: 'virsh net-define' failed — network NOT recreated (fix and re-run)." >&2
        return 1
    fi
    echo "network: 'local' defined."

    # A freshly defined network is inactive; guard anyway in case it is
    # already active (e.g. autostart raced us between undefine and define).
    if sudo virsh net-info local 2>/dev/null | grep -q "Active:.*yes"; then
        echo "network: 'local' already active after define (skipped start)."
    else
        if ! sudo virsh net-start local; then
            echo "ERROR: 'virsh net-start' failed — network defined but NOT active." >&2
            return 1
        fi
        echo "network: 'local' started."
    fi

    if ! sudo virsh net-autostart local; then
        echo "ERROR: 'virsh net-autostart' failed — network active but autostart NOT set." >&2
        return 1
    fi
    echo "network: 'local' autostart enabled."

    echo "Network recreated (defined, active, autostart)."
}

start_vms() {
    if [[ "$PLATFORM" != "local" ]]; then
        echo "start: not applicable on remote — use 'pmctl start <vmid>' on the Proxmox node." >&2
        return 1
    fi
    echo "Starting VMs..."
    for vm in "$VM_CP_01" "$VM_WK_01" "$VM_WK_02"; do
        sudo virsh start "$vm"
    done
    echo "VMs started"
}

stop_vms() {
    if [[ "$PLATFORM" != "local" ]]; then
        echo "stop: not applicable on remote — use 'qm shutdown <vmid>' on the Proxmox node." >&2
        return 1
    fi
    echo "Stopping VMs (graceful shutdown)..."
    for vm in "$VM_CP_01" "$VM_WK_01" "$VM_WK_02"; do
        sudo virsh shutdown "$vm"
    done
    for vm in "$VM_CP_01" "$VM_WK_01" "$VM_WK_02"; do
        echo "Waiting for $vm to shutdown..."
        for _ in {1..60}; do
            if ! sudo virsh list | grep -q "$vm"; then
                echo "$vm stopped"
                break
            fi
            sleep 1
        done
    done
}

force_stop_vms() {
    if [[ "$PLATFORM" != "local" ]]; then
        echo "force-stop: not applicable on remote — use 'qm destroy <vmid>' on the Proxmox node." >&2
        return 1
    fi
    echo "Force stopping VMs..."
    for vm in "$VM_CP_01" "$VM_WK_01" "$VM_WK_02"; do
        sudo virsh destroy "$vm"
    done
    echo "VMs destroyed"
}

get_ips() {
    if [[ "$PLATFORM" != "local" ]]; then
        echo "ips: on remote, run 'terraform -chdir=$TF_DIR output vm_ips' instead."
        return 0
    fi
    echo "Static IPs (Terraform-pinned, ${ENV}):"
    echo "  cp-01: ${VM_CP_01_IP}"
    echo "  wk-01: ${VM_WK_01_IP}"
    echo "  wk-02: ${VM_WK_02_IP}"
    echo ""
    echo "DHCP leases (network 'local', leftovers only):"
    if ! sudo virsh net-dhcp-leases local 2>/dev/null; then
        echo "  (no leases — expected: guests use their static cloud-init IPs)"
    fi
    echo ""
    echo "VM status:"
    sudo virsh list --all
}

# -------------------------------------------------------
# SSH helper
# -------------------------------------------------------
ssh_vm() {
    local ip="$1"
    shift
    ssh -o BatchMode=yes -o ConnectTimeout=5 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR "${SSH_USER}@${ip}" "$@"
}

wait_ssh() {
    local name="$1" ip="$2" deadline="$3" now
    echo "==> ${name} (${ip}): waiting for SSH..."
    while true; do
        now=$(date +%s)
        if (( now >= deadline )); then
            echo "TIMEOUT: ${name}: SSH never came up."
            return 1
        fi
        if ssh_vm "$ip" "true" 2>/dev/null; then
            echo "OK: ${name} SSH reachable"
            return 0
        fi
        echo "    ... SSH unavailable, retrying in ${WAIT_INTERVAL}s"
        sleep "$WAIT_INTERVAL"
    done
}

# Wait for a single VM: cloud-init done + apt upgrade + tailscale up. Returns 0 on success.
wait_one_vm() {
    local name="$1" ip="$2" deadline="$3" ci ts_ip now apt_status
    echo "==> ${name} (${ip}): waiting for cloud-init (incl. apt upgrade) + tailscale..."
    while true; do
        now=$(date +%s)
        if (( now >= deadline )); then
            echo "TIMEOUT: ${name} did not become ready in time."
            return 1
        fi
        if ! ssh_vm "$ip" "true" 2>/dev/null; then
            echo "    ... SSH unavailable, retrying in ${WAIT_INTERVAL}s"
            sleep "${WAIT_INTERVAL}"
            continue
        fi
        ci=$(ssh_vm "$ip" "cloud-init status 2>/dev/null" || true)
        if ! echo "$ci" | grep -q ": done"; then
            echo "    ... cloud-init: ${ci:-unknown}"
            sleep "${WAIT_INTERVAL}"
            continue
        fi
        # cloud-init done - verify apt upgrade completed (no pending upgrades)
        apt_status=$(ssh_vm "$ip" "apt list --upgradable 2>/dev/null | grep -c ^" || true)
        if [[ "${apt_status:-0}" -gt 1 ]]; then
            echo "    ... cloud-init done but apt upgrades still pending, waiting..."
            sleep "${WAIT_INTERVAL}"
            continue
        fi
        # Verify tailscale is up and authenticated
        ts_ip=$(ssh_vm "$ip" "tailscale ip -4 2>/dev/null" | head -1 || true)
        if echo "$ts_ip" | grep -qE "^100\."; then
            # Verify tailscale status command succeeds (means fully authenticated and up)
            if ssh_vm "$ip" "tailscale status 2>/dev/null | grep -q '100\.'"; then
                echo "OK: ${name} cloud-init done (apt upgraded), tailscale ${ts_ip} (status: active)"
                return 0
            fi
            echo "    ... tailscale IP ${ts_ip} but status not fully active, waiting..."
            sleep "${WAIT_INTERVAL}"
            continue
        fi
        echo "    ... cloud-init done, apt upgraded, tailscale not up yet"
        sleep "${WAIT_INTERVAL}"
    done
}




# Wait for all VMs. Usage: wait_all_vms [timeout_seconds]
wait_all_vms() {
    local timeout="${1:-$WAIT_TIMEOUT_DEFAULT}"
    local deadline failed=0
    deadline=$(( $(date +%s) + timeout ))
    echo "Waiting for cloud-init + tailscale on all VMs (timeout ${timeout}s)..."
    wait_one_vm "$VM_CP_01" "$VM_CP_01_IP" "$deadline" || failed=1
    wait_one_vm "$VM_WK_01" "$VM_WK_01_IP" "$deadline" || failed=1
    wait_one_vm "$VM_WK_02" "$VM_WK_02_IP" "$deadline" || failed=1
    if (( failed != 0 )); then
        echo "DONE with errors: one or more VMs are not ready. Check with: $0 ips"
        return 1
    fi
    echo "All VMs are ready (cloud-init done + tailscale up)."
}

# Bring Tailscale up on all nodes after a plain start. See original comment block
# in tf.sh (lines 231-362) for the full rationale — identity verification happens
# twice (hostname exact-match + pairwise distinctness) before any state change.
tailscale_start() {
    ensure_tailscale_vars || return 1

    local timeout="${1:-$WAIT_TIMEOUT_DEFAULT}"
    local deadline failed=0
    deadline=$(( $(date +%s) + timeout ))
    local names=() ips=() families=() ids=() expected=() hostnames=("" "" "")
    local spec rest
    for spec in "${NODES[@]}"; do
        expected+=("${spec##*:}")
        rest="${spec%:*}"
        ids+=("${rest##*:}")
        rest="${rest%:*}"
        families+=("${rest##*:}")
        rest="${rest%:*}"
        ips+=("${rest##*:}")
        rest="${rest%:*}"
        names+=("${rest%%:*}")
    done
    local i j name ip remote_name ts_ip

    echo "Bringing Tailscale up on all VMs (timeout ${timeout}s)..."
    for i in 0 1 2; do
        name="${names[$i]}"
        ip="${ips[$i]}"
        id="${ids[$i]}"
        wait_ssh "${id}" "$ip" "$deadline" || { failed=1; continue; }
        remote_name=$(ssh_vm "$ip" "hostname" 2>/dev/null | tr -d '\r\n ' || true)
        if [[ -z "$remote_name" ]]; then
            echo "FAILED: ${id} (${ip}): SSH answers but hostname is unreadable."
            failed=1
            continue
        fi
        echo "OK: ${id} (${ip}): reached host '${remote_name}'"
        if [[ "$remote_name" != "${expected[$i]}" ]]; then
            echo "FAILED: ${id} (${ip}): host '${remote_name}' is not '${expected[$i]}' -- wrong box, swapped IP or renamed host, refusing to touch it."
            failed=1
            continue
        fi
        hostnames[$i]="$remote_name"
    done
    for i in 0 1 2; do
        for j in 0 1 2; do
            if (( j > i )) && [[ -n "${hostnames[$i]}" && "${hostnames[$i]}" == "${hostnames[$j]}" ]]; then
                echo "FAILED: ${ids[$i]} (${ips[$i]}) and ${ids[$j]} (${ips[$j]}) both reach '${hostnames[$i]}' -- duplicate IP or stale DHCP lease. Refusing to touch either."
                failed=1
                hostnames[$i]=""
                hostnames[$j]=""
            fi
        done
    done
    for i in 0 1 2; do
        [[ -n "${hostnames[$i]}" ]] || continue
        name="${names[$i]}"
        id="${ids[$i]}"
        ip="${ips[$i]}"
        ts_ip=$(ssh_vm "$ip" "tailscale ip -4 2>/dev/null" | head -1 || true)
        if echo "$ts_ip" | grep -qE '^100\.'; then
            echo "OK: ${id} tailscale already up (${ts_ip}), skipping re-auth"
            continue
        fi
        if [[ -z "${TAILSCALE_AUTH_KEY:-}" ]]; then
            echo "FAILED: ${id}: Tailscale session is down and no auth key is set. Export TAILSCALE_AUTH_KEY and re-run."
            failed=1
            continue
        fi
        echo "==> ${id}: re-authenticating tailscale (non-interactive)..."
        if ! ssh_vm "$ip" "sudo systemctl enable --now tailscaled >/dev/null 2>&1"; then
            echo "FAILED: ${id}: could not enable/start tailscaled."
            failed=1
            continue
        fi
        if ! ssh_vm "$ip" "sudo tailscale up --authkey='${TAILSCALE_AUTH_KEY}' --hostname=${name} --accept-dns" < /dev/null; then
            echo "FAILED: ${id}: non-interactive 'tailscale up' failed (key may be expired -- generate a new reusable one)."
            failed=1
            continue
        fi
        ts_ip=$(ssh_vm "$ip" "tailscale ip -4 2>/dev/null" | head -1 || true)
        if echo "$ts_ip" | grep -qE '^100\.'; then
            echo "OK: ${id} tailscale up (${ts_ip})"
        else
            echo "FAILED: ${id}: no 100.x address after re-auth (got '${ts_ip:-none}')."
            failed=1
        fi
    done
    if (( failed != 0 )); then
        echo "DONE with errors: Tailscale is not up on every VM."
        return 1
    fi
    echo "Tailscale is up on all VMs."
}

# Ensure the Floci-emulated S3 bucket used for remote state exists
# (idempotent). Also removes leftover DynamoDB lock table from the old era.
# REQUIRES: FLOCI_ENDPOINT, AWS_ACCESS_KEY_ID, AWS_SECRET_ACCESS_KEY, AWS_DEFAULT_REGION, AWS_EC2_METADATA_DISABLED
# All must be set in the environment — no defaults provided.
# Idempotent: safe to call multiple times; caches success state.
ensure_state_backend() {
    # Fast path: already ensured this session
    if [[ "${_STATE_BACKEND_ENSURED:-0}" == "1" ]]; then
        return 0
    fi

    local missing=()

    [[ -z "${FLOCI_ENDPOINT:-}" ]]                && missing+=("FLOCI_ENDPOINT")
    [[ -z "${AWS_ACCESS_KEY_ID:-}" ]]             && missing+=("AWS_ACCESS_KEY_ID")
    [[ -z "${AWS_SECRET_ACCESS_KEY:-}" ]]         && missing+=("AWS_SECRET_ACCESS_KEY")
    [[ -z "${AWS_DEFAULT_REGION:-}" ]]            && missing+=("AWS_DEFAULT_REGION")
    [[ -z "${AWS_EC2_METADATA_DISABLED:-}" ]]     && missing+=("AWS_EC2_METADATA_DISABLED")

    if [[ ${#missing[@]} -gt 0 ]]; then
        echo "ERROR: Missing required environment variables for state backend (no defaults):" >&2
        for v in "${missing[@]}"; do
            echo "  - $v" >&2
        done
        echo "" >&2
        echo "Set them before running, e.g.:" >&2
        echo "  export FLOCI_ENDPOINT=\"...\"" >&2
        echo "  export AWS_ACCESS_KEY_ID=\"...\"" >&2
        echo "  export AWS_SECRET_ACCESS_KEY=\"...\"" >&2
        echo "  export AWS_DEFAULT_REGION=\"...\"" >&2
        echo "  export AWS_EC2_METADATA_DISABLED=\"...\"" >&2
        return 1
    fi

    local endpoint="${FLOCI_ENDPOINT}"

    if ! command -v aws &> /dev/null; then
        echo "aws CLI not found (needed for remote-state bootstrap)" >&2
        return 1
    fi

    # Check and create S3 bucket if needed
    if ! aws --endpoint-url "$endpoint" s3api head-bucket --bucket astrolumina-terraform-state 2>/dev/null; then
        echo "Creating S3 state bucket..."
        aws --endpoint-url "$endpoint" s3 mb s3://astrolumina-terraform-state --region "$AWS_DEFAULT_REGION" || return 1
        aws --endpoint-url "$endpoint" s3api put-bucket-versioning --bucket astrolumina-terraform-state --versioning-configuration Status=Enabled || return 1
    else
        echo "S3 state bucket already exists"
    fi

    # Remove leftover DynamoDB lock table if it exists
    if aws --endpoint-url "$endpoint" dynamodb describe-table --table-name terraform-state-locks &>/dev/null; then
        echo "Removing leftover DynamoDB lock table (locking is S3-native now)..."
        aws --endpoint-url "$endpoint" dynamodb delete-table --table-name terraform-state-locks --region "$AWS_DEFAULT_REGION" || return 1
    else
        echo "No leftover DynamoDB lock table"
    fi

    _STATE_BACKEND_ENSURED=1
    return 0
}

# Status helpers — platform-aware
status_vms() {
    if [[ "$PLATFORM" == "local" ]]; then
        echo "==> local VMs:"
        sudo virsh list --all
    else
        echo "==> remote state: $TF_DIR"
        echo "Run: terraform -chdir=$TF_DIR output vm_details"
        echo "Or check Proxmox UI at ${PM_API_URL:-https://192.168.100.200:8006/}"
    fi
}

# ============================================================
# Pre-flight checks for remote (Proxmox) environment.
#
# Usage: ./tf.sh [platform] [env] init-pve [--auto-create-template]
#   --auto-create-template : if the cloud-init template doesn't exist,
#     download Ubuntu ${UBUNTU_VERSION} cloud image and create it via qm commands on
#     the Proxmox node (requires SSH access with root key auth).
#
# This command does NOT modify any VMs or templates unless --auto-create-template
# is passed AND the template is missing. It always reports the full status.
#
# Prerequisites documented in preconditions.md:
#   A) Firewall rules (laptop → PVE TCP 8006 + 22) — external to PVE
#   B) API token / credentials exported as PM_API_TOKEN_ID / PM_API_TOKEN_SECRET
#      (or PM_USER / PM_PASSWD for basic auth)
#   C) Storage pool 'local' — default on PVE
#   D) Bridge 'vmbr0' — default on PVE
#   E) Cloud-init template 'ubuntu-${UBUNTU_VERSION}-cloudinit-template' — see below
# ============================================================
init_pve_preflight() {
    local auto_create_template=false
    shift  # remove the command name from args; remaining args are from CLI
    for a in "$@"; do
        case "$a" in
            --auto-create-template) auto_create_template=true ;;
        esac
    done

    if [[ "$PLATFORM" != "remote" ]]; then
        echo "init-pve is only valid for the remote (Proxmox) platform." >&2
        exit 1
    fi

    ensure_pm_creds || exit 1

    local api_url pm_host api_port token_id token_secret
    api_url="${PM_API_URL:-https://192.168.100.200:8006/}"
    api_url="${api_url%/}/"
    pm_host="$(pve_ssh_host)"
    api_port="$(echo "$api_url" | sed -E 's|^https?://[^:/]+:([0-9]+).*|\1|')"
    [[ "$api_port" =~ ^[0-9]+$ ]] || api_port="8006"
    token_id="${PM_API_TOKEN_ID:-${PM_USER}}"
    token_secret="${PM_API_TOKEN_SECRET:-${PM_PASSWD}}"

    echo ""
    echo "============================================================"
    echo " Proxmox pre-flight checks  —  host=${pm_host}:${api_port}"
    echo "============================================================"
    echo ""

    # --- Check 1: HTTP connectivity ------------------------------------------------
    echo "[1/7] API reachability (${api_url})"
    local http_code
    # Proxmox uses a self-signed certificate by default — always use -k, the same
    # way the provider does (pm_tls_insecure = true).
    http_code=$(curl -k -sS -o /dev/null -w "%{http_code}" --max-time 5 "${api_url}api2/json/version" 2>/dev/null || echo "000")
    if [[ "$http_code" == "200" || "$http_code" == "401" || "$http_code" == "403" ]]; then
        echo "    ✅ OK  (HTTP ${http_code})"
    elif [[ "$http_code" == "000" ]]; then
        echo "    ❌ FAIL — cannot reach ${pm_host}:${api_port}" >&2
        echo "    Hint: verify firewall rule on your LAN allows TCP ${api_port} from this machine to ${pm_host}." >&2
        echo ""
        echo "    To open the port temporarily on the Proxmox node (run ON the PVE host):"
        echo "      iptables -I INPUT -p tcp -s $(hostname -I | awk '{print $1}' | cut -d. -f1-3).0/24 --dport ${api_port} -j ACCEPT"
        echo ""
    else
        echo "    ⚠️  Unexpected HTTP code ${http_code}"
    fi
    echo ""

    # --- Check 2: Authentication ----------------------------------------------------
    echo "[2/7] Authentication (API token)"
    if [[ -z "${token_secret}" ]]; then
        echo "    ❌ MISSING — set PM_API_TOKEN_SECRET (preferred) or PM_PASSWD" >&2
        echo "    Recommended (create token on Proxmox):"
        echo "      pveum token add root@pam astroterra --comment \"Terraform $(date +%F)\""
        echo "      export PM_API_TOKEN_ID=root@pam!astroterra"
        echo "      export PM_API_TOKEN_SECRET=<the-secret-value>"
    else
        # NOTE: /access/ticket is meaningless for token auth (returns data:null).
        # /version is an authenticated endpoint, so HTTP 200 proves the token works.
        local auth_code auth_body
        auth_code=$(curl -k -sS -o /dev/null -w "%{http_code}" --max-time 5 \
            -H "Authorization: PVEAPIToken=${token_id}=${token_secret}" \
            "${api_url}api2/json/version" 2>/dev/null || echo "000")
        if [[ "$auth_code" == "200" ]]; then
            echo "    ✅ OK  (token authenticated as ${token_id})"
        else
            auth_body=$(curl -k -sS --max-time 5 \
                -H "Authorization: PVEAPIToken=${token_id}=${token_secret}" \
                "${api_url}api2/json/version" 2>/dev/null | head -c 200 || true)
            echo "    ⚠️  Auth may be invalid (HTTP ${auth_code}) — response:"
            echo "    ${auth_body:-<empty>}"
            echo "    Continuing anyway; Terraform init will surface real errors."
        fi
    fi
    echo ""

    # --- Check 3: Storage pools -----------------------------------------------------
    echo "[3/7] Storage pools"
    local storage_json storage_names
    storage_json=$(curl -k -sS --max-time 5 \
        -H "Authorization: PVEAPIToken=${token_id}=${token_secret}" \
        "${api_url}api2/json/storage" 2>/dev/null || true)
    storage_names=$(echo "$storage_json" | python3 -c "
import json, sys
try:
    d = json.load(sys.stdin)
    print(','.join(x.get('storage','') for x in (d.get('data') or [])))
except Exception:
    print('')
" 2>/dev/null || true)
    if [[ ",${storage_names}," == *",${PM_STORAGE},"* ]]; then
        echo "    ✅ Storage pool '${PM_STORAGE}' present (available: ${storage_names})"
        local storage_snippets
        storage_snippets=$(echo "$storage_json" | python3 -c "
import json, sys
try:
    d = json.load(sys.stdin)
    for x in (d.get('data') or []):
        if x.get('storage') == '${PM_STORAGE}':
            print('yes' if 'snippets' in (x.get('content') or '').split(',') else 'no')
            break
except Exception:
    print('unknown')
" 2>/dev/null || true)
        if [[ "$storage_snippets" == "yes" ]]; then
            echo "    ✅ Storage '${PM_STORAGE}' supports snippets (cloud-init user-data)"
        else
            echo "    ⚠️  Storage '${PM_STORAGE}' does not advertise the 'snippets' content type." >&2
            echo "       The bpg/proxmox provider uploads cloud-init user-data as a snippet." >&2
            echo "       Fix: pvesm set ${PM_STORAGE} --content <existing-types>,snippets" >&2
        fi
    else
        echo "    ❌ MISSING storage pool '${PM_STORAGE}' (available: ${storage_names:-none})" >&2
        echo "    Create it (on PVE node):"
        echo "      pvesm add dir ${PM_STORAGE} -path /var/lib/vz"
    fi
    echo ""

    # --- Check 4: Network bridge -----------------------------------------------------
    echo "[4/7] Network bridge '${PM_NETWORK_BRIDGE}'"
    local bridge_info
    bridge_info=$(curl -k -sS --max-time 5 \
        -H "Authorization: PVEAPIToken=${token_id}=${token_secret}" \
        "${api_url}api2/json/nodes/${PM_NODE}/network" 2>/dev/null | python3 -c "
import json, sys
try:
    d = json.load(sys.stdin)
    for n in (d.get('data') or []):
        if n.get('iface') == '${PM_NETWORK_BRIDGE}':
            print(n.get('address') or n.get('cidr') or 'configured')
            break
except Exception:
    pass
" 2>/dev/null || true)
    if [[ -n "$bridge_info" ]]; then
        echo "    ✅ ${PM_NETWORK_BRIDGE} exists  (${bridge_info})"
    else
        echo "    ⚠️  '${PM_NETWORK_BRIDGE}' not reported by the API for node '${PM_NODE}'"
        echo "    If Terraform apply reports a missing bridge, check /etc/network/interfaces on the PVE node."
    fi
    echo ""

    # --- Check 5: Snippets directory -----------------------------------------------
    echo "[5/7] Snippets directory (/var/lib/vz/snippets)"
    local snippets_ok="no"
    snippets_ok=$(pve_ssh "test -d /var/lib/vz/snippets && echo yes || echo no" 2>/dev/null || echo "no")
    if [[ "$snippets_ok" == "yes" ]]; then
        echo "    ✅ /var/lib/vz/snippets exists"
    else
        echo "    ⚠️  /var/lib/vz/snippets missing (only needed when a cicustom user-data snippet is used)"
        echo "    Fix (on PVE node): sudo mkdir -p /var/lib/vz/snippets"
    fi
    echo ""

    # --- Check 6: Cloud-init template -----------------------------------------------
    local template_name="ubuntu-${UBUNTU_VERSION}-cloudinit-template"

    _find_template_vmid() {
        curl -k -sS --max-time 5 \
            -H "Authorization: PVEAPIToken=${token_id}=${token_secret}" \
            "${api_url}api2/json/nodes/${PM_NODE}/qemu" 2>/dev/null | python3 -c "
import json, sys
try:
    d = json.load(sys.stdin)
    for x in (d.get('data') or []):
        if x.get('name') == '${template_name}' and int(x.get('template', 0)) == 1:
            print(x.get('vmid', ''))
            break
except Exception:
    pass
" 2>/dev/null || true
    }

    echo "[6/7] Cloud-init template '${template_name}'"
    local tmpl_id
    tmpl_id="$(_find_template_vmid)"
    if [[ -n "$tmpl_id" ]]; then
        echo "    ✅ Template found  (VMID ${tmpl_id})"
    else
        echo "    ❌ Template NOT FOUND" >&2
        echo ""
        echo "    Two options to proceed:"
        echo ""
        echo "    Option A — one-liner on the Proxmox node (manual copy/paste):"
        echo "      See environments/remote/preconditions.md §Manual one-liner"
        echo ""
        echo "    Option B — let tf.sh create it automatically (--auto-create-template):"
        echo "      ./tf.sh remote ${ENV} --ubuntu-version=${UBUNTU_VERSION} init-pve --auto-create-template"
        echo "      (Requires root SSH keys or PM_PASSWD; sshpass is needed only for password auth)"
        if [[ "$auto_create_template" == "true" ]]; then
            echo ""
            echo "    → Running auto-creation now..."
            if _create_cloudinit_template_on_host; then
                tmpl_id="$(_find_template_vmid)"
                if [[ -n "$tmpl_id" ]]; then
                    echo "    ✅ Template created successfully (VMID ${tmpl_id})."
                else
                    echo "    ⚠️  Creation finished but the template is not visible via the API yet." >&2
                fi
            else
                echo ""
                echo "    Auto-creation failed. Falling back to manual steps above." >&2
                return 1
            fi
        fi
    fi
    echo ""

    # --- Check 7: SSH reachability for snippet upload --------------------------------
    echo "[7/7] SSH reachability (cloud-init snippet upload)"
    local ssh_ok=""
    ssh_ok=$(pve_ssh "echo ok" 2>/dev/null || true)
    if [[ "$ssh_ok" == "ok" ]]; then
        echo "    ✅ SSH login works as '${PM_SSH_USER:-root}@${pm_host}'"
        echo "       (bpg/proxmox can upload cloud-init user-data snippets)"
    else
        echo "    ❌ SSH unreachable as '${PM_SSH_USER:-root}@${pm_host}'" >&2
        echo "       The provider cannot upload cloud-init user-data, so VM creation will fail." >&2
        echo "       Fix: add your key to root@${pm_host} (or load it into ssh-agent) and/or export PM_PASSWD." >&2
    fi
    echo ""

    echo "============================================================"
    echo " Pre-flight complete."
    echo " When all ❌ items are resolved, run:"
    echo "   ./tf.sh remote ${ENV} plan"
    echo "============================================================"
    echo ""
}

# Internal helper: create the cloud-init template on the Proxmox node via SSH.
# The setup script runs ON the PVE host (bash -s over SSH), so qm/pvesm are
# available and no fragile nested quoting is needed.
#
# Template VMIDs are version-specific so multiple Ubuntu versions can
# coexist on one node: 24.04 -> 9000 (kept for backward compatibility),
# 26.04 -> 9001. Unknown versions fall back to the first free ID in 9000-9099.
_create_cloudinit_template_on_host() {
    local ubuntu_ver="${UBUNTU_VERSION}"
    local template_name="ubuntu-${ubuntu_ver}-cloudinit-template"
    local iso_name="ubuntu-${ubuntu_ver}-server-cloudimg-amd64.img"
    local iso_url="https://cloud-images.ubuntu.com/releases/${ubuntu_ver}/release/${iso_name}"
    local pm_storage="${PM_STORAGE:-local}"
    local bridge="${PM_NETWORK_BRIDGE:-vmbr0}"
    local preferred_vmid=""
    case "$ubuntu_ver" in
        24.04) preferred_vmid="9000" ;;
        26.04) preferred_vmid="9001" ;;
        *)     preferred_vmid="" ;;
    esac

    if ! pve_ssh true 2>/dev/null; then
        echo "    ERROR: cannot SSH to the Proxmox host (key auth failed and no usable PM_PASSWD/sshpass)." >&2
        echo "    Fix: add your key to root@$(pve_ssh_host) or install sshpass and export PM_PASSWD." >&2
        return 1
    fi

    echo "    Creating '${template_name}' on node '${PM_NODE}' (storage=${pm_storage}, bridge=${bridge})..."
    pve_ssh bash -s -- "$ubuntu_ver" "$template_name" "$iso_name" "$iso_url" "$pm_storage" "$bridge" "$preferred_vmid" <<'REMOTE_SETUP'
set -euo pipefail
ver="$1"
template_name="$2"
iso_name="$3"
iso_url="$4"
pm_storage="$5"
bridge="$6"
preferred_vmid="${7:-}"

# Idempotent: exact-name match first.
existing=$(qm list 2>/dev/null | awk -v n="$template_name" '$2 == n {print $1; exit}')
if [[ -n "${existing}" ]]; then
    is_template=$(qm config "$existing" 2>/dev/null | grep -q '^template: 1' && echo yes || echo no)
    if [[ "$is_template" == "yes" ]]; then
        echo "    Template '${template_name}' already exists (VMID ${existing})."
        exit 0
    fi
    echo "    ERROR: VMID ${existing} is named '${template_name}' but is not a template." >&2
    echo "    Destroy it first: qm destroy ${existing} --purge" >&2
    exit 1
fi

# Pick a VMID: prefer the version-specific slot (24.04->9000, 26.04->9001)
# when it is free, otherwise scan 9000-9099 for the first free ID. This lets
# multiple Ubuntu versions coexist on one node without colliding.
vmid=""
if [[ -n "${preferred_vmid}" ]] && ! qm config "${preferred_vmid}" >/dev/null 2>&1; then
    vmid="${preferred_vmid}"
fi
if [[ -z "${vmid}" ]]; then
    for id in $(seq 9000 9099); do
        if ! qm config "$id" >/dev/null 2>&1; then
            vmid="$id"
            break
        fi
    done
fi
if [[ -z "${vmid}" ]]; then
    echo "    ERROR: no free VMID in 9000-9099." >&2
    exit 1
fi
echo "    Using VMID ${vmid} for '${template_name}' (preferred ${preferred_vmid:-scan})."

tmp_img="/var/tmp/${iso_name}"
cleanup() { rm -f "$tmp_img"; }
trap cleanup EXIT

echo "    Downloading ${iso_name} (Ubuntu ${ver})..."
if ! wget -q -O "$tmp_img" "$iso_url"; then
    echo "    wget failed, trying curl..." >&2
    curl -fsSL -o "$tmp_img" "$iso_url"
fi

echo "    Creating VM ${vmid}..."
qm create "$vmid" \
    --name "$template_name" \
    --description "AstroLumina Ubuntu ${ver} cloud-init template (auto-created by tf.sh)" \
    --memory 2048 --cores 2 --sockets 1 --cpu host \
    --net0 "virtio,bridge=${bridge}" \
    --scsihw virtio-scsi-single \
    --ostype l26 --agent enabled=1

echo "    Importing disk into '${pm_storage}' (this takes a moment)..."
qm importdisk "$vmid" "$tmp_img" "$pm_storage" --format qcow2

# Attach whatever volume importdisk created (unusedN line), without assuming
# a storage-specific volume name.
disk=$(qm config "$vmid" | sed -nE 's/^unused[0-9]+: (.*)$/\1/p' | head -1)
if [[ -z "$disk" ]]; then
    echo "    ERROR: could not detect the imported disk (no unusedN volume)." >&2
    qm config "$vmid" >&2
    exit 1
fi

echo "    Configuring cloud-init drive, console and boot order..."
qm set "$vmid" \
    --scsi0 "$disk" \
    --ide2 "${pm_storage}:cloudinit" \
    --boot order=scsi0 \
    --serial0 socket --vga serial0

qm template "$vmid"
echo "    Template '${template_name}' created (VMID ${vmid})."
REMOTE_SETUP
}

# -------------------------------------------------------
# Helper: Download Ubuntu cloud image to ~/ISOs/
# Idempotent: skips download only if the existing file is complete
# (a failed download leaves a 0-byte file that must be re-fetched).
# -------------------------------------------------------
download_iso() {
    local iso_dir="${HOME}/ISOs"
    local iso_name="ubuntu-${UBUNTU_VERSION}-server-cloudimg-amd64.img"
    local iso_path="${iso_dir}/${iso_name}"
    local iso_url="https://cloud-images.ubuntu.com/releases/${UBUNTU_VERSION}/release/${iso_name}"
    local min_bytes=$((100 * 1024 * 1024))

    echo "Downloading Ubuntu ${UBUNTU_VERSION} cloud image to ${iso_path}..."
    mkdir -p "${iso_dir}"

    if [[ -f "${iso_path}" ]]; then
        local existing_size
        existing_size=$(stat -c '%s' "${iso_path}" 2>/dev/null || echo 0)
        if (( existing_size >= min_bytes )); then
            echo "ISO already exists at ${iso_path} (skipping download)"
            ls -lh "${iso_path}"
            return 0
        fi
        echo "Existing ISO is invalid (${existing_size} bytes) — re-downloading."
        rm -f "${iso_path}"
    fi

    wget -O "${iso_path}" "${iso_url}" || {
        echo "ERROR: Failed to download ISO" >&2
        return 1
    }

    local downloaded_size
    downloaded_size=$(stat -c '%s' "${iso_path}" 2>/dev/null || echo 0)
    if (( downloaded_size < min_bytes )); then
        echo "ERROR: Downloaded ISO is too small (${downloaded_size} bytes) — download failed." >&2
        return 1
    fi

    echo "✅ Downloaded: ${iso_path}"
    ls -lh "${iso_path}"
}

# -------------------------------------------------------
# Helper: Upload ISO to Proxmox storage
# Idempotent: checks if ISO already exists on Proxmox before uploading.
# -------------------------------------------------------
upload_iso() {
    ensure_pm_creds || return 1

    local iso_dir="${HOME}/ISOs"
    local iso_name="ubuntu-${UBUNTU_VERSION}-server-cloudimg-amd64.img"
    local iso_path="${iso_dir}/${iso_name}"
    local pm_storage="${PM_STORAGE:-local}"

    if [[ ! -f "${iso_path}" ]]; then
        echo "ERROR: ISO not found at ${iso_path}" >&2
        echo "Run: ./tf.sh remote ${ENV} download-iso" >&2
        return 1
    fi

    local api_url="${PM_API_URL%/}/"
    local token_id="${PM_API_TOKEN_ID}"
    local token_secret="${PM_API_TOKEN_SECRET}"

    # Check if ISO already exists on Proxmox storage
    echo "Checking if ISO already exists on Proxmox..."
    local existing
    existing=$(curl -k -sS \
        -H "Authorization: PVEAPIToken=${token_id}=${token_secret}" \
        "${api_url}api2/json/nodes/${PM_NODE}/storage/${pm_storage}/content" 2>/dev/null | \
        python3 -c "
import json, sys
try:
    d = json.load(sys.stdin)
    for item in d.get('data', []):
        if item.get('volid', '').endswith('${iso_name}') or item.get('volid', '').endswith('${iso_name}.iso'):
            print(item.get('volid', ''))
            break
except:
    pass
" 2>/dev/null)

    if [[ -n "${existing}" ]]; then
        echo "ISO already exists on Proxmox storage '${pm_storage}': ${existing}"
        echo "Skipping upload."
        return 0
    fi

    echo "Uploading Ubuntu ${UBUNTU_VERSION} ISO to Proxmox storage '${pm_storage}' on node '${PM_NODE}'..."

    # Upload via Proxmox API
    curl -k -sS -X POST \
        -H "Authorization: PVEAPIToken=${token_id}=${token_secret}" \
        -F "content=iso" \
        -F "filename=@${iso_path}" \
        "${api_url}api2/json/nodes/${PM_NODE}/storage/${pm_storage}/upload" | \
        python3 -c "
import json, sys
try:
    d = json.load(sys.stdin)
    if d.get('data') is not None:
        print('✅ Upload successful')
    else:
        print('Response:', json.dumps(d))
        sys.exit(1)
except Exception as e:
    print('Parse error:', e)
    sys.exit(1)
" || {
        echo "ERROR: Upload failed" >&2
        return 1
    }

    echo "✅ ISO uploaded to Proxmox storage '${pm_storage}'"
}

# -------------------------------------------------------
# Helper: Create cloud-init template on Proxmox
# Idempotent: checks if template already exists on Proxmox before creating.
# -------------------------------------------------------
create_template() {
    ensure_pm_creds || return 1

    local template_name="ubuntu-${UBUNTU_VERSION}-cloudinit-template"
    local api_url="${PM_API_URL%/}/"
    local token_id="${PM_API_TOKEN_ID}"
    local token_secret="${PM_API_TOKEN_SECRET}"

    # Check if template already exists on Proxmox
    echo "Checking if template '${template_name}' already exists on Proxmox..."
    local existing
    existing=$(curl -k -sS \
        -H "Authorization: PVEAPIToken=${token_id}=${token_secret}" \
        "${api_url}api2/json/nodes/${PM_NODE}/qemu" 2>/dev/null | \
        python3 -c "
import json, sys
try:
    d = json.load(sys.stdin)
    for item in d.get('data', []):
        if item.get('name') == '${template_name}' and item.get('template') == 1:
            print(item.get('vmid', ''))
            break
except:
    pass
" 2>/dev/null)

    if [[ -n "${existing}" ]]; then
        echo "Template '${template_name}' already exists on Proxmox (VMID: ${existing})"
        echo "Skipping creation."
        return 0
    fi

    echo "Creating Ubuntu ${UBUNTU_VERSION} cloud-init template on Proxmox node '${PM_NODE}'..."
    _create_cloudinit_template_on_host || {
        echo "ERROR: Template creation failed" >&2
        return 1
    }
    echo "✅ Ubuntu ${UBUNTU_VERSION} template created successfully"
}

# -------------------------------------------------------
# prerequisite / prereq — one-command pre-apply setup (idempotent).
#
# Prepares everything `apply` needs, prints clear ensure/skip messages, and
# ends with a short summary. Safe to re-run; exits non-zero if any step fails.
#   local  : check_packages + ensure_network (define/start/autostart)
#            + init_images (qcow2) for each target version
#   remote : init_pve_preflight (connectivity/auth/storage/bridge, no
#            auto-create) + download_iso + upload_iso + create_template
#            for each target version
#
# --all-versions prepares 24.04 AND 26.04 in one run; the default prepares
# only the selected Ubuntu version. Template VMIDs are version-specific
# (24.04 -> 9000, 26.04 -> 9001) so both versions coexist on one node.
# -------------------------------------------------------
prerequisite() {
    local orig_version="$UBUNTU_VERSION"

    # Target Ubuntu versions to prepare.
    local -a versions=("$orig_version")
    if [[ "$ALL_VERSIONS" == "true" ]]; then
        versions=("24.04" "26.04")
    fi

    local rc=0
    local v

    echo "============================================================"
    echo " prerequisite — one-command pre-apply setup"
    echo " platform=$PLATFORM environment=$ENV versions=${versions[*]}"
    echo "============================================================"

    if [[ "$PLATFORM" == "local" ]]; then
        # Version-independent steps (run once).
        check_packages || rc=1
        ensure_network || rc=1

        # Version-specific base image (qcow2).
        for v in "${versions[@]}"; do
            UBUNTU_VERSION="$v"
            init_images || rc=1
        done
    else
        # Version-independent PVE preflight (report-only, no auto-create-template).
        init_pve_preflight || rc=1

        # Version-specific ISO download/upload + cloud-init template.
        for v in "${versions[@]}"; do
            UBUNTU_VERSION="$v"
            if download_iso && upload_iso && create_template; then
                echo "prerequisite: ubuntu $v ISO + template ready."
            else
                echo "ERROR: prerequisite: failed to prepare ubuntu $v on Proxmox." >&2
                rc=1
            fi
        done
    fi

    # Restore the originally-selected version (nothing runs after this, but
    # keep the global clean regardless).
    UBUNTU_VERSION="$orig_version"

    echo ""
    echo "============================================================"
    echo " prerequisite summary ($PLATFORM/$ENV):"
    echo "============================================================"
    if (( rc == 0 )); then
        echo "  ✅ all steps ensured or skipped. Ready to run:"
        echo "     $0 $PLATFORM $ENV apply"
    else
        echo "  ❌ one or more steps failed — see errors above, fix and re-run." >&2
    fi
    echo "============================================================"

    return $rc
}


case ${1:-} in
    "init")
        # Run the same prerequisite bootstrap steps as `prerequisite`, but the
        # init command fails loudly on any of them (no silent continuation).
        check_packages || exit 1
        ensure_network || exit 1
        init_images || exit 1
        ensure_state_backend || exit 1
        if [[ "$PLATFORM" == "remote" ]]; then
            ensure_pm_creds || exit 1
            ensure_ssh_agent || exit 1
        fi
        terraform -chdir="$TF_DIR" init
        ;;
    "prerequisite"|"prereq")
        prerequisite || exit 1
        ;;
    "ansible-inventory")
        # Print the correct Ansible inventory file for the current platform/env
        echo "${SCRIPT_DIR}/../AstroLumina-Ansible/inventory/_${PLATFORM}_${ENV_SHORT}.yml"
        ;;
    "fmt")
        terraform -chdir="$TF_DIR" fmt -recursive
        ;;
    "validate")
        terraform -chdir="$TF_DIR" validate
        ;;
    "apply")
        ensure_tailscale_vars || exit 1
        ensure_pm_creds || exit 1
        ensure_ssh_agent || exit 1
        terraform -chdir="$TF_DIR" apply -auto-approve "${TFVARS_ARGS[@]}" "${VERSION_VAR_ARGS[@]}" || exit 1
        wait_all_vms "${2:-$WAIT_TIMEOUT_DEFAULT}" || exit 1
        ;;
    "plan")
        ensure_tailscale_vars || exit 1
        ensure_pm_creds || exit 1
        ensure_ssh_agent || exit 1
        terraform -chdir="$TF_DIR" plan "${TFVARS_ARGS[@]}" "${VERSION_VAR_ARGS[@]}"
        ;;
    "destroy")
        ensure_pm_creds || exit 1
        ensure_ssh_agent || exit 1
        terraform -chdir="$TF_DIR" destroy -auto-approve "${TFVARS_ARGS[@]}" "${VERSION_VAR_ARGS[@]}"
        ;;
    "start")
        start_vms || exit 1
        tailscale_start "${2:-$WAIT_TIMEOUT_DEFAULT}" || exit 1
        ;;
    "stop")
        stop_vms
        ;;
    "force-stop")
        force_stop_vms
        ;;
    "ips")
        get_ips
        ;;
    "wait")
        wait_all_vms "${2:-$WAIT_TIMEOUT_DEFAULT}"
        ;;
    "recreate-network")
        recreate_network
        ;;
    "status")
        status_vms
        ;;
    "init-pve")
        init_pve_preflight "$@"
        ;;
    "download-iso")
        download_iso
        ;;
    "upload-iso")
        upload_iso
        ;;
    "create-template")
        create_template
        ;;
    *)
        cat <<EOF
Terraform KVM/QEMU + Proxmox Helper
==================================
Platform : $PLATFORM (set TF_PLATFORM or pass as first arg)
Env      : $ENV  (set TF_ENV or pass as second arg)
TF dir   : $TF_DIR
Ubuntu   : ${UBUNTU_VERSION} (set TF_UBUNTU_VERSION or pass --ubuntu-version=24.04|26.04)

Usage: $0 [local|remote] [environment] [--ubuntu-version=24.04|26.04] [--all-versions] [command]

Commands:
  prerequisite    - One-command pre-apply setup (idempotent); alias: prereq
                    local : packages + libvirt network + base image(s)
                    remote: PVE preflight + ISO download/upload + template(s)
  --all-versions  - (prerequisite only) prepare BOTH 24.04 and 26.04 in one run
                    (default: only the selected --ubuntu-version)
  init            - Download images / check deps, bootstrap S3 state bucket, terraform init
  fmt             - Reformat .tf files recursively
  validate          - Dry-check syntax and module references
  plan              - Show what apply would do
  apply             - Create / update VMs; then wait for cloud-init + tailscale
  destroy           - Destroy everything managed by this environment
  start [timeout]   - Start VMs (local only), then bring Tailscale up on each node
  stop              - Graceful shutdown VMs (local only)
  force-stop        - Force stop VMs (local only)
  ips               - Show DHCP leases / VM status (local) or suggest remote alternative
  wait [timeout]    - Wait for cloud-init done + tailscale up on all VMs
  status            - Show running VMs
  init-pve          - Pre-flight checks for remote (Proxmox): connectivity, auth, storage, bridge, template
  --auto-create-template  - optional flag for init-pve; creates cloud-init template via SSH if missing
  recreate-network  - Recreate libvirt network (local only; fails loudly on error)
  download-iso      - Download Ubuntu ${UBUNTU_VERSION} cloud image to ~/ISOs/ (remote)
  upload-iso        - Upload ISO to Proxmox storage (remote)
  create-template   - Create cloud-init template on Proxmox (remote):
                      24.04 -> VMID 9000 (backward-compatible), 26.04 -> VMID 9001;
                      both versions coexist on one node
  ansible-inventory - Print path to the Ansible inventory file for current platform/env

Environment combinations (6 total):
  local development  (dev)  -> inventory/_local_dev.yml
  local staging      (stg)  -> inventory/_local_stg.yml
  local production   (prd)  -> inventory/_local_prd.yml
  remote development (dev)  -> inventory/_remote_dev.yml
  remote staging     (stg)  -> inventory/_remote_stg.yml
  remote production  (prd)  -> inventory/_remote_prd.yml

Examples:
  $0 init
  $0 remote init
  $0 staging apply
  $0 remote staging apply
  TF_ENV=production TF_PLATFORM=local $0 apply
  TF_PLATFORM=remote $0 wait
  # One-command pre-apply setup (idempotent):
  $0 local development prerequisite
  $0 remote development prerequisite
  # Prepare BOTH Ubuntu versions in one run:
  $0 local development prerequisite --all-versions
  $0 remote development prerequisite --all-versions
  # Legacy remote setup sequence (still works, default Ubuntu 24.04):
  $0 remote development download-iso
  $0 remote development upload-iso
  $0 remote development create-template
  $0 remote development apply
  # With Ubuntu 26.04:
  $0 remote development --ubuntu-version=26.04 download-iso
  $0 remote development --ubuntu-version=26.04 upload-iso
  $0 remote development --ubuntu-version=26.04 create-template
  $0 remote development --ubuntu-version=26.04 apply
  # Or via env var:
  TF_UBUNTU_VERSION=26.04 $0 remote development download-iso
  # Get Ansible inventory path:
  $0 local production ansible-inventory
EOF
        ;;
esac
