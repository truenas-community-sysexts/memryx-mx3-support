#!/usr/bin/env bash
# Validate that .github/tracked-versions.json has the shape the rest of the
# CI machinery (check-releases.yml, build.yml, truenas_trains.py) assumes.
#
# Run locally:
#   .github/scripts/validate-tracked-versions.sh [path]
# Exits non-zero with a `::error::` annotation on any shape violation.

set -euo pipefail

SCRIPTS_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "${SCRIPTS_DIR}/../.." && pwd)"
FILE="${1:-${REPO_ROOT}/.github/tracked-versions.json}"

if [ ! -f "$FILE" ]; then
  echo "::error title=tracked-versions::file not found: ${FILE}" >&2
  exit 1
fi

python3 - "$FILE" "$SCRIPTS_DIR" <<'PY'
import datetime
import json
import re
import sys

path, scripts_dir = sys.argv[1], sys.argv[2]
sys.path.insert(0, scripts_dir)
from truenas_trains import DOWNLOAD_ROOT, display_name, train_key  # noqa: E402


def fail(msg):
    print(f"::error title=tracked-versions::{msg}", file=sys.stderr)
    sys.exit(1)


try:
    with open(path) as f:
        data = json.load(f)
except json.JSONDecodeError as e:
    fail(f"invalid JSON in {path}: {e}")

if not isinstance(data, dict):
    fail("top-level value must be an object")

# Final releases only: 2 to 5 numeric parts (27.0, 25.10.3.1).
ver_re = re.compile(r"^\d+(\.\d+){1,4}$")
codename_re = re.compile(r"^[A-Z][a-zA-Z]+$")

if "truenas" in data:
    fail("'truenas' was replaced by the 'truenas_trains' list; move the train into it")

trains = data.get("truenas_trains")
if not isinstance(trains, list) or not trains:
    fail("'truenas_trains' missing or not a non-empty list")

seen = {}
for i, t in enumerate(trains):
    where = f"truenas_trains[{i}]"
    if not isinstance(t, dict):
        fail(f"{where} is not an object")
    version = t.get("version")
    if not isinstance(version, str) or not ver_re.match(version):
        fail(f"{where}.version missing or malformed (got {version!r}); expected a final release, X.Y[.Z[.W[.V]]]")
    key = train_key(version)
    where = f"truenas_trains[{i}] (train {key})"
    if key in seen:
        fail(f"{where} duplicates truenas_trains[{seen[key]}]: one entry per train")
    seen[key] = i

    dir_url = t.get("dir_url")
    if not isinstance(dir_url, str) or not dir_url.startswith(DOWNLOAD_ROOT) or not dir_url.endswith("/"):
        fail(f"{where}.dir_url must be a {DOWNLOAD_ROOT}... URL ending in '/' (got {dir_url!r})")
    dir_name = dir_url[len(DOWNLOAD_ROOT):-1]

    codename = t.get("codename")
    if codename is not None:
        if int(version.split(".")[0]) >= 26:
            fail(f"{where} has a codename, but TrueNAS has none from 26 on")
        if not isinstance(codename, str) or not codename_re.match(codename):
            fail(f"{where}.codename malformed (got {codename!r}); expected a capitalized word (e.g. Goldeye)")
        if dir_name != f"TrueNAS-SCALE-{codename}":
            fail(f"{where}.dir_url names {dir_name!r}, expected TrueNAS-SCALE-{codename}/")
    elif dir_name != f"TrueNAS-{key}":
        fail(f"{where}.dir_url names {dir_name!r}, expected TrueNAS-{key}/ (or set a codename for a pre-26 train)")

    runner = t.get("runner")
    if not isinstance(runner, str) or not runner.strip():
        fail(f"{where}.runner missing or empty (got {runner!r}); expected a runner image (e.g. ubuntu-24.04)")

    until = t.get("supported_until")
    if until is not None:
        try:
            datetime.date.fromisoformat(until)
        except (TypeError, ValueError):
            fail(f"{where}.supported_until must be a YYYY-MM-DD date (got {until!r})")

    unknown = set(t) - {"codename", "version", "dir_url", "runner", "supported_until"}
    if unknown:
        fail(f"{where} has unknown keys {sorted(unknown)}")

