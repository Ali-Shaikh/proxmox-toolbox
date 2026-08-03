#!/usr/bin/env bash
#
# Kubernetes-ready Ubuntu 24.04 template — standalone script.
#
# Self-contained: copy this one file to your Proxmox node and run it as root.
# Kubernetes, containerd and Tailscale are installed by cloud-init on first
# boot, so every clone does its own install (several minutes, needs network).
#
# For a template with all of it baked into the disk instead — clones boot ready
# in seconds, with pinned versions — see build-template.sh in this repo.

set -euo pipefail

# ===== CONFIGURABLE PARAMETERS =====
VMID=10008
VM_NAME="ubuntu-2404-cloudinit-k8s-template"
STORAGE="local-lvm" # Change if you use a different storage (e.g. local-zfs)
MEMORY=3072         # Memory in MB (3GB default)
SOCKETS=1           # CPU sockets
CORES=2             # CPU cores per socket
DISK_ADDITIONAL_SIZE="+8G"
BRIDGE="vmbr0"
CI_USER="ubuntu"

# Kubernetes minor version. The pkgs.k8s.io repo is per-minor, so this selects
# both the repository and the pinned packages. Match your control plane.
K8S_MINOR="1.32"

# Public key installed into the template. REQUIRED — set it here or export it.
#   SSH_PUBKEY='ssh-ed25519 AAAAC3Nza... you@host' ./this-script.sh
SSH_PUBKEY="${SSH_PUBKEY:-}"

# A random cloud-init password is generated and saved alongside the template.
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

  SSH_PUBKEY='ssh-ed25519 AAAAC3Nza... you@host' ./ubuntu-noble-cloudinit-k8s-template.sh

MSG
  exit 1
fi

# Written and read from the same path — the original wrote ./ssh.pub but told
# qm to read ~/ssh.pub, silently installing a stale key or none at all.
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

# Written with an expanding heredoc so ${K8S_MINOR} is substituted here, on the
# node. Anything the guest must expand at boot is escaped as \$.
cat <<EOF | tee /var/lib/vz/snippets/ubuntu_k8s.yaml
#cloud-config
package_update: true
package_upgrade: true
packages:
  - apt-transport-https
  - ca-certificates
  - curl
  - gnupg2
  - lsb-release
  - software-properties-common
  - qemu-guest-agent
  - htop

write_files:
  - path: /etc/sysctl.d/99-k8s.conf
    permissions: "0644"
    content: |
      net.bridge.bridge-nf-call-iptables  = 1
      net.bridge.bridge-nf-call-ip6tables = 1
      net.ipv4.ip_forward                 = 1

  # Both modules in one file. Writing them with two '>' redirections — easy to
  # do by accident — leaves only the second, so overlay never loads at boot.
  - path: /etc/modules-load.d/k8s.conf
    permissions: "0644"
    content: |
      overlay
      br_netfilter

runcmd:
  # Swap must stay off across reboots, and this template reboots at the end.
  # 'swapoff -a' alone does not survive that, so persist it in fstab as well.
  - swapoff -a
  - sed -i -E 's@^([^#].*[[:space:]]swap[[:space:]])@#\\1@' /etc/fstab || true
  - systemctl mask swap.target || true

  - modprobe overlay
  - modprobe br_netfilter
  - sysctl --system

  - systemctl enable --now qemu-guest-agent

  # Docker's repo provides containerd.io, so it must be configured before the
  # package is requested. Listing containerd.io under 'packages:' above would
  # run long before this and fail.
  - install -m 0755 -d /etc/apt/keyrings
  - curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
  - chmod a+r /etc/apt/keyrings/docker.asc
  - echo "deb [arch=amd64 signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu \$(lsb_release -cs) stable" > /etc/apt/sources.list.d/docker.list
  - apt-get update
  - apt-get install -y containerd.io
  - mkdir -p /etc/containerd
  - containerd config default | tee /etc/containerd/config.toml
  - sed -i 's/SystemdCgroup = false/SystemdCgroup = true/' /etc/containerd/config.toml
  - systemctl restart containerd
  - systemctl enable containerd

  # Tailscale
  - curl -fsSL https://pkgs.tailscale.com/stable/ubuntu/noble.noarmor.gpg -o /usr/share/keyrings/tailscale-archive-keyring.gpg
  - curl -fsSL https://pkgs.tailscale.com/stable/ubuntu/noble.tailscale-keyring.list -o /etc/apt/sources.list.d/tailscale.list
  - apt-get update
  - apt-get install -y tailscale

  # Kubernetes ${K8S_MINOR}
  - curl -fsSL https://pkgs.k8s.io/core:/stable:/v${K8S_MINOR}/deb/Release.key | gpg --dearmor -o /etc/apt/keyrings/kubernetes-apt-keyring.gpg
  - echo "deb [signed-by=/etc/apt/keyrings/kubernetes-apt-keyring.gpg] https://pkgs.k8s.io/core:/stable:/v${K8S_MINOR}/deb/ /" > /etc/apt/sources.list.d/kubernetes.list
  - apt-get update
  - apt-get install -y 'kubelet=${K8S_MINOR}.*' 'kubeadm=${K8S_MINOR}.*' 'kubectl=${K8S_MINOR}.*'
  - apt-mark hold kubelet kubeadm kubectl
  - systemctl enable kubelet

  # (Optional) join your tailnet by uncommenting and supplying an auth key.
  # Never bake a key into the template itself — every clone would inherit it.
  #- tailscale up --authkey=tskey-...

  - reboot
EOF

qm set "$VMID" --cicustom "vendor=local:snippets/ubuntu_k8s.yaml"
qm set "$VMID" --tags ubuntu-template,noble,cloudinit,k8s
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
echo "Kubernetes: v${K8S_MINOR} (held with apt-mark)"
echo "Credentials written to ${CRED_FILE}"
echo
echo "Clone it:"
echo "  qm clone ${VMID} 123 --name k8s-control-plane --full"
echo "  qm resize 123 scsi0 +20G"
echo "  qm start 123"
echo
echo "Then on the first node: kubeadm init --pod-network-cidr=10.244.0.0/16"
