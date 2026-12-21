#!/usr/bin/env bash
# Installs the pre-built memryx.raw sysext on a running TrueNAS system.
# All compilation happens on GitHub Actions; this script only downloads and
# places the pre-built memryx.raw file, then loads the MX3 PCIe kernel module
# and starts the mxa-manager device-management daemon.
#
# The sysext bundles everything (kernel module, libmemx/mx_accl runtime,
# mxa_manager daemon, firmware, udev) — no install-time download from MemryX
# is needed. Frigate's `memryx` detector connects to /run/mxa_manager (created
# by the daemon) and /dev/memx0.
#
# Usage: curl -fsSL https://raw.githubusercontent.com/truenas-community-sysexts/memryx-mx3-support/main/get.sh | sudo bash
#    or: curl -fsSL <release-url>/install.sh | sudo bash
#    or: sudo ./install.sh [path-to-memryx.raw]
#    or: sudo ./install.sh --pool=fast
#    or: sudo ./install.sh --check          (probe an existing install)
#    or: sudo ./install.sh --release=TAG    (that release, no selection)
#    or: sudo ./install.sh --dry-run        (validate without modifying)
# See --help for the full option list.
#
# With no --release and no local image, it installs the newest release
# approved for this box's TrueNAS train and built for its running kernel
# (see the approved-release block below). Nothing unverified is installed,
# and an image built for another kernel is refused before anything changes.

set -euo pipefail

# do_check: read-only probe of an existing install. Exits 0 if all checks
# pass (warnings allowed), 1 if any check fails. Used by --check.
do_check() {
    local pass=0 warn=0 fail=0
    local mark_ok="✓" mark_warn="⚠" mark_fail="✗"
    local -a status_lines=()
    local -a hint_lines=()

    record_pass() { status_lines+=("  ${mark_ok} $1"); pass=$((pass+1)); }
    record_warn() {
        status_lines+=("  ${mark_warn} $1"); warn=$((warn+1))
        [ -n "${2:-}" ] && hint_lines+=("    → $2")
    }
    record_fail() {
        status_lines+=("  ${mark_fail} $1"); fail=$((fail+1))
        [ -n "${2:-}" ] && hint_lines+=("    → $2")
    }

    echo "=== MemryX MX3 install status ==="
    echo ""

    # 1. PCIe device node
    if [ -e /dev/memx0 ]; then
        record_pass "Device /dev/memx0 present"
    else
        record_fail "Device /dev/memx0 not present" \
            "is the MemryX MX3 seated, and was the system rebooted after install?"
    fi

    # 2. Kernel module loaded
    # awk reads all of its input: an early-exiting grep -q would SIGPIPE
    # lsmod, and pipefail would turn a match into a failure.
    if lsmod 2>/dev/null | awk '$1 == "memx_cascade_plus_pcie" {f = 1} END {exit !f}'; then
        record_pass "Kernel module memx_cascade_plus_pcie loaded"
    else
        record_fail "Kernel module memx_cascade_plus_pcie not loaded" \
            "reinstall with $(get_sh), or manually insmod /usr/lib/modules/\$(uname -r)/extra/memx_cascade_plus_pcie.ko"
    fi

    # 2b. mxa-manager daemon active and its runtime socket dir present.
    # Frigate connects to /run/mxa_manager; without the daemon the MX3 is
    # visible at /dev/memx0 but applications can't use it.
    if systemctl is-active --quiet mxa-manager 2>/dev/null; then
        record_pass "mxa-manager daemon active"
    else
        record_fail "mxa-manager daemon not active" \
            "check 'systemctl status mxa-manager'; the daemon needs /dev/memx0 present"
    fi
    if [ -d /run/mxa_manager ]; then
        record_pass "Runtime socket dir /run/mxa_manager present"
    else
        record_warn "/run/mxa_manager not present" \
            "mxa-manager creates it on start; check the daemon status"
    fi

    # 2c. Firmware (informational). The anti-rollback counter isn't exposed in
    # verinfo, so we can't assert >= 6 here — but if the device is present we
    # surface its firmware commit and point at the fix for the tell-tale
    # "accelerator has <garbage> chips" failure (firmware too old).
    if [ -r /sys/memx0/verinfo ]; then
        local fw_commit
        fw_commit=$(grep -oE 'FW_CommitID=0x[0-9a-fA-F]+' /sys/memx0/verinfo 2>/dev/null | head -1)
        record_pass "Device firmware present (${fw_commit:-version unknown})"
        if systemd-detect-virt -q --vm 2>/dev/null; then
            hint_lines+=("    → firmware (anti-rollback cnt >= 6) must be flashed on the BARE-METAL host, not this VM")
        else
            hint_lines+=("    → if a detector reports 'accelerator has <garbage> chips', run: $(get_sh --update-firmware)")
        fi
    fi

    # 3. Activation symlink present and resolves to an image. It lives on tmpfs
    # (/run/extensions), so the PREINIT script recreates it on every boot; a
    # missing symlink is a warning, not a hard failure.
    if [ -L /run/extensions/memryx.raw ] && [ -f /run/extensions/memryx.raw ]; then
        record_pass "Activation symlink /run/extensions/memryx.raw resolves to an image"
    else
        record_warn "Activation symlink /run/extensions/memryx.raw missing or dangling" \
            "the PREINIT script recreates it on boot; reboot, or reinstall with $(get_sh)"
    fi

    # 4. Sysext merged into /usr
    if systemd-sysext list 2>/dev/null | awk '$1 == "memryx" {f = 1} END {exit !f}'; then
        record_pass "Sysext merged into /usr"
    else
        record_warn "Sysext not currently merged" \
            "the PREINIT script merges it on boot; check 'systemctl status systemd-sysext'"
    fi

    # 5. Persistent config dir (same resolver as install path)
    local persist_dir=""
    if resolve_persist_dir; then
        persist_dir="$PERSIST_DIR"
        record_pass "Persistent config at ${persist_dir}"
    else
        record_fail "No persistent config resolved" \
            "reinstall with $(get_sh --pool=NAME) (or --persist-path=PATH)"
    fi

    # 6. Backup memryx.raw on persistent pool
    if [ -n "$persist_dir" ] && [ -f "${persist_dir}/memryx.raw" ]; then
        record_pass "Backup ${persist_dir}/memryx.raw present"
    elif [ -n "$persist_dir" ]; then
        record_fail "Backup memryx.raw missing in ${persist_dir}" "reinstall with $(get_sh)"
    fi

    # 7. PREINIT script on disk
    if [ -n "$persist_dir" ] && [ -x "${persist_dir}/memryx-preinit.sh" ]; then
        record_pass "PREINIT script ${persist_dir}/memryx-preinit.sh present and executable"
    elif [ -n "$persist_dir" ]; then
        record_fail "PREINIT script missing or not executable in ${persist_dir}" "reinstall with $(get_sh)"
    fi

    # 8. PREINIT registered with TrueNAS middleware (read-only midclt query)
    if command -v midclt >/dev/null 2>&1; then
        local lookup script_when script_enabled
        lookup=$(memryx_init_script_lookup)
        case "$lookup" in
            error)
                record_warn "Could not query TrueNAS middleware" \
                    "run with sudo on TrueNAS SCALE"
                ;;
            "")
                record_fail "No init script registered for memryx" "reinstall with $(get_sh)"
                ;;
            *)
                IFS='|' read -r _ script_when script_enabled <<<"$lookup"
                if [ "$script_when" = "PREINIT" ] && [ "$script_enabled" = "True" ]; then
                    record_pass "PREINIT script registered with TrueNAS middleware (PREINIT, enabled)"
                else
                    record_warn "Init script registered but not as enabled PREINIT" \
                        "reinstall with $(get_sh) to fix"
                fi
                ;;
        esac
    else
        record_warn "midclt not available, skipping middleware check" \
            "this script must run on TrueNAS SCALE"
    fi

    # 9. Kernel module path matches running kernel
    local running_kver memx_ko
    running_kver=$(uname -r)
    memx_ko="/usr/lib/modules/${running_kver}/extra/memx_cascade_plus_pcie.ko"
    if [ -f "$memx_ko" ]; then
        record_pass "Kernel module path matches running kernel ${running_kver}"
    else
        record_fail "Missing memx_cascade_plus_pcie.ko for running kernel ${running_kver}" \
            "reinstall with $(get_sh), which installs the approved build for this kernel; see docs/troubleshooting.md"
    fi

    # 10. PREINIT script result on last boot.
    # memryx-preinit.sh logs via `logger -t memryx-preinit`, so journalctl can
    # filter by tag. The script ends with a "Done" sentinel on success; any
    # ERROR: line in the same boot indicates a failure path was hit.
    if ! command -v journalctl >/dev/null 2>&1; then
        record_fail "journalctl not available, cannot read PREINIT result" \
            "this script must run on TrueNAS SCALE"
    else
        local preinit_log preinit_last
        preinit_log=$(journalctl -b -t memryx-preinit --no-pager -o cat 2>/dev/null || true)
        if [ -z "$preinit_log" ]; then
            record_warn "No memryx-preinit entries this boot" \
                "PREINIT may not be registered yet; reboot after install, or reinstall with $(get_sh)"
        elif grep -q '^ERROR:' <<< "$preinit_log"; then
            preinit_last=$(printf '%s' "$preinit_log" | grep '^ERROR:' | head -1)
            record_fail "PREINIT logged an error this boot: ${preinit_last}" \
                "see full log: journalctl -b -t memryx-preinit"
        else
            preinit_last=$(printf '%s' "$preinit_log" | tail -1)
            if [ "$preinit_last" = "Done" ]; then
                record_pass "PREINIT completed successfully this boot"
            else
                record_warn "PREINIT ran but did not log the Done sentinel (last: ${preinit_last})" \
                    "review full log: journalctl -b -t memryx-preinit"
            fi
        fi
    fi

    printf '%s\n' "${status_lines[@]}"
    echo ""
    if [ "${#hint_lines[@]}" -gt 0 ]; then
        printf '%s\n' "${hint_lines[@]}"
        echo ""
    fi
    printf 'Summary: %d ok, %d warn, %d fail\n' "$pass" "$warn" "$fail"

    [ "$fail" -gt 0 ] && return 1
    return 0
}

