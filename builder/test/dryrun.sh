#!/usr/bin/env bash
#
# dryrun.sh — exercise build-template.sh end to end without a Proxmox host.
#
# Stubs qm/pvesm/pvesh/libguestfs inside a Debian container, runs every profile,
# checks the flags that matter, and writes out the provisioning script each
# profile would actually run inside the guest.
#
#   ./test/dryrun.sh              # run everything
#   ./test/dryrun.sh -o /tmp/out  # also keep the generated provision scripts
#
# Requires Docker. Nothing here touches a real hypervisor.

set -euo pipefail

# ------------------------------------------------------ host side: re-exec ---
if [[ ${DRYRUN_INSIDE:-} != 1 ]]; then
  REPO="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
  OUTDIR=""
  [[ ${1:-} == -o ]] && { OUTDIR="${2:?-o needs a directory}"; mkdir -p "$OUTDIR"; }

  command -v docker >/dev/null 2>&1 || {
    echo "docker is required to run the dry run" >&2
    exit 1
  }

  args=(--rm -e DRYRUN_INSIDE=1
    -v "$REPO:/work:ro"
    -v "$REPO/test/dryrun.sh:/dryrun.sh:ro")
  if [[ -n $OUTDIR ]]; then
    args+=(-e DRYRUN_OUT_MOUNTED=1 -v "$OUTDIR:/out")
  fi

  exec docker run "${args[@]}" debian:13-slim bash -c '
    apt-get -qq update >/dev/null 2>&1
    apt-get -qq install -y openssh-client openssl >/dev/null 2>&1
    bash /dryrun.sh'
fi

# ------------------------------------------------------------ container side ---
STUB=/stub
mkdir -p "$STUB" /out /var/lib/vz/template/cloudimg /root/.ssh
: >/out/qm-calls.log

mk() { cat >"$STUB/$1"; chmod +x "$STUB/$1"; }

mk dpkg <<'EOF'
#!/bin/bash
[[ $1 == --print-architecture ]] && echo amd64
exit 0
EOF

mk pct <<'EOF'
#!/bin/bash
exit 1
EOF

mk pvesh <<'EOF'
#!/bin/bash
[[ "$*" == *nextid* ]] && { echo 9000; exit 0; }
exit 1
EOF

mk pvesm <<'EOF'
#!/bin/bash
echo "Name             Type     Status    Total   Used  Available  %"
if [[ "$*" == *"-content images"* ]]; then
  echo "local-lvm     lvmthin   active  1000000  10000     990000  1%"
else
  echo "${3:-local-lvm}  lvmthin   active  1000000  10000     990000  1%"
fi
exit 0
EOF

mk qm <<'EOF'
#!/bin/bash
echo "qm $*" >> /out/qm-calls.log
case "$1" in
  status) [[ ${QM_VMID_IN_USE:-0} == 1 ]] && exit 0 || exit 1 ;;
  disk)   [[ $2 == import ]] && { [[ $3 == --help ]] && exit 0; exit 0; } ;;
  config) echo "unused0: local-lvm:vm-9000-disk-0"; exit 0 ;;
esac
exit 0
EOF

mk qemu-img <<'EOF'
#!/bin/bash
case "$1" in
  info)   echo "image: $2"; echo "virtual-size: 3.06 GiB (3284140032 bytes)" ;;
  create) : > "$4" ;;
esac
exit 0
EOF

mk guestfish <<'EOF'
#!/bin/bash
echo /dev/sda1
EOF

mk virt-resize <<'EOF'
#!/bin/bash
echo "virt-resize $*" >> /out/qm-calls.log
touch "${@: -1}"
EOF

# Capture the provisioning script — the thing worth actually reading.
mk virt-customize <<'EOF'
#!/bin/bash
echo "virt-customize $*" >> /out/qm-calls.log
prev=""
for a in "$@"; do
  [[ $prev == --run ]] && cp "$a" "/out/provision-${PROFILE_UNDER_TEST:-unknown}.sh"
  prev="$a"
done
exit 0
EOF

