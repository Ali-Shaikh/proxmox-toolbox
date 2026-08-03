#!/usr/bin/env bash
# Reusable bake fragments for profiles.
#
# Like profile_bake(), each helper *prints* shell to be run inside the guest
# during virt-customize. Profiles call them from their own profile_bake().

# Docker CE, Buildx and Compose, plus the bits that make it safe to clone.
# Used by the 'docker' and 'portainer' profiles.
bake_docker_ce() {
  local ciuser="${1:-${CIUSER:-root}}"
  cat <<BAKE
DOCKER_CI_USER="${ciuser}"
BAKE
  cat <<'BAKE'
# --- Docker apt repository --------------------------------------------------
install -m 0755 -d /etc/apt/keyrings
curl -fsSL "https://download.docker.com/linux/${ID}/gpg" -o /etc/apt/keyrings/docker.asc
chmod a+r /etc/apt/keyrings/docker.asc

# Docker does not always ship a repo for a distro on release day; fall back to
# the newest suite they do publish rather than failing the whole build.
DOCKER_SUITE="${VERSION_CODENAME}"
if ! curl -fsI "https://download.docker.com/linux/${ID}/dists/${DOCKER_SUITE}/Release" >/dev/null 2>&1; then
  case "$ID" in
    debian) DOCKER_SUITE=bookworm ;;
    ubuntu) DOCKER_SUITE=noble ;;
  esac
  echo "WARNING: no Docker repo for ${VERSION_CODENAME}; using ${DOCKER_SUITE}" >&2
fi

echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/${ID} ${DOCKER_SUITE} stable" \
  > /etc/apt/sources.list.d/docker.list

apt-get update
apt-get install -y \
  docker-ce docker-ce-cli containerd.io \
  docker-buildx-plugin docker-compose-plugin

systemctl enable docker containerd

# --- daemon configuration ---------------------------------------------------
mkdir -p /etc/docker
cat > /etc/docker/daemon.json <<'EOF'
{
  "storage-driver": "overlay2",
  "log-driver": "json-file",
  "log-opts": { "max-size": "10m", "max-file": "3" },
  "live-restore": true
}
EOF

# Docker writes its node identity on first start. Baking it would give every
# clone the same one, so clear anything the install created.
rm -rf /var/lib/docker/* /var/lib/containerd/* 2>/dev/null || true

# --- put the cloud-init user in the docker group ----------------------------
# The user does not exist at bake time — cloud-init creates it on first boot —
# so the group has to be arranged in advance.
#
# Primary mechanism: extend the distro's own default_user group list, so the
# membership exists the moment the user is created and the very first login
# already has it. The list is read from the running image rather than
# hardcoded, because overriding it with a guess would silently drop 'sudo'.
groupadd -f docker
python3 - <<'PYEOF'
import sys

try:
    import yaml
except ImportError:
    sys.exit("no pyyaml; leaving the group to the fallback unit")

CFG = "/etc/cloud/cloud.cfg"
OUT = "/etc/cloud/cloud.cfg.d/99-docker-group.cfg"

try:
    with open(CFG) as fh:
        cfg = yaml.safe_load(fh) or {}
except OSError as exc:
    sys.exit("cannot read %s (%s); leaving the group to the fallback unit" % (CFG, exc))

groups = (cfg.get("system_info") or {}).get("default_user", {}).get("groups", [])
if isinstance(groups, str):
    groups = [g.strip() for g in groups.split(",") if g.strip()]

# An empty list means this distro does not declare defaults where we expect
# them. Writing our own would replace whatever it does use, so don't.
if not groups:
    sys.exit("no default_user.groups in %s; leaving the group to the fallback unit" % CFG)

if "docker" not in groups:
    groups.append("docker")

with open(OUT, "w") as fh:
    fh.write("# Written at template build time: the distro's own default_user\n")
    fh.write("# groups, plus docker. Generated from %s.\n" % CFG)
    yaml.safe_dump({"system_info": {"default_user": {"groups": groups}}},
                   fh, default_flow_style=False)
print("default_user groups ->", ", ".join(groups))
PYEOF

# Fallback: covers images whose defaults live somewhere the above did not find.
#
# Membership of the docker group is equivalent to root on the guest, so this
# grants it to the one configured cloud-init account and nothing else. An
# earlier version swept every login-capable UID in /etc/passwd, which would
# hand root-equivalent access to any additional account a clone happens to
# carry.
mkdir -p /etc/default
echo "DOCKER_CI_USER=${DOCKER_CI_USER}" > /etc/default/docker-group-fixup

# Ordering matters here. cloud-init.target is itself After=multi-user.target, so
# a unit that is WantedBy=multi-user.target *and* After=cloud-final.service
# closes an ordering cycle, and systemd resolves it by silently dropping the
# job — enabled, never queued, nothing in its journal. Being wanted by
# cloud-init.target instead keeps the ordering acyclic.
cat > /usr/local/sbin/docker-group-fixup <<'EOF'
#!/bin/bash
set -eu
. /etc/default/docker-group-fixup
getent group docker >/dev/null || groupadd docker
if [ -n "${DOCKER_CI_USER:-}" ] && id -u "$DOCKER_CI_USER" >/dev/null 2>&1; then
  usermod -aG docker "$DOCKER_CI_USER"
fi
touch /var/lib/.docker-group-applied
EOF
chmod 0755 /usr/local/sbin/docker-group-fixup

cat > /etc/systemd/system/docker-group-fixup.service <<'EOF'
[Unit]
Description=Add the cloud-init user to the docker group
After=cloud-final.service
ConditionPathExists=!/var/lib/.docker-group-applied

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/sbin/docker-group-fixup

[Install]
WantedBy=cloud-init.target
EOF
systemctl enable docker-group-fixup.service
BAKE
}

# Pull a container image into a local tarball at bake time.
#
# dockerd cannot run inside the libguestfs appliance, so images cannot be
# pulled into /var/lib/docker during the bake. skopeo needs no daemon — it
# speaks the registry protocol directly — so the image bits still end up on
# the template, and first boot only has to 'docker load' from local disk.
#
#   $1  image reference, e.g. portainer/portainer-ee:lts
#   $2  destination tarball path inside the guest
bake_image_tarball() {
  local image="$1" dest="$2"
  cat <<BAKE

# --- pre-fetch ${image} ---
apt-get install -y --no-install-recommends skopeo
skopeo copy --quiet "docker://${image}" "docker-archive:${dest}:${image}"
BAKE
}