# do_update_firmware: flash the bundled cnt>=6 MX3 firmware to the card's QSPI.
# BARE METAL ONLY — VFIO passthrough silently swallows the QSPI writes, so we
# refuse inside a VM and print the host-side procedure. Requires the sysext to
# be installed+merged (the flash tool + firmware live in it). A full power-cycle
# is needed afterward; the card only reads firmware from QSPI at power-on.
do_update_firmware() {
    local fw="/usr/lib/firmware/cascade_4chips_flash.bin"
    local flash="/usr/lib/memryx/flash/pcieupdateflash"

    # 1. VM guard — flashing from a passthrough guest does not work.
    if command -v systemd-detect-virt >/dev/null 2>&1 && systemd-detect-virt -q --vm; then
        local virt; virt=$(systemd-detect-virt 2>/dev/null || echo "vm")
        echo "ERROR: this TrueNAS is a VM (${virt}). MX3 firmware CANNOT be flashed from a" >&2
        echo "  passthrough guest — VFIO silently drops the QSPI writes. Flash on the" >&2
        echo "  bare-metal hypervisor host instead:" >&2
        echo "    1. shut down this VM" >&2
        echo "    2. on the host:  echo <BDF> > /sys/bus/pci/drivers/vfio-pci/unbind   # BDF from: lspci -d 1fe9:" >&2
        echo "    3. git clone https://github.com/memryx/mx3_driver_pub && cd mx3_driver_pub" >&2
        echo "       tools/flash_update_tool/bin/x86_64/pcieupdateflash -f firmware/cascade_4chips_flash.bin" >&2
        echo "    4. FULL power-cycle the host (a reboot is NOT enough) to load the new firmware" >&2
        return 1
    fi

    [ -e /dev/memx0 ] || { echo "ERROR: /dev/memx0 not present — is the MX3 seated and the sysext merged?" >&2; return 1; }
    [ -x "$flash" ]   || { echo "ERROR: flash tool not found at ${flash} — install the sysext first." >&2; return 1; }
    [ -f "$fw" ]      || { echo "ERROR: firmware not found at ${fw} — install the sysext first." >&2; return 1; }

    echo "=== MX3 firmware update (bare metal) ==="
    echo "Current device firmware:"
    sed 's/^/  /' /sys/memx0/verinfo 2>/dev/null || echo "  (could not read /sys/memx0/verinfo)"
    echo ""
    echo "WARNING: this writes the card's QSPI flash. Do not interrupt it."
    if [ "$FORCE" != "1" ]; then
        if { : </dev/tty; } 2>/dev/null; then
            printf 'Flash %s now? [y/N] ' "$fw"
            read -r ans </dev/tty || ans=""
            case "$ans" in y|Y|yes|YES) ;; *) echo "Aborted."; return 1 ;; esac
        else
            echo "ERROR: no terminal to confirm; re-run with --force to flash non-interactively." >&2
            return 1
        fi
    fi

    # Release the device: stop the daemon, unload the module (the flasher does
    # direct PCIe access and needs the driver out of the way).
    echo "Stopping mxa-manager and unloading the driver..."
    systemctl stop mxa-manager 2>/dev/null || true
    if lsmod 2>/dev/null | awk '$1 == "memx_cascade_plus_pcie" {f = 1} END {exit !f}'; then
        rmmod memx_cascade_plus_pcie || {
            echo "ERROR: could not unload memx_cascade_plus_pcie (in use?). Stop any consumers (e.g. docker stop frigate) and retry." >&2
            return 1
        }
    fi

    echo "Flashing..."
    if ! "$flash" -f "$fw"; then
        echo "ERROR: firmware flash failed." >&2
        return 1
    fi

    echo ""
    echo "=== Firmware flash complete ==="
    echo "A FULL POWER-CYCLE is now required (power off, then on — a soft reboot is"
    echo "NOT enough; the card only loads firmware from QSPI at power-on)."
    echo "After power-on, verify: cat /sys/memx0/verinfo"
    return 0
}

# if_real: run a command unless --dry-run is set, in which case print what
# would have been run. For redirections and heredocs, gate the entire block
# manually with `if [ "$DRY_RUN" = "1" ]; then ... else ... fi` since the
# shell evaluates redirections before the command runs.
if_real() {
    if [ "$DRY_RUN" = "1" ]; then
        printf '[dry-run] would: %s\n' "$*"
    else
        "$@"
    fi
}

