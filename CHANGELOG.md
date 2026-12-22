# Changelog

All notable changes to this project are documented here.

## [Unreleased]

### TrueNAS 27 and multi-train builds

- **TrueNAS 27 builds.** TrueNAS 27 publishes releases under `download.truenas.com/TrueNAS-27/<version>/TrueNAS-<version>.iso`, has no `scale-build` tags, ships no GITMANIFEST and no longer uses codenames, so the daily check never saw 27.0.0 or 27.0.1. The check, the kernel map and `build.yml` now read both download layouts. Ported from hailo8-support and coral-pcie-support.
- **Every supported train gets builds.** `tracked-versions.json` lists each supported train (`truenas_trains`) with its download directory, pinned runner and optional `supported_until`. 25.10 gets builds until 2028-12-08, two years after 27.0 shipped. A new major is adopted automatically when its first final ISO appears, with the preview's runner, and the previous newest train gets two more years.
- **Builds follow state, not events.** `plan-stable-builds.py` replaces `check-kernel-coverage.py` (and its Latest-is-a-k-tag guard: Latest has been a k-tag since r18) and the `scale-build` tag check. Every run, each kernel shipped by a downloadable version of a supported train gets a build of the current SDK if it has none, at most 4 dispatches a run. A pending build, a kept draft, or a build already queued or running counts as built; deleting a release forces a rebuild; a lost dispatch is planned again the next day; a build that failed in the last 7 days is skipped with a warning. A MemryX SDK bump rebuilds every supported kernel. `check-releases.yml` gained a `dry_run` input, and `build.yml`'s concurrency group is per build target, so several dispatches in a row no longer cancel each other.
- **Runners pinned per train.** `resolve-runner.sh` is gone (it needed the GITMANIFEST 27 no longer publishes); 25.10 builds on `ubuntu-22.04`, 27 on `ubuntu-24.04`. `build.yml` takes the ISO URL and runner from the version's train and names its runs `Build <version> driver <sdk>`. A manual run must name the TrueNAS version and MemryX SDK; blank inputs no longer pick the newest tracked train. The driver and firmware refs, repo and apt channel still default to the tracked ones.
- **Table.** The supported-versions table has a Train column, keys rows on the train in each release's notes header, and marks the rows of a train that gets no more builds (25.04, or a train past `supported_until`) as end of support.
- **A signed-off build is a full release on any train (#41).** `promote.yml` promotes a preview (beta/RC) sign-off the same way as a stable one: full release, changelog, `verified-train` marker, in one update. The changelog counts from the previous full release of the same channel. Latest is the newest signed-off build on any train by build order (the `-r<N>` run number), not the newest stable version, and a late sign-off of an older build never moves it backwards. A preview release with no marker is approved for no train. Who installs what is unchanged: the marker limits a build to its train, and a stable box never installs a preview build.
- **Preview follows TrueNAS 26 being renamed 27 (#32, #36).** 27.0.0-RC.1 was published under `iso.sys.truenas.net/TrueNAS-27-RC/`, not the tracked `TrueNAS-26-BETA/`, so the daily check missed it. `.github/scripts/latest-preview.py` now reads the server's root index (every channel) plus the tracked channel listing, and moves `truenas_preview.version` and `truenas_preview.channel_url` together. The docs call the preview train 27.

### Added

- **Kernel-keyed releases.** A sysext's kernel module binds to the exact
  kernel string (`uname -r`), and TrueNAS point releases often ship the same
  kernel, so one build covers every version on that kernel. Ported from the
  sibling hailo8-support and coral-pcie-support repos.
  - The README supported-versions table is keyed by kernel: one row per
    known stable kernel with the range of TrueNAS versions shipping it,
    including kernels with no build yet ("not built yet") and builds still
    waiting for their hardware test. Rows only name a release built for
    their own train. The new `.github/scripts/gen-kernel-map.py` maintains
    `.github/kernel-map.json` (TrueNAS version to kernel, read from each
    release's `rootfs.mtree` on `download.truenas.com`, cached, with the
    cached trains kept when the train listing comes back empty), and
    `update-supported-versions.yml` refreshes both and paginates the
    releases.
  - `get.sh`, `install.sh`, `uninstall.sh` and `restore.sh` select by the
    running kernel: a release's `Target kernel` notes row must equal
    `uname -r` (a `k<kernel>-...` tag whose notes lost the row matches by
    its tag, promoted only). A box on a version that never had a build of
    its own gets the build for its kernel. The **train guard** serves a
    kernel match only from the box's own train, since the userspace is
    staged against that train's base system; a refused cross-train match is
    named in a warning. Releases without a kernel row fall back to the exact
    TrueNAS version. The channel gate (a stable box never installs a BETA/RC
    build, by tag or notes header) and the approval gate are unchanged, and
    the no-match message still names the waiting hardware-test issues. The
    shared block stays a verbatim copy in all four scripts.
  - `install.sh` refuses an image whose `usr/lib/modules/<kernel>` does not
    match the running kernel before changing anything, and replaces the
    live pool image by staging `memryx.raw.new` and renaming it over the old
    one instead of rewriting the loop-mounted file in place.
  - Builds are released per kernel: `build.yml` tags
    `k<kernel>-memryx<sdk>-r<run>` (e.g. `k6.12.105-memryx2.1-r17`), titles
    the release `Kernel <kernel> (TrueNAS <version>) - MemryX SDK <sdk>
    (r<run>)`, ships a `memryx.kver` asset, and keeps the notes header and
    `Target kernel` row every parser reads (pinned by
    `tests/test_notes_contract.py`). The publish step classifies the build
    once (k-tags carry no BETA marker) and retries; the hardware-test issue
    takes its label from it and names the kernel and train the build
    serves. Older `v<truenas>-...` releases keep their tags.
  - `check-releases.yml` resolves a new stable version's kernel from its
    `rootfs.mtree` and skips the build when a release for that kernel and
    SDK is already served on the version's train
    (`.github/scripts/check-kernel-coverage.py`). A build still awaiting its
    hardware test also skips the build but holds the tracked version back.
    Coverage only counts once the Latest release is a k-tag (the older
    one-liner runs Latest's installer); preview and cross-train builds never
    count. `promote.yml` takes a k-tag build's train from its notes header.
    Superseded: `plan-stable-builds.py` replaced `check-kernel-coverage.py`
    and its Latest guard (see the top of this file).
- **Per-train approval, and a `get.sh` bootstrap.** A hardware test now approves
  a build for the TrueNAS train it was built for, and nothing unapproved is ever
  installed.
  - `get.sh` on `main` is the new entry point (`.../main/get.sh`, see the
    README). It detects the TrueNAS version and train, picks the newest
    approved release built for that version, downloads that release's
    `install.sh`, `memryx-lib.sh`, `memryx.raw` and `memryx.raw.sha256`,
    verifies the image, and runs that release's installer with the local image.
    `--uninstall` runs the same release's `uninstall.sh`/`restore.sh`, and
    `--release=TAG` pins one. The old
    `releases/latest/download/install.sh` one-liner still works, but it runs
    whatever installer Latest carries.
  - **Approved** means the release notes carry `<!-- verified-train: <train> -->`
    for the box's train, or the release is a full (non-prerelease) release with
    no marker at all (promoted before per-train sign-off, grandfathered for
    every train). The train is the major version from 26 on (every 27.x
    release, RCs included, is train 27; TrueNAS 26 was renamed 27 at its
    first RC) and `major.minor` before that. There
    is no fallback to an unverified build, on stable or preview boxes: a beta
    box no longer installs an unverified beta build straight away.
  - The selection is one shared block, carried verbatim by `get.sh`,
    `scripts/install.sh`, `scripts/uninstall.sh` and `scripts/restore.sh` (each
    a self-contained `curl | bash` script); `tests/test_release_selection.py`
    fails CI when the copies drift. The exact-TrueNAS-version match that picks a
    release is unchanged; approval is one extra filter on top of it.
    Superseded: the match is by running kernel now (see Kernel-keyed
    releases above).
  - Script-only modes (`--check`, `--help`, `--uninstall`, a user-supplied
    image) load no module from the release, so they fall back to the newest
    approved release built for the box's **own train**, never one built for
    another train. With none, they fail with the waiting hardware-test issue
    named and `--release=TAG` offered.
  - `promote.yml` handles `hardware-test` and `preview-hardware-test` issues
    closed as completed: it appends the `verified-train` marker, taking the
    train from the TrueNAS version in the release notes header. A stable
    sign-off still promotes (prerelease cleared, Latest when it is the newest
    stable version, changelog appended) in the same update; a preview sign-off
    adds the marker only and the build stays a prerelease. Issues opened before
    per-train approval keep working. Superseded by #41: a preview sign-off
    promotes too, and Latest is the newest signed-off build on any train.
  - `install.sh` gained `--release=TAG`, and no longer fetches `memryx-lib.sh`
    from `releases/latest`: it uses the sibling file, the copy bundled in a
    local `.raw`, or the chosen release. `uninstall.sh` and `restore.sh` do the
    same for `restore.sh` and `memryx-lib.sh`, and both take `--release=TAG`.
  - `tests/` (run by a new `lint.yml` job) covers the approval filter, the
    script-only fallback, the no-candidate message, train-key parsing,
    `promote.yml`'s marker logic and end-to-end `get.sh` runs against stubbed
    `curl`/`midclt`.

### Removed

- **`build.yml`'s `mark_latest` input**, and the `mark_latest: 'false'` it was
  handed by `check-releases.yml`. It published straight to Latest as a full
  release with no `verified-train` marker, which the grandfather rule would
  then treat as approved on every train, untested. Every build now publishes as
  a prerelease and opens its hardware-test issue; only `promote.yml` approves
  one.

Initial implementation of the MemryX MX3 sysext for TrueNAS SCALE, adapted from
the sibling [coral-pcie-support](https://github.com/truenas-community-sysexts/coral-pcie-support)
and [hailo8-support](https://github.com/truenas-community-sysexts/hailo8-support)
CI/CD approach.

### Fixed

- **Docker waits for the boot scripts, for at most 60 seconds** (truenas-community-sysexts/.github#26). TrueNAS starts Docker while PREINIT scripts still run. Merging a sysext at boot takes the files of all merged sysexts away for a moment, and a container that starts just then can fail ("no such file or directory") and stay down. The PREINIT script now makes `docker.service` wait until all PREINIT scripts are done. After 60 seconds Docker starts regardless, so a stuck script cannot keep apps down.
- **Installers run under sudo on TrueNAS 24.10 to 25.10.** The release picker in `get.sh`,
  `install.sh`, `uninstall.sh` and `restore.sh` was passed to Python as one 12.3 KB `python3 -c`
  argument. TrueNAS turns on sudo's `log_subcmds` on these versions, and the sudo it ships kills
  any command with an argument of 4096 bytes or more (`sudo: argv[2] mismatch`), so
  `curl ... | sudo bash` failed for anyone not logged in as root. The picker now runs as
  `python3 -` from a quoted heredoc and reads the release pages from the file named by
  `RELEASES_FILE`. A test holds every inline `-c` program in the scripts under 2048 bytes.
- **`/dev/memx0` is created `crw-rw-rw-` again.** The upstream PCIe header defines the node mode
  as `0x0666` (hex, 0o3146), so the device came up `c--xr-SrwT`, and the sysext udev rule did not
  correct it (seen on TrueNAS 26.0.0-BETA.3 hardware). New build-time patch
  `patches/0002-pcie-devnode-mode-octal.patch` makes it octal `0666` in both driver copies; the
  applier skips it once upstream fixes the pinned tag.
- **`grep -q` no longer reads from a pipe under `pipefail`.** It exits at its first match, so the
  command feeding it could die of SIGPIPE and turn a match into a failure (shellcheck SC2337).
  `install.sh`, `restore.sh` and the build and release-check workflows now match in `awk` or
  give `grep` a here-string.

### Hardware bring-up fixes (r2-r4)

- **r2**: prerelease `install.sh` couldn't fetch `memryx-lib.sh` from
  `releases/latest` (a fresh repo has no Latest); now bundled in the `.raw` and
  extracted from a local image.
- **r3**: `mxa-manager` died with `Config file not found at
  /etc/memryx/mxa_manager.conf` (the SDK 2.1 binary reads that hardcoded path
  unconditionally; a sysext can't ship `/etc`). The unit now copies a bundled
  conf into `/etc/memryx/` via `ExecStartPre` on every start.
- **r4**: **firmware anti-rollback**: the SDK 2.1 runtime requires firmware
  cnt ≥ 6, but the `v2.1.0`-tag firmware we shipped was the stale cnt-5 image
  (cards failed with `accelerator has <garbage> chips`). Firmware now comes from
  a separate **`firmware_ref`** (`v2.2.0`, cnt ≥ 6); added `install.sh
  --update-firmware` with the bundled flash tools, gated to **bare metal** only
  (VFIO blocks flashing from a passthrough VM). Documented the full
  hardware-confirmed recipe: firmware ≥ 6 (bare-metal flash + power-cycle) +
  Frigate as a **privileged** Custom App (SYS_RAWIO insufficient) with
  `device: PCIe:0`.
- **Driver log-noise patch (build-time, no version change).** `build.yml` now
  applies `patches/*.patch` to the cloned `mx3_driver_pub` tree before compiling,
  via the idempotent `.github/scripts/apply-driver-patches.sh`. The first patch
  gates the un-guarded `fops_read`/`fops_write` `wait timeout N(s), retrying
  again` `pr_info` logs behind `#ifdef DEBUG` (matching every other diagnostic in
  that file), so an idle-but-open accelerator (Frigate holding the device
  between motion-gated detections) no longer floods the kernel log every ~10s on
  a perfectly healthy card. Upstreamed as `scyto/mx3_driver_pub` branch
  `gate-fops-timeout-debug-logs` (PR pending); the applier auto-skips the patch
  once the fix lands in the pinned `driver_ref`.

### Added

- **TrueNAS 26 beta preview channel.** A `truenas_preview` block in
  `tracked-versions.json` tracks the latest TrueNAS 26 beta (e.g. `26.0.0-BETA.2`).
  Because 26 betas are not in `scale-build` tags and ship no GITMANIFEST,
  `check-releases.yml` scrapes the browsable channel listing
  (`iso.sys.truenas.net/TrueNAS-26-BETA/`) for the highest `X.Y.Z-BETA.N`/`-RC.N`,
  ISO-gates it, and `build.yml` fetches the ISO via an `iso_url` override against a
  pinned runner. A MemryX SDK bump now dispatches **both** a stable (25.x) and a
  preview (26-beta) build; a TrueNAS-only bump on one channel builds just that
  channel. Preview builds publish as permanent pre-releases (label
  `preview-hardware-test`) and are never promoted to Latest, so stable installs are
  unaffected; `promote.yml` additionally refuses any `BETA`/`RC` tag.
  Superseded: since #41 a preview sign-off makes a full release and
  `promote.yml` no longer refuses `BETA`/`RC` tags; since #32 the preview
  follows the release into a new channel directory (`TrueNAS-27-RC/` after
  TrueNAS 26 was renamed 27).
- **Full Frigate-ready host stack in one sysext.** Ships the MX3 PCIe kernel
  module, the MemryX userspace runtime (`libmemx` / `mx_accl`), the `mxa-manager`
  daemon, firmware, udev rules, and the boot-time PREINIT activation: everything
  Frigate's `memryx` detector needs on the host.
- **Two-source build.** `build.yml` compiles `memx_cascade_plus_pcie.ko` from
  [memryx/mx3_driver_pub](https://github.com/memryx/mx3_driver_pub) (GPLv2) against
  the exact TrueNAS kernel headers, and pulls the redistributable userspace stack
  from MemryX's `developer.memryx.com/deb` packages pinned to the Frigate SDK.
- **`mxa-manager.service` daemon.** Persistent unit (adapted from MemryX's
  upstream) that runs `/usr/bin/mxa_manager`, waits for `/dev/memx0`, exposes
  `/run/mxa_manager`, and is ordered `Before=docker.service` so containers start
  after the socket exists.
- **`memryx-load.service`.** Oneshot module load, idempotent (guards on
  `/sys/module/memx_cascade_plus_pcie`), with restart-loop caps.
- **Frigate SDK cap.** `check-releases.yml` parses Frigate's
  `docker/memryx/user_installation.sh` for the pinned MemryX SDK (currently 2.1)
  and resolves the matching driver source tag, mirroring how the Hailo sysext
  caps at Frigate's HailoRT pin.
- **TrueNAS auto-tracking.** Daily check bumps the TrueNAS version/train and
  dispatches a kernel-matched build, same as the sibling sysexts.
  Superseded: `plan-stable-builds.py` plans builds from the download
  listings for every supported train (see the top of this file).
- **`install.sh --check` / `--dry-run`.** Read-only probe (device node, module,
  daemon + socket, sysext merge, persistence, PREINIT registration, kernel match,
  PREINIT boot result) and a no-op validation mode.
- **Prerelease + hardware-test gate.** Auto-builds publish as prereleases and open
  a `hardware-test` issue; closing it as completed promotes the build to Latest
  (`promote.yml`). Superseded: a sign-off now approves the build for its own
  train only, and `get.sh` does not read Latest (see per-train approval and
  #41 above).
- **Build-time smoke test.** Asserts required paths exist, key binaries are ELF,
  and the module vermagic matches the target kernel before publishing.

### Notes

- Open verification items for the first hardware build (exact deb layout, GLIBC
  compatibility, `mxa_manager` config, firmware flashing) are tracked in
  [docs/build-ci-notes.md](docs/build-ci-notes.md).
