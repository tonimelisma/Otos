#!/usr/bin/env bash
# A sandbox library for a tour or a survey: a sandbox home with a library of generated media
# on a volume of its own, mounted inside that home (ADR 0015, ADR 0020).
#
# Why a volume: Move to Trash (`FileManager.trashItem`) keeps an item on its own volume. On
# the volume that holds the account's home it moves it into the account's own `~/.Trash`,
# whatever HOME or CFFIXED_USER_HOME says; on any other volume into that volume's
# `.Trashes/<uid>` (docs/research/2026-11-16-trash-destination-by-volume.md). A library on a
# disk image mounted inside the sandbox home therefore trashes inside the sandbox, through
# exactly the path a user's Move to Trash takes, and detaching the image takes every trashed
# file with it. The app runs the tour's act steps only when every source's volume is mounted
# inside the sandbox home (`SmokeTour.trashStays`).
#
# The library is registered by the app itself, through the window's own Add Library intent,
# when the dev build is launched with OTOS_SANDBOX_LIBRARY=<library> in this home
# (`SandboxLibrary`); nothing here writes into a catalog.
#
# Every generated file's name starts with the run's own prefix and is listed in the home's
# manifest, so `check-trash` can test the account's Trash for each one by path (it never
# lists that Trash), remove any it finds, and fail loudly.
#
# hdiutil and diskutil cannot run inside the agent's sandbox: there `create` refuses, and
# with no volume no act step can run anywhere. Run it unsandboxed or as a person.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MARKER=".otos-sandbox-library"
FILES=".otos-sandbox-library-files"
IMAGE=".otos-sandbox-library.sparsebundle"
MOUNT_NAME="TourLibrary"
LIBRARY_NAME="Photos"

usage() {
  cat <<'EOF'
usage:
  script/sandbox-library.sh create --home <dir> --count <photos> [--videos <n>] [--media camera|small]
      Makes <dir> (it must not exist), a sparse APFS bundle inside it mounted at
      <dir>/TourLibrary without Finder seeing it and served by the system's disk image
      daemon (a volume served by a process of the account's own user is refused), and <photos> generated photos (some with
      words, some skies, a few near-duplicates, some with GPS) and <n> short videos,
      landscape and portrait 9:16 in turn (default 2), in <dir>/TourLibrary/Photos. Prints
      the environment the dev build needs.
      --media camera (the default): camera-size photos (48/12 MP HEIC, 24/12 MP JPEG) in one
      folder, about 2 MB each. --media small: a library of the reference size, 64 x 64 JPEGs of
      a few KB in a year/month/ten-day folder tree, written in parallel (160,000 in a few
      minutes, a few hundred MB).
  script/sandbox-library.sh check-trash --home <dir>
      Tests the account's own Trash for every file this home generated, by name; removes
      any it finds there and exits 1, loudly. Exits 0 only when none is there.
  script/sandbox-library.sh destroy --home <dir>
      check-trash, then detaches the volume (never forced), confirms it is gone and removes
      <dir>. Refuses a folder this script did not make; a volume an app still holds is
      reported and left mounted.
  script/sandbox-library.sh self-test
      Checks what a refused volume reports (the tool, its exit status and its stderr)
      against a stand-in for the tool, and which volume servers are refused; runs anywhere,
      without hdiutil or a disk image.
EOF
}

COMMAND="${1:-}"
[[ -n "$COMMAND" ]] && shift
HOME_DIR=""
COUNT=""
VIDEOS=2
MEDIA=camera
while [[ $# -gt 0 ]]; do
  case "$1" in
    --home) HOME_DIR="${2:?}"; shift 2 ;;
    --count) COUNT="${2:?}"; shift 2 ;;
    --videos) VIDEOS="${2:?}"; shift 2 ;;
    --media) MEDIA="${2:?}"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
  esac
done

# The account's own home, from the user database: HOME may be a sandbox's.
account_home() {
  /usr/bin/dscl . -read "/Users/$(/usr/bin/id -un)" NFSHomeDirectory | /usr/bin/awk '{print $2}'
}

