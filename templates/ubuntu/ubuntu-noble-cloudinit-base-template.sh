#!/usr/bin/env bash
#
# Ubuntu 24.04 (Noble) cloud-init template — standalone script.
#
# Self-contained: copy this one file to your Proxmox node and run it as root.
# Packages are installed by cloud-init on first boot, so every clone does its
# own install (a minute or two, and it needs network).
#
# For templates with software baked into the disk instead — clones boot ready
# in seconds, with pinned versions — see build-template.sh in this repo.

set -euo pipefail

# ===== CONFIGURABLE PARAMETERS =====
VMID=10002
VM_NAME="ubuntu-2404-cloudinit-template"
STORAGE="local-lvm" # Change if you use a different storage (e.g. local-zfs)
MEMORY=2048
SOCKETS=1
CORES=2
DISK_ADDITIONAL_SIZE="+8G"
BRIDGE="vmbr0"
CI_USER="ubuntu"

# Public key installed into the template. REQUIRED — set it here or export it
# before running. No placeholder is written: a template nobody can log into is
# worse than a script that stops and tells you.
#   SSH_PUBKEY='ssh-ed25519 AAAAC3Nza... you@host' ./this-script.sh
SSH_PUBKEY="${SSH_PUBKEY:-}"

# A random cloud-init password is generated and saved alongside the template.
# Set this to pin your own instead.
CI_PASSWORD_PLAIN="${CI_PASSWORD_PLAIN:-}"

# Destroying an existing VM is opt-in. Run with REPLACE=yes to rebuild.
REPLACE="${REPLACE:-no}"

IMAGE_URL="https://cloud-images.ubuntu.com/noble/current/noble-server-cloudimg-amd64.img"
IMAGE_PATH="/var/lib/vz/template/iso/$(basename "${IMAGE_URL}")"
# ===================================

# ----- preflight -----
[[ $EUID -eq 0 ]] || { echo "Run as root on the Proxmox node." >&2; exit 1; }
command -v qm >/dev/null || { echo "'qm' not found — run this on a Proxmox VE node." >&2; exit 1; }

if [[ -z $SSH_PUBKEY ]]; then
  cat >&2 <<'MSG'
SSH_PUBKEY is not set.

Edit the SSH_PUBKEY line near the top of this script, or run:

  SSH_PUBKEY='ssh-ed25519 AAAAC3Nza... you@host' ./ubuntu-noble-cloudinit-base-template.sh

MSG
  exit 1
fi

# One temp file, written and read from the same path. The original wrote
# ./ssh.pub but told qm to read ~/ssh.pub, which silently installed a stale key
# (or none at all) whenever it ran from anywhere but the home directory.
KEYFILE="$(mktemp)"
trap 'rm -f "$KEYFILE"' EXIT
chmod 600 "$KEYFILE"
printf '%s\n' "$SSH_PUBKEY" >"$KEYFILE"

if [[ -z $CI_PASSWORD_PLAIN ]]; then
  CI_PASSWORD_PLAIN="$(openssl rand -base64 18)"
fi
CI_PASSWORD="$(openssl passwd -6 "$CI_PASSWORD_PLAIN")"

# ----- existing VMID -----
if qm status "$VMID" &>/dev/null || pct status "$VMID" &>/dev/null; then
  if [[ $REPLACE == yes ]]; then
    echo "==> Destroying existing VM ${VMID} (REPLACE=yes)"
    qm destroy "$VMID" --purge
  else
    echo "VMID ${VMID} is already in use. Re-run with REPLACE=yes to overwrite it." >&2
    exit 1
  fi
fi

# ----- image -----
if [[ ! -f ${IMAGE_PATH} ]]; then
  echo "Downloading Ubuntu 24.04 cloud image..."
  wget -P /var/lib/vz/template/iso/ "${IMAGE_URL}"
else
  echo "Image already exists at ${IMAGE_PATH}"
fi

set -x

qm create "${VMID}" \
  --name "${VM_NAME}" \
  --ostype l26 \
  --memory "${MEMORY}" \
  --sockets "${SOCKETS}" \
  --cores "${CORES}" \
  --agent 1 \
  --bios ovmf --machine q35 --efidisk0 "${STORAGE}:0,efitype=4m,pre-enrolled-keys=0" \
  --cpu host \
  --vga serial0 --serial0 socket \
  --net0 "virtio,bridge=${BRIDGE}"

qm importdisk "${VMID}" "${IMAGE_PATH}" "${STORAGE}"

UNUSED_DISK=$(qm config "$VMID" | awk '/^unused[0-9]+:/ {print $2; exit}')
if [[ -z $UNUSED_DISK ]]; then
  echo "ERROR: Could not find imported disk in VM configuration." >&2
  exit 1
fi

qm set "$VMID" --scsihw virtio-scsi-pci --scsi0 "$UNUSED_DISK,discard=on"
qm resize "${VMID}" scsi0 "${DISK_ADDITIONAL_SIZE}"
qm set "$VMID" --boot order=scsi0
qm set "$VMID" --scsi1 "$STORAGE:cloudinit"

mkdir -p /var/lib/vz/snippets

cat <<'EOF' | tee /var/lib/vz/snippets/ubuntu.yaml
#cloud-config
runcmd:
    - apt-get update
    - apt-get install -y qemu-guest-agent htop
    - systemctl enable --now qemu-guest-agent
    - systemctl enable ssh
    - reboot
EOF

qm set "$VMID" --cicustom "vendor=local:snippets/ubuntu.yaml"
qm set "$VMID" --tags ubuntu-template,noble,cloudinit
qm set "${VMID}" --ciuser "${CI_USER}" --cipassword "${CI_PASSWORD}"
qm set "$VMID" --sshkeys "$KEYFILE"
qm set "$VMID" --ipconfig0 ip=dhcp

qm template "${VMID}"

set +x

CRED_FILE="/root/${VM_NAME}-${VMID}.credentials"
umask 077
cat >"$CRED_FILE" <<EOF
Template : ${VM_NAME} (VMID ${VMID})
Built    : $(date -Is)
Username : ${CI_USER}
Password : ${CI_PASSWORD_PLAIN}

Every clone inherits this password until you change it under
VM > Cloud-Init in the Proxmox UI. Delete this file once noted:
  rm -f ${CRED_FILE}
EOF
chmod 600 "$CRED_FILE"

echo
echo "Template ${VM_NAME} (VMID: ${VMID}) created successfully."
echo "Memory: ${MEMORY}MB, CPUs: ${SOCKETS} socket(s) x ${CORES} core(s)"
echo "Credentials written to ${CRED_FILE}"
echo
echo "Clone it:"
echo "  qm clone ${VMID} 201 --name ubuntu01 --full && qm start 201"
