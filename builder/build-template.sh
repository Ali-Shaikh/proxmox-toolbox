#!/usr/bin/env bash
#
# build-template.sh — build a Proxmox VE cloud-image template with the
# software baked into the disk at build time.
#
# The pipeline is:
#
#   download + verify → virt-resize → virt-customize (install) → generalise
#   → qm create → import → qm template
#
# Clones therefore boot ready in seconds, pin identical package versions, and
# do not need network access to become useful. Cloud-init is left to do only
# what it is good at: hostname, SSH keys, network and user setup.
#
# Run this on the Proxmox VE node, as root.

set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"
# shellcheck source=lib/bake-helpers.sh
source "${SCRIPT_DIR}/lib/bake-helpers.sh"

# --------------------------------------------------------------- defaults ---
PROFILE=""
OS_KEY=""
VMID=""
TPL_NAME=""
STORAGE=""
DISK_SIZE=""
MEMORY=""
CORES=""
SOCKETS=1
BRIDGE="vmbr0"
VLAN=""
CIUSER=""
SSH_KEY_INPUTS=()
SSH_KEY_FILE=""
SET_PASSWORD=yes
ALLOW_REPLACE=no
KEEP_IMAGES=no
ONBOOT=1
USE_KVM=auto
ALLOW_UNVERIFIED_IMAGE=no

CREATED_VMID=""
WORKDIR=""

