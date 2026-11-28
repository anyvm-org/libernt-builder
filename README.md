

[![Build](https://github.com/anyvm-org/libernt-builder/actions/workflows/build.yml/badge.svg)](https://github.com/anyvm-org/libernt-builder/actions/workflows/build.yml)

Latest: v2.0.0


The image builder for `libernt`


All the supported releases are here:



| Release | x86_64 | aarch64 |
|---------|---------|---------|
| nt10.0-043-2555 | ✅ (tar) | ✅ (tar) |

> **Note:** LiberNT support is a **tech preview**, and upstream itself
> publishes only **Debug** snapshot builds, all marked pre-release. Remote
> command execution works over telnet, and file sync works via `tar` streamed
> over that same channel (busybox-w32 is baked at `C:\anyvm\tar.exe`).
>
> The image is upstream's own pre-installed disk (`LiberNT-img-*.zip`), not an
> install. The builder only changes it offline: it grows the disk and the NTFS
> `C:` volume by 200 GB, sets the boot menu timeout to 0, and adds
> `C:\anyvm` with `anyvmtd`, a small no-login Win32 telnet server
> (LiberNT's own `telnetd` asks for a password, which anyvm's telnet channel
> cannot answer). `anyvmtd` is registered as an auto-start service directly in
> the `SYSTEM` hive. It authenticates nobody: whoever can reach the forwarded
> control port gets a `cmd.exe` shell. anyvm forwards that port on the host's
> loopback and private (LAN) addresses unless `--public` widens it further.
>
> **x86_64** runs on the `pc` machine with AHCI, e1000 and std VGA, and is
> capped at **3072 MB** of RAM: from 3.5 GB up, RAM crosses the 4 GB line
> and LiberNT's HAL bug-checks when its 32-bit DMA drivers are handed a
> buffer above it. anyvm applies the cap even if `--mem` asks for more.
>
> **aarch64** runs on the `virt` machine with UEFI, NVMe, virtio-net and a
> `ramfb` framebuffer (LiberNT arm64 has no virtio-blk or virtio-gpu
> driver), and has no RAM cap. Its FAT boot partition is retyped to an EFI
> System Partition so that `\Windows` is `C:` as on x86_64, and its
> busybox-w32 is built from source without the UTF-8 code-page manifest,
> which LiberNT does not support.
>
> **Accelerator:** LiberNT x86_64 boots under TCG and under Windows WHPX.
> Under KVM inside WSL2 on an AMD host it bug-checks about 30 seconds into
> every boot: Hyper-V's nested AMD-V now and then lets a guest write to CR8
> through without the VM exit KVM asked for, KVM then puts its stale value
> back, and the IRQL the Debug kernel reads from CR8 no longer matches the
> code it is running, so an IRQL assertion fires. None of the QEMU options
> tried avoided it. anyvm therefore uses TCG for LiberNT x86_64 on every
> Linux host that is a Hyper-V guest on an AMD CPU (WSL2, Linux VMs on
> Hyper-V or Azure) unless `--cpu-type` is given, and the images are built
> under TCG (GitHub-hosted runners are Azure VMs).

How the images are built:

Each image is built automatically in the
[anyvm-org/libernt-builder](https://github.com/anyvm-org/libernt-builder)
repo's GitHub Actions: it downloads upstream's pre-installed LiberNT disk
image, grows the disk, adds a telnet service for remote access, boots it in
QEMU to verify the remote channel, and exports the disk as a compressed
qcow2 image.

Upstream images: the LiberNT-img zips published on
https://github.com/LiberNT/LiberNT/releases (project page:
https://libernt.com).




How to build:

1. Use the [manual.yml](.github/workflows/manual.yml) to build manually.
   
    Run the workflow manually, you will get a view-only webconsole from the output of the workflow, just open the link in your web browser.
   
    You will also get an interactive VNC connection port from the output, you can connect to the vm by any vnc client.

2. Run the builder locally on your Ubuntu machine.

    Just clone the repo. and run:
    ```bash
    python3 build.py conf/libernt-nt10.0-043-2555.conf
    ```
   