require_home() {
  [[ -n "$HOME_DIR" ]] || { echo "--home is required" >&2; usage >&2; exit 2; }
  case "$HOME_DIR" in /*) ;; *) HOME_DIR="$PWD/$HOME_DIR" ;; esac
}

# Runs one step of making the volume (`tool` names it in a report) and keeps its stderr. On
# failure VOLUME_FAILURE says which tool refused, its exit status and what it wrote, on one
# line, so a `reason=noVolume` names its cause: the runner once refused a second image 1.4 s
# after detaching the first, and the report could not say why (issue #5).
VOLUME_FAILURE=""
volume_step() {
  local tool="$1"
  shift
  local errors status=0
  errors="$(/usr/bin/mktemp "${TMPDIR:-/tmp}/otos-volume-step.XXXXXX")"
  "$@" 2> "$errors" || status=$?
  if (( status != 0 )); then
    local said
    said="$(/usr/bin/tr '\n\t' '  ' < "$errors" | /usr/bin/tr -d '"' | /usr/bin/sed 's/  */ /g; s/^ //; s/ $//' | /usr/bin/cut -c1-400)"
    VOLUME_FAILURE="tool=$tool status=$status stderr=\"$said\""
  fi
  rm -f "$errors"
  return "$status"
}

mounted() {
  /sbin/mount | /usr/bin/grep -qF " on $1 ("
}

# The process that serves an attached image, as "<uid> <path>", read from `hdiutil info`
# (`hdid-pid`); nothing when no attached image has that path.
volume_server() {
  local pid
  pid="$(/usr/bin/hdiutil info -plist | /usr/bin/python3 -I -c '
import plistlib, sys
for image in plistlib.loads(sys.stdin.buffer.read()).get("images", []):
    if image.get("image-path") == sys.argv[1] and "hdid-pid" in image:
        print(image["hdid-pid"])
        break
' "$1")"
  [[ -n "$pid" ]] && /bin/ps -o uid=,comm= -p "$pid"
}

# Whether a volume's server is refused: <server uid> <server path> <account uid>. A volume
# lives only as long as the process serving its image. A sparse image (`-type SPARSE`) is
# served by a `diskimages-helper` of the account's own user, outside launchd; when it ends,
# the volume vanishes with it, ejected by nobody (issue #5,
# docs/research/2026-12-07-the-sandbox-volume-and-its-server.md). A sparse bundle attached by
# `diskutil image attach` is served by launchd's `diskimagesiod` daemon. Prints the refusal
# and returns 0 when refused.
server_refusal() {
  if [[ -z "$1" ]]; then
    echo "reason=volumeServerUnknown"
  elif [[ "$1" == "$3" ]]; then
    echo "reason=volumeServedByAccountProcess server=$(basename "$2") serverUid=$1"
  else
    return 1
  fi
}

