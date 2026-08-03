#!/usr/bin/env bash
# Profile: base — a clean, well-behaved cloud image with nothing opinionated.
#
# A profile provides metadata plus profile_bake(), which *prints* the shell
# that will run inside the guest during virt-customize. Printing (rather than
# executing) keeps quoting sane and lets the builder assemble one script.

# Consumed by build-template.sh after sourcing.
# shellcheck disable=SC2034

PROFILE_DESC="Minimal cloud image with guest agent and everyday tools"
PROFILE_TAGS="base"
PROFILE_OS="debian13"
PROFILE_DISK="16G"
PROFILE_MEMORY=2048
PROFILE_CORES=2

PROFILE_PACKAGES="htop vim tmux jq git rsync unzip less bash-completion"

profile_bake() {
  cat <<'BAKE'
# Timezone and a predictable, quiet login.
ln -sf /usr/share/zoneinfo/Europe/London /etc/localtime
echo "Europe/London" > /etc/timezone

# Journald on a cloned VM should not eat the disk.
mkdir -p /etc/systemd/journald.conf.d
cat > /etc/systemd/journald.conf.d/99-size.conf <<'EOF'
[Journal]
SystemMaxUse=200M
EOF

# Unattended security updates, without surprise reboots.
apt-get install -y --no-install-recommends unattended-upgrades
cat > /etc/apt/apt.conf.d/99-template <<'EOF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
Unattended-Upgrade::Automatic-Reboot "false";
EOF
BAKE
}