usage() {
  cat <<EOF
${BD}build-template.sh${CL} — bake a Proxmox VE cloud-image template

${BD}Usage${CL}
  ./build-template.sh --profile <name> [options]

${BD}Required${CL}
  --profile NAME     profile to bake (see profiles/): $(list_profiles | tr '\n' ' ')

${BD}Options${CL}
  --os KEY           debian13 | debian12 | ubuntu2404 | ubuntu2204
                     (default: the profile's own preference)
  --vmid ID          template VMID           (default: next free)
  --name NAME        template name           (default: derived from profile+OS)
  --storage NAME     target storage          (default: auto / prompt)
  --disk SIZE        final disk size, e.g. 20G
  --memory MB        RAM for clones
  --cores N          cores per socket
  --sockets N        CPU sockets             (default: 1)
  --bridge NAME      network bridge          (default: vmbr0)
  --vlan TAG         VLAN tag                (default: none)
  --ciuser NAME      cloud-init user         (default: the distro's own)
  --ssh-key KEY      public key to install — either a file path or the key
                     itself in quotes. Repeatable; all keys are installed.
                     (default: auto-discovered from /root/.ssh)
  --no-password      SSH-key-only; do not set a cloud-init password
  --no-onboot        do not mark clones to start on node boot
  --no-kvm           build for a node without hardware virtualisation
                     (kvm=0 + an emulatable CPU; slow but it boots)
  --kvm              build for KVM even if /dev/kvm is not visible now
                     Without either flag: KVM if /dev/kvm exists, otherwise
                     you are asked. Nothing is chosen for you.
  --replace          destroy an existing VM/template at --vmid first
  --keep-images      keep intermediate images for inspection
  --allow-unverified-image
                     proceed when the distro's checksum manifest cannot be
                     fetched or does not list the image. Off by default:
                     an unverified image would be baked into every clone.
  -h, --help         this message

${BD}Examples${CL}
  ./build-template.sh --profile docker
  ./build-template.sh --profile k8s --os ubuntu2404 --disk 40G --memory 4096
  ./build-template.sh --profile base --vmid 9000 --storage local-zfs --replace
EOF
}

list_profiles() {
  local f
  for f in "${SCRIPT_DIR}"/profiles/*.sh; do
    [[ -e $f ]] || continue
    basename "$f" .sh
  done
}

# ----------------------------------------------------------------- cleanup ---
on_err() {
  printf '\n%s\n' "${RD} ✗ ${CL} failed at line $1: ${DM}$2${CL} (exit $3)" >&2
}

on_exit() {
  local rc=$?
  set +e
  trap - ERR
  if [[ -n $WORKDIR && -d $WORKDIR && $KEEP_IMAGES == no ]]; then
    rm -rf "$WORKDIR"
  fi
  if [[ -n ${TMP_SSH_KEYFILE:-} && -e ${TMP_SSH_KEYFILE:-} ]]; then
    rm -f "$TMP_SSH_KEYFILE"
  fi
  if ((rc != 0)) && [[ -n $CREATED_VMID ]]; then
    warn "removing partially built VM ${CREATED_VMID}"
    qm destroy "$CREATED_VMID" --purge >/dev/null 2>&1
  fi
  exit "$rc"
}

trap 'on_err "$LINENO" "$BASH_COMMAND" "$?"' ERR
trap on_exit EXIT

# --------------------------------------------------------------- arguments ---
while (($#)); do
  case "$1" in
  --profile) PROFILE="${2:?--profile needs a value}"; shift 2 ;;
  --os) OS_KEY="${2:?--os needs a value}"; shift 2 ;;
  --vmid) VMID="${2:?--vmid needs a value}"; shift 2 ;;
  --name) TPL_NAME="${2:?--name needs a value}"; shift 2 ;;
  --storage) STORAGE="${2:?--storage needs a value}"; shift 2 ;;
  --disk) DISK_SIZE="${2:?--disk needs a value}"; shift 2 ;;
  --memory) MEMORY="${2:?--memory needs a value}"; shift 2 ;;
  --cores) CORES="${2:?--cores needs a value}"; shift 2 ;;
  --sockets) SOCKETS="${2:?--sockets needs a value}"; shift 2 ;;
  --bridge) BRIDGE="${2:?--bridge needs a value}"; shift 2 ;;
  --vlan) VLAN="${2:?--vlan needs a value}"; shift 2 ;;
  --ciuser) CIUSER="${2:?--ciuser needs a value}"; shift 2 ;;
  --ssh-key) SSH_KEY_INPUTS+=("${2:?--ssh-key needs a value}"); shift 2 ;;
  --no-password) SET_PASSWORD=no; shift ;;
  --no-onboot) ONBOOT=0; shift ;;
  --no-kvm) USE_KVM=no; shift ;;
  --kvm) USE_KVM=yes; shift ;;
  --replace) ALLOW_REPLACE=yes; shift ;;
  --keep-images) KEEP_IMAGES=yes; shift ;;
  --allow-unverified-image) ALLOW_UNVERIFIED_IMAGE=yes; shift ;;
  -h | --help) usage; exit 0 ;;
  *) usage >&2; die "unknown argument: $1" ;;
  esac
done

[[ -n $PROFILE ]] || { usage >&2; exit 1; }

# --------------------------------------------------------------- preflight ---
require_root
require_pve

PROFILE_FILE="${SCRIPT_DIR}/profiles/${PROFILE}.sh"
[[ -r $PROFILE_FILE ]] ||
  die "no such profile '${PROFILE}' (available: $(list_profiles | tr '\n' ' '))"
# shellcheck source=/dev/null
source "$PROFILE_FILE"

ARCH="$(host_arch)"

# Profile defaults fill in anything not given on the command line.
OS_KEY="${OS_KEY:-${PROFILE_OS:-debian13}}"
DISK_SIZE="${DISK_SIZE:-${PROFILE_DISK:-20G}}"
MEMORY="${MEMORY:-${PROFILE_MEMORY:-2048}}"
CORES="${CORES:-${PROFILE_CORES:-2}}"
CIUSER="${CIUSER:-}"

if [[ $DISK_SIZE =~ ^[0-9]+$ ]]; then DISK_SIZE="${DISK_SIZE}G"; fi
[[ $DISK_SIZE =~ ^[0-9]+[GgMmTt]$ ]] || die "--disk must look like 20G"
[[ $MEMORY =~ ^[1-9][0-9]*$ ]] || die "--memory must be a positive integer (MiB)"
[[ $CORES =~ ^[1-9][0-9]*$ ]] || die "--cores must be a positive integer"
[[ $SOCKETS =~ ^[1-9][0-9]*$ ]] || die "--sockets must be a positive integer"
if [[ -n $VLAN ]]; then
  [[ $VLAN =~ ^[0-9]+$ ]] && ((VLAN >= 1 && VLAN <= 4094)) ||
    die "--vlan must be between 1 and 4094"
fi

os_meta "$OS_KEY" "$ARCH"
CIUSER="${CIUSER:-$OS_ID}"
TPL_NAME="${TPL_NAME:-${OS_ID}-${OS_VER//./}-${PROFILE}-template}"
# Proxmox names must be DNS-ish.
TPL_NAME="$(printf '%s' "${TPL_NAME,,}" | tr -cs 'a-z0-9-' '-' | sed 's/^-//;s/-$//')"

# --- VMID: never destroy anything without being told to ---------------------
if [[ -z $VMID ]]; then
  VMID="$(next_free_vmid)"
elif vmid_in_use "$VMID"; then
  if [[ $ALLOW_REPLACE == yes ]]; then
    warn "VMID ${VMID} is in use and will be destroyed (--replace)"
    qm destroy "$VMID" --purge >/dev/null 2>&1 ||
      die "could not destroy existing VM ${VMID}"
  else
    die "VMID ${VMID} is already in use — pass --replace to overwrite it"
  fi
fi
[[ $VMID =~ ^[0-9]+$ ]] && ((VMID >= 100)) || die "--vmid must be a number >= 100"

STORAGE="$(select_storage "$STORAGE")"
storage_profile "$STORAGE"

if ! resolve_ssh_keys ${SSH_KEY_INPUTS[@]+"${SSH_KEY_INPUTS[@]}"}; then
  die "no SSH public key found in /root/.ssh.
     Pass a key with either form:
       --ssh-key /path/to/key.pub
       --ssh-key 'ssh-ed25519 AAAAC3Nza... you@host'
     or create one with:
       ssh-keygen -t ed25519"
fi
SSH_KEY_FILE="$RESOLVED_SSH_KEYS"
SSH_KEY_COUNT="$(grep -cE "$SSH_KEY_LINE_RE" "$SSH_KEY_FILE")"
if [[ -n $TMP_SSH_KEYFILE ]]; then
  SSH_KEY_SOURCE="the command line"
elif ((${#SSH_KEY_INPUTS[@]})); then
  SSH_KEY_SOURCE="$SSH_KEY_FILE"
else
  SSH_KEY_SOURCE="$SSH_KEY_FILE ${DM}(auto-discovered)${CL}"
fi

# Settle this before building, not after a clone refuses to start. An explicit
# --kvm/--no-kvm is taken at face value; otherwise this asks rather than
# choosing a slow build on your behalf.
if [[ $USE_KVM == auto ]]; then
  if kvm_available; then
    USE_KVM=yes
  else
    prompt_kvm_decision
  fi
fi

require_libguestfs

cat <<EOF

  ${BD}Template${CL}   ${TPL_NAME}  (VMID ${VMID})
  ${BD}Profile${CL}    ${PROFILE} — ${PROFILE_DESC:-no description}
  ${BD}OS${CL}         ${OS_LABEL} ${ARCH}
  ${BD}Storage${CL}    ${STORAGE}
  ${BD}Hardware${CL}   ${SOCKETS} socket(s) × ${CORES} core(s), ${MEMORY} MiB, ${DISK_SIZE} disk
  ${BD}Virt${CL}       $([[ $USE_KVM == yes ]] && echo "KVM, cpu=host" || echo "${YW}emulated (kvm=0, cpu=qemu64)${CL}")
  ${BD}Network${CL}    ${BRIDGE}${VLAN:+ (VLAN ${VLAN})}
  ${BD}Cloud-init${CL} user '${CIUSER}', ${SSH_KEY_COUNT} SSH key(s) from ${SSH_KEY_SOURCE}

EOF

# ------------------------------------------------------------------- image ---
info "Fetching base image"
fetch_image "$IMAGE_URL" "$SUMS_URL" "$SUMS_ALGO"
SRC_IMAGE="$FETCHED_IMAGE"
ok "Base image ready"

WORKDIR="$(mktemp -d /var/tmp/pve-template.XXXXXX)"
BAKED="${WORKDIR}/baked.qcow2"

# libguestfs on a PVE node is happiest talking to KVM directly.
export LIBGUESTFS_BACKEND=direct

# --- grow the image before installing anything ------------------------------
# qemu-img resize alone would grow the container but leave the filesystem at
# its original ~2 GiB, which is not enough room to install into. virt-resize
# grows the partition and the filesystem together, offline.
info "Expanding image to ${DISK_SIZE}"
SRC_BYTES="$(qemu-img info "$SRC_IMAGE" | sed -n 's/.*(\([0-9]\{1,\}\) bytes).*/\1/p' | head -1)"
case "${DISK_SIZE^^}" in
*G) TGT_BYTES=$((${DISK_SIZE%[GgMmTt]} * 1024 ** 3)) ;;
*M) TGT_BYTES=$((${DISK_SIZE%[GgMmTt]} * 1024 ** 2)) ;;
*T) TGT_BYTES=$((${DISK_SIZE%[GgMmTt]} * 1024 ** 4)) ;;
esac
if ((TGT_BYTES <= SRC_BYTES)); then
  die "--disk ${DISK_SIZE} is not larger than the base image ($((SRC_BYTES / 1024 / 1024)) MiB)"
