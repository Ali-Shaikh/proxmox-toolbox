# Windows templates on Proxmox

Notes on building a Windows VM template, and why it needs a different approach
from everything else in this repo.

> **Status: documentation only.** There are no scripts here. Unlike the
> [builder](../builder/README.md), nothing below has been exercised by a test
> suite — treat it as a worked outline to adapt, not a recipe to paste blindly.

## Why the builder cannot do this

`build-template.sh` bakes software into a disk image *offline* with
`virt-customize`: mount the image, run the guest's package manager, never boot
it. None of that transfers to Windows.

- `virt-customize --install` needs a package manager and `--run` needs a shell.
  libguestfs can read and write NTFS, but there is no offline equivalent of
  "install this software into Windows".
- There are no official Windows cloud images. Debian and Ubuntu publish qcow2
  files ready to boot; Microsoft publishes installation ISOs. Setup has to run.
- Windows Setup cannot see a virtio-scsi disk at all until the driver is loaded
  during installation.
- `sysprep /generalize` is mandatory before templating. Skip it and every clone
  shares one SID, which breaks domain joins and anything keyed on machine
  identity.

So the Windows pipeline is **boot → unattended install → provision → sysprep →
template**, not mount-and-modify. That is different enough that adding it as
another builder profile would misrepresent what it does.

## The shape of it

```
Windows ISO  +  virtio-win ISO  +  autounattend ISO
      ↓   boot; Setup runs unattended, loading the virtio storage driver
      ↓   install QEMU guest agent and the remaining virtio drivers
      ↓   install cloudbase-init  ← the cloud-init equivalent for Windows
      ↓   sysprep /generalize /oobe /shutdown
   qm template
```

## The Proxmox-specific trap

Almost every Windows automation guide delivers `Autounattend.xml` on a **virtual
floppy**. Proxmox has no floppy device, so those instructions simply do not
work here.

Put the answer file on a **second ISO** instead. Windows Setup scans the root of
all removable media for `Autounattend.xml`, and a CD-ROM qualifies:

```bash
mkdir -p /tmp/unattend
# place your Autounattend.xml at the root of that directory, then:
genisoimage -o /var/lib/vz/template/iso/autounattend.iso -J -r -V UNATTEND /tmp/unattend
```

`xorriso -as mkisofs` works identically if `genisoimage` is not installed.

## Ingredients

| | |
|---|---|
| Windows ISO | Microsoft Evaluation Center, or your volume-licence media |
| virtio drivers | [virtio-win.iso](https://fedorapeople.org/groups/virt/virtio-win/direct-downloads/stable-virtio/virtio-win.iso) |
| cloud-init for Windows | [cloudbase-init](https://cloudbase.it/cloudbase-init/) |

Upload the first two to a storage with `iso` content (`local` by default).

## Creating the VM

Note how much of this differs from the Linux templates in this repo:

```bash
qm create 9500 \
  --name win2025-template \
  --ostype win11 \
  --memory 8192 --cores 4 --cpu host \
  --machine q35 --bios ovmf \
  --efidisk0 local-lvm:0,efitype=4m,pre-enrolled-keys=1 \
  --tpmstate0 local-lvm:0,version=v2.0 \
  --scsihw virtio-scsi-single \
  --scsi0 local-lvm:64,discard=on,ssd=1,iothread=1 \
  --ide0 local:iso/virtio-win.iso,media=cdrom \
  --ide2 local:iso/windows-server-2025.iso,media=cdrom \
  --ide3 local:iso/autounattend.iso,media=cdrom \
  --net0 virtio,bridge=vmbr0 \
  --boot order=ide2 \
  --agent enabled=1
```

Four things are the **opposite** of the Linux side:

- **`pre-enrolled-keys=1`.** The Linux templates disable Secure Boot because
  distro cloud kernels are not signed for Microsoft's keys. Windows wants
  exactly those keys, and Windows 11 requires Secure Boot.
- **`--tpmstate0`.** Windows 11 requires a TPM 2.0. Server editions do not.
- **The disk is created, not imported.** There is no image to import; Setup
  installs onto an empty disk.
- **`--ostype win11`** (or `win10` for Server 2019/2022) changes Proxmox's
  device defaults and timer behaviour. Getting it wrong causes clock drift.

## The answer file

The parts that matter, beyond a normal unattended install:

- **`<DriverPaths>` in the `windowsPE` pass**, pointing at the virtio-win
  CD-ROM, so Setup can see the disk. Paths on that ISO follow
  `<driver>\<os>\<arch>` — e.g. `vioscsi\2k25\amd64`. Mount the ISO and check
  the exact directory names for your Windows version rather than guessing.
- **Disk configuration** for UEFI: EFI system partition, MSR, then Windows.
- **A local administrator account** for the build only.
- **`<FirstLogonCommands>`** to install the guest agent, the rest of the virtio
  drivers, and cloudbase-init.

The admin password sits in plaintext in this file and on the ISO. Use a
throwaway credential — never a domain account — and do not ship the answer-file
ISO with the template.

## cloudbase-init

This is the piece that makes a Windows template behave like the Linux ones:
it reads Proxmox's cloud-init drive on first boot and applies hostname, user,
password and network settings per clone.

The non-obvious part is the drive format. Proxmox defaults to `nocloud`, which
cloudbase-init does not read. Set it explicitly:

```bash
qm set 9500 --citype configdrive2
```

Then point cloudbase-init at that service in `cloudbase-init.conf`:

```ini
metadata_services=cloudbaseinit.metadata.services.configdrive.ConfigDriveService
```

## Generalise, then template

The Windows equivalent of resetting machine-id and SSH host keys:

```
C:\Windows\System32\Sysprep\sysprep.exe /generalize /oobe /shutdown /unattend:C:\sysprep-unattend.xml
```

The `/unattend` file stops clones halting at OOBE prompts. Once the VM has shut
down on its own, detach the installation media and convert:

```bash
qm set 9500 --ide0 none --ide2 none --ide3 none
qm template 9500
```

Detaching matters — a template that still references an uploaded ISO breaks
every clone the day that ISO is deleted.

## Licensing

Evaluation ISOs expire after 180 days, and so does anything built from them.
A template from eval media is a time bomb: clones made months later inherit
whatever remains of the countdown.

For anything lasting, use volume-licence media with KMS, or AVMA if the
Proxmox host is licensed for it. Activation state should be established
per-clone after sysprep, not baked in.

## If you want this automated

Driving it from shell means writing a poll-until-Setup-finishes loop, and
Windows Setup reports progress poorly. [Packer](https://developer.hashicorp.com/packer)'s
`proxmox-iso` builder already solves the boot-and-wait, WinRM polling and
template conversion, and is the usual answer. Useful write-ups, all of which
hit the no-floppy problem described above:

- [Windows Server 2025 Proxmox Packer build](https://www.virtualizationhowto.com/2024/11/windows-server-2025-proxmox-packer-build-fully-automated/)
- [Building secure Windows images with Packer on Proxmox](https://michaelwaterman.nl/2025/12/19/from-clickops-to-devops-building-secure-windows-images-with-packer-on-proxmox/)
- [Templating with Packer (GOAD on Proxmox)](https://mayfly277.github.io/posts/GOAD-on-proxmox-part2-packer/)
