# The builder

`build-template.sh` builds Proxmox VE cloud-image templates with the software
**baked into the disk at build time**, so clones boot ready in seconds instead
of spending their first few minutes installing packages.

```bash
./build-template.sh --profile docker
```

## Why bake

There are two ways to get software into a Proxmox VM template, and they are not
equivalent.

**Boot-time provisioning** attaches a cloud-init snippet (`--cicustom`) to the
template. The snippet is inherited by every clone, so every clone runs the whole
install on first boot. That means:

- 3–7 minutes before a clone is usable, every time
- clones are useless without working network and upstream repos
- **version drift** — a clone made in January and one made in June get different
  package versions from the same "template"

**Bake-time provisioning** installs into the disk image offline with
`virt-customize`, *before* the template is created. Clones then boot in seconds,
pin identical versions forever, and need no network to become useful.

This builder does the second. Cloud-init is kept for what it is actually good
at: hostname, SSH keys, network and user setup. The [standalone
scripts](../templates/README.md) do the first, deliberately.

## Pipeline

```
download + checksum        →  official cloud image, verified against
                              the distro's own SHA256/SHA512SUMS
virt-resize                →  grow partition *and* filesystem, offline
virt-customize (one --run) →  install packages, configure services
generalise                 →  reset machine-id, SSH host keys, cloud-init
qm create / import         →  UEFI + q35 + virtio-scsi
qm template                →  golden image
```

One `virt-customize` invocation, not many: each call boots a libguestfs
appliance, so batching the whole provisioning script into a single `--run` is
substantially faster.

## Requirements

Run on the Proxmox VE node, as root. `libguestfs-tools` is installed on demand
if missing. An SSH public key is required — the builder refuses to write a
placeholder, because a template nobody can log into is worse than a failure.

## SSH keys

`--ssh-key` takes either a file path or the key text itself, and can be repeated
to install several. Anything starting with `ssh-`/`ecdsa-`/`sk-` *and* containing
whitespace is treated as an inline key; everything else is a path.

```bash
# a file
--ssh-key /root/.ssh/deploy.pub

# inline, quoted
--ssh-key 'ssh-ed25519 AAAAC3Nza... ali@laptop'

# several, mixed freely
--ssh-key 'ssh-ed25519 AAAAC3Nza... ali@laptop' --ssh-key /root/team-keys.pub
```

With none given, auto-discovery tries `/root/.ssh/id_ed25519.pub`,
`id_rsa.pub`, `id_ecdsa.pub`, then `authorized_keys`. Multiple keys are combined
into a `chmod 600` temp file that is removed when the build ends.

## Usage

```
./build-template.sh --profile <name> [options]
```