# resolve_persist_dir: determine where persistent config lives.
# Priority: --persist-path > --pool > existing config dir > only-data-pool
#         > interactive prompt (multi-pool) > error (no tty + ambiguous)
# Sets PERSIST_DIR on success; prints to stderr and returns 1 on failure.
resolve_persist_dir() {
    PERSIST_DIR=""
    local d p
    local -a existing=() pools=() choices=()
    local header n i

    if [ -n "${PERSIST_PATH:-}" ]; then
        PERSIST_DIR="$PERSIST_PATH"
        return 0
    fi
    if [ -n "${POOL_NAME:-}" ]; then
        PERSIST_DIR="/mnt/${POOL_NAME}/.config/memryx"
        return 0
    fi

    shopt -s nullglob
    for d in /mnt/*/.config/memryx; do
        [ -d "$d" ] && existing+=("$d")
    done
    shopt -u nullglob

    if [ "${#existing[@]}" -eq 1 ]; then
        PERSIST_DIR="${existing[0]}"
        echo "Re-using existing config: $PERSIST_DIR"
        return 0
    fi

    while IFS= read -r p; do
        [ -n "$p" ] && [ "$p" != "boot-pool" ] && pools+=("$p")
    done < <(zpool list -H -o name 2>/dev/null)

    if [ "${#existing[@]}" -eq 0 ] && [ "${#pools[@]}" -eq 0 ]; then
        echo "ERROR: No ZFS pool found (excluding boot-pool). Cannot set up persistence." >&2
        echo "  Re-run with --pool=<name> or --persist-path=/mnt/<pool>/<path>" >&2
        return 1
    fi

    if [ "${#existing[@]}" -eq 0 ] && [ "${#pools[@]}" -eq 1 ]; then
        PERSIST_DIR="/mnt/${pools[0]}/.config/memryx"
        echo "Auto-selected pool: ${pools[0]} → $PERSIST_DIR"
        return 0
    fi

    if [ "${#existing[@]}" -gt 1 ]; then
        header="Found existing memryx configs on multiple pools:"
        choices=("${existing[@]}")
    else
        header="Multiple data pools available (no existing config):"
        for p in "${pools[@]}"; do
            choices+=("/mnt/${p}/.config/memryx")
        done
    fi

    if ! { : </dev/tty; } 2>/dev/null; then
        echo "ERROR: $header" >&2
        echo "  No controlling terminal. Pass --pool=<name> or --persist-path=<path>." >&2
        return 1
    fi

    echo "$header"
    for i in "${!choices[@]}"; do
        echo "  [$((i+1))] ${choices[$i]}"
    done
    while true; do
        printf 'Pick one (1-%d): ' "${#choices[@]}"
        read -r n </dev/tty || return 1
        if [[ "$n" =~ ^[0-9]+$ ]] && [ "$n" -ge 1 ] && [ "$n" -le "${#choices[@]}" ]; then
            PERSIST_DIR="${choices[$((n-1))]}"
            echo "Selected: $PERSIST_DIR"
            return 0
        fi
        echo "  Invalid. Enter 1-${#choices[@]}."
    done
}

# BEGIN approved-release (a verbatim copy lives in get.sh, scripts/install.sh,
# scripts/uninstall.sh and scripts/restore.sh, each a self-contained curl|bash
# script; tests/test_release_selection.py fails CI when the copies differ)

# TrueNAS version of this box: the version string decides the release channel
# (stable vs preview) and the train. The running kernel picks the build.
detect_truenas_version() {
    local v
    v=$(midclt call system.info | python3 -c "
import sys, json
try:
    print(json.load(sys.stdin)['version'])
except Exception as e:
    print(f'ERROR: {e}', file=sys.stderr)
    sys.exit(1)
") || { echo "ERROR: Failed to detect TrueNAS version" >&2; return 1; }
    [ -n "$v" ] || { echo "ERROR: TrueNAS version is empty" >&2; return 1; }
    printf '%s\n' "$v"
}

# Train key of a TrueNAS version: the major version from 26 on (27.0.0-RC.1
# and 27.0.1 are both train 27), major.minor before that (25.10.7 is 25.10,
# 25.04.2.6 is 25.04). Fails on anything else. Copied verbatim from
# nvidia-driver-support's get.sh; the selection's train_key applies the same
# rule to the version in a release's notes header, and promote.yml's trainKey
# is held to it by tests/test_promote.py.
truenas_train_key() {
    local v="$1" major minor
    major="${v%%.*}"
    case "$major" in ''|*[!0-9]*) return 1 ;; esac
    if [ "$major" -ge 26 ]; then
        printf '%s\n' "$major"
        return 0
    fi
    case "$v" in *.*) ;; *) return 1 ;; esac
    minor="${v#*.}"
    minor="${minor%%[!0-9]*}"
    [ -n "$minor" ] || return 1
    printf '%s.%s\n' "$major" "$minor"
}

# Every page of the repo's releases, appended to $1 as one JSON array per
# page. The oldest releases are exactly the ones a single newest-first page
# drops once the repo outgrows it, and the version and scripts-only fallbacks
# need them. Only a full page can have more behind it; anything else (short
# page, API error object) ends the loop, and the selection reports API errors.
fetch_release_pages() {
    local out="$1" page=1 page_json page_len
    : > "$out"
    while :; do
        page_json=$(curl -sS --max-time 30 "https://api.github.com/repos/${REPO}/releases?per_page=100&page=${page}") \
            || { echo "ERROR: Failed to query GitHub releases" >&2; return 1; }
        printf '%s\n' "$page_json" >> "$out"
        page_len=$(printf '%s' "$page_json" | python3 -c "
import sys, json
try:
    doc = json.load(sys.stdin)
except Exception:
    print(0)
else:
    print(len(doc) if isinstance(doc, list) else 0)
")
        [ "$page_len" -eq 100 ] || break
        page=$((page + 1))
    done
}

# The newest release approved for train $4 on a box running TrueNAS $2 on
# kernel $3, chosen from the release pages in $5. $1 is the mode: "install"
# (the image is installed, so the release must be built for this kernel and
# this train) or "scripts" (only the release's scripts run: --check, --help,
# uninstall, a user's own image; see the selection below). $6, when given, is
# a file holding the repo's open issues, so the no-match message can name the
# hardware tests that are waiting. Prints the tag; explains on stderr and
# fails when there is none (exit 3 when nothing is approved, 1 on an API or
# parse error).
select_approved_release() {
    # On stdin, not in -c: sudo's log_subcmds (on in TrueNAS 24.10 to 25.10)
    # kills any command with an argument of 4096 bytes or more.
    MODE="$1" VERSION="$2" KVER="$3" TRAIN="$4" ISSUES_FILE="${6:-}" REPO="$REPO" RELEASES_FILE="$5" python3 - <<'PY'
# BEGIN release-selection (extracted verbatim by tests/test_release_selection.py;
# no line may be exactly PY, which would end the heredoc)
import sys, json, os, re
# RELEASES_FILE holds one JSON array per fetched API page, concatenated.
decoder = json.JSONDecoder()
with open(os.environ['RELEASES_FILE'], encoding='utf-8') as f:
    text = f.read()
data = []
pos = 0
while pos < len(text):
    if text[pos].isspace():
        pos += 1
        continue
    try:
        doc, pos = decoder.raw_decode(text, pos)
    except ValueError:
        print('Failed to parse GitHub API response', file=sys.stderr)
        sys.exit(1)
    if isinstance(doc, dict) and 'message' in doc:
        msg = doc['message']
        if 'rate limit' in msg.lower():
            print('GitHub API rate limit exceeded (60 requests/hour for unauthenticated calls).', file=sys.stderr)
            print('Wait a few minutes and try again.', file=sys.stderr)
        else:
            print(f'GitHub API error: {msg}', file=sys.stderr)
        sys.exit(1)
    elif isinstance(doc, list):
        data.extend(doc)
    else:
        print('Failed to parse GitHub API response', file=sys.stderr)
        sys.exit(1)
if not text.strip():
    print('Failed to parse GitHub API response', file=sys.stderr)
    sys.exit(1)
version = os.environ['VERSION']
kver = os.environ['KVER']
# This box's train key, from truenas_train_key (same rule as train_key below).
train = os.environ['TRAIN']
repo = os.environ.get('REPO', '')
# Scripts only (--check, --help, uninstall, a user's own image): no module
# from the release is loaded, so a release built for another kernel of this
# train serves when this kernel has no approved build. See the selection
# below.
scripts_only = os.environ.get('MODE', 'install') == 'scripts'
# Channel gate: a BETA/RC box is on the preview channel and may install
# preview builds, full releases or prereleases (preview builds signed off
# before 2026-10-06 stayed prereleases). A stable box only installs promoted
# (non-prerelease) builds and never a preview build, whatever its flag: an
# unverified stable build stays a prerelease until a human closes its
# hardware-test issue, and auto-installing one would bypass that gate. On
# both channels the approval gate below also applies: no unverified build is
# installed, not even on a preview box.
vu = version.upper()
is_preview = ('-BETA' in vu) or ('-RC' in vu)
hdr_re = re.compile(r'for TrueNAS SCALE (\S+)')
def preview_release(release):
    # Kernel-keyed tags (k6.18.52-...) carry no BETA marker, so the tag check
    # alone does not cover new preview builds; the notes header still names
    # the TrueNAS version they were built for.
    tu = release.get('tag_name', '').upper()
    if ('-BETA' in tu) or ('-RC' in tu):
        return True
    m = hdr_re.search(release.get('body') or '')
    hv = m.group(1).upper() if m else ''
    return ('-BETA' in hv) or ('-RC' in hv)
# Approval gate (per-train sign-off). promote.yml writes one verified-train
# line into the notes when a hardware-test issue for the build closes as
# completed; the train is the one the build was made for. A release with a
# line for this train is approved here; lines for other trains only are not.
# A full release with no line at all was promoted before per-train sign-off
# and is grandfathered for every train, unless it is a preview build. Nothing
# else qualifies: there is no fallback to an unverified build, on stable or
# preview boxes.
vt_re = re.compile(r'^[ \t]*<!--\s*verified-train:\s*([^\s>]+?)\s*-->', re.M)
def verified_trains(release):
    return set(vt_re.findall(release.get('body') or ''))
def approved(release):
    trains = verified_trains(release)
    if trains:
        return train in trains
    return not release.get('prerelease') and not preview_release(release)
def published(release):
    return release.get('published_at') or release.get('created_at') or ''
def train_key(v):
    major, dot, rest = v.partition('.')
    if not major.isdigit():
        return ''
    if int(major) >= 26:
        return major
    minor = re.match(r'[0-9]*', rest).group(0)
    return major + '.' + minor if dot and minor else ''
# The TrueNAS train a build was made for: the version in its notes header (a
# v-tag names it too, a k-tag does not), keyed like truenas_train_key.
def built_train(release):
    m = hdr_re.search(release.get('body') or '')
    v = m.group(1) if m else ''
    if not v:
        tm = re.match(r'v(.+?)-memryx', release.get('tag_name', ''))
        v = tm.group(1) if tm else ''
    return train_key(v)
# Train guard: the sysext also ships userspace (libmemx, mx_accl,
# mxa_manager) staged on a runner matched to a train's base system, so a
# kernel match is only served from the box's own TrueNAS train. A release
# whose train cannot be told (a k-tag whose notes lost their header) passes.
def same_train(release):
    bt = built_train(release)
    return not bt or bt == train
# The Target kernel notes row is the primary key. A k-tag whose body lost the
# row still encodes its short kernel in the tag; check-releases counts such a
# release as covering its kernel (and skips builds for it), so the installer
# must serve it by the same rule. A body row always wins over the tag: it is
# written from REAL_KVER at build time, so a tag/body mismatch means a
# mispublished release that must not be served.
ker_re = re.compile(r'Target kernel\s*\|\s*\x60([^\x60]+)\x60')
def target_kernel(release):
    m = ker_re.search(release.get('body') or '')
    return m.group(1) if m else ''
short = kver.split('-')[0]
def kernel_match(release):
    tk = target_kernel(release)
    if tk:
        return tk == kver
    return release.get('tag_name', '').startswith(f'k{short}-memryx')
candidates = [r for r in data
              if not r.get('draft')
              and (is_preview or (not r.get('prerelease') and not preview_release(r)))
              and approved(r)]
matches = [r for r in candidates if kernel_match(r) and same_train(r)]
cross = [r for r in candidates if kernel_match(r) and not same_train(r)]
for r in ([] if scripts_only else cross):
    print('WARNING: ' + r.get('tag_name', '?') + ' matches kernel ' + kver
          + ' but was built for a different TrueNAS train; not using it'
          + ' (the MemryX userspace must match the train).', file=sys.stderr)
if not matches:
    # Releases published before the Target kernel row existed can only be
    # matched the old way: exact TrueNAS version. Never fall back onto a
    # release that DOES advertise a kernel: a version match with the wrong
    # kernel would ship a module that cannot load.
    prefix = f'v{version}-'
    matches = [r for r in candidates
               if r.get('tag_name', '').startswith(prefix) and not target_kernel(r)]
    if matches:
        print(f'NOTE: no release advertises kernel {kver}; matched by TrueNAS version instead.', file=sys.stderr)
if not matches and scripts_only:
    # With no approved build for this kernel (a box on an untested kernel,
    # say), the scripts of the newest approved release BUILT FOR THIS TRAIN
    # serve. Never another train's, grandfathered or not: an older train's
    # install.sh --check inspects another install layout, and its restore.sh
    # runs another removal flow.
    matches = [r for r in candidates if built_train(r) == train]
if not matches:
    channel = 'preview (beta)' if is_preview else 'stable'
    if scripts_only:
        print(f'No {channel} release built for TrueNAS train {train} is approved yet (TrueNAS {version}).', file=sys.stderr)
        print('Its scripts are needed here, and a release built for another train does not', file=sys.stderr)
        print('serve: pin one with --release=TAG to use it anyway.', file=sys.stderr)
    else:
        print(f'No approved {channel} release found for kernel {kver} (TrueNAS {version}).', file=sys.stderr)
        print(f'Only a release approved for TrueNAS train {train} is installed: a hardware test on', file=sys.stderr)
        print('that train signed it off, or it was promoted before per-train sign-off.', file=sys.stderr)
    # Builds this box would take once approved: its channel, its kernel and
    # train (or for scripts its train), not approved. A stable box never takes
    # a preview build, so none is promised to it.
    pending = sorted([r for r in data
                      if not r.get('draft')
                      and (is_preview or not preview_release(r))
                      and (built_train(r) == train if scripts_only
                           else kernel_match(r) and same_train(r))
                      and not approved(r)], key=published, reverse=True)
    what = f'TrueNAS train {train}' if scripts_only else f'kernel {kver}'
    if pending:
        if is_preview:
            print(f'A build for {what} exists but is a prerelease awaiting its preview hardware', file=sys.stderr)
            print('test; re-run this installer once it is signed off.', file=sys.stderr)
        else:
            print(f'A build for {what} exists but is a prerelease awaiting hardware-test', file=sys.stderr)
            print('promotion; re-run this installer once it is promoted.', file=sys.stderr)
        print('Builds waiting for a hardware test:', file=sys.stderr)
        for r in pending[:5]:
            t = r.get('tag_name', '?')
            mark = ' (prerelease)' if r.get('prerelease') else ''
            print(f'  {t}{mark}', file=sys.stderr)
        # Name the open hardware-test issues for those builds, from the issue
        # list approved_release_tag fetched into ISSUES_FILE.
        issues = None
        path = os.environ.get('ISSUES_FILE', '')
        if path:
            try:
                with open(path, encoding='utf-8') as f:
                    issues = json.load(f)
            except Exception:
                issues = None
        if isinstance(issues, list):
            tags = [r.get('tag_name', '') for r in pending[:5]]
            rt_re = re.compile(r'<!--\s*release-tag:\s*(\S+?)\s*-->')
            waiting = []
            for i in issues:
                if not isinstance(i, dict) or 'pull_request' in i:
                    continue
                names = [(l.get('name') if isinstance(l, dict) else l) for l in i.get('labels') or []]
                if 'hardware-test' not in names and 'preview-hardware-test' not in names:
                    continue
                m = rt_re.search(i.get('body') or '')
                it = m.group(1) if m else ''
                title = i.get('title') or ''
                if it in tags or any(t and t in title for t in tags):
                    waiting.append(i)
            if waiting:
                print('Open hardware-test issues for these builds, waiting for a tester:', file=sys.stderr)
                for i in waiting:
                    num, ttl, url = i.get('number'), i.get('title'), i.get('html_url')
                    print(f'  #{num} {ttl}', file=sys.stderr)
                    print(f'  {url}', file=sys.stderr)
            else:
                print('No hardware-test issue is open for these builds yet.', file=sys.stderr)
        else:
            label = 'preview-hardware-test' if is_preview else 'hardware-test'
            print('Open hardware tests:', file=sys.stderr)
            print(f'  https://github.com/{repo}/issues?q=is%3Aissue+is%3Aopen+label%3A{label}', file=sys.stderr)
    else:
        print(f'No build for {what} is waiting for a hardware test, so no hardware-test issue', file=sys.stderr)
        print('exists for it yet.', file=sys.stderr)
    print('Otherwise a build may not exist yet (the daily check builds within ~24h of an', file=sys.stderr)
    print('ISO going live), or you can build one yourself from the repo. Available releases:', file=sys.stderr)
    for r in [x for x in data if not x.get('draft')]:
        t = r.get('tag_name', '?')
        k = target_kernel(r) or 'no kernel recorded'
        mark = ' (prerelease)' if r.get('prerelease') else ''
        vt = sorted(verified_trains(r))
        if vt:
            mark += ' (approved for train ' + ', '.join(vt) + ')'
        print(f'  {t} ({k}){mark}', file=sys.stderr)
    sys.exit(3)
matches.sort(key=published, reverse=True)
print(matches[0]['tag_name'], end='')
# END release-selection
PY
}

# The release to use on this box when none is pinned with --release: the
# newest one approved for its TrueNAS train and built for its running kernel
# (and, because of the userspace, for its train). With --scripts-only
# (--check, --help, uninstall, a user's own image: only the release's scripts
# run) that release if there is one, else the newest approved one built for
# this train, never one built for another train. Prints the tag; with nothing
# approved, the message names the hardware tests that are waiting.
approved_release_tag() {
    local mode=install version kver train pages err issues tag="" rc=0
    [ "${1:-}" = --scripts-only ] && mode=scripts
    version=$(detect_truenas_version) || return 1
    # The running kernel is the match key: the module binds to the exact
    # kernel string, and many TrueNAS versions share one kernel, so the right
    # build is the one for this kernel, whichever TrueNAS version produced it.
    kver=$(uname -r 2>/dev/null) || kver=""
    [ -n "$kver" ] || { echo "ERROR: could not read the running kernel (uname -r)" >&2; return 1; }
    train=$(truenas_train_key "$version") || {
        echo "ERROR: cannot derive a TrueNAS train from version '${version}'" >&2
        return 1
    }
    echo "Detected TrueNAS version: ${version} (train ${train}, kernel: ${kver})" >&2
    if [ "$mode" = scripts ]; then
        echo "Searching for an approved release of this train, preferring this kernel..." >&2
    else
        echo "Searching for an approved release matching this kernel..." >&2
    fi
    pages=$(mktemp) || return 1
    err=$(mktemp) || { rm -f "$pages"; return 1; }
    if fetch_release_pages "$pages"; then
        tag=$(select_approved_release "$mode" "$version" "$kver" "$train" "$pages" 2>"$err") || rc=$?
    else
        rc=1
    fi
    if [ "$rc" -eq 3 ]; then
        # Nothing approved: select again with the open issues, so the message
        # names the hardware tests waiting. Best effort: without the issue
        # list it links the open tests instead.
        if issues=$(mktemp); then
            curl -sS --max-time 30 "https://api.github.com/repos/${REPO}/issues?state=open&per_page=100" \
                > "$issues" 2>/dev/null || : > "$issues"
            select_approved_release "$mode" "$version" "$kver" "$train" "$pages" "$issues" \
                > /dev/null 2>"$err" || true
            rm -f "$issues"
        fi
    fi
    cat "$err" >&2
    rm -f "$pages" "$err"
    [ "$rc" -eq 0 ] || return 1
    echo "Found release: ${tag} (approved for TrueNAS train ${train})" >&2
    printf '%s\n' "$tag"
}
# END approved-release

# REPO can be overridden via --repo=OWNER/NAME or MEMRYX_REPO env var.
DEFAULT_REPO="truenas-community-sysexts/memryx-mx3-support"
REPO="${MEMRYX_REPO:-$DEFAULT_REPO}"
# Hints name the get.sh one-liner: a get.sh install leaves no local install.sh.
get_sh() {
    local opts="$*"
    [ "$REPO" = "$DEFAULT_REPO" ] || opts="--repo=${REPO}${opts:+ $opts}"
    printf 'curl -fsSL https://raw.githubusercontent.com/%s/main/get.sh | sudo bash%s' \
        "$REPO" "${opts:+ -s -- $opts}"
}
# MEMRYX_RAW (the sysext image we activate) lives on the data pool and is set
# to "${PERSIST_DIR}/memryx.raw" once the persistent pool is resolved below.
MEMRYX_RAW=""

# --- Parse CLI arguments ---
LOCAL_RAW=""
RELEASE_TAG=""
POOL_NAME=""
PERSIST_PATH=""
CHECK_MODE=0
DRY_RUN=0
UPDATE_FW_MODE=0
FORCE=0

for arg in "$@"; do
    case "$arg" in
        --repo=*)
            REPO="${arg#*=}"
            [ -n "$REPO" ] || { echo "ERROR: --repo= requires a non-empty value (e.g., --repo=owner/name)" >&2; exit 2; }
            ;;
        --pool=*)
            POOL_NAME="${arg#*=}"
            [ -n "$POOL_NAME" ] || { echo "ERROR: --pool= requires a non-empty value" >&2; exit 2; }
            ;;
        --persist-path=*)
            PERSIST_PATH="${arg#*=}"
            [ -n "$PERSIST_PATH" ] || { echo "ERROR: --persist-path= requires a non-empty value" >&2; exit 2; }
            ;;
        --release=*)
            RELEASE_TAG="${arg#*=}"
            [ -n "$RELEASE_TAG" ] || { echo "ERROR: --release= requires a release tag (e.g., --release=k6.12.113-memryx2.1-r19)" >&2; exit 2; }
            ;;
        --check) CHECK_MODE=1 ;;
        --dry-run) DRY_RUN=1 ;;
        --update-firmware) UPDATE_FW_MODE=1 ;;
        --force) FORCE=1 ;;
        --help)
            echo "Usage: $(get_sh '[OPTIONS]')"
            echo "   or: sudo ./install.sh [OPTIONS] [path-to-memryx.raw]   (from a checkout)"
            echo ""
            echo "Options:"
            echo "  --repo=OWNER/NAME             GitHub repo to download release from (default: truenas-community-sysexts/memryx-mx3-support)"
            echo "                                Can also be set via MEMRYX_REPO env var."
            echo "  --pool=NAME                   ZFS pool for persistent config (e.g., fast)"
            echo "  --persist-path=PATH           Exact path for persistent config"
            echo "  --release=TAG                 Install that release (no selection); with a path to memryx.raw,"
            echo "                                record it as that release's image"
            echo "  --check                       Probe an existing install (read-only) and report status"
            echo "  --update-firmware             Flash the bundled MX3 firmware (BARE METAL ONLY; needs the sysext installed)"
            echo "  --force                       With --update-firmware: flash without the interactive prompt"
            echo "  --dry-run                     Validate everything (downloads, checksums, network) without modifying the system"
            echo "  --help                        Show this help"
            echo ""
            echo "Examples:"
            echo "  $(get_sh --pool=fast)"
            echo "  $(get_sh --check)"
            echo "  $(get_sh --update-firmware)"
            echo "  $(get_sh --dry-run)"
            echo "  sudo ./install.sh /tmp/memryx-input.raw"
            exit 0
            ;;
        *)
            # A `curl | sudo bash` user who typos `--pol=fast` or `/tmp/typ.raw`
            # silently gets auto-detect / a release download. They think their
            # flag took effect when it didn't. Refuse rather than guess.
            if [ -f "$arg" ]; then
                LOCAL_RAW="$arg"
            elif [[ "$arg" == -* ]]; then
                echo "ERROR: unknown option: $arg (see --help)" >&2
                exit 2
            else
                echo "ERROR: positional argument is not an existing file: $arg" >&2
                echo "  Pass --help for usage." >&2
                exit 2
            fi
            ;;
    esac
done

if [ "$CHECK_MODE" = "1" ] && [ "$DRY_RUN" = "1" ]; then
    echo "ERROR: --check and --dry-run are mutually exclusive" >&2
    exit 2
fi

# Every mode past --help touches privileged state: zfs readonly toggles,
# writes under /usr, midclt, insmod. Fail fast with a clear message rather
# than partway through after a download and unsquash.
if [ "$(id -u 2>/dev/null)" != "0" ]; then
    echo "ERROR: must run as root (use sudo)" >&2
    exit 1
fi

# --update-firmware is standalone (operates on an already-installed sysext);
# it doesn't need the lib, pool resolution, or a release download.
if [ "$UPDATE_FW_MODE" = "1" ]; then
    do_update_firmware
    exit $?
fi

# Persistence only works if --persist-path is the exact location the
# boot-time PREINIT script scans: /mnt/<pool>/.config/memryx, a single pool
# component under /mnt. memryx-preinit.sh re-derives the dir by globbing
# /mnt/*/.config/memryx and reads nothing else, so any other path silently
# breaks persistence after the next reboot or TrueNAS update:
#   - tmpfs (/tmp, /run): backup and script gone on the next reboot
#   - an OS dir (/usr, /etc, /var, /data, /): wiped on the next update
#   - a real pool but wrong/deeper subdir (/mnt/tank/foo): the glob misses it
# Anchored regex (not a case glob, whose * would span /) enforces a single
# pool component. --pool resolves to this shape automatically.
if [ -n "$PERSIST_PATH" ]; then
    PERSIST_PATH_REAL=$(realpath -m "$PERSIST_PATH" 2>/dev/null || echo "$PERSIST_PATH")
    if [[ ! "$PERSIST_PATH_REAL" =~ ^/mnt/[^/]+/\.config/memryx/?$ ]]; then
        echo "ERROR: --persist-path must be /mnt/<pool>/.config/memryx (got: ${PERSIST_PATH})" >&2
        echo "  The boot-time PREINIT script only scans /mnt/*/.config/memryx for the backup," >&2
        echo "  so any other location silently breaks persistence after a reboot or update." >&2
        echo "  Pass --pool=<name> instead (it resolves to /mnt/<name>/.config/memryx)." >&2
        exit 2
    fi
fi

# Source shared library (provides memryx_init_script_lookup).
# Resolution order: sibling file (checkout, extracted release dir, or get.sh,
# which downloads it beside this script) > the bundled copy inside a local
# .raw > download from the release this run uses (--release, or the one
# selected for this box), never from whatever GitHub marks Latest. The .raw
# fallback is what makes the piped form
#   curl .../install.sh | sudo bash -s -- /path/to/memryx.raw
# work with no network lookup at all.
_source_memryx_lib() {
    local dir tag
    dir="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" 2>/dev/null && pwd)" || dir=""
    if [ -n "$dir" ] && [ -f "${dir}/memryx-lib.sh" ]; then
        # shellcheck source=scripts/memryx-lib.sh
        source "${dir}/memryx-lib.sh"
        return 0
    fi
    # Bundled inside a local .raw at usr/lib/memryx/memryx-lib.sh. LOCAL_RAW is
    # set during arg parsing above, before this runs.
    if [ -n "${LOCAL_RAW:-}" ] && [ -f "$LOCAL_RAW" ] && command -v unsquashfs >/dev/null 2>&1; then
        local libtmp
        libtmp=$(mktemp -d /tmp/memryx-lib-extract.XXXXXXXXXX)
        if unsquashfs -q -d "${libtmp}/x" "$LOCAL_RAW" usr/lib/memryx/memryx-lib.sh >/dev/null 2>&1 \
           && [ -f "${libtmp}/x/usr/lib/memryx/memryx-lib.sh" ]; then
            # shellcheck source=scripts/memryx-lib.sh
            source "${libtmp}/x/usr/lib/memryx/memryx-lib.sh"
            rm -rf "$libtmp"
            return 0
        fi
        rm -rf "$libtmp"
    fi
    # The lib has no kernel code: with no release chosen yet (--check, or a
    # local memryx.raw whose bundled copy could not be read), an approved
    # release of this train serves.
    tag="$RELEASE_TAG"
    if [ -z "$tag" ]; then
        tag=$(approved_release_tag --scripts-only) || return 1
    fi
    local tmp
    tmp=$(mktemp /tmp/memryx-lib.XXXXXXXXXX)
    if curl -fsSL --max-time 30 \
           "https://github.com/${REPO}/releases/download/${tag}/memryx-lib.sh" \
           -o "$tmp" 2>/dev/null && [ -s "$tmp" ]; then
        # shellcheck source=scripts/memryx-lib.sh
        source "$tmp"
        rm -f "$tmp"
        return 0
    fi
    rm -f "$tmp"
    return 1
}
load_memryx_lib() {
    _source_memryx_lib || {
        echo "ERROR: Could not load memryx-lib.sh (no sibling file, none bundled in the .raw, download failed)." >&2
        echo "  Download it alongside install.sh from the same release and re-run, e.g.:" >&2
        echo "    curl -fsSL <release-url>/memryx-lib.sh -o memryx-lib.sh" >&2
        exit 1
    }
}