fi

ROOT_DEV="$(guestfish --ro -a "$SRC_IMAGE" run : inspect-os 2>/dev/null | head -n1 | tr -d '[:space:]')"
[[ -n $ROOT_DEV ]] || die "could not identify the root filesystem in ${SRC_IMAGE##*/}"
step "root filesystem is ${ROOT_DEV}"

qemu-img create -f qcow2 "$BAKED" "$DISK_SIZE" >/dev/null
if [[ $ROOT_DEV == /dev/[sv]d[a-z][0-9]* || $ROOT_DEV == /dev/nvme*p[0-9]* ]]; then
  virt-resize --quiet --expand "$ROOT_DEV" "$SRC_IMAGE" "$BAKED"
else
  # LVM-rooted images need the logical volume expanded instead.
  virt-resize --quiet --lv-expand "$ROOT_DEV" "$SRC_IMAGE" "$BAKED"
fi
ok "Expanded to ${DISK_SIZE}"

# --- assemble one provisioning script ---------------------------------------
# Every virt-customize invocation boots a libguestfs appliance, so doing this
# as a single --run is dramatically faster than a chain of --run-command calls.
PROVISION="${WORKDIR}/provision.sh"
{
  cat <<'HDR'
#!/bin/bash
set -euxo pipefail
export DEBIAN_FRONTEND=noninteractive
. /etc/os-release
HDR

  BASE_PACKAGES="qemu-guest-agent cloud-init ca-certificates curl gnupg"
  printf 'apt-get update\n'
  printf 'apt-get install -y --no-install-recommends %s %s\n' \
    "$BASE_PACKAGES" "${PROFILE_PACKAGES:-}"
  printf 'systemctl enable qemu-guest-agent\n'

  if declare -F profile_bake >/dev/null; then
    printf '\n# --- profile: %s ---\n' "$PROFILE"
    profile_bake
  fi

  emit_generalise
} >"$PROVISION"
chmod +x "$PROVISION"

