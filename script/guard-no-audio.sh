#!/usr/bin/env bash
# MED-004: Otos is an image and video product. The app uses no audio playback or audio
# types, and MediaMetadata reads no sound format's metadata (ID3, WAV and its Broadcast
# Wave chunk) and names no sound kind or file type.
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib/guard-scan.sh"
ROOT_DIR="${GUARD_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
check_root() {
  local root="$1"
  guard_scans guard-no-audio "$root/OtosKit" || return 1
  guard_scans guard-no-audio "$root/MediaMetadata/Sources" || return 1
  if grep -RInE 'AVAudio|UTType\.audio|kUTTypeAudio|AVAudioSession|audioPlayer' "$root/OtosKit" --include='*.swift'; then
    echo "FAIL: MED-004 forbids audio workflows" >&2; return 1
  fi
  if grep -RInE 'ID3|riffWAV|"WAVE"|"bext"|\bcase (audio|mp3|wav|m4a)\b' "$root/MediaMetadata/Sources" --include='*.swift'; then
    echo "FAIL: MED-004 forbids MediaMetadata reading or naming sound formats" >&2; return 1
  fi
}
# Validates: MED-004
self_test() {
  local d; d="$(mktemp -d)"; trap 'rm -rf "$d"' RETURN
  if check_root "$d/missing" 2>/dev/null; then echo "guard-no-audio self-test failed (a missing scan root passed)" >&2; return 1; fi
  mkdir -p "$d/OtosKit" "$d/MediaMetadata/Sources/MediaMetadata"
  printf 'let p = AVAudioPlayer()\n' > "$d/OtosKit/Bad.swift"
  : > "$d/MediaMetadata/Sources/MediaMetadata/Clean.swift"
  if check_root "$d" 2>/dev/null; then echo "guard-no-audio self-test failed (an app audio player passed)" >&2; return 1; fi
  : > "$d/OtosKit/Bad.swift"
  printf 'struct ID3MetadataParser {}\n' > "$d/MediaMetadata/Sources/MediaMetadata/Bad.swift"
  if check_root "$d" 2>/dev/null; then echo "guard-no-audio self-test failed (an ID3 parser passed)" >&2; return 1; fi
  printf 'enum Kind { case image\n case audio }\n' > "$d/MediaMetadata/Sources/MediaMetadata/Bad.swift"
  if check_root "$d" 2>/dev/null; then echo "guard-no-audio self-test failed (an audio kind passed)" >&2; return 1; fi
  : > "$d/MediaMetadata/Sources/MediaMetadata/Bad.swift"; check_root "$d"; echo "guard-no-audio self-test: clean oracle"
}
case "${1:-check}" in check) check_root "$ROOT_DIR";; self-test) self_test;; *) exit 2;; esac
