#!/usr/bin/env bash
# Profile: openclaw — Node.js toolchain, OpenClaw CLI and Tailscale.

# Consumed by build-template.sh after sourcing.
# shellcheck disable=SC2034

PROFILE_DESC="Node.js 24, pnpm, OpenClaw CLI and Tailscale"
PROFILE_TAGS="openclaw,nodejs"
PROFILE_OS="debian13"
PROFILE_DISK="24G"
PROFILE_MEMORY=4096
PROFILE_CORES=2

NODE_MAJOR="${NODE_MAJOR:-24}"

PROFILE_PACKAGES="build-essential procps file htop vim tmux jq git unzip bash-completion"

profile_bake() {
  cat <<BAKE
NODE_MAJOR="${NODE_MAJOR}"
BAKE

  cat <<'BAKE'
# --- Node.js ----------------------------------------------------------------
# NodeSource's setup_*.x script only configures their apt repository, so do that
# directly against a pinned signing key. Piping a mutable remote script into
# root's shell would bake whatever it served that day into every clone.
install -m 0755 -d /etc/apt/keyrings
curl -fsSL https://deb.nodesource.com/gpgkey/nodesource-repo.gpg.key \
  | gpg --dearmor -o /etc/apt/keyrings/nodesource.gpg
chmod a+r /etc/apt/keyrings/nodesource.gpg
echo "deb [signed-by=/etc/apt/keyrings/nodesource.gpg] https://deb.nodesource.com/node_${NODE_MAJOR}.x nodistro main" \
  > /etc/apt/sources.list.d/nodesource.list
apt-get update
apt-get install -y nodejs

npm install -g --no-fund --no-audit pnpm openclaw@latest
npm cache clean --force

# Record what actually landed, so a clone can be identified later.
{
  echo "built:    $(date -Is)"
  echo "node:     $(node --version)"
  echo "npm:      $(npm --version)"
  echo "pnpm:     $(pnpm --version 2>/dev/null || echo n/a)"
  echo "openclaw: $(openclaw --version 2>/dev/null || echo n/a)"
} > /etc/template-versions

# --- Tailscale --------------------------------------------------------------
install -m 0755 -d /usr/share/keyrings
curl -fsSL "https://pkgs.tailscale.com/stable/${ID}/${VERSION_CODENAME}.noarmor.gpg" \
  -o /usr/share/keyrings/tailscale-archive-keyring.gpg
curl -fsSL "https://pkgs.tailscale.com/stable/${ID}/${VERSION_CODENAME}.tailscale-keyring.list" \
  -o /etc/apt/sources.list.d/tailscale.list
apt-get update
apt-get install -y tailscale
systemctl enable tailscaled

# Tailscale writes a node identity the moment it authenticates. If that state
# were baked in, every clone would claim to be the same machine and fight over
# it, so clear it and let each clone register itself.
rm -f /var/lib/tailscale/tailscaled.state
rm -rf /var/lib/tailscale/files 2>/dev/null || true

# --- a short status banner --------------------------------------------------
cat > /etc/profile.d/template-banner.sh <<'EOF'
#!/bin/bash
if [ -r /etc/template-versions ]; then
  printf '\n\033[1mOpenClaw template\033[0m\n'
  sed 's/^/  /' /etc/template-versions
  if command -v tailscale >/dev/null && ! tailscale status >/dev/null 2>&1; then
    printf '  \033[33mtailscale: not connected — sudo tailscale up\033[0m\n'
  fi
  printf '\n'
fi
EOF
chmod 0755 /etc/profile.d/template-banner.sh
BAKE
}

profile_notes() {
  cat <<EOF
  ${BD}OpenClaw notes${CL}
    Node, pnpm and the OpenClaw CLI are already on the disk; clones do not
    install anything on boot. Versions are recorded in ${DM}/etc/template-versions${CL}.

    Tailscale is installed but deliberately unauthenticated — never bake an
    auth key into a template. On each clone:
      ${DM}sudo tailscale up${CL}
EOF
}
