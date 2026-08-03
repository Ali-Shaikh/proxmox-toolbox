#!/usr/bin/env bash
# Shared helpers for the Proxmox cloud-image template builder.
# Sourced by build-template.sh — not meant to be run directly.

# ------------------------------------------------------------------ output ---
if [[ -t 1 ]]; then
  RD=$'\033[31m'; GN=$'\033[32m'; YW=$'\033[33m'; BL=$'\033[34m'
  BD=$'\033[1m'; DM=$'\033[2m'; CL=$'\033[0m'
else
  RD=''; GN=''; YW=''; BL=''; BD=''; DM=''; CL=''
fi

info() { printf '%s\n' "${BL}==>${CL} ${BD}$*${CL}"; }
step() { printf '%s\n' "    ${DM}$*${CL}"; }
ok()   { printf '%s\n' "${GN} ✓ ${CL} $*"; }
warn() { printf '%s\n' "${YW} ! ${CL} $*" >&2; }
die()  { printf '%s\n' "${RD} ✗ ${CL} $*" >&2; exit 1; }

# --------------------------------------------------------------- preflight ---
require_root() {
  [[ $EUID -eq 0 ]] || die "must run as root on the Proxmox VE node"
}

require_pve() {
  command -v qm >/dev/null 2>&1 || die "'qm' not found — run this on a Proxmox VE node"
  command -v pvesm >/dev/null 2>&1 || die "'pvesm' not found — run this on a Proxmox VE node"
}

# libguestfs is what makes bake-time provisioning possible. Install on demand.
require_libguestfs() {
  if command -v virt-customize >/dev/null 2>&1 &&
     command -v virt-resize >/dev/null 2>&1 &&
     command -v guestfish >/dev/null 2>&1; then
    return 0
  fi
  info "Installing libguestfs-tools"
  apt-get -qq update >/dev/null
  apt-get -qq install -y libguestfs-tools >/dev/null ||
    die "failed to install libguestfs-tools"
  ok "Installed libguestfs-tools"
}

# Proxmox defaults every VM to kvm=1. On a node without hardware virtualisation
# — VT-x/AMD-V off in the BIOS, or a nested PVE whose host does not pass it
# through — such a VM fails to start with:
#   "KVM virtualisation configured, but not available"
kvm_available() {
  [[ -e /dev/kvm && -r /dev/kvm ]]
}

# Sets USE_KVM. Deliberately does not pick for you: a template built with
# kvm=0 is dramatically slower, and the real fix is usually a BIOS setting
# rather than a build flag. Ask, or refuse to guess.
prompt_kvm_decision() {
  local warning="This node has no /dev/kvm, so hardware virtualisation is unavailable.

That usually means VT-x/AMD-V is switched off in the BIOS, or this is a
nested Proxmox whose host does not pass virtualisation through.

Building anyway works, but clones run under software emulation (kvm=0,
cpu=qemu64) and will be substantially slower.

Build for software emulation?"

  if [[ ! -t 0 ]]; then
    die "no /dev/kvm on this node, and no terminal to ask on.
     Re-run stating what you want:
       --no-kvm   build for software emulation (slow)
       --kvm      build for KVM anyway (for a node you are about to fix)"
  fi

  if command -v whiptail >/dev/null 2>&1; then
    if whiptail --backtitle "Proxmox template builder" \
      --title "No hardware virtualisation" \
      --yes-button "Build emulated" --no-button "Abort" \
      --yesno "$warning" 20 72; then
      USE_KVM=no
    else
      die "aborted — enable VT-x/AMD-V and re-run, or pass --no-kvm explicitly"
    fi
    return 0
  fi

  printf '\n%s\n' "$warning" >&2
  local answer
  read -r -p "  Build for software emulation? [y/N] " answer
  case "$answer" in
  [Yy] | [Yy][Ee][Ss]) USE_KVM=no ;;
  *) die "aborted — enable VT-x/AMD-V and re-run, or pass --no-kvm explicitly" ;;
  esac
}

host_arch() {
  local a
  a=$(dpkg --print-architecture 2>/dev/null || uname -m)
  case "$a" in
    amd64 | x86_64) echo amd64 ;;
    arm64 | aarch64) echo arm64 ;;
    *) die "unsupported architecture: $a (need amd64 or arm64)" ;;
  esac
}