if [ "$CHECK_MODE" = "1" ]; then
    load_memryx_lib
    do_check
    exit $?
fi

WORK_DIR=$(mktemp -d /tmp/memryx-install.XXXXXXXXXX)

cleanup() {
    [ -n "${WORK_DIR:-}" ] && rm -rf "$WORK_DIR"
    # A staged image an interrupted install left next to the live one.
    if [ "$DRY_RUN" != "1" ] && [ -n "${MEMRYX_RAW_NEW:-}" ]; then
        rm -f "$MEMRYX_RAW_NEW"
    fi
}
trap cleanup EXIT INT TERM

# The release to install: --release=TAG as given, else the newest release
# approved for this box's TrueNAS train and built for its running kernel
# (approved_release_tag above). The TrueNAS version decides the channel
# (stable vs preview) and the train; it is never inferred from the kernel. A local memryx.raw needs no release; with
# --release too (get.sh passes both) it is recorded as that release's image.
if [ -z "$LOCAL_RAW" ]; then
    if [ -n "$RELEASE_TAG" ]; then
        echo "Release ${RELEASE_TAG} (pinned with --release)"
    else
        RELEASE_TAG=$(approved_release_tag) || exit 1
    fi
fi

if [ -n "$RELEASE_TAG" ]; then
    # Extract the MemryX SDK version from the tag for informational purposes.
    # Tags look like k6.12.113-memryx2.1-r19 (kernel-keyed) or, before the
    # kernel-keyed migration, v25.10.4-memryx2.1-r1.
    MEMRYX_SDK_VERSION=$(echo "$RELEASE_TAG" | sed -n 's/.*memryx\([0-9][0-9.]*[0-9]\).*/\1/p')
    if [ -z "$MEMRYX_SDK_VERSION" ]; then
        echo "ERROR: Could not parse MemryX SDK version from release tag '${RELEASE_TAG}'." >&2
        echo "  Expected format: k<kernel>-memryx<sdk>-r<run> (or legacy v<truenas>-memryx<sdk>-r<run>)" >&2
        exit 1
    fi
    echo "MemryX SDK version: ${MEMRYX_SDK_VERSION}"