info "Baking ${PROFILE} into the image (this is the slow part)"
step "installing packages, then generalising for clone safety"
virt-customize -a "$BAKED" \
  --smp 4 --memsize 2048 \
  --run "$PROVISION" ||
  die "virt-customize failed — re-run with --keep-images and inspect ${WORKDIR}"
ok "Image baked"

# -------------------------------------------------------------- create vm ---
info "Creating VM shell ${VMID}"

QM_CREATE=(
  qm create "$VMID"
  --name "$TPL_NAME"
  --ostype l26
  --memory "$MEMORY"
  --sockets "$SOCKETS"
  --cores "$CORES"
  --agent enabled=1
  --scsihw virtio-scsi-pci
  --vga serial0 --serial0 socket
  --net0 "virtio,bridge=${BRIDGE}${VLAN:+,tag=${VLAN}}"
  --onboot "$ONBOOT"
  --tablet 0
)

if [[ $ARCH == arm64 ]]; then
  QM_CREATE+=(--bios ovmf --machine virt)
else
  QM_CREATE+=(--bios ovmf --machine q35)
  if [[ $USE_KVM == no ]]; then
    # 'host' passes the physical CPU through and cannot work under emulation,
    # so the model has to change at the same time as kvm is turned off.
    QM_CREATE+=(--kvm 0 --cpu qemu64)
  else
    QM_CREATE+=(--cpu host)
  fi
fi