# ------------------------------------------------------------- os catalogue ---
# Populates: OS_ID OS_VER OS_CODENAME OS_LABEL IMAGE_URL SUMS_URL SUMS_ALGO
os_meta() {
  local key="$1" arch="$2"
  case "$key" in
  debian13)
    OS_ID=debian; OS_VER=13; OS_CODENAME=trixie; OS_LABEL="Debian 13 (Trixie)"
    IMAGE_URL="https://cloud.debian.org/images/cloud/trixie/latest/debian-13-generic-${arch}.qcow2"
    SUMS_URL="https://cloud.debian.org/images/cloud/trixie/latest/SHA512SUMS"
    SUMS_ALGO=sha512
    ;;
  debian12)
    OS_ID=debian; OS_VER=12; OS_CODENAME=bookworm; OS_LABEL="Debian 12 (Bookworm)"
    IMAGE_URL="https://cloud.debian.org/images/cloud/bookworm/latest/debian-12-generic-${arch}.qcow2"
    SUMS_URL="https://cloud.debian.org/images/cloud/bookworm/latest/SHA512SUMS"
    SUMS_ALGO=sha512
    ;;
  ubuntu2404)
    OS_ID=ubuntu; OS_VER=24.04; OS_CODENAME=noble; OS_LABEL="Ubuntu 24.04 LTS (Noble)"
    IMAGE_URL="https://cloud-images.ubuntu.com/noble/current/noble-server-cloudimg-${arch}.img"
    SUMS_URL="https://cloud-images.ubuntu.com/noble/current/SHA256SUMS"
    SUMS_ALGO=sha256
    ;;
  ubuntu2204)
    OS_ID=ubuntu; OS_VER=22.04; OS_CODENAME=jammy; OS_LABEL="Ubuntu 22.04 LTS (Jammy)"
    IMAGE_URL="https://cloud-images.ubuntu.com/jammy/current/jammy-server-cloudimg-${arch}.img"
    SUMS_URL="https://cloud-images.ubuntu.com/jammy/current/SHA256SUMS"
    SUMS_ALGO=sha256
    ;;
  *)
    die "unknown --os '$key' (valid: debian13, debian12, ubuntu2404, ubuntu2204)"
    ;;
  esac
}

# ------------------------------------------------------------------ images ---
IMAGE_CACHE="/var/lib/vz/template/cloudimg"

# Downloads to the cache and verifies against the distro's published sums.
# Neither of the scripts this replaces verified anything they downloaded.
#
# Sets FETCHED_IMAGE rather than echoing the path, so that progress output is
# free to go to stdout without ending up in the caller's variable.
FETCHED_IMAGE=""
fetch_image() {
  local url="$1" sums_url="$2" algo="$3"
  local base cached
  base="$(basename "$url")"
  cached="${IMAGE_CACHE}/${base}"
  mkdir -p "$IMAGE_CACHE"

  if [[ -s $cached ]]; then
    step "using cached ${base}"
  else
    step "downloading ${base}"
    curl -f#SL -o "${cached}.part" "$url" || die "download failed: $url"
    mv "${cached}.part" "$cached"
  fi

  FETCHED_IMAGE="$cached"

  # Verification fails closed. Anything that reaches virt-customize is baked
  # into a template and cloned indefinitely, so "could not check" must not be
  # treated the same as "checked and fine".
  local sums expected actual
  if ! sums=$(curl -fsSL "$sums_url" 2>/dev/null); then
    if [[ ${ALLOW_UNVERIFIED_IMAGE:-no} == yes ]]; then
      warn "could not fetch ${sums_url} — continuing UNVERIFIED as requested"
      return 0
    fi
    FETCHED_IMAGE=""
    die "could not fetch the checksum manifest: ${sums_url}
     ${base} has not been verified, so the build stops rather than baking an
     unchecked image into a template. Retry, or pass --allow-unverified-image
     if you genuinely cannot reach the manifest."
  fi
  # Debian writes "hash  name", Ubuntu writes "hash *name".
  expected=$(printf '%s\n' "$sums" | awk -v f="$base" '{gsub(/^\*/,"",$2)} $2==f {print $1; exit}')
  if [[ -z $expected ]]; then
    if [[ ${ALLOW_UNVERIFIED_IMAGE:-no} == yes ]]; then
      warn "${base} not listed in the manifest — continuing UNVERIFIED as requested"
      return 0
    fi
    FETCHED_IMAGE=""
    die "${base} is not listed in ${sums_url}
     That usually means the image URL and the manifest have drifted apart.
     Pass --allow-unverified-image only if you are certain the image is sound."
  fi
  step "verifying ${algo}sum"
  actual=$("${algo}sum" "$cached" | awk '{print $1}')
  if [[ $expected != "$actual" ]]; then
    rm -f "$cached"
    FETCHED_IMAGE=""
    die "checksum mismatch for ${base} (cached copy deleted, re-run to retry)"
  fi
  step "checksum verified"
}