fi

# If a local path is provided, use it; otherwise download from GitHub releases
if [ -n "$LOCAL_RAW" ]; then
    # Reject input path == staging path: cp would refuse with "are the same
    # file" and the EXIT trap would then rm -rf the work dir, deleting the
    # user's input. Detect and refuse rather than risk data loss.
    LOCAL_REAL=$(realpath "$LOCAL_RAW" 2>/dev/null || echo "$LOCAL_RAW")
    STAGE_REAL=$(realpath -m "${WORK_DIR}/memryx.raw" 2>/dev/null || echo "${WORK_DIR}/memryx.raw")
    if [ "$LOCAL_REAL" = "$STAGE_REAL" ]; then
        echo "ERROR: input file collides with the installer's staging path." >&2
        echo "  Move or copy it to a different path and re-run." >&2
        exit 2
    fi
    echo "Using local memryx.raw: $LOCAL_RAW"
    cp "$LOCAL_RAW" "${WORK_DIR}/memryx.raw"
else
    # Download memryx.raw and checksum
    BASE_URL="https://github.com/${REPO}/releases/download/${RELEASE_TAG}"
    echo "Downloading memryx.raw..."
    curl -fSL --max-time 600 "${BASE_URL}/memryx.raw" -o "${WORK_DIR}/memryx.raw" || { echo "ERROR: Failed to download memryx.raw"; exit 1; }
    curl -fSL --max-time 600 "${BASE_URL}/memryx.raw.sha256" -o "${WORK_DIR}/memryx.raw.sha256" || { echo "ERROR: Failed to download checksum"; exit 1; }

    # Validate downloads are non-empty
    [ -s "${WORK_DIR}/memryx.raw" ] || { echo "ERROR: memryx.raw is empty"; exit 1; }
    [ -s "${WORK_DIR}/memryx.raw.sha256" ] || { echo "ERROR: checksum file is empty"; exit 1; }

    # Verify checksum
    echo "Verifying checksum..."
    if ! (cd "$WORK_DIR" && sha256sum -c memryx.raw.sha256); then
        echo "ERROR: Checksum verification failed!"
        exit 1
    fi
    echo "Checksum OK"
