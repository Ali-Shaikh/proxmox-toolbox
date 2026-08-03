#!/usr/bin/env bash
#
# ===== DOCKER PLAYGROUND PROXMOX TEMPLATE =====
# Based on original script by Ali Shaikh <alishaikh.me>
# Creates a Debian 13 VM template with Docker and OpenClaw.
#
# Repository: Ali-Shaikh/proxmox-toolbox
#
# Self-contained: copy this one file to your Proxmox node and run it as root.
# Everything is installed by cloud-init on first boot, so every clone does its
# own install (several minutes, and it needs network).
#
# For a template with the software baked into the disk instead — clones boot
# ready in seconds, with pinned versions — see build-template.sh in this repo.

set -euo pipefail

# ===== CONFIGURABLE PARAMETERS =====
VMID=10013
VM_NAME="debian-13-docker-playground"
STORAGE="local-lvm"
MEMORY=4096
SOCKETS=1
CORES=2
DISK_ADDITIONAL_SIZE="+15G"
BRIDGE="vmbr0"
CI_USER="debian"

# Public key installed into the template. REQUIRED — set it here or export it.
#   SSH_PUBKEY='ssh-ed25519 AAAAC3Nza... you@host' ./this-script.sh
SSH_PUBKEY="${SSH_PUBKEY:-}"

# A random cloud-init password is generated and saved alongside the template.
CI_PASSWORD_PLAIN="${CI_PASSWORD_PLAIN:-}"

# Destroying an existing VM is opt-in. Run with REPLACE=yes to rebuild.
REPLACE="${REPLACE:-no}"

IMAGE_URL="https://cloud.debian.org/images/cloud/trixie/latest/debian-13-generic-amd64.qcow2"
IMAGE_PATH="/var/lib/vz/template/iso/$(basename "${IMAGE_URL}")"
# ===================================

# ----- preflight -----
[[ $EUID -eq 0 ]] || { echo "Run as root on the Proxmox node." >&2; exit 1; }
command -v qm >/dev/null || { echo "'qm' not found — run this on a Proxmox VE node." >&2; exit 1; }

if [[ -z $SSH_PUBKEY ]]; then
  cat >&2 <<'MSG'
SSH_PUBKEY is not set.

Edit the SSH_PUBKEY line near the top of this script, or run:

  SSH_PUBKEY='ssh-ed25519 AAAAC3Nza... you@host' ./debian-13-docker-playground.sh

MSG
  exit 1
fi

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
  echo "Downloading Debian 13 cloud image..."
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

mkdir -p /var/lib/vz/snippets/

cat <<'CLOUDCONFIG' | tee /var/lib/vz/snippets/debian13_docker_playground.yaml
#cloud-config

package_update: true
package_upgrade: true

packages:
  - curl
  - wget
  - git
  - build-essential
  - ca-certificates
  - gnupg
  - qemu-guest-agent
  - htop
  - vim
  - tmux
  - jq
  - cron

write_files:
  - path: /etc/profile.d/cloud-init-status.sh
    permissions: '0755'
    owner: root:root
    content: |
      #!/bin/bash
      GREEN='\033[0;32m'
      YELLOW='\033[1;33m'
      NC='\033[0m'

      if cloud-init status 2>/dev/null | grep -q "running"; then
        echo -e "${YELLOW}System is still initialising...${NC}"
        echo "Monitor: sudo tail -f /var/log/cloud-init-output.log"
      elif [ -f /root/.docker-ready ]; then
        echo -e "${GREEN}Docker Playground is READY!${NC}"
        echo "Run 'docker ps' to start."
      fi

  - path: /root/install-docker.sh
    permissions: '0755'
    owner: root:root
    content: |
      #!/bin/bash
      exec > /var/log/docker-install.log 2>&1
      set -eux

      echo "=== Docker Playground Installation Started ==="

      # Docker
      install -m 0755 -d /etc/apt/keyrings
      curl -fsSL https://download.docker.com/linux/debian/gpg -o /etc/apt/keyrings/docker.asc
      chmod a+r /etc/apt/keyrings/docker.asc
      echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/debian $(. /etc/os-release && echo "$VERSION_CODENAME") stable" > /etc/apt/sources.list.d/docker.list
      apt-get update
      apt-get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
      systemctl enable --now docker

      # Membership of the docker group is equivalent to root on this guest, so
      # grant it to the cloud-init user only — not to every account that can
      # log in.
      getent group docker >/dev/null || groupadd docker
      if id -u debian >/dev/null 2>&1; then
        usermod -aG docker debian
      fi

      # Node.js 24. NodeSource's setup_*.x script only adds their apt repo, so
      # configure it directly against a pinned key rather than piping a mutable
      # remote script into root's shell.
      install -m 0755 -d /etc/apt/keyrings
      curl -fsSL https://deb.nodesource.com/gpgkey/nodesource-repo.gpg.key | gpg --dearmor -o /etc/apt/keyrings/nodesource.gpg
      chmod a+r /etc/apt/keyrings/nodesource.gpg
      echo "deb [signed-by=/etc/apt/keyrings/nodesource.gpg] https://deb.nodesource.com/node_24.x nodistro main" > /etc/apt/sources.list.d/nodesource.list
      apt-get update
      apt-get install -y nodejs
      npm install -g pnpm openclaw@latest

      touch /root/.docker-ready
      echo "=== Installation Complete ==="

runcmd:
  - systemctl enable --now qemu-guest-agent
  - chmod +x /root/install-docker.sh
  - /root/install-docker.sh

CLOUDCONFIG

qm set "$VMID" --cicustom "vendor=local:snippets/debian13_docker_playground.yaml"
qm set "$VMID" --tags debian-template,docker-playground,docker,openclaw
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
echo "Template ${VMID} (${VM_NAME}) created successfully!"
echo "Credentials written to ${CRED_FILE}"
echo
echo "Clone it:"
echo "  qm clone ${VMID} 201 --name docker-playground --full && qm start 201"
echo
echo "Installation takes a few minutes on first boot. Watch it with:"
echo "  tail -f /var/log/docker-install.log"