"${QM_CREATE[@]}" >/dev/null
CREATED_VMID="$VMID"
qm set "$VMID" --efidisk0 "${STORAGE}:0,efitype=4m,pre-enrolled-keys=0" >/dev/null
ok "Created VM shell"

# ------------------------------------------------------------ import disk ---
info "Importing baked disk into ${STORAGE}"
import_disk "$VMID" "$BAKED" "$STORAGE" "$DISK_FORMAT_ARG"
DISK_REF="$(imported_disk_ref "$VMID")"
[[ -n $DISK_REF ]] || die "could not find the imported disk on VM ${VMID}"
qm set "$VMID" --scsi0 "${DISK_REF},${DISK_OPTS}" >/dev/null
qm set "$VMID" --boot order=scsi0 >/dev/null
ok "Imported ${DISK_REF}"

# ------------------------------------------------------------- cloud-init ---
info "Configuring cloud-init"

# ide2 is the conventional slot; the virt machine type has no IDE bus.
if [[ $ARCH == arm64 ]] || ! qm set "$VMID" --ide2 "${STORAGE}:cloudinit" >/dev/null 2>&1; then
  qm set "$VMID" --scsi1 "${STORAGE}:cloudinit" >/dev/null
fi

qm set "$VMID" --ciuser "$CIUSER" >/dev/null
qm set "$VMID" --sshkeys "$SSH_KEY_FILE" >/dev/null
qm set "$VMID" --ipconfig0 ip=dhcp >/dev/null

# The whole point of baking is that clones do not spend their first boot
# talking to package mirrors, so the cloud-init upgrade pass is off.
qm set "$VMID" --ciupgrade 0 >/dev/null 2>&1 || true

CRED_FILE=""
if [[ $SET_PASSWORD == yes ]]; then
  CI_PASSWORD="$(random_password)"
  qm set "$VMID" --cipassword "$CI_PASSWORD" >/dev/null
  CRED_FILE="/root/${TPL_NAME}-${VMID}.credentials"
  (
    umask 077
    cat >"$CRED_FILE" <<EOF
Proxmox template credentials — delete this file once noted.

Template : ${TPL_NAME} (VMID ${VMID})
Built    : $(date -Is)
Username : ${CIUSER}
Password : ${CI_PASSWORD}
SSH key  : ${SSH_KEY_FILE}

Every clone of this template inherits this password until you change it
under VM > Cloud-Init in the Proxmox UI.

  rm -f ${CRED_FILE}
EOF
  )
  chmod 600 "$CRED_FILE"
fi

# A profile's own tags often repeat its name; Proxmox shows duplicates verbatim.
TAGS="$(printf '%s\n' template "${OS_ID}${OS_VER//./}" "$PROFILE" ${PROFILE_TAGS//,/ } |
  awk 'NF && !seen[$0]++' | paste -sd, -)"
qm set "$VMID" --tags "$TAGS" >/dev/null

DESC="**${TPL_NAME}**

| | |
|---|---|
| Profile | ${PROFILE} — ${PROFILE_DESC:-} |
| OS | ${OS_LABEL} (${ARCH}) |
| Built | $(date -Is) |
| Baked | software installed at build time; clones boot ready |

Clone with \`--full\`, then set hostname and network under Cloud-Init."
qm set "$VMID" --description "$DESC" >/dev/null

ok "Cloud-init configured"

# --------------------------------------------------------------- template ---
info "Converting to template"
qm template "$VMID" >/dev/null
CREATED_VMID=""   # committed — the cleanup trap must not touch it now
ok "Template ${TPL_NAME} (${VMID}) created"

# ----------------------------------------------------------------- summary ---
cat <<EOF

${GN}${BD}Done.${CL}

  Clone it:
    ${DM}qm clone ${VMID} 201 --name my-vm --full${CL}
    ${DM}qm set 201 --ipconfig0 ip=dhcp${CL}
    ${DM}qm start 201${CL}

  Then:
    ${DM}ssh ${CIUSER}@<vm-ip>${CL}
EOF

if [[ -n $CRED_FILE ]]; then
  printf '\n  %s\n    %s\n' \
    "Cloud-init password written to:" "${CRED_FILE} ${DM}(chmod 600 — delete once noted)${CL}"
fi

if declare -F profile_notes >/dev/null; then
  printf '\n'
  profile_notes
fi

printf '\n'