fi

# memryx-lib.sh (for the PREINIT registration below), loaded before anything
# on the system changes.
load_memryx_lib

# --- Extract PREINIT script from sysext ---
# The sysext bundles memryx-preinit.sh at usr/lib/memryx/memryx-preinit.sh.
# Extract it via unsquashfs (read-only). No repacking is needed: the firmware
# blobs are already inside the sysext at /usr/lib/firmware, so unlike the Hailo
# installer there's nothing to fetch or inject at install time.
echo ""
echo "=== Extracting PREINIT script from memryx.raw ==="

if ! command -v unsquashfs &>/dev/null; then
    echo "ERROR: unsquashfs not found, cannot extract PREINIT script from sysext"
    echo "  Install squashfs-tools: apt-get install squashfs-tools"
    exit 1
fi

unsquashfs -q -d "${WORK_DIR}/memryx-sysext-unpack" "${WORK_DIR}/memryx.raw" usr/lib/memryx/memryx-preinit.sh

BUNDLED_PREINIT="${WORK_DIR}/memryx-sysext-unpack/usr/lib/memryx/memryx-preinit.sh"
if [ ! -f "$BUNDLED_PREINIT" ]; then
    echo "ERROR: memryx-preinit.sh not found in sysext at /usr/lib/memryx/memryx-preinit.sh" >&2
    echo "  This memryx.raw was built before the preinit script was bundled in." >&2
    echo "  Re-fetch a current release: https://github.com/${REPO}/releases/latest" >&2
    exit 1
