#!/usr/bin/env bash
# Profile: docker — Docker CE, Buildx and Compose baked into the image.

# Consumed by build-template.sh after sourcing.
# shellcheck disable=SC2034

PROFILE_DESC="Docker CE with Buildx and Compose plugins, pre-installed"
PROFILE_TAGS="docker"
PROFILE_OS="debian13"
PROFILE_DISK="24G"
PROFILE_MEMORY=4096
PROFILE_CORES=2

PROFILE_PACKAGES="htop vim tmux jq git unzip bash-completion"

profile_bake() {
  bake_docker_ce
}

profile_notes() {
  cat <<EOF
  ${BD}Docker notes${CL}
    Docker is already installed — clones do not download anything on boot.
    The cloud-init user is put in the docker group as the account is created,
    so the first login can already talk to the daemon.

    Verify a clone with:
      ${DM}docker run --rm hello-world${CL}

    If a clone ever does report a permission error on the socket:
      ${DM}getent group docker${CL}          # is your user listed?
      ${DM}sudo /usr/local/sbin/docker-group-fixup${CL}   # then log out and in
EOF
}
