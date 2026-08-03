# proxmox-toolbox

Proxmox VE helper scripts and cloud-init VM templates.

There are **two ways** to build a template here. They take genuinely different
approaches, and neither is a wrapper around the other — pick the one that suits
how you work.

|  | **Builder** | **Standalone scripts** |
|---|---|---|
| Run | `./builder/build-template.sh --profile docker` | `./templates/lyra/debian-13-docker-playground.sh` |
| Needs | the repo cloned on your node | one file copied to your node |
| Software installed | **at build time**, into the disk | **at first boot**, by cloud-init |
| Clone is ready in | seconds | 2–7 minutes |
| Versions across clones | identical, pinned forever | whatever the mirrors serve that day |
| Clone needs network | no | yes |
| Change what's installed | edit a profile, rebuild | edit the script's cloud-config |

**Rule of thumb:** building the same template repeatedly, or cloning it often →
use the builder. Following one of the [articles](https://alishaikh.me/tag/proxmox/),
or you just want a single file you can read top to bottom → use a standalone
script.

---

## Option 1 — the builder (recommended)

Bakes packages into the disk image with `virt-customize` *before* the template
is created, so clones boot ready.

```bash
git clone https://github.com/Ali-Shaikh/proxmox-toolbox.git
cd proxmox-toolbox
./builder/build-template.sh --profile docker
```

| Profile | Contents | Default OS |
|---|---|---|
| `base` | guest agent, everyday tools, unattended security updates | Debian 13 |
| `docker` | Docker CE, Buildx, Compose | Debian 13 |
| `portainer` | Docker CE plus Portainer Business Edition | Debian 13 |
| `k8s` | containerd, kubeadm/kubelet/kubectl (pinned) | Ubuntu 24.04 |
| `openclaw` | Node.js 24, pnpm, OpenClaw CLI, Tailscale | Debian 13 |

```bash
./builder/build-template.sh --profile k8s --os ubuntu2404 --disk 40G --memory 4096
./builder/build-template.sh --profile base --vmid 9000 --storage local-zfs --replace
```

Full documentation: **[builder/README.md](builder/README.md)**

## Option 2 — standalone scripts

One self-contained file per template. Copy it to your node, edit the block at
the top, run it. Provisioning happens on first boot via a cloud-init snippet.

```bash
wget https://raw.githubusercontent.com/Ali-Shaikh/proxmox-toolbox/main/templates/openclaw/debian-13-openclaw-ready-template.sh
SSH_PUBKEY='ssh-ed25519 AAAAC3Nza... you@host' bash debian-13-openclaw-ready-template.sh
```

Index and per-script notes: **[templates/README.md](templates/README.md)**

---

## Layout

```
proxmox-toolbox/
├── builder/              ← Option 1: bake at build time
│   ├── README.md             full builder documentation
│   ├── build-template.sh     the command you run
│   ├── profiles/             what it can bake (one file per profile)
│   ├── lib/                  internals: common.sh, bake-helpers.sh
│   └── test/dryrun.sh        dry-run suite (Docker; no Proxmox node needed)
├── templates/            ← Option 2: standalone one-file scripts
│   ├── README.md             index and per-script notes
│   ├── lyra/                 debian-13-docker-playground.sh
│   ├── openclaw/             debian-13-openclaw-ready-template.sh
│   └── ubuntu/               base and k8s cloud-init templates
└── windows/              ← Windows guests: notes, no scripts
```

## Windows guests

Both options above build Linux templates. Windows needs a different pipeline
entirely — Setup has to run, so nothing can be baked offline — and the usual
guides do not work on Proxmox because it has no virtual floppy for the answer
file. See **[windows/README.md](windows/README.md)** for the approach.

## Requirements

Both options run on the Proxmox VE node, as root. The builder additionally
installs `libguestfs-tools` on demand.

Both require an SSH public key and refuse to write a placeholder — a template
nobody can log into is worse than a script that stops and tells you.

## Testing

`test/dryrun.sh` exercises the builder end to end against stubbed
`qm`/`pvesm`/libguestfs inside a container, and dumps the provisioning script
each profile would run. Requires Docker; touches no hypervisor.

```bash
./builder/test/dryrun.sh
```

## Licence

MIT — see [LICENSE](LICENSE).
