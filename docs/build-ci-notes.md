# Build / CI notes

Reasoning behind non-obvious CI decisions that aren't self-evident from the
workflow YAML, plus the open items that need confirmation on the first real
hardware build. Living document; update when a decision changes.

## What CI builds

`memryx.raw`: a sysext (`ID=_any`) containing the MX3 PCIe kernel module, the
MemryX userspace runtime + `mxa-manager` daemon, the firmware and flash tools, the two systemd
units, the udev rule, and the bundled PREINIT script. The build runs on a
GLIBC-matched Ubuntu runner (~10-20 min including the ISO download).

Steps (see [`build.yml`](../.github/workflows/build.yml)):

1. Download + checksum-verify the TrueNAS ISO; extract kernel headers from the
   nested `rootfs.squashfs`; detect `REAL_KVER` and the kernel's GCC major.
2. Clone [`mx3_driver_pub`](https://github.com/memryx/mx3_driver_pub) at the
   tracked `driver_ref`, apply `patches/*.patch` with
   [`apply-driver-patches.sh`](../.github/scripts/apply-driver-patches.sh)
   (it skips a patch the ref already carries and fails if one no longer
   applies), and compile `memx_cascade_plus_pcie.ko` against those exact
   headers with the kernel-matching GCC.
3. Clone `mx3_driver_pub` again at the tracked `firmware_ref` for the firmware
   blobs and the prebuilt x86_64 flash tools (item 4 under
   [Verification status](#verification-status) explains why it is a separate
   ref).
4. Add `developer.memryx.com/deb <channel> main`, resolve the concrete patch
   version of `memx-drivers` / `memx-accl` / `mxa-manager` matching the tracked
   SDK (`<sdk>.*`, mirroring Frigate's pin), `apt-get download` them, and
   `dpkg-deb -x` the userspace files.
5. Assemble the sysext tree, `mksquashfs`, and smoke-test the result (required
   paths present, key binaries are ELF, module vermagic references `REAL_KVER`).

## The source-vs-deb split

The kernel module is compiled from source (it must match the running kernel). The
userspace stack is taken from MemryX's official redistributable `.deb` packages,
**not** compiled, because:

- `libmemx.so` (the userspace C API) is not in the public source mirror; the
  `memx-accl` / `mxa-manager` source build-depends on the `memx-drivers` package
  for it.
- The debs are the exact binaries Frigate's release is validated against.
- Every deb's payload is redistributable (GPLv2 / MPL-2.0 / redistributable
  firmware), so shipping it in the release is fine.

The DKMS module *source* shipped inside `memx-drivers` is ignored; we build the
`.ko` ourselves so it targets the TrueNAS kernel, not the install host's.

## Version tracking ([`check-releases.yml`](../.github/workflows/check-releases.yml))

Daily cron + manual dispatch (with a **dry_run** input that prints the plan and
the `tracked-versions.json` change without committing or dispatching
anything). Every build publishes as a prerelease and installs nowhere until a
hardware test on its train signs it off. A **MemryX SDK bump rebuilds every
supported kernel**, paced by the 4-builds-a-run cap, and builds the preview
target too while the preview's major is still in beta or RC; a TrueNAS-only
bump on one channel builds just that channel.

- **TrueNAS stable trains**: `truenas_trains` lists every supported train.
  [`plan-stable-builds.py`](../.github/scripts/plan-stable-builds.py) reads
  `download.truenas.com` directly, in both of its layouts:
  `TrueNAS-SCALE-<codename>/<version>/` up to 25.10, `TrueNAS-<major>/<version>/`
  from 27 on (TrueNAS dropped codenames with 27). For every supported train it
  resolves each downloadable version's kernel, plans a build of the newest
  version shipping each kernel that has no build of the current SDK for that
  train (once its ISO and `.sha256` are up), and moves the train's tracked
  `version`. A new major becomes a new train automatically, and the previous
  newest train is supported for two more years (`supported_until`). See
  [Kernel-keyed builds](#kernel-keyed-builds).
- **TrueNAS preview half**: tracks the latest TrueNAS beta or RC
  (`truenas_preview.version`, e.g. `27.0.0-RC.1`; TrueNAS 26 was renamed 27 at its
  first RC). Previews are not in `scale-build` tags and ship no GITMANIFEST. They
  are published on `iso.sys.truenas.net` in one directory per channel, and the
  directory moves with the release (`TrueNAS-26-BETA/`, then `TrueNAS-27-RC/`), so
  `.github/scripts/latest-preview.py` reads the server's root index (every
  channel) plus the tracked `truenas_preview.channel_url` listing, picks the
  highest `X.Y.Z-BETA.N` / `-RC.N`, gates on the ISO being uploaded, and bumps
  `truenas_preview.version` and `channel_url` together. The runner is pinned (`truenas_preview.runner`,
  `ubuntu-24.04`) since there is no GITMANIFEST to resolve from, and `build.yml`
  fetches the ISO via an `iso_url` override. Preview builds publish as
  pre-releases (label `preview-hardware-test`) and become full releases for
  their own train when their hardware test passes.
- **MemryX half**: parses
  [Frigate's `docker/memryx/user_installation.sh`](https://github.com/blakeblackshear/frigate/blob/dev/docker/memryx/user_installation.sh)
  for the `memx-drivers=<sdk>.*` pin (currently `2.1`). Frigate explicitly
  supports one SDK at a time, so its pin **is** the target (the same
  cap-at-the-consumer logic the Hailo sysext uses). When the pin moves, the workflow resolves
  the matching `mx3_driver_pub` source tag (e.g. SDK `2.1` → `v2.1.0`) and bumps
  `memryx.sdk` + `memryx.driver_ref`.

`tracked-versions.json` shape:

```json
{
  "truenas_trains": [               // every supported stable train, newest first
    { "version": "27.0.1", "dir_url": "https://download.truenas.com/TrueNAS-27/",
      "runner": "ubuntu-24.04" },
    { "codename": "Goldeye", "version": "25.10.9",   // codename only before 26
      "dir_url": "https://download.truenas.com/TrueNAS-SCALE-Goldeye/",
      "runner": "ubuntu-22.04", "supported_until": "2028-12-08" }
  ],
  "truenas_preview": {
    "version": "27.0.0-RC.1",       // latest TrueNAS beta/RC; its train comes from the version
    "runner": "ubuntu-24.04",       // pinned per train, like the stable trains
    "channel_url": "https://iso.sys.truenas.net/TrueNAS-27-RC/"  // moves with the release
  },
  "memryx": {
    "sdk": "2.1",                       // major.minor; userspace debs pinned <sdk>.*
    "driver_ref": "v2.1.0",             // mx3_driver_pub tag the .ko is built from
    "firmware_ref": "v2.2.0",           // mx3_driver_pub tag the firmware + flash tools come from
    "driver_repo": "memryx/mx3_driver_pub",
    "apt_channel": "stable"             // stable | early_access
  }
}
```

Validated by [`validate-tracked-versions.sh`](../.github/scripts/validate-tracked-versions.sh)
in `lint.yml`.

## Release tagging + promotion

- **Tag:** `k<kernel>-memryx<sdk>-r<run_number>` (e.g. `k6.12.113-memryx2.1-r19`,
  the kernel cut at its first `-`), titled `Kernel <kernel> (TrueNAS <version>) -
  MemryX SDK <sdk> (r<run>)`. Releases from before kernel-keyed builds keep their
  `v<truenas>-memryx<sdk>-r<run>` tags. The `-r<run>` suffix is monotonic per
  workflow, so every dispatch gets a unique tag even on same-commit retries
  (GitHub immutable-release tag-burn), and it orders builds of both tag schemes
  for the Latest decision. The release notes keep the `for TrueNAS SCALE
  <version> (<train>)` header and the `Target kernel` row:
  `tests/test_notes_contract.py` renders the notes and feeds them to every
  parser.
- **Every** build publishes as a **prerelease** and opens one hardware-test
  issue: `hardware-test` for a stable target, `preview-hardware-test` for a
  TrueNAS beta/RC one. There is no override that publishes straight to Latest:
  a full release with no `verified-train` marker counts as approved for every
  train (the grandfather rule), so it would reach every box untested.
- Closing that issue as **completed** runs
  [`promote.yml`](../.github/workflows/promote.yml), which appends
  `<!-- verified-train: <train> -->` to the release notes. The train comes from
  the TrueNAS version in the notes header: the major from 26 on, `major.minor`
  before that. The build, stable or preview, is promoted in the same update
  (prerelease flag cleared, changelog appended from the previous full release
  of the same channel), and takes Latest when it is the newest signed-off build
  on any train by build order (the `-r<N>` run number). A stable box still never
  installs a preview build.
- `get.sh` and `install.sh` install a build on a train only when its notes
  carry that train's marker, or when it is a full release with no marker at
  all, and only on the kernel it was built for. Nothing else is ever
  installed, on stable or preview boxes. GitHub's "Latest" flag selects
  nothing for `get.sh`; only the older `releases/latest/download/install.sh`
  one-liner runs the Latest release's installer.

## Kernel-keyed builds

A sysext's kernel module binds to the exact kernel string (vermagic must
equal `uname -r`), and TrueNAS point releases usually reuse the previous
release's kernel. The pipeline is keyed accordingly:

- `check-releases.yml` resolves each stable version's kernel from
  `kernel-map.json`, else its `rootfs.mtree` manifest. A version whose kernel
  already has a build of the current MemryX SDK for its train (approved,
  awaiting its hardware test, a kept draft, or queued or running) needs
  nothing, and the installer serves it by kernel match. The plan is recomputed
  from the releases every run, so deleting a failed build forces a rebuild.
  Preview (BETA/RC) builds and builds from another train never count
  ([`plan-stable-builds.py`](../.github/scripts/plan-stable-builds.py)).
- A new kernel or an SDK bump gets a build, and a version whose kernel
  cannot be read is built once in case it ships a new one. The daily check
  dispatches at most 4 stable builds a run (newest train and version first;
  the rest wait for the next run), and skips a version whose build failed in
  the last 7 days, with a warning, so a broken build does not take a slot
  every day. Fix it and run `build.yml` by hand, or wait for the failure to
  age out. The preview build is dispatched separately, outside the cap and
  the skip, when the preview version or the SDK moves.
- `install.sh` (and `get.sh`, `uninstall.sh` and `restore.sh`, which carry the
  same selection code) matches `uname -r` against a release's `Target kernel`
  row, falling back to the short kernel in a k-tag when a body lost its row
  (the build planner's rule), and only from the box's own train: the
  userspace (`libmemx`, `mx_accl`, `mxa_manager`) is staged on a runner
  matched to that train's base system. It then checks the image's own
  `usr/lib/modules/<kernel>` before installing. The `memryx.kver` asset
  carries the same kernel string for external tooling; the installers do not
  read it (older immutable releases predate it).
- The README supported versions table is kernel-keyed too: `.github/kernel-map.json`
  (version to kernel, from each release's `rootfs.mtree`, refreshed by
  `gen-kernel-map.py`) plus the releases give one row per kernel with the
  range of versions it covers.
- Hardware-test sign-off is per build, which now means per kernel and train:
  one verification covers every TrueNAS version of that train sharing that
  kernel.

## Verification status

The first end-to-end build (`v25.10.4-memryx2.1-r1`, kernel
`6.12.91-production+truenas`) ran green, which already confirms the build-time
items below. The remaining ones are runtime/hardware concerns the build can't
exercise; the prerelease + hardware-test gate exists to catch them before users
do, and every assembly assumption fails loud in `build.yml` rather than shipping
a broken sysext.

**Confirmed by the first build:**

1. **Deb file layout.** The apt pool served `memx-drivers 2.1.1-1.1`,
   `memx-accl 2.1.2-1`, `mxa-manager 2.1.1-1`; the assembly globs picked up
   `libmemx.so(.2.1.1)`, `libmx_accl.so(.2)`, `usr/bin/mxa_manager` (+ bonus
   `acclBench`) and all four `cascade*.bin` firmware blobs, and the smoke-test
   passed (paths present, binaries ELF, module vermagic matches the kernel). If a
   future SDK renames/relocates these the build fails loudly; adjust the globs then.

2. **GLIBC compatibility: confirmed on hardware (r1).** The module loaded
   (`/dev/memx0` + `/dev/memx0_feature` created) and `ldd /usr/bin/mxa_manager`
   resolved every userspace lib (`libmemx.so`, `libmx_accl.so.2`, …) against the
   TrueNAS rootfs after the sysext merge + `ldconfig`. No GLIBC issue.

3. **`mxa_manager` config: resolved (r3).** `mxa_manager` hardcodes
   `/etc/memryx/mxa_manager.conf` (no `--config` flag) and the **SDK 2.1 binary
   reads it unconditionally**, exiting `critical` if it's missing, which a sysext
   can't satisfy directly (no `/etc`). The `argc`-based "skip the conf if given
   CLI flags" branch in `main_linux.cpp` only exists in newer MxAccl (≥2.2); the
   r2 attempt to pass flags was confirmed on hardware to **not** help on 2.1.
   The working fix: bundle the conf in the sysext at
   `/usr/lib/memryx/mxa_manager.conf` (taken from the `mxa-manager` deb, with a
   built-in default fallback) and have an `ExecStartPre` copy it to
   `/etc/memryx/mxa_manager.conf` on every start. `/etc` is writable on TrueNAS,
   and the copy is recreated each start so it needn't persist. r1/r2 failed with
   "Config file not found"; r3+ is fixed. (The optional `/etc/memryx/power.conf`
   read by `dfp_executor.cpp` is guarded by an `exists()` check, so its absence is
   harmless.)

4. **Firmware anti-rollback: resolved (r4), confirmed on hardware.** The SDK 2.1
   runtime requires firmware **anti-rollback cnt ≥ 6**; cards with an older
   counter fail with `accelerator has <garbage> chips` (e.g. `301989888`). The
   firmware in the `driver_ref` (`v2.1.0`) tag is the OLD cnt-5 image, so we now
   source firmware from a separate **`firmware_ref`** (`v2.2.0`, the cnt ≥ 6
   image), kept independent of the SDK-matched `driver_ref` (the kernel module
   still builds from `driver_ref`). r4 also bundles the prebuilt GPLv2+ flash
   tools (`pcieupdateflash` etc.) under `/usr/lib/memryx/flash/` and adds
   `install.sh --update-firmware`. **Flashing only works on bare metal**:
   `--update-firmware` calls `systemd-detect-virt` and refuses inside a VM,
   because VFIO passthrough silently swallows the QSPI write (confirmed on a
   Proxmox host: the in-guest flash reported OK but `verinfo` never changed;
   flashing from the bare-metal host worked). A full power-cycle is required to
   load new firmware.

## Hardware-confirmed requirements (the full working recipe)

End-to-end validated on bare-metal-flashed hardware + TrueNAS-in-Proxmox:
1. Kernel module + `mxa-manager` daemon (with `/etc/memryx/mxa_manager.conf`
   materialized by the unit, r3).
2. Firmware anti-rollback ≥ 6, flashed on **bare metal** + full power-cycle (r4).
3. Frigate as a **privileged** Custom App (`privileged: true`; `cap_add:
   SYS_RAWIO` confirmed **insufficient**, since the detector `mmap`s the BAR memory)
   with `device: PCIe:0`, `/dev/memx0`, and the `/run/mxa_manager` socket.
   The TrueNAS catalog app can't be privileged.

## Lint

[`lint.yml`](../.github/workflows/lint.yml) runs `shellcheck --severity=warning`
over `get.sh`, `scripts/*.sh` + `.github/scripts/*.sh`, validates
`tracked-versions.json` shape, runs `actionlint` (with the same shellcheck
severity) over the workflows, byte-compiles `.github/scripts/*.py` and runs the
unit tests in `tests/`.