# Preview channel: tracks the latest TrueNAS beta/RC (e.g. 27.0.0-RC.1) on
# iso.sys.truenas.net. These ISOs publish no GITMANIFEST, so the runner is
# pinned here, and the ISO URL is derived from channel_url + version (see
# check-releases.yml / build.yml). Its train comes from the version.
preview_ver_re = re.compile(r"^\d+(\.\d+){1,3}-(?:BETA|RC)\.\d+$")
preview = data.get("truenas_preview")
if not isinstance(preview, dict):
    fail("'truenas_preview' key missing or not an object")

pv_version = preview.get("version")
if not isinstance(pv_version, str) or not preview_ver_re.match(pv_version):
    fail(f"'truenas_preview.version' missing or malformed (got {pv_version!r}); expected X.Y[.Z]-BETA.N or -RC.N")

if "train" in preview:
    fail("'truenas_preview.train' is no longer used: the train comes from the version. Remove the field.")

pv_runner = preview.get("runner")
if not isinstance(pv_runner, str) or not pv_runner.strip():
    fail(f"'truenas_preview.runner' missing or empty (got {pv_runner!r}); expected a runner image (e.g. ubuntu-24.04)")

pv_channel = preview.get("channel_url")
if not isinstance(pv_channel, str) or not pv_channel.startswith("https://"):
    fail(f"'truenas_preview.channel_url' missing or not an https URL (got {pv_channel!r})")
if not pv_channel.endswith("/"):
    fail(f"'truenas_preview.channel_url' must end with '/' (got {pv_channel!r}); the ISO URL is derived as <channel_url><version>/TrueNAS-<version>.iso")

# MemryX SDK is a major.minor string (e.g. "2.1"): the value Frigate pins
# (memx-drivers=2.1.*). The build resolves the concrete patch from the apt
# pool at build time.
sdk_re = re.compile(r"^\d+\.\d+$")
# Driver-source tag in memryx/mx3_driver_pub (e.g. v2.1.0). The kernel module
# is compiled from this tag; it pairs with the SDK major.minor above.
driver_ref_re = re.compile(r"^v?\d+\.\d+(\.\d+)?$")

memryx = data.get("memryx")
if not isinstance(memryx, dict):
    fail("'memryx' key missing or not an object")

mx_sdk = memryx.get("sdk")
if not isinstance(mx_sdk, str) or not sdk_re.match(mx_sdk):
    fail(f"'memryx.sdk' missing or malformed (got {mx_sdk!r}); expected X.Y (e.g. 2.1)")

mx_ref = memryx.get("driver_ref")
if not isinstance(mx_ref, str) or not driver_ref_re.match(mx_ref):
    fail(f"'memryx.driver_ref' missing or malformed (got {mx_ref!r}); expected a mx3_driver_pub tag like v2.1.0")

# Firmware is sourced from a separate ref: the v2.1.0-tag firmware predates the
# anti-rollback cnt>=6 bump the SDK 2.1.x runtime requires, so we ship the
# newer firmware (e.g. v2.2.0) while the kernel module still builds from
# driver_ref. Same tag-shape as driver_ref.
mx_fw_ref = memryx.get("firmware_ref")
if not isinstance(mx_fw_ref, str) or not driver_ref_re.match(mx_fw_ref):
    fail(f"'memryx.firmware_ref' missing or malformed (got {mx_fw_ref!r}); expected a mx3_driver_pub tag like v2.2.0")

mx_repo = memryx.get("driver_repo")
if not isinstance(mx_repo, str) or not mx_repo.strip():
    fail(f"'memryx.driver_repo' missing or empty (got {mx_repo!r})")
if "/" not in mx_repo:
    fail(f"'memryx.driver_repo' must be owner/name format (got {mx_repo!r})")

mx_channel = memryx.get("apt_channel")
if not isinstance(mx_channel, str) or not mx_channel.strip():
    fail(f"'memryx.apt_channel' missing or empty (got {mx_channel!r})")
# developer.memryx.com/deb publishes 'stable' and 'early_access' channels.
if mx_channel not in ("stable", "early_access"):
    fail(f"'memryx.apt_channel' must be 'stable' or 'early_access' (got {mx_channel!r})")

names = ", ".join(f"{t['version']} ({display_name(t)}, runner {t['runner']}"
                  + (f", until {t['supported_until']}" if t.get("supported_until") else "")
                  + ")" for t in trains)
print(f"tracked-versions OK: TrueNAS {names}; preview {pv_version} (train {train_key(pv_version)}, runner {pv_runner}); "
      f"MemryX SDK {mx_sdk} (driver {mx_ref}, firmware {mx_fw_ref} from {mx_repo}, apt channel {mx_channel})")
PY
