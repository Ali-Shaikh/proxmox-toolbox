# Standalone template scripts

One self-contained file per template. Copy it to your Proxmox node, set your
SSH key, run it as root. Nothing else in this repo is needed.

Provisioning happens **on first boot**, via a cloud-init snippet attached to the
template — so every clone installs its own packages. That takes a few minutes
per clone and needs network, but it keeps each script readable end to end and
easy to adapt.

If you would rather the software were already in the disk so clones boot ready
in seconds, use the [builder](../builder/README.md) instead.

## The scripts

| Script | Builds | VMID |
|---|---|---|
| [`ubuntu/ubuntu-noble-cloudinit-base-template.sh`](ubuntu/ubuntu-noble-cloudinit-base-template.sh) | Ubuntu 24.04 + guest agent | 10002 |
| [`ubuntu/ubuntu-noble-cloudinit-k8s-template.sh`](ubuntu/ubuntu-noble-cloudinit-k8s-template.sh) | Ubuntu 24.04 + containerd, kubeadm/kubelet/kubectl, Tailscale | 10008 |
| [`openclaw/debian-13-openclaw-ready-template.sh`](openclaw/debian-13-openclaw-ready-template.sh) | Debian 13 + Node.js 24, OpenClaw CLI, Tailscale | 10010 |
| [`lyra/debian-13-docker-playground.sh`](lyra/debian-13-docker-playground.sh) | Debian 13 + Docker CE, Node.js 24, OpenClaw | 10013 |

Paths and default VMIDs are stable — the [articles](https://alishaikh.me/tag/proxmox/)
link them directly.

## Running one

```bash
wget https://raw.githubusercontent.com/Ali-Shaikh/proxmox-toolbox/main/templates/openclaw/debian-13-openclaw-ready-template.sh
```

Either edit `SSH_PUBKEY` near the top of the file, or pass it in:

```bash
SSH_PUBKEY='ssh-ed25519 AAAAC3Nza... you@host' bash debian-13-openclaw-ready-template.sh
```

Then clone the template:

```bash
qm clone 10010 201 --name openclaw01 --full && qm start 201
```

Give it a few minutes on first boot while cloud-init installs everything.

## Settings

Every script takes the same three environment variables, and has a
`CONFIGURABLE PARAMETERS` block at the top for storage, memory, cores and disk.

| Variable | Default | Meaning |
|---|---|---|
| `SSH_PUBKEY` | *(none — required)* | public key installed into the template |
| `CI_PASSWORD_PLAIN` | random | cloud-init password; written to `/root/<name>-<vmid>.credentials`, mode 600 |
| `REPLACE` | `no` | set to `yes` to destroy an existing VM at that VMID first |

```bash
REPLACE=yes SSH_PUBKEY='ssh-ed25519 AAAA... you@host' bash ubuntu-noble-cloudinit-k8s-template.sh
```

## Behaviour notes

A few things changed from the earliest versions of these scripts, and are worth
knowing if you are following an older write-up:

- **They no longer destroy an existing VM automatically.** The VMID is checked
  first and the script stops unless `REPLACE=yes`. The old behaviour would wipe
  whatever happened to be at that ID, with no prompt.
- **The SSH key is required.** Previously a placeholder was written to disk,
  which produced a template nobody could log into.
- **The cloud-init password is random**, not `debian`/`ubuntu`. It is saved to a
  `chmod 600` file next to the template, and every clone inherits it until you
  change it under *VM → Cloud-Init*.
- **Disks are `scsi0`, not `virtio0`** (since Proxmox 9). Resize with
  `qm resize <vmid> scsi0 +20G`.

## Kubernetes template

Pinned to **v1.32** via `K8S_MINOR` at the top of the script, and held with
`apt-mark` so an unattended upgrade cannot drag a node out of step with its
control plane. Change it there and rebuild to target another minor.

Swap is disabled in `/etc/fstab` as well as with `swapoff`, so it stays off
across the reboot at the end of provisioning — kubelet will not start otherwise.

Clones are nodes, not clusters. On the first one:

```bash
kubeadm init --pod-network-cidr=10.244.0.0/16
```

Then install a CNI and join the rest with the printed command. Tailscale is
installed but deliberately unauthenticated — never bake an auth key into a
template, as every clone would inherit it.