fi
cp "$BUNDLED_PREINIT" "${WORK_DIR}/memryx-preinit.sh"
chmod +x "${WORK_DIR}/memryx-preinit.sh"
rm -rf "${WORK_DIR}/memryx-sysext-unpack"
echo "PREINIT script extracted"

# --- Verify the image was built for the running kernel ---
# The selected release should already match uname -r, but the legacy version
# fallback, a pinned --release and a hand-supplied memryx.raw can still deliver
# a module built for a different kernel, which can never load. Refuse before
# touching the system: without this check the install "succeeds", registers
# persistence, and the user reboots into a sysext whose module never comes up.
echo ""
echo "=== Verifying image kernel ==="
RUNNING_KVER=$(uname -r)
# || true: unsquashfs exits nonzero on an unmatched pattern, and pipefail
# would kill the script before the no-module-directory diagnostic prints.
IMAGE_MODULE_DIRS=$(unsquashfs -l "${WORK_DIR}/memryx.raw" 'usr/lib/modules/*' 2>/dev/null \
    | sed -n 's|^squashfs-root/usr/lib/modules/\([^/]*\)/.*|\1|p' | sort -u) || true
if ! grep -qxF "$RUNNING_KVER" <<< "$IMAGE_MODULE_DIRS"; then
    echo "ERROR: this memryx.raw was not built for the running kernel (${RUNNING_KVER})." >&2
    if [ -n "$IMAGE_MODULE_DIRS" ]; then
        echo "  Kernels in the image:" >&2
        printf '%s\n' "$IMAGE_MODULE_DIRS" | sed 's/^/    /' >&2
    else
        echo "  The image contains no kernel module directory at all." >&2
    fi
    echo "  Its module could never load. Get the build for this kernel from:" >&2
    echo "  https://github.com/${REPO}/releases" >&2
    exit 1
fi
echo "Image kernel matches running kernel (${RUNNING_KVER})"

echo ""
echo "=== Installing memryx.raw ==="

# --- Detect persistent storage pool ---
# The sysext image lives only on the data pool; /run/extensions points at it
# directly. Resolve the pool first so the blob is in place before we activate.
if ! resolve_persist_dir; then
    echo "ERROR: No persistent storage pool found; cannot install." >&2
    exit 1
fi
echo "Persistent config directory: ${PERSIST_DIR}"
if_real mkdir -p "$PERSIST_DIR"
MEMRYX_RAW="${PERSIST_DIR}/memryx.raw"

# Write the sysext image to the data pool. This is the single copy we activate
# and the one that survives reboots and TrueNAS updates (no boot-pool copy).
# On a reinstall the existing file is the live, loop-mounted image, so it must
# not be rewritten in place: stage the new image in the same directory and
# rename it over the old one. The rename is atomic, and the mounted loop
# device keeps the old inode until the unmerge below.
echo "Installing memryx.raw to ${MEMRYX_RAW}..."
MEMRYX_RAW_NEW="${MEMRYX_RAW}.new"
if_real cp "${WORK_DIR}/memryx.raw" "${MEMRYX_RAW_NEW}"
if_real mv -f "${MEMRYX_RAW_NEW}" "${MEMRYX_RAW}"

# Remove memryx from sysext before modifying. If nothing is currently merged,
# unmerge exits non-zero with "No extensions found" on stderr, which is fine.
# A real failure (overlay held open by another process) must not be swallowed.
echo "Removing old memryx sysext symlink..."
if_real rm -f /run/extensions/memryx.raw
if [ "$DRY_RUN" != "1" ]; then
    UNMERGE_ERR=$(systemd-sysext unmerge 2>&1) || {
        if grep -qi "no extensions" <<< "$UNMERGE_ERR"; then
            true  # nothing was merged, harmless
        else
            echo "ERROR: systemd-sysext unmerge failed: ${UNMERGE_ERR}" >&2
            echo "  Another process may be holding the overlay open." >&2
            exit 1
        fi
    }
else
    echo "[dry-run] would: systemd-sysext unmerge"
fi

# Activate sysext via symlink + refresh (TrueNAS middleware pattern).
# systemd-sysext loop-mounts the symlink target wherever it lives, so pointing
# at the ZFS data-pool path works the same as a boot-pool path would. ldconfig
# after refresh so the new libmemx/mx_accl sonames merged under /usr/lib are
# resolvable by the daemon and by container loaders.
echo "Activating memryx sysext..."
if_real mkdir -p /run/extensions
if_real ln -sf "${MEMRYX_RAW}" /run/extensions/memryx.raw
if_real systemd-sysext refresh
if_real ldconfig

# Load the kernel module (use insmod directly: /lib/modules is read-only on
# TrueNAS so depmod can't update module deps, and modprobe can't find modules
# without it).
echo "Loading MemryX MX3 kernel module..."
MEMX_KO="/usr/lib/modules/$(uname -r)/extra/memx_cascade_plus_pcie.ko"
if [ "$DRY_RUN" = "1" ]; then
    echo "[dry-run] would: insmod ${MEMX_KO} (if present and not already loaded)"
elif [ -f "$MEMX_KO" ]; then
    if [ -e /sys/module/memx_cascade_plus_pcie ]; then
        echo "memx_cascade_plus_pcie already loaded, skipping insmod"
    else
        insmod "$MEMX_KO" || echo "WARNING: insmod memx_cascade_plus_pcie failed (device may not be present)"
    fi
else
    echo "WARNING: memx_cascade_plus_pcie.ko not found at ${MEMX_KO}"
fi

# Reload udev rules from sysext so /dev/memx0 gets correct permissions
echo "Reloading udev rules..."
if_real udevadm control --reload-rules 2>/dev/null || true
if [ -e /dev/memx0 ]; then
    if_real udevadm trigger --subsystem-match=memx 2>/dev/null || true
fi

# Start the mxa-manager daemon. The sysext ships the unit with a
# multi-user.target.wants symlink so it auto-starts on boot; here we bring it
# up immediately for this session (systemd already sees the unit after the
# sysext refresh above). A failure here is non-fatal to the install — the unit
# retries on boot — but we surface it.
echo "Starting mxa-manager daemon..."
if [ "$DRY_RUN" = "1" ]; then
    echo "[dry-run] would: systemctl daemon-reload && systemctl restart mxa-manager"
else
    systemctl daemon-reload 2>/dev/null || true
    if ! systemctl restart mxa-manager 2>/dev/null; then
        echo "WARNING: could not start mxa-manager now (it will retry on boot once /dev/memx0 is present)."
        echo "  Check: systemctl status mxa-manager"
    fi
fi

echo ""
echo "=== Installation complete ==="
echo ""