# --------------------------------------------------------------- vm plumbing ---
next_free_vmid() {
  local id
  if id=$(pvesh get /cluster/nextid 2>/dev/null); then
    printf '%s' "$id"
    return 0
  fi
  for ((id = 9000; id < 999999; id++)); do
    vmid_in_use "$id" || { printf '%s' "$id"; return 0; }
  done
  die "could not find a free VMID"
}

vmid_in_use() {
  local id="$1"
  qm status "$id" &>/dev/null || pct status "$id" &>/dev/null
}

# Storage must support 'images'. Non-interactive when there is exactly one
# candidate or --storage was given; prompts only when it genuinely has to.
select_storage() {
  local preset="${1:-}"
  local -a candidates=()
  mapfile -t candidates < <(pvesm status -content images 2>/dev/null | awk 'NR>1 {print $1}')

  ((${#candidates[@]})) || die "no storage on this node accepts VM images"

  if [[ -n $preset ]]; then
    local s
    for s in "${candidates[@]}"; do
      [[ $s == "$preset" ]] && { printf '%s' "$preset"; return 0; }
    done
    die "storage '$preset' not found or does not accept images (available: ${candidates[*]})"
  fi

  if ((${#candidates[@]} == 1)); then
    printf '%s' "${candidates[0]}"
    return 0
  fi

  if [[ -t 0 ]] && command -v whiptail >/dev/null 2>&1; then
    local -a menu=() s
    for s in "${candidates[@]}"; do
      menu+=("$s" "$(pvesm status -storage "$s" | awk 'NR>1 {printf "type=%s", $2}')" OFF)
    done
    local choice
    choice=$(whiptail --title "Storage" --radiolist \
      "Select storage for the template disk" 16 60 6 "${menu[@]}" 3>&1 1>&2 2>&3) ||
      die "cancelled"
    printf '%s' "$choice"
    return 0
  fi

  die "multiple storages available — pass --storage (one of: ${candidates[*]})"
}

# Sets: DISK_FORMAT_ARG DISK_OPTS
# Thin/discard only makes sense on block-backed storage; file-backed storage
# gets qcow2 and no discard flags.
storage_profile() {
  local storage="$1" type
  type=$(pvesm status -storage "$storage" | awk 'NR>1 {print $2}')
  case "$type" in
  nfs | dir | cifs | glusterfs)
    DISK_FORMAT_ARG="--format qcow2"
    DISK_OPTS="discard=on"
    ;;
  btrfs)
    DISK_FORMAT_ARG="--format raw"
    DISK_OPTS="discard=on"
    ;;
  *) # lvm, lvmthin, zfspool, rbd, …
    DISK_FORMAT_ARG="--format raw"
    DISK_OPTS="discard=on,ssd=1"
    ;;
  esac
  step "storage '${storage}' is type ${type}"
}

# PVE 8+ prefers `qm disk import`; older releases only have `qm importdisk`.
import_disk() {
  local vmid="$1" file="$2" storage="$3" fmt="$4"
  if qm disk import --help >/dev/null 2>&1; then
    # shellcheck disable=SC2086
    qm disk import "$vmid" "$file" "$storage" $fmt >/dev/null
  else
    # shellcheck disable=SC2086
    qm importdisk "$vmid" "$file" "$storage" $fmt >/dev/null
  fi
}

# Reading the unused slot back out of the config is more reliable than
# scraping the import command's stdout.
imported_disk_ref() {
  local vmid="$1"
  qm config "$vmid" | awk '/^unused[0-9]+:/ {print $2; exit}'
}

# ------------------------------------------------------------------ secrets ---
random_password() {
  if command -v openssl >/dev/null 2>&1; then
    openssl rand -base64 18
    return 0
  fi
  # dd rather than head, so the producer is not killed by SIGPIPE under pipefail.
  LC_ALL=C tr -dc 'A-Za-z0-9@%+=' </dev/urandom 2>/dev/null | dd bs=1 count=24 2>/dev/null
}

# ------------------------------------------------------------------ ssh keys ---
# Never write a placeholder key file — that silently produces templates nobody
# can log into. Either we find a real key or we say so.
SSH_KEY_LINE_RE='^(ssh-(rsa|ed25519|dss)|ecdsa-|sk-)'

# An inline key starts with a key type *and* contains whitespace; a filesystem
# path realistically does neither, so the two never get confused.
is_inline_key() {
  [[ $1 == ssh-* || $1 == ecdsa-* || $1 == sk-* ]] && [[ $1 == *[[:space:]]* ]]
}

# Accepts any mix of inline keys and file paths, in any order, and reduces them
# to a single file for `qm set --sshkeys`.
#
# Sets RESOLVED_SSH_KEYS. If it had to combine inputs it also sets
# TMP_SSH_KEYFILE, which the caller is responsible for removing.
RESOLVED_SSH_KEYS=""
TMP_SSH_KEYFILE=""
resolve_ssh_keys() {
  local -a inputs=("$@")
  local -a lines=()
  local v

  # Nothing given — fall back to whatever root already has.
  if ((${#inputs[@]} == 0)); then
    for v in /root/.ssh/id_ed25519.pub /root/.ssh/id_rsa.pub \
             /root/.ssh/id_ecdsa.pub /root/.ssh/authorized_keys; do
      if [[ -s $v ]] && grep -qE "$SSH_KEY_LINE_RE" "$v"; then
        RESOLVED_SSH_KEYS="$v"
        return 0
      fi
    done
    return 1
  fi

  for v in "${inputs[@]}"; do
    if is_inline_key "$v"; then
      lines+=("$v")
    elif [[ -r $v ]]; then
      grep -qE "$SSH_KEY_LINE_RE" "$v" ||
        die "'$v' contains no OpenSSH public key"
      mapfile -t -O "${#lines[@]}" lines < <(grep -E "$SSH_KEY_LINE_RE" "$v")
    elif [[ -e $v ]]; then
      die "ssh key file not readable: $v"
    else
      die "--ssh-key '${v:0:40}…' is neither a readable file nor an inline key.
     Inline keys look like: ssh-ed25519 AAAAC3Nza... you@host"
    fi
  done

  ((${#lines[@]})) || die "no usable SSH public keys among the --ssh-key values"

  # A single file can be handed to qm as-is; anything else gets combined.
  if ((${#inputs[@]} == 1)) && ! is_inline_key "${inputs[0]}"; then
    RESOLVED_SSH_KEYS="${inputs[0]}"
    return 0
  fi

  TMP_SSH_KEYFILE="$(mktemp /tmp/pve-template-keys.XXXXXX)"
  chmod 600 "$TMP_SSH_KEYFILE"
  printf '%s\n' "${lines[@]}" >"$TMP_SSH_KEYFILE"
  RESOLVED_SSH_KEYS="$TMP_SSH_KEYFILE"
}

# ------------------------------------------------------- guest script pieces ---
# Emitted last, after the profile has run. Everything here exists to make the
# image safe to clone: shared machine-ids and SSH host keys across clones are
# the classic golden-image mistakes.
emit_generalise() {
  cat <<'GENERALISE'

# ---------------------------------------------------------------------------
# Generalise for templating
# ---------------------------------------------------------------------------
apt-get -y autoremove --purge
apt-get clean
rm -rf /var/lib/apt/lists/*

# Reset cloud-init so every clone runs a first boot of its own.
cloud-init clean --logs --seed 2>/dev/null || true
rm -rf /var/lib/cloud/instances/* /var/lib/cloud/instance 2>/dev/null || true

# Host keys must be unique per clone; cloud-init regenerates these on boot.
rm -f /etc/ssh/ssh_host_*

# An empty (but present) machine-id makes systemd generate a fresh one, which
# in turn stops every clone requesting the same DHCP lease.
truncate -s 0 /etc/machine-id
rm -f /var/lib/dbus/machine-id
ln -sf /etc/machine-id /var/lib/dbus/machine-id

# Shrink and scrub.
find /var/log -type f -exec truncate -s 0 {} \; 2>/dev/null || true
rm -rf /tmp/* /var/tmp/* 2>/dev/null || true
rm -f /root/.bash_history /home/*/.bash_history 2>/dev/null || true
GENERALISE
}
