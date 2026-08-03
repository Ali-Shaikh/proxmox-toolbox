#!/usr/bin/env bash
# Profile: portainer — Docker CE plus Portainer Business Edition.
#
# The Portainer image is fetched at bake time with skopeo and stored as a
# tarball, because dockerd cannot run inside the build appliance. First boot
# loads it from local disk and starts the container — no registry round trip.

# Consumed by build-template.sh after sourcing.
# shellcheck disable=SC2034

PROFILE_DESC="Docker CE with Portainer Business Edition"
PROFILE_TAGS="docker,portainer"
PROFILE_OS="debian13"
PROFILE_DISK="24G"
PROFILE_MEMORY=4096
PROFILE_CORES=2

PROFILE_PACKAGES="htop vim tmux jq git unzip bash-completion"

# Override with e.g. PORTAINER_IMAGE=portainer/portainer-ce:lts for Community
# Edition, or pin a version such as portainer/portainer-ee:2.44.0.
PORTAINER_IMAGE="${PORTAINER_IMAGE:-portainer/portainer-ee:lts}"
PORTAINER_TARBALL="/var/lib/portainer-image.tar"

profile_bake() {
  bake_docker_ce
  bake_image_tarball "$PORTAINER_IMAGE" "$PORTAINER_TARBALL"

  # Unquoted heredoc: these two values are injected from the builder.
  cat <<BAKE

mkdir -p /etc/default
cat > /etc/default/portainer <<'EOF'
# Edit and 'systemctl restart portainer-bootstrap' to change the deployment.
PORTAINER_IMAGE=${PORTAINER_IMAGE}
PORTAINER_TARBALL=${PORTAINER_TARBALL}
PORTAINER_HTTPS_PORT=9443
PORTAINER_TUNNEL_PORT=8000
EOF
BAKE

  cat <<'BAKE'

# --- first-boot bootstrap ---------------------------------------------------
# A container cannot be created at bake time, so this runs once on the clone.
# It only touches local disk, so it takes seconds rather than a pull.
cat > /usr/local/sbin/portainer-bootstrap <<'EOF'
#!/bin/bash
set -eu
exec >/var/log/portainer-bootstrap.log 2>&1
echo "[$(date -Is)] starting Portainer bootstrap"

. /etc/default/portainer

systemctl start docker
for _ in $(seq 1 30); do
  docker info >/dev/null 2>&1 && break
  sleep 2
done

if [ -f "$PORTAINER_TARBALL" ]; then
  echo "loading $PORTAINER_TARBALL"
  docker load -i "$PORTAINER_TARBALL"
  rm -f "$PORTAINER_TARBALL"
fi

docker volume inspect portainer_data >/dev/null 2>&1 || docker volume create portainer_data
docker rm -f portainer >/dev/null 2>&1 || true

docker run -d \
  --name portainer \
  --restart=always \
  -p "${PORTAINER_TUNNEL_PORT}:8000" \
  -p "${PORTAINER_HTTPS_PORT}:9443" \
  -v /var/run/docker.sock:/var/run/docker.sock \
  -v portainer_data:/data \
  "$PORTAINER_IMAGE"

touch /var/lib/.portainer-bootstrapped
echo "[$(date -Is)] Portainer bootstrap complete"
EOF
chmod 0755 /usr/local/sbin/portainer-bootstrap

# cloud-init.target is After=multi-user.target, so pairing
# After=cloud-final.service with WantedBy=multi-user.target closes an ordering
# cycle and systemd deletes the job without a word. Wanted by cloud-init.target
# instead — see the same note in lib/bake-helpers.sh.
cat > /etc/systemd/system/portainer-bootstrap.service <<'EOF'
[Unit]
Description=Load and start Portainer on first boot
After=docker.service cloud-final.service
Wants=docker.service
ConditionPathExists=!/var/lib/.portainer-bootstrapped

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/sbin/portainer-bootstrap

[Install]
WantedBy=cloud-init.target
EOF
systemctl enable portainer-bootstrap.service

# --- login banner -----------------------------------------------------------
cat > /etc/profile.d/portainer-banner.sh <<'EOF'
#!/bin/bash
if [ ! -f /var/lib/.portainer-bootstrapped ]; then
  printf '\n\033[33mPortainer is still starting — check: journalctl -u portainer-bootstrap\033[0m\n\n'
elif command -v docker >/dev/null && docker ps --filter name=portainer --format '{{.Names}}' 2>/dev/null | grep -q portainer; then
  ip=$(hostname -I 2>/dev/null | awk '{print $1}')
  printf '\n\033[1mPortainer\033[0m  https://%s:9443\n\n' "${ip:-<this-host>}"
fi
EOF
chmod 0755 /etc/profile.d/portainer-banner.sh
BAKE
}

profile_notes() {
  cat <<EOF
  ${BD}Portainer notes${CL}
    Image ${BD}${PORTAINER_IMAGE}${CL} is baked into the template as a tarball and
    loaded on first boot — clones do not pull from a registry.

    On a clone, open:
      ${DM}https://<vm-ip>:9443${CL}
    and create the admin user within a few minutes of first boot (Portainer
    locks initial setup after that; ${DM}docker restart portainer${CL} reopens it).

    ${BD}Business Edition needs a licence key${CL}, entered at that first login —
    the free tier covers a small node count. No key is baked in, deliberately:
    it is a secret, and every clone would inherit it.

    For Community Edition instead, rebuild with:
      ${DM}PORTAINER_IMAGE=portainer/portainer-ce:lts ./build-template.sh --profile portainer${CL}

    Deployment settings live in ${DM}/etc/default/portainer${CL} on the clone.
EOF
}