# Never download; serve checksums matching the seeded fake images.
mk curl <<'EOF'
#!/bin/bash
args=("$@"); url=""; out=""
for ((i=0;i<${#args[@]};i++)); do
  case "${args[i]}" in
    -o) out="${args[i+1]}" ;;
    http*) url="${args[i]}" ;;
  esac
done
case "$url" in
  *SHA512SUMS|*SHA256SUMS)
    case "$url" in *SHA512SUMS) algo=sha512 ;; *) algo=sha256 ;; esac
    for f in /var/lib/vz/template/cloudimg/*; do
      [[ -f $f ]] && echo "$(${algo}sum "$f" | awk '{print $1}')  $(basename "$f")"
    done
    exit 0 ;;
esac
[[ -n $out ]] && : > "$out"
exit 0
EOF

export PATH="$STUB:$PATH"

for img in debian-13-generic-amd64.qcow2 debian-12-generic-amd64.qcow2 \
           noble-server-cloudimg-amd64.img jammy-server-cloudimg-amd64.img; do
  echo "fake image" >"/var/lib/vz/template/cloudimg/${img}"
done

ssh-keygen -t ed25519 -N '' -f /root/.ssh/id_ed25519 -q

cd /work
rc=0
pass() { echo "  ✓ $*"; }
fail() { echo "  ✗ $*"; rc=1; }

# The container has no /dev/kvm, and the builder deliberately refuses to guess.
# Tests that are not about KVM must therefore say what they want.
build() {
  local a prev="" has=0 prof=""
  for a in "$@"; do
    if [[ $prev == --profile ]]; then prof="$a"; fi
    if [[ $a == --kvm || $a == --no-kvm ]]; then has=1; fi
    prev="$a"
  done
  # The virt-customize stub names its capture after this. Deriving it from the
  # actual arguments stops a build of one profile overwriting another's
  # captured script — which silently made the ordering-cycle scan read the
  # wrong file and pass when it should have failed.
  export PROFILE_UNDER_TEST="${prof:-unknown}"
  if ((has)); then
    bash ./build-template.sh "$@"
  else
    bash ./build-template.sh "$@" --no-kvm
  fi
}

echo
echo "── profiles ──────────────────────────────────────────────"
vmid=9000
for p in $(cd profiles && ls *.sh | sed 's/\.sh$//'); do
  export PROFILE_UNDER_TEST="$p"
  vmid=$((vmid + 1))
  if build --profile "$p" --vmid "$vmid" --storage local-lvm >/tmp/o 2>&1; then
    pass "$p builds"
  else
    fail "$p builds"
    tail -5 /tmp/o | sed 's/^/      /'
  fi
done

echo
echo "── argument validation ───────────────────────────────────"
neg() {
  local desc="$1"; shift
  if build "$@" >/tmp/o 2>&1; then
    fail "should have rejected: $desc"
  else
    pass "rejects $desc"
  fi
}
neg "unknown profile"              --profile nope
neg "non-numeric disk size"        --profile base --disk banana
neg "zero cores"                   --profile base --cores 0
neg "out-of-range VLAN"            --profile base --vlan 9999
neg "disk smaller than base image" --profile base --disk 1G
neg "missing ssh key file"         --profile base --ssh-key /nope/key.pub
neg "garbage --ssh-key value"      --profile base --ssh-key 'not a key at all'
neg "file with no key in it"       --profile base --ssh-key /etc/hostname

echo
echo "── flags ─────────────────────────────────────────────────"
check() { # desc, grep-pattern, expected(yes|no), build args...
  local desc="$1" pat="$2" want="$3"; shift 3
  : >/out/qm-calls.log
  if ! build "$@" >/tmp/o 2>&1; then
    fail "$desc (build failed)"; tail -3 /tmp/o | sed 's/^/      /'; return
  fi
  if grep -q -- "$pat" /out/qm-calls.log; then
    [[ $want == yes ]] && pass "$desc" || fail "$desc (unexpected '$pat')"
  else
    [[ $want == no ]] && pass "$desc" || fail "$desc (missing '$pat')"
  fi
}

check "--no-password emits no cipassword" '--cipassword' no \
  --profile base --vmid 9100 --storage local-lvm --no-password
check "--os override renames template" 'ubuntu-2404-base-template' yes \
  --profile base --vmid 9101 --storage local-lvm --os ubuntu2404
check "--vlan/--bridge reach net0" 'bridge=vmbr1,tag=42' yes \
  --profile base --vmid 9102 --storage local-lvm --vlan 42 --bridge vmbr1
check "tags are de-duplicated" 'tags template,debian13,docker$' yes \
  --profile docker --vmid 9103 --storage local-lvm

check "--no-kvm sets kvm=0 and an emulatable cpu" 'kvm 0 --cpu qemu64' yes \
  --profile base --vmid 9104 --storage local-lvm --no-kvm
check "--no-kvm drops cpu=host" 'cpu host' no \
  --profile base --vmid 9105 --storage local-lvm --no-kvm
check "--kvm forces cpu=host without /dev/kvm" 'cpu host' yes \
  --profile base --vmid 9106 --storage local-lvm --kvm
# The container has no /dev/kvm and no tty, so the builder must refuse to
# choose rather than quietly producing a slow template.
if bash ./build-template.sh --profile base --vmid 9107 --storage local-lvm </dev/null >/tmp/o 2>&1; then
  fail "silently defaulted with no /dev/kvm and no tty"
else
  grep -q 'no terminal to ask on' /tmp/o &&
    pass "refuses to guess about KVM when it cannot ask" ||
    { fail "failed for the wrong reason"; tail -3 /tmp/o | sed 's/^/      /'; }
fi

echo
echo "── bake content ──────────────────────────────────────────"
bake_has() { # profile, description, pattern...
  local p="$1" desc="$2"; shift 2
  export PROFILE_UNDER_TEST="$p"
  build --profile "$p" --vmid 9150 --storage local-lvm >/tmp/o 2>&1 || {
    fail "$desc (build failed)"; return; }
  local pat missing=""
  for pat in "$@"; do
    grep -q -- "$pat" "/out/provision-${p}.sh" || missing+=" '$pat'"
  done
  [[ -z $missing ]] && pass "$desc" || fail "$desc — missing:$missing"
}

bake_has docker "docker profile installs Docker CE" \
  'docker-ce docker-ce-cli containerd.io' 'docker-group-fixup.service'
bake_has docker "docker group is set via cloud-init default_user" \
  '/etc/cloud/cloud.cfg.d/99-docker-group.cfg' 'default_user'

# Membership of the docker group is root-equivalent on the guest, so the
# fallback must name the single cloud-init account, never sweep /etc/passwd.
bake_has docker "docker group fallback targets only the cloud-init user" \
  'DOCKER_CI_USER="debian"' 'usermod -aG docker "$DOCKER_CI_USER"'
if grep -q 'done < /etc/passwd' /out/provision-docker.sh; then
  fail "docker-group fallback sweeps every account in /etc/passwd"
else
  pass "docker-group fallback does not sweep /etc/passwd"
fi

# Piping a mutable remote script into root's shell bakes whatever it served
# that day into every clone.
pipe_offenders="$(grep -lE 'curl[^|]*\|[[:space:]]*(bash|sh)( |$)' /out/provision-*.sh 2>/dev/null || true)"
if [[ -n $pipe_offenders ]]; then
  fail "profiles pipe a remote script into a root shell:"
  printf '%s\n' "$pipe_offenders" | sed 's/^/      /'
else
  pass "no profile pipes a remote script into a root shell"
fi
bake_has openclaw "node comes from a signed apt repo, not curl|bash" \
  'nodesource-repo.gpg.key' 'signed-by=/etc/apt/keyrings/nodesource.gpg'

bake_has portainer "portainer profile installs Docker CE too (shared helper)" \
  'docker-ce docker-ce-cli containerd.io' 'docker-group-fixup.service'
bake_has portainer "portainer pre-fetches the image with skopeo" \
  'skopeo copy --quiet "docker://portainer/portainer-ee:lts"' \
  'docker-archive:/var/lib/portainer-image.tar'
bake_has portainer "portainer bootstrap unit is enabled" \
  'systemctl enable portainer-bootstrap.service' 'docker load -i' \
  'PORTAINER_IMAGE=portainer/portainer-ee:lts'
# The tarball must not sit inside the directory the Docker bake wipes.
if grep -q 'docker-archive:/var/lib/docker/' /out/provision-portainer.sh 2>/dev/null; then
  fail "portainer tarball is inside the wiped /var/lib/docker"
else
  pass "portainer tarball is outside the wiped /var/lib/docker"
fi

# Regression, across every profile: cloud-init.target is After=multi-user.target,
# so any unit that is WantedBy=multi-user.target *and* After=cloud-final.service
# closes an ordering cycle. systemd deletes the job silently — the unit reports
# enabled, is never queued, and its journal is empty. Hit in the wild on both
# docker-group-fixup and portainer-bootstrap; must not come back anywhere.
offenders="$(
  for f in /out/provision-*.sh; do
    [[ -f $f ]] || continue
    awk -v src="$(basename "$f")" '
      /^cat > \/etc\/systemd\/system\/.*\.service/ { inu=1; u=$3; a=0; m=0; next }
      inu && /^EOF$/ { if (a && m) print src " -> " u; inu=0; next }
      inu && /^After=.*cloud-final/          { a=1 }
      inu && /^WantedBy=multi-user\.target/  { m=1 }
    ' "$f"
  done
)"
if [[ -n $offenders ]]; then
  fail "units re-create the systemd ordering cycle:"
  printf '%s\n' "$offenders" | sed 's/^/      /'
else
  pass "no unit pairs After=cloud-final with WantedBy=multi-user.target"
fi
bake_has docker "docker-group-fixup is wanted by cloud-init.target" \
  'WantedBy=cloud-init.target'

echo
echo "── ssh keys ──────────────────────────────────────────────"
INLINE_A="$(cat /root/.ssh/id_ed25519.pub)"
ssh-keygen -t rsa -b 2048 -N '' -f /root/.ssh/second -q
INLINE_B="$(cat /root/.ssh/second.pub)"

keycount() { # expected-count, build args...
  local want="$1" desc="$2"; shift 2
  : >/out/qm-calls.log
  if ! build "$@" >/tmp/o 2>&1; then
    fail "$desc (build failed)"; tail -3 /tmp/o | sed 's/^/      /'; return
  fi
  local kf got
  kf="$(grep -oE '\-\-sshkeys \S+' /out/qm-calls.log | tail -1 | awk '{print $2}')"
  # qm ran before the temp file was cleaned up; count what the run reported.
  got="$(grep -oE '[0-9]+ SSH key\(s\)' /tmp/o | tail -1 | grep -oE '^[0-9]+')"
  if [[ $got == "$want" ]]; then
    pass "$desc → ${got} key(s)"
  else
    fail "$desc → expected ${want}, got ${got:-none} (file ${kf:-?})"
  fi
}

keycount 1 "inline key"          --profile base --vmid 9110 --storage local-lvm \
  --ssh-key "$INLINE_A"
keycount 2 "two inline keys"     --profile base --vmid 9111 --storage local-lvm \
  --ssh-key "$INLINE_A" --ssh-key "$INLINE_B"
keycount 2 "inline + file mixed" --profile base --vmid 9112 --storage local-lvm \
  --ssh-key "$INLINE_A" --ssh-key /root/.ssh/second.pub
keycount 1 "file path (as before)" --profile base --vmid 9113 --storage local-lvm \
  --ssh-key /root/.ssh/second.pub
keycount 1 "auto-discovery"      --profile base --vmid 9114 --storage local-lvm

# The combined key file is a temp file; it must not survive the run.
if ls /tmp/pve-template-keys.* >/dev/null 2>&1; then
  fail "temp key file left behind"
else
  pass "temp key file cleaned up"
fi

echo
echo "── image verification ────────────────────────────────────"
# Anything that reaches virt-customize is baked into a template and cloned
# indefinitely, so "could not check" must not pass for "checked and fine".
cp /stub/curl /stub/curl.bak
cat > /stub/curl <<'EOF'
#!/bin/bash
for a in "$@"; do
  case "$a" in *SHA512SUMS|*SHA256SUMS) exit 22 ;; esac   # manifest unreachable
done
for ((i=1;i<=$#;i++)); do [[ ${!i} == -o ]] && { j=$((i+1)); : > "${!j}"; }; done
exit 0
EOF
chmod +x /stub/curl
if build --profile base --vmid 9300 --storage local-lvm --no-kvm >/tmp/o 2>&1; then
  fail "built a template from an unverified image"
else
  grep -q 'has not been verified' /tmp/o &&
    pass "refuses to bake when the checksum manifest is unreachable" ||
    { fail "failed for the wrong reason"; tail -3 /tmp/o | sed 's/^/      /'; }
fi
if build --profile base --vmid 9301 --storage local-lvm --no-kvm --allow-unverified-image >/tmp/o 2>&1; then
  pass "--allow-unverified-image is an explicit opt-out"
else
  fail "--allow-unverified-image did not allow the build"; tail -3 /tmp/o | sed 's/^/      /'
fi

# A manifest that loads but omits the image must fail the same way.
cat > /stub/curl <<'EOF'
#!/bin/bash
for a in "$@"; do
  case "$a" in *SHA512SUMS|*SHA256SUMS) echo "deadbeef  some-other-image.qcow2"; exit 0 ;; esac
done
for ((i=1;i<=$#;i++)); do [[ ${!i} == -o ]] && { j=$((i+1)); : > "${!j}"; }; done
exit 0
EOF
chmod +x /stub/curl
if build --profile base --vmid 9302 --storage local-lvm --no-kvm >/tmp/o 2>&1; then
  fail "built despite the image being absent from the manifest"
else
  grep -q 'is not listed in' /tmp/o &&
    pass "refuses when the image is absent from the manifest" ||
    { fail "failed for the wrong reason"; tail -3 /tmp/o | sed 's/^/      /'; }
fi
mv /stub/curl.bak /stub/curl

echo
echo "── in-use VMID guard ─────────────────────────────────────"
export QM_VMID_IN_USE=1
if build --profile base --vmid 9200 --storage local-lvm >/tmp/o 2>&1; then
  fail "built over an in-use VMID without --replace"
else
  pass "refuses an in-use VMID without --replace"
fi
: >/out/qm-calls.log
if build --profile base --vmid 9200 --storage local-lvm --replace >/tmp/o 2>&1 &&
   grep -q 'qm destroy 9200 --purge' /out/qm-calls.log; then
  pass "--replace destroys first"
else
  fail "--replace did not destroy first"
fi
unset QM_VMID_IN_USE

echo
if ((rc == 0)); then
  echo "all checks passed"
else
  echo "FAILURES — see above"
fi
if mountpoint -q /out 2>/dev/null || [[ -n ${DRYRUN_OUT_MOUNTED:-} ]]; then
  echo "provision scripts written to the -o directory"
fi
exit $rc