# Verify
if [ -e /dev/memx0 ]; then
    echo "Device /dev/memx0 detected!"
else
    echo "Device /dev/memx0 not found."
    echo "  - Ensure a MemryX MX3 M.2 card is installed"
    echo "  - Try rebooting the system"
fi

# ==========================================================================
# Persistence setup: survives reboots and TrueNAS updates
# ==========================================================================

echo ""
echo "=== Setting up persistence ==="

# The sysext image (${PERSIST_DIR}/memryx.raw) and its activation symlink were
# put in place during install above. Here we record metadata and register the
# boot-time PREINIT script that re-creates the symlink after each reboot.

# Save MemryX SDK version for reference
if [ -n "${MEMRYX_SDK_VERSION:-}" ]; then
    if [ "$DRY_RUN" = "1" ]; then
        echo "[dry-run] would: write \$MEMRYX_SDK_VERSION (${MEMRYX_SDK_VERSION}) to ${PERSIST_DIR}/.memryx-sdk-version"
    else
        printf '%s' "$MEMRYX_SDK_VERSION" > "${PERSIST_DIR}/.memryx-sdk-version"
    fi
fi

# Save source repo so the boot-time PREINIT script can point users at the right
# releases page when a kernel mismatch is detected.
if [ "$DRY_RUN" = "1" ]; then
    echo "[dry-run] would: write \$REPO (${REPO}) to ${PERSIST_DIR}/.memryx-repo"
else
    printf '%s' "$REPO" > "${PERSIST_DIR}/.memryx-repo"
fi

# --- Install PREINIT script to persistent storage ---
# Source is ${WORK_DIR}/memryx-preinit.sh, extracted from the unsquashed
# sysext earlier. Bundling the script in the sysext means the memryx.raw
# release artifact is self-contained.
echo "Installing PREINIT script..."

# Clean up old postinit script if present
if_real rm -f "${PERSIST_DIR}/memryx-postinit.sh"

if_real cp "${WORK_DIR}/memryx-preinit.sh" "${PERSIST_DIR}/memryx-preinit.sh"
if_real chmod +x "${PERSIST_DIR}/memryx-preinit.sh"

# --- Register PREINIT script via midclt ---
PREINIT_SCRIPT="${PERSIST_DIR}/memryx-preinit.sh"
echo "Registering PREINIT script..."

# Find any existing memryx init script (postinit or preinit). A midclt
# lookup error is NOT the same as not-found: midclt records aren't keyed
# by command, so falling through to create on a transient query failure
# can produce a duplicate registration that restore.sh's first-match
# cleanup won't fully undo. Refuse rather than guess.
EXISTING_LOOKUP=$(memryx_init_script_lookup)
if [ "$EXISTING_LOOKUP" = "error" ]; then
    echo "ERROR: Could not query TrueNAS middleware to check for existing init scripts." >&2
    echo "  Refusing to register without a clean lookup, risks duplicate PREINIT entries." >&2
    echo "  Run 'midclt call initshutdownscript.query' to confirm middleware health, then re-run." >&2
    exit 1
fi
EXISTING_ID="${EXISTING_LOOKUP%%|*}"

# Build the payload via python3 -> json.dumps so PREINIT_SCRIPT is escaped
# correctly even if the path ever grows characters that are special to JSON.
PREINIT_PAYLOAD=$(PREINIT_SCRIPT="$PREINIT_SCRIPT" python3 -c '
import json, os
print(json.dumps({
    "type": "COMMAND",
    "command": os.environ["PREINIT_SCRIPT"],
    "when": "PREINIT",
    "enabled": True,
    "timeout": 30,
    "comment": "Activate MemryX MX3 sysext before apps start",
}))
')

if [ -n "$EXISTING_ID" ]; then
    echo "MemryX init script already registered (id: ${EXISTING_ID}), updating to PREINIT..."
    if ! if_real midclt call initshutdownscript.update "$EXISTING_ID" "$PREINIT_PAYLOAD"; then
        echo "ERROR: Failed to update init script (id: ${EXISTING_ID})." >&2
        echo "ERROR: Without a registered PREINIT script the sysext will NOT survive a reboot." >&2
        echo "ERROR: Check 'midclt call initshutdownscript.query' and re-run the installer." >&2
        exit 1
    fi
else
    if ! if_real midclt call initshutdownscript.create "$PREINIT_PAYLOAD"; then
        echo "ERROR: Failed to register PREINIT script via midclt." >&2
        echo "ERROR: Without a registered PREINIT script the sysext will NOT survive a reboot." >&2
        echo "ERROR: Check that the TrueNAS middleware is reachable (midclt call core.ping) and re-run." >&2
        exit 1
    fi
    echo "PREINIT script registered"
fi

echo ""
echo "=== Persistence setup complete ==="
echo ""
echo "Persistent config: ${PERSIST_DIR}/"
echo "  memryx.raw                - sysext backup"
echo "  .memryx-sdk-version       - MemryX SDK version (informational)"
echo "  memryx-preinit.sh         - runs before apps start (registered as PREINIT)"
echo ""
echo "The MemryX MX3 driver + mxa-manager daemon will survive TrueNAS updates and reboots."

# ==========================================================================
# Final verification: did the stack actually come up?
# ==========================================================================
# A silently-failed daemon (missing config, device init, etc.) is the failure
# mode that's most expensive to discover later — apps just can't reach the MX3.
# `systemctl restart` returning 0 only means the start was accepted; a
# Type=simple daemon can crash a moment later (and Restart=on-failure will then
# cycle it). So settle briefly, then check is-active + the socket dir and
# report clearly. NOT an EXIT trap: this must run only on the successful path,
# not after the many `exit 1` error branches above.
if [ "$DRY_RUN" != "1" ]; then
    echo ""
    echo "=== Verifying the MX3 stack ==="
    # Wait for the daemon to settle (its ExecStartPre waits for /dev/memx0,
    # then it binds the socket). Poll up to ~10s.
    for _ in 1 2 3 4 5 6 7 8 9 10; do
        systemctl is-active --quiet mxa-manager 2>/dev/null && [ -d /run/mxa_manager ] && break
        sleep 1
    done

    verify_fail=0
    if [ -e /dev/memx0 ]; then
        echo "  ✓ device /dev/memx0 present"
    else
        echo "  ⚠ device /dev/memx0 not present — reboot, or confirm the card is seated / passed through"
    fi
    if systemctl is-active --quiet mxa-manager 2>/dev/null; then
        echo "  ✓ mxa-manager daemon active"
    else
        echo "  ✗ mxa-manager daemon NOT active"
        echo "      diagnose: systemctl status mxa-manager ; journalctl -u mxa-manager -b --no-pager | tail"
        verify_fail=1
    fi
    if [ -d /run/mxa_manager ]; then
        echo "  ✓ /run/mxa_manager socket dir present (mount this into your Frigate container)"
    else
        echo "  ✗ /run/mxa_manager missing (the daemon creates it on start)"
        verify_fail=1
    fi

    if [ "$verify_fail" -eq 0 ]; then
        echo ""
        echo "Stack is up. For Frigate: run it PRIVILEGED with device /dev/memx0,"
        echo "volume /run/mxa_manager, and detector 'device: PCIe:0'. If a detector"
        echo "later reports 'accelerator has <garbage> chips', the card firmware is"
        echo "too old. Flash it (bare metal only) with:"
        echo "  $(get_sh --update-firmware)"
    else
        echo ""
        echo "WARNING: the MX3 stack did not fully come up (see the ✗ lines above)."
        echo "  It will retry on boot. For a full probe, run:"
        echo "  $(get_sh --check)"
    fi
fi

if [ "$DRY_RUN" = "1" ]; then
    echo ""
    echo "=== Dry-run complete ==="
    echo "No changes were made to the system."
    echo ""
    echo "Would have installed:"
    echo "  Sysext image:      ${MEMRYX_RAW}"
    echo "  Persistent dir:    ${PERSIST_DIR}"
    [ -n "${MEMRYX_SDK_VERSION:-}" ] && echo "  MemryX SDK:        ${MEMRYX_SDK_VERSION}"
    [ -n "${RELEASE_TAG:-}" ] && echo "  Release tag:       ${RELEASE_TAG}"
fi
