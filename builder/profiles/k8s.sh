#!/usr/bin/env bash
# Profile: k8s — a Kubernetes node image (containerd + kubeadm/kubelet/kubectl).
#
# The template is a *node*, not a cluster: kubelet is enabled but idle until
# you run kubeadm init/join on the clone.

# Consumed by build-template.sh after sourcing.
# shellcheck disable=SC2034

PROFILE_DESC="Kubernetes node: containerd, kubeadm, kubelet, kubectl"
PROFILE_TAGS="k8s,containerd"
PROFILE_OS="ubuntu2404"
PROFILE_DISK="40G"
PROFILE_MEMORY=4096
PROFILE_CORES=2

# Must match the control plane you intend to join. The pkgs.k8s.io repo is
# per-minor, so this string selects both the repo and the pinned packages.
K8S_MINOR="${K8S_MINOR:-1.34}"

PROFILE_PACKAGES="apt-transport-https software-properties-common htop vim jq git bash-completion"

profile_bake() {
  cat <<BAKE
K8S_MINOR="${K8S_MINOR}"
BAKE

  cat <<'BAKE'
# --- kernel prerequisites ---------------------------------------------------
# Both modules go in one file. Writing them with two '>' redirections — as is
# easy to do by accident — leaves only the second one.
cat > /etc/modules-load.d/k8s.conf <<'EOF'
overlay
br_netfilter
EOF

cat > /etc/sysctl.d/99-k8s.conf <<'EOF'
net.bridge.bridge-nf-call-iptables  = 1
net.bridge.bridge-nf-call-ip6tables = 1
net.ipv4.ip_forward                 = 1
EOF

# --- swap -------------------------------------------------------------------
# kubelet refuses to start with swap on. 'swapoff -a' is useless in a template
# (nothing is running, and it does not survive a reboot), so disable it in a
# way that persists into every clone.
sed -i -E 's@^([^#].*\s+swap\s+)@#\1@' /etc/fstab || true
systemctl mask swap.target || true
mkdir -p /etc/cloud/cloud.cfg.d
cat > /etc/cloud/cloud.cfg.d/99-no-swap.cfg <<'EOF'
# Stop cloud-init re-creating a swapfile on first boot.
swap: {}
EOF

# --- containerd -------------------------------------------------------------
# Installed from Docker's repo, which is where containerd.io comes from. The
# repo has to be configured *before* the package is requested.
install -m 0755 -d /etc/apt/keyrings
curl -fsSL "https://download.docker.com/linux/${ID}/gpg" -o /etc/apt/keyrings/docker.asc
chmod a+r /etc/apt/keyrings/docker.asc

CONTAINERD_SUITE="${VERSION_CODENAME}"
if ! curl -fsI "https://download.docker.com/linux/${ID}/dists/${CONTAINERD_SUITE}/Release" >/dev/null 2>&1; then
  case "$ID" in
    debian) CONTAINERD_SUITE=bookworm ;;
    ubuntu) CONTAINERD_SUITE=noble ;;
  esac
fi
echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/${ID} ${CONTAINERD_SUITE} stable" \
  > /etc/apt/sources.list.d/docker.list

apt-get update
apt-get install -y containerd.io

mkdir -p /etc/containerd
containerd config default > /etc/containerd/config.toml
# kubelet and the runtime must agree on the cgroup driver.
sed -i 's/SystemdCgroup = false/SystemdCgroup = true/' /etc/containerd/config.toml
systemctl enable containerd

cat > /etc/crictl.yaml <<'EOF'
runtime-endpoint: unix:///run/containerd/containerd.sock
image-endpoint: unix:///run/containerd/containerd.sock
timeout: 10
EOF

# --- kubernetes -------------------------------------------------------------
curl -fsSL "https://pkgs.k8s.io/core:/stable:/v${K8S_MINOR}/deb/Release.key" \
  | gpg --dearmor -o /etc/apt/keyrings/kubernetes-apt-keyring.gpg
echo "deb [signed-by=/etc/apt/keyrings/kubernetes-apt-keyring.gpg] https://pkgs.k8s.io/core:/stable:/v${K8S_MINOR}/deb/ /" \
  > /etc/apt/sources.list.d/kubernetes.list

apt-get update
apt-get install -y \
  "kubelet=${K8S_MINOR}.*" \
  "kubeadm=${K8S_MINOR}.*" \
  "kubectl=${K8S_MINOR}.*"
apt-mark hold kubelet kubeadm kubectl

# Enabled but not started: kubelet idles until kubeadm writes its config.
systemctl enable kubelet

# Control-plane images are deliberately not pre-pulled: containerd is not
# running inside the build appliance, so there is nowhere to pull them to.
# The clone fetches them during kubeadm init/join.

kubectl completion bash > /etc/bash_completion.d/kubectl 2>/dev/null || true
kubeadm completion bash > /etc/bash_completion.d/kubeadm 2>/dev/null || true
BAKE
}

profile_notes() {
  cat <<EOF
  ${BD}Kubernetes notes${CL}
    Pinned to ${BD}v${K8S_MINOR}${CL} and held with apt-mark — change K8S_MINOR in
    ${DM}profiles/k8s.sh${CL} to match your control plane, then rebuild.

    Clones are nodes, not clusters. On the first one:
      ${DM}kubeadm init --pod-network-cidr=10.244.0.0/16${CL}
    then install a CNI, and join the rest with the printed command.

    Swap is disabled in fstab and cloud-init, so it stays off across reboots.
EOF
}