| Option | Meaning |
|---|---|
| `--profile NAME` | profile to bake |
| `--os KEY` | `debian13` · `debian12` · `ubuntu2404` · `ubuntu2204` |
| `--vmid ID` | template VMID (default: next free) |
| `--name NAME` | template name |
| `--storage NAME` | target storage (auto-detected, or prompts) |
| `--disk SIZE` | final disk size, e.g. `40G` |
| `--memory MB` / `--cores N` / `--sockets N` | hardware for clones |
| `--bridge NAME` / `--vlan TAG` | networking |
| `--ciuser NAME` | cloud-init user (default: the distro's own) |
| `--ssh-key KEY` | public key — a file path *or* the key itself, quoted. Repeatable. |
| `--no-password` | SSH-key-only; set no cloud-init password |
| `--no-onboot` | do not mark clones to start on node boot |
| `--kvm` / `--no-kvm` | hardware virtualisation or software emulation |
| `--replace` | destroy an existing VM/template at `--vmid` first |
| `--keep-images` | keep intermediate images for inspection |

```bash
./build-template.sh --profile docker
./build-template.sh --profile k8s --os ubuntu2404 --disk 40G --memory 4096
./build-template.sh --profile base --vmid 9000 --storage local-zfs --replace
```

Then:

```bash
qm clone 9000 201 --name my-vm --full
qm start 201
```

## Profiles

| Profile | Contents | Default OS |
|---|---|---|
| `base` | guest agent, everyday tools, unattended security updates | Debian 13 |
| `docker` | Docker CE, Buildx, Compose | Debian 13 |
| `portainer` | Docker CE plus Portainer Business Edition | Debian 13 |
| `k8s` | containerd, kubeadm/kubelet/kubectl (pinned) | Ubuntu 24.04 |
| `openclaw` | Node.js 24, pnpm, OpenClaw CLI, Tailscale | Debian 13 |

A profile is a small shell file that sets some metadata and defines
`profile_bake()`, which **prints** the shell to run inside the guest rather than
executing it. That keeps quoting sane and lets the builder assemble one script.

```bash
PROFILE_DESC="What this is"
PROFILE_TAGS="tag1,tag2"
PROFILE_OS="debian13"          # plus PROFILE_DISK / _MEMORY / _CORES
PROFILE_PACKAGES="htop jq"     # installed before profile_bake runs

profile_bake() {
  cat <<'BAKE'
# runs inside the image; $ID and $VERSION_CODENAME are available
apt-get install -y whatever
BAKE
}

profile_notes() {     # optional, printed after a successful build
  echo "  remember to do X"
}
```

Single-quoted `<<'BAKE'` passes `${VAR}` through for the guest to expand. Use an
unquoted heredoc when you deliberately want to inject a build-time value — see
`K8S_MINOR` in `profiles/k8s.sh`.

`lib/bake-helpers.sh` holds fragments shared between profiles — `bake_docker_ce`
(used by both `docker` and `portainer`) and `bake_image_tarball`.

### Container images in a template

dockerd cannot run inside the libguestfs appliance, so `docker pull` is not
available at bake time. `bake_image_tarball` uses **skopeo**, which speaks the
registry protocol directly with no daemon, to write the image to a tarball on
the template. First boot does a local `docker load` — measured at ~2.4 s for
Portainer, against a registry pull of tens of seconds.

The tarball is deliberately placed outside `/var/lib/docker`, which the Docker
bake wipes to stop clones sharing a node identity. It is deleted after a
successful load.

### First-boot units: the ordering trap

If a profile installs a systemd unit that has to run after cloud-init, make it
`WantedBy=cloud-init.target`, **not** `WantedBy=multi-user.target`.

`cloud-init.target` is itself `After=multi-user.target`. A unit that is wanted
by `multi-user.target` while ordered `After=cloud-final.service` therefore
closes an ordering cycle, and systemd resolves it by deleting the job:

```
multi-user.target: Found ordering cycle on docker-group-fixup.service/start
Job docker-group-fixup.service/start deleted to break ordering cycle
```

The unit then reports `enabled` and `inactive (dead)`, with an empty journal of
its own — the only trace is in the boot log. This bit both `docker-group-fixup`
and `portainer-bootstrap`; `test/dryrun.sh` now scans every profile's generated
script for the combination.

Better still, avoid a first-boot unit where cloud-init can do the job at the
right moment — the docker group is set through `default_user.groups`, read from
the image's own `/etc/cloud/cloud.cfg` so the distro's existing groups (`sudo`
in particular) are preserved rather than overwritten.

## Hardware virtualisation

Proxmox defaults every VM to `kvm=1`. On a node without hardware virtualisation
the clone fails at start with *"KVM virtualisation configured, but not
available"* — usually VT-x/AMD-V switched off in the BIOS, or a nested Proxmox
whose host does not pass it through.

If `/dev/kvm` is present the build uses KVM with `cpu=host`. If it is missing,
the builder **asks** — it does not quietly produce an emulated template, because
that is much slower and the honest fix is normally a BIOS setting. With no
terminal to ask on, it stops and tells you to state a choice:

| | |
|---|---|
| `--no-kvm` | `kvm=0` with `cpu=qemu64` — boots anywhere, slowly |
| `--kvm` | force KVM, for a node you are about to fix |

`cpu=host` passes the physical CPU through and cannot work under emulation, so
both settings have to change together — that is why `--no-kvm` exists rather
than expecting you to `qm set --kvm 0` afterwards. Both are ordinary VM config,
so either can be changed on a template or a clone at any time:

```bash
qm set 9000 --kvm 0 --cpu qemu64   # to emulation
qm set 9000 --kvm 1 --cpu host     # back again
```

## Clone safety

Golden images fail in characteristic ways when state that should be unique gets
baked in. Every build resets:

- **`/etc/machine-id`** — truncated, not deleted. Shared machine-ids make every
  clone request the same DHCP lease.
- **SSH host keys** — removed; cloud-init regenerates per clone.
- **cloud-init state** — cleaned, so each clone runs a genuine first boot.
- **Docker/containerd state** — cleared, so clones do not share a node identity.
- **Tailscale state** — cleared, so clones do not fight over one node. An auth
  key is deliberately never baked in.

## Testing

`test/dryrun.sh` exercises the whole builder against stubbed `qm`/`pvesm`/
libguestfs inside a Debian container, and dumps the provisioning script each
profile would run. Requires Docker; needs no Proxmox host.

```bash
./test/dryrun.sh              # run everything
./test/dryrun.sh -o /tmp/out  # also keep the generated provision scripts
```

## Notes

- `--cipassword` is passed on the `qm` command line, so it is briefly visible in
  `ps` to other users on the node. Use `--no-password` on shared hosts.
- Secure Boot is disabled (`pre-enrolled-keys=0`) because distro cloud kernels
  are not signed for the keys Proxmox enrols by default.
- `--ciupgrade 0` is set deliberately: the point of baking is that clones do not
  spend their first boot talking to package mirrors.
- Storage type is detected — file-backed storage gets qcow2, block-backed gets
  raw with `discard`/`ssd`.
- To shrink the final image further, run `virt-sparsify --in-place` on the baked
  image before import (slower build, smaller template).