create() {
  require_home
  [[ "$COUNT" =~ ^[0-9]+$ && "$COUNT" -gt 0 ]] || { echo "--count <photos> is required" >&2; exit 2; }
  [[ "$VIDEOS" =~ ^[0-9]+$ ]] || { echo "--videos takes a number" >&2; exit 2; }
  [[ "$MEDIA" == camera || "$MEDIA" == small ]] || { echo "--media is camera or small" >&2; exit 2; }
  if [[ -e "$HOME_DIR" ]]; then
    echo "op=sandboxLibrary.create phase=refused reason=homeExists home=$HOME_DIR — a sandbox home is made fresh" >&2
    exit 1
  fi
  local account
  account="$(account_home)"
  mkdir -p "$HOME_DIR"
  HOME_DIR="$(cd "$HOME_DIR" && pwd -P)"
  if [[ "$HOME_DIR" == "$account" || "$account" == "$HOME_DIR"/* ]]; then
    rmdir "$HOME_DIR"
    echo "op=sandboxLibrary.create phase=refused reason=accountHome — a sandbox home is never the account's home or a folder holding it" >&2
    exit 1
  fi
  local token prefix mount image library
  token="$(/usr/bin/uuidgen | tr -d '-' | tr '[:upper:]' '[:lower:]' | cut -c1-12)"
  prefix="otos-tour-$token"
  mount="$HOME_DIR/$MOUNT_NAME"
  image="$HOME_DIR/$IMAGE"
  library="$mount/$LIBRARY_NAME"
  {
    echo "token=$token"
    echo "mount=$mount"
    echo "image=$image"
    echo "library=$library"
  } > "$HOME_DIR/$MARKER"
  : > "$HOME_DIR/$FILES"
  # Room for every file (two megabytes a camera photo; a small one fills one 4 KB block, a
  # sign with words a few, plus its folder's share); a sparse bundle takes only what is written.
  local size_mb=$(( COUNT * 2 + VIDEOS * 4 + 256 ))
  [[ "$MEDIA" == small ]] && size_mb=$(( COUNT / 50 + VIDEOS * 4 + 256 ))
  mkdir -p "$mount"
  # Not `-quiet`: it silences hdiutil's error too, and the refusal reports what it said.
  if ! volume_step hdiutil /usr/bin/hdiutil create -type SPARSEBUNDLE -fs APFS -volname OtosTourLibrary -size "${size_mb}m" "$image" >/dev/null \
    || ! volume_step diskutil /usr/sbin/diskutil image attach --mountOptions nobrowse --mountPoint "$mount" "$image" >/dev/null; then
    echo "op=sandboxLibrary.create phase=refused reason=noVolume $VOLUME_FAILURE — hdiutil or diskutil could not make the library's volume (the agent sandbox cannot run them: run unsandboxed or as a person). Without a volume of its own no act step can keep its files out of the account's Trash." >&2
    destroy_quietly
    exit 1
  fi
  mounted "$mount" || { echo "op=sandboxLibrary.create phase=refused reason=notMounted mount=$mount" >&2; destroy_quietly; exit 1; }
  local server_uid="" server_path="" refusal
  read -r server_uid server_path <<< "$(volume_server "$image")" || true
  if refusal="$(server_refusal "$server_uid" "$server_path" "$(/usr/bin/id -u)")"; then
    echo "op=sandboxLibrary.create phase=refused $refusal image=$image — the volume would last only as long as that process" >&2
    destroy_quietly
    exit 1
  fi
  mkdir -p "$library"
  local generator="$HOME_DIR/.otos-sandbox-library-media"
  /usr/bin/xcrun swiftc -O -suppress-warnings "$ROOT_DIR/script/sandbox-library-media.swift" -o "$generator"
  echo "op=sandboxLibrary.create phase=generating photos=$COUNT videos=$VIDEOS media=$MEDIA library=$library" >&2
  local started=$SECONDS
  "$generator" "$library" "$prefix" "$COUNT" "$VIDEOS" "$MEDIA" >> "$HOME_DIR/$FILES"
  rm -f "$generator"
  local made library_kb
  made="$(/usr/bin/wc -l < "$HOME_DIR/$FILES" | tr -d ' ')"
  library_kb="$(/usr/bin/du -sk "$library" | /usr/bin/awk '{print $1}')"
  echo "op=sandboxLibrary.create phase=finish home=$HOME_DIR library=$library files=$made media=$MEDIA seconds=$((SECONDS - started)) libraryMB=$((library_kb / 1024)) prefix=$prefix server=$(basename "$server_path") serverUid=$server_uid"
  echo "env CFFIXED_USER_HOME=$HOME_DIR HOME=$HOME_DIR OTOS_SANDBOX_LIBRARY=$library"
}

# Reads the home's manifest into MOUNT, IMAGE and LIBRARY; refuses a folder without one.
read_marker() {
  require_home
  if [[ ! -f "$HOME_DIR/$MARKER" ]]; then
    echo "op=sandboxLibrary phase=refused reason=notASandboxLibrary home=$HOME_DIR — no $MARKER: this script did not make it" >&2
    exit 1
  fi
  MOUNT="$(/usr/bin/sed -n 's/^mount=//p' "$HOME_DIR/$MARKER")"
  IMAGE_PATH="$(/usr/bin/sed -n 's/^image=//p' "$HOME_DIR/$MARKER")"
}

check_trash() {
  read_marker
  local trash
  trash="$(account_home)/.Trash"
  /usr/bin/python3 -I "$ROOT_DIR/script/lib/scorecard.py" --trash-leftovers "$HOME_DIR/$FILES" "$trash"
}

detach_volume() {
  if mounted "$MOUNT"; then
    # Never forced: a volume an app still holds stays mounted and is reported.
    /usr/sbin/diskutil eject "$MOUNT" >/dev/null 2>&1 || /usr/bin/hdiutil detach "$MOUNT" >/dev/null 2>&1 || true
  fi
  if mounted "$MOUNT"; then
    echo "op=sandboxLibrary.destroy phase=failed reason=stillMounted mount=$MOUNT — something holds the volume (an Otos still running?); quit it and run destroy again" >&2
    return 1
  fi
}

# For a create that failed part way: its own folder only, whatever state it reached.
destroy_quietly() {
  MOUNT="$HOME_DIR/$MOUNT_NAME"
  detach_volume || return 1
  rm -rf "$HOME_DIR"
}

destroy() {
  read_marker
  local trash_status=0
  check_trash || trash_status=$?
  detach_volume
  rm -rf "$IMAGE_PATH"
  rm -rf "$HOME_DIR"
  if [[ -e "$HOME_DIR" ]]; then
    echo "op=sandboxLibrary.destroy phase=failed reason=homeRemains home=$HOME_DIR" >&2
    exit 1
  fi
  echo "op=sandboxLibrary.destroy phase=finish home=$HOME_DIR removed=true trashClean=$([[ $trash_status == 0 ]] && echo true || echo false)"
  exit "$trash_status"
}

# The refusal report against stand-ins for the tools: a failing one names itself, its status
# and its stderr (quotes dropped, lines joined); a succeeding one leaves no report.
self_test() {
  local expected='tool=hdiutil status=3 stderr="hdiutil: create failed - Resource busy (second line)"'
  VOLUME_FAILURE=""
  if volume_step hdiutil /bin/sh -c 'printf "hdiutil: create failed - \"Resource busy\"\n(second line)\n" >&2; exit 3'; then
    echo "op=sandboxLibrary.selfTest phase=fail reason=failureNotSeen" >&2
    exit 1
  fi
  if [[ "$VOLUME_FAILURE" != "$expected" ]]; then
    echo "op=sandboxLibrary.selfTest phase=fail reason=report got=$VOLUME_FAILURE expected=$expected" >&2
    exit 1
  fi
  VOLUME_FAILURE=""
  if ! volume_step diskutil /bin/sh -c 'echo attached; echo "noise" >&2' > /dev/null || [[ -n "$VOLUME_FAILURE" ]]; then
    echo "op=sandboxLibrary.selfTest phase=fail reason=successReported got=$VOLUME_FAILURE" >&2
    exit 1
  fi
  # The volume's server: a process of the account's own user is refused and named; the system's
  # disk image daemon is not.
  local refusal
  if ! refusal="$(server_refusal 501 /System/Library/PrivateFrameworks/DiskImages.framework/Resources/diskimages-helper 501)" \
    || [[ "$refusal" != "reason=volumeServedByAccountProcess server=diskimages-helper serverUid=501" ]]; then
    echo "op=sandboxLibrary.selfTest phase=fail reason=accountServerAccepted got=$refusal" >&2
    exit 1
  fi
  if refusal="$(server_refusal 245 /usr/libexec/diskimagesiod 501)"; then
    echo "op=sandboxLibrary.selfTest phase=fail reason=daemonRefused got=$refusal" >&2
    exit 1
  fi
  if ! refusal="$(server_refusal "" "" 501)" || [[ "$refusal" != "reason=volumeServerUnknown" ]]; then
    echo "op=sandboxLibrary.selfTest phase=fail reason=unknownServerAccepted got=$refusal" >&2
    exit 1
  fi
  echo "op=sandboxLibrary.selfTest phase=pass cases=5"
}

case "$COMMAND" in
  create) create ;;
  self-test) self_test ;;
  check-trash) check_trash ;;
  destroy) destroy ;;
  -h|--help|help) usage ;;
  *) usage >&2; exit 2 ;;
esac
