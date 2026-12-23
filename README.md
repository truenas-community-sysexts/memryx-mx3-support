# MemryX MX3 Sysext for TrueNAS

A [systemd-sysext](https://www.freedesktop.org/software/systemd/man/latest/systemd-sysext.html)
package that adds [MemryX MX3](https://memryx.com/) M.2 AI accelerator support to
TrueNAS SCALE. Primarily useful for running [Frigate NVR](https://frigate.video/)
with hardware-accelerated AI object detection (Frigate's `memryx` detector).

Unlike a typical accelerator that only needs a kernel module + device node, the
MX3 stack is a **daemon-mediated** design: applications don't talk to `/dev/memx0`
directly; they connect to the **`mxa-manager`** daemon over a `/run/mxa_manager`
socket. So this sysext ships the full host stack: the kernel module, the MemryX
userspace runtime, the `mxa-manager` daemon (as a systemd service), the firmware,
and udev rules.

## Firmware requirements

Getting the MX3 working with Frigate has three non-obvious gates beyond installing
the sysext. Miss any one and you'll see `Init DFP Runner failed` /
`accelerator has <garbage> chips`:

1. **Bare-metal TrueNAS for the firmware step.** The card's firmware must be at
   **anti-rollback counter ≥ 6** for the SDK 2.1 runtime. If yours is older,
   `get.sh` with `--update-firmware` flashes it, but **only on bare metal**.
   Inside a **passthrough VM** the flash is silently swallowed by VFIO; you must
   flash from the **hypervisor host** and **fully power-cycle** (a reboot doesn't
   re-load QSPI firmware). See [Firmware](#firmware).
2. **Frigate must run privileged.** Its detector opens `/dev/memx0` directly and
   `mmap`s the chip's BAR memory, which a non-privileged container can't do
   (`cap_add: SYS_RAWIO` is **not** enough; it must be `privileged: true`). The
   TrueNAS **catalog** Frigate app has no privileged toggle, so you must run
   Frigate as a **Custom App** (compose). See [Using with Frigate](#using-with-frigate).
3. **`device: PCIe:0` in the detector config**: a bare `PCIe` crashes the
   detector with `IndexError`.

## Compatibility

| Device | Supported | Notes |
| --- | --- | --- |
| MemryX MX3 M.2 module | Yes | PCIe, primary target. Creates `/dev/memx0`. |
| MemryX MX3 mini-PCIe / carrier boards | Likely | Same PCIe driver; not yet hardware-verified here |
| MemryX MX3 USB accelerator | No | Different path; no PCIe kernel module needed |

**Frigate compatibility is SDK-pinned.** Frigate's stable release supports exactly
one MemryX SDK at a time (currently **SDK 2.1**). CI tracks
[Frigate's `docker/memryx/user_installation.sh`](https://github.com/blakeblackshear/frigate/blob/dev/docker/memryx/user_installation.sh)
and builds the SDK it pins, exactly the way the sibling Hailo sysext caps at
Frigate's HailoRT pin. The current target is recorded in
[`.github/tracked-versions.json`](.github/tracked-versions.json).

## Quick Start

### Supported TrueNAS versions

Each sysext build is **kernel-exact**: its module loads only on the exact kernel it was built for (`uname -r`). TrueNAS point releases often ship the same kernel, so one build covers every TrueNAS version on that kernel, whether or not that exact version ever had a build of its own. The installer reads your running kernel and your TrueNAS version (`midclt call system.info`) and installs the matching build automatically; you don't pick one by hand. Builds come in two channels: **Stable** (TrueNAS releases) and **Preview** (TrueNAS betas and RCs: experimental, not for production).

The table below is generated from the TrueNAS kernel map ([`.github/kernel-map.json`](.github/kernel-map.json), read from each release's `rootfs.mtree` on `download.truenas.com`) and this repo's **actual published releases**, so it lists every known stable kernel, not just the ones with a build. TrueNAS point releases often ship the same kernel, so one row can span several versions. Rows marked "not built yet" are kernels no release targets so far: check back after the daily build, or [build it yourself](docs/build-ci-notes.md). A row whose build is still waiting for its hardware test names that build as awaiting it. The Train column is the TrueNAS train a build installs on (`27`, `25.10`); a build never installs across trains. Rows marked "end of support" belong to a train that gets no new builds; any build already listed there still installs. Builds are made for the newest TrueNAS major, and for the train before it until two years after that major shipped; each new major is picked up automatically when it ships.

**Nothing untested is installed.** Every build is published as a pre-release, and a build installs only once a hardware test on the TrueNAS train it was built for signs it off (closing its hardware-test issue as completed writes a `verified-train` marker into its release notes). A signed-off build becomes a full release, and GitHub's **Latest** is the newest build that passed a hardware test, on any train. A 27 sign-off approves a build for TrueNAS 27 boxes only; a 25.10 box keeps the newest build verified on 25.10, and a stable box never installs a preview build. Releases promoted before per-train sign-off count for every train. The train is the major version from 26 on (every 27.x release, RCs included, is train 27; TrueNAS 26 was renamed 27 at its first RC) and major.minor before that (25.10). When nothing is approved for your kernel yet, `get.sh` says so and names the hardware test that is waiting for a tester.

Kernel matching is scoped to your TrueNAS train (25.04, 25.10, 27): the sysext also ships userspace (`libmemx`, `mx_accl`, `mxa_manager`) staged on a runner matched to that train's base system, so a build from another train is never served even when its kernel matches. A refused cross-train match prints a warning naming the release tag, and the installer exits with the usual no-match error.

Releases are tagged by kernel: `k<kernel>-memryx<sdk>-r<run>` (for example `k6.12.113-memryx2.1-r19` for kernel `6.12.113-production+truenas`). Releases published before kernel-keyed builds keep their `v<truenas>-memryx<sdk>-r<run>` tags; both install the same way, by the kernel their release notes record.

> **Older one-liners:** `.../releases/latest/download/install.sh` still works, but it runs the installer attached to the current **Latest** release. Under `sudo` on TrueNAS 24.10 to 25.10 it also fails with `sudo: argv[2] mismatch` until a release built with the fix is Latest; see [Troubleshooting](docs/troubleshooting.md). Use `get.sh` below.

<!-- BEGIN supported-versions (auto-generated by .github/workflows/update-supported-versions.yml - do not edit by hand) -->
| Channel | Train | Kernel | TrueNAS versions | Driver | Release |
| --- | --- | --- | --- | --- | --- |
| Stable | 27 | `6.18.67-production+truenas` | 27.0.1 | MemryX SDK 2.1 | [`k6.18.67-memryx2.1-r23`](https://github.com/truenas-community-sysexts/memryx-mx3-support/releases/tag/k6.18.67-memryx2.1-r23) |
| Stable | 27 | `6.18.65-production+truenas` | 27.0.0 | MemryX SDK 2.1 | [`k6.18.65-memryx2.1-r22`](https://github.com/truenas-community-sysexts/memryx-mx3-support/releases/tag/k6.18.65-memryx2.1-r22) _(awaiting hardware-test promotion)_ |
| Stable | 25.10 | `6.12.122-production+truenas` | 25.10.10 | MemryX SDK 2.1 | [`k6.12.122-memryx2.1-r25`](https://github.com/truenas-community-sysexts/memryx-mx3-support/releases/tag/k6.12.122-memryx2.1-r25) _(awaiting hardware-test promotion)_ |
| Stable | 25.10 | `6.12.120-production+truenas` | 25.10.9 | MemryX SDK 2.1 | [`k6.12.120-memryx2.1-r24`](https://github.com/truenas-community-sysexts/memryx-mx3-support/releases/tag/k6.12.120-memryx2.1-r24) _(awaiting hardware-test promotion)_ |
| Stable | 25.10 | `6.12.113-production+truenas` | 25.10.8 | MemryX SDK 2.1 | [`k6.12.113-memryx2.1-r19`](https://github.com/truenas-community-sysexts/memryx-mx3-support/releases/tag/k6.12.113-memryx2.1-r19) _(awaiting hardware-test promotion)_ |
| Stable | 25.10 | `6.12.105-production+truenas` | 25.10.7 | MemryX SDK 2.1 | [`v25.10.7-memryx2.1-r14`](https://github.com/truenas-community-sysexts/memryx-mx3-support/releases/tag/v25.10.7-memryx2.1-r14) _(awaiting hardware-test promotion)_ |
| Stable | 25.10 | `6.12.99-production+truenas` | 25.10.6 | MemryX SDK 2.1 | [`v25.10.6-memryx2.1-r12`](https://github.com/truenas-community-sysexts/memryx-mx3-support/releases/tag/v25.10.6-memryx2.1-r12) _(awaiting hardware-test promotion)_ |
| Stable | 25.10 | `6.12.95-production+truenas` | 25.10.5 | MemryX SDK 2.1 | [`v25.10.5-memryx2.1-r11`](https://github.com/truenas-community-sysexts/memryx-mx3-support/releases/tag/v25.10.5-memryx2.1-r11) _(awaiting hardware-test promotion)_ |
| Stable | 25.10 | `6.12.91-production+truenas` | 25.10.4 | MemryX SDK 2.1 | [`v25.10.4-memryx2.1-r6`](https://github.com/truenas-community-sysexts/memryx-mx3-support/releases/tag/v25.10.4-memryx2.1-r6) |
| Stable | 25.10 | `6.12.33-production+truenas` | 25.10.0 - 25.10.3.1 | MemryX SDK 2.1 | [`v25.10.3-memryx2.1-r10`](https://github.com/truenas-community-sysexts/memryx-mx3-support/releases/tag/v25.10.3-memryx2.1-r10) |
| Stable | 25.04 | `6.12.15-production+truenas` | 25.04.0 - 25.04.2.6 | - | _end of support_ |
| Preview (beta) | 27 | `6.18.52-production+truenas` | 27.0.0-RC.1 | MemryX SDK 2.1 | [`k6.18.52-memryx2.1-r18`](https://github.com/truenas-community-sysexts/memryx-mx3-support/releases/tag/k6.18.52-memryx2.1-r18) |
| Preview (beta) | 26 | `6.18.42-production+truenas` | 26.0.0-BETA.3 | MemryX SDK 2.1 | [`v26.0.0-BETA.3-memryx2.1-r15`](https://github.com/truenas-community-sysexts/memryx-mx3-support/releases/tag/v26.0.0-BETA.3-memryx2.1-r15) |
| Preview (beta) | 26 | `6.18.23-production+truenas` | 26.0.0-BETA.2 | MemryX SDK 2.1 | [`v26.0.0-BETA.2-memryx2.1-r9`](https://github.com/truenas-community-sysexts/memryx-mx3-support/releases/tag/v26.0.0-BETA.2-memryx2.1-r9) |
<!-- END supported-versions -->

### Prerequisites

- A supported TrueNAS SCALE version (25.10, 27, or a 27 RC) on amd64 (see [Supported TrueNAS versions](#supported-truenas-versions) above; the installer auto-detects yours)
- MemryX MX3 installed and visible: `lspci -d 1fe9:` (MemryX vendor ID `1fe9`)
- Root/sudo access
- Internet access (to download the release)

### Install

Detects your TrueNAS version and train, picks the newest release approved for
them, checks its image against the release checksum, runs that release's
installer, sets up persistence, loads the module, and starts the
`mxa-manager` daemon:

```bash
curl -fsSL https://raw.githubusercontent.com/truenas-community-sysexts/memryx-mx3-support/main/get.sh | sudo bash
```

With an explicit pool for persistence (any installer option goes after
`bash -s --`):

```bash
curl -fsSL https://raw.githubusercontent.com/truenas-community-sysexts/memryx-mx3-support/main/get.sh | sudo bash -s -- --pool=fast
```

> **Kernel matching:** each release is built for a specific TrueNAS kernel.
> `get.sh` auto-detects your kernel, TrueNAS version and train and downloads
> the approved release for them, and the installer refuses an image built for
> another kernel before changing anything. `--release=TAG` installs that exact
> release instead (see [docs/install.md](docs/install.md)).

### Verify

Run the built-in status probe:

```bash
curl -fsSL https://raw.githubusercontent.com/truenas-community-sysexts/memryx-mx3-support/main/get.sh | sudo bash -s -- --check
```

Or check manually:

```bash
ls /dev/memx0                              # device node present
lsmod | grep memx_cascade_plus_pcie        # module loaded
systemctl status mxa-manager               # daemon active
ls /run/mxa_manager                        # socket dir present
```

### Uninstall

```bash
curl -fsSL https://raw.githubusercontent.com/truenas-community-sysexts/memryx-mx3-support/main/get.sh | sudo bash -s -- --uninstall
```

## Firmware

The MX3 boots its firmware from on-board QSPI flash. The SDK 2.1 runtime requires
the firmware's **anti-rollback counter to be ≥ 6**; cards that shipped with an
older counter fail with `accelerator has <garbage> chips` even though the device
is otherwise healthy. Check yours:

```bash
cat /sys/memx0/verinfo            # healthy device; FW_CommitID is the firmware rev
```

If a detector reports the chip-count error, update the firmware. **This only works
on bare metal:**

```bash
# bare-metal TrueNAS: flashes + tells you to power-cycle
curl -fsSL https://raw.githubusercontent.com/truenas-community-sysexts/memryx-mx3-support/main/get.sh | sudo bash -s -- --update-firmware
```

**On a hypervisor with PCIe passthrough, you cannot flash from inside the TrueNAS
VM**: VFIO silently swallows the QSPI writes (the flash reports success but
nothing changes). Flash from the **hypervisor host** instead: shut down the VM,
`echo <BDF> > /sys/bus/pci/drivers/vfio-pci/unbind` (BDF from `lspci -d 1fe9:`),
run `mx3_driver_pub/tools/flash_update_tool/bin/x86_64/pcieupdateflash -f
.../firmware/cascade_4chips_flash.bin`, then **fully power off and on** the
physical host (a reboot does not re-load QSPI firmware). See
[docs/troubleshooting.md](docs/troubleshooting.md#firmware).

## Using with Frigate

Frigate's `memryx` detector needs a **privileged** container with the device, the
manager socket, and `device: PCIe:0`. The TrueNAS **catalog** Frigate app cannot
do privileged, so install Frigate as a **Custom App** (Apps → Discover → *Install
via YAML*).

### 1. Custom App compose

```yaml
services:
  frigate:
    image: ghcr.io/blakeblackshear/frigate:0.17.1
    privileged: true                       # REQUIRED: SYS_RAWIO alone is NOT enough
    shm_size: "512mb"                       # size to your camera count
    devices:
      - /dev/memx0:/dev/memx0
    volumes:
      - /run/mxa_manager:/run/mxa_manager   # the host daemon's socket
      - <your frigate config dataset>:/config
      - <your media dataset>:/media/frigate
    ports: ["8971:8971", "8554:8554", "8555:8555/tcp", "8555:8555/udp"]
    restart: unless-stopped
```

> **`privileged: true` is mandatory.** The detector `mmap`s the chip's PCIe BAR
> memory; a non-privileged container can open `/dev/memx0` but reads garbage back
> (the `301989888 chips` error). `cap_add: [SYS_RAWIO]` is **not** sufficient
> (confirmed on hardware).

### 2. Detector config

```yaml
detectors:
  memryx:
    type: memryx
    device: PCIe:0     # REQUIRED: ":0" = first MX3 (/dev/memx0)
```

> **Don't omit `device: PCIe:0`.** Frigate's `device` defaults to `"PCIe"` but is
> parsed as `device.split(":")[1]`, so a bare `"PCIe"` raises `IndexError` and the
> detector crashes.

`.dfp` models are downloaded by Frigate at runtime (default `model_type: yolonas`).
See the [MemryX + Frigate guide](https://devblog.memryx.com/memryx-frigate-manual-setup/)
for model configuration.

## Important Notes

- **Use the Frigate-pinned SDK only.** Frigate explicitly supports a single SDK
  version; mixing a newer driver/runtime than Frigate expects breaks the detector.
  CI handles this for you by tracking Frigate's pin.
- The kernel module must match the exact TrueNAS kernel version. If a TrueNAS
  update changes the kernel, re-run `get.sh` to install the build for the new
  kernel. See [troubleshooting](docs/troubleshooting.md#devmemx0-does-not-appear-after-a-truenas-update).
- The unsigned kernel module may require disabling Secure Boot.
- Firmware is bundled and redistributable: no MemryX download at install time.
  The on-board QSPI flash is **not** re-flashed automatically; see
  [docs/troubleshooting.md](docs/troubleshooting.md) if the firmware version is
  reported as mismatched.

## Documentation

| Doc | Contents |
| --- | --- |
| [Quick Start](#quick-start) | Install, verify, uninstall |
| [docs/install.md](docs/install.md) | Install options, persistence, scripts reference |
| [docs/architecture.md](docs/architecture.md) | Sysext structure, the daemon model, build pipeline, read-only constraints |
| [docs/build-ci-notes.md](docs/build-ci-notes.md) | Build process, the source-vs-deb split, automated updates, open verification items |
| [docs/troubleshooting.md](docs/troubleshooting.md) | Kernel mismatch recovery, daemon issues |

## What's Included

The `memryx.raw` sysext contains:

| Component | Description | Source / License |
| --- | --- | --- |
| `memx_cascade_plus_pcie.ko` | MX3 PCIe kernel module (built for the exact TrueNAS kernel) | [mx3_driver_pub](https://github.com/memryx/mx3_driver_pub), GPLv2 |
| `libmemx*` / `libmx*` | Userspace C API + `mx_accl` C++ runtime | MemryX `memx-drivers`/`memx-accl` debs; GPLv2 / MPL-2.0 |
| `mxa_manager` + `mxa-manager.service` | Device-management daemon, exposes `/run/mxa_manager` | [MxAccl](https://github.com/memryx/MxAccl), MPL-2.0 |
| `memryx-load.service` | Loads the kernel module on boot (oneshot) | this repo, MIT |
| `cascade*.bin` | MX3 firmware (anti-rollback cnt ≥ 6) | MemryX firmware license (redistributable exact copies) |
| `flash/pcieupdateflash`, `check_version`, `read_fwver` | Firmware flash tools (for `--update-firmware`) | mx3_driver_pub `tools/`, GPLv2+ |
| `51-memryx-udev.rules` | `/dev/memx*` permissions (`0666`) | this repo, MIT |

Everything is bundled in the sysext: there is **no install-time download from
MemryX**.

## License

**MIT** ([LICENSE](LICENSE)) for all first-party code in this repository (scripts,
workflows, systemd units, udev rules).

Bundled third-party components keep their upstream licenses: the kernel module is
GPLv2 ([mx3_driver_pub](https://github.com/memryx/mx3_driver_pub)); the runtime and
`mxa-manager` are MPL-2.0 ([MxAccl](https://github.com/memryx/MxAccl)); the firmware
blobs are redistributable exact copies under MemryX's firmware license. See
[docs/architecture.md](docs/architecture.md#licensing) for the per-artifact breakdown.

## Credits

- [truenas-community-sysexts/hailo8-support](https://github.com/truenas-community-sysexts/hailo8-support) and [coral-pcie-support](https://github.com/truenas-community-sysexts/coral-pcie-support): project structure, scripts, and CI workflows adapted from scyto's sibling accelerator sysexts
- [memryx/mx3_driver_pub](https://github.com/memryx/mx3_driver_pub): MX3 kernel driver source mirror
- [memryx/MxAccl](https://github.com/memryx/MxAccl): MemryX C++ runtime + `mxa-manager` daemon
