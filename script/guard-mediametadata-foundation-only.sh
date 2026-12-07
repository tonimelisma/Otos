#!/usr/bin/env bash
# MediaMetadata's sources import Foundation and nothing else (ADR 0079), so the byte parser
# builds and tests anywhere Swift runs, CI's Linux job included, and never reaches for a
# platform decoder: every fact it reports is read from the bytes themselves.
# Validates: MM-001
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib/guard-scan.sh"
ROOT_DIR="${GUARD_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
check_root() {
  local sources="$1/MediaMetadata/Sources/MediaMetadata" others
  guard_scans guard-mediametadata-foundation-only "$sources" || return 1
  others="$(grep -rhE '^[[:space:]]*(@[A-Za-z_]+[[:space:]]+)*import[[:space:]]+' "$sources" |
    sed -E 's/.*import[[:space:]]+(class |struct |enum |protocol |func |var |let )?([A-Za-z_]+).*/\2/' |
    sort -u | grep -vx Foundation || true)"
  if [[ -n "$others" ]]; then
    echo "FAIL: guard-mediametadata-foundation-only: MediaMetadata imports only Foundation; found: $(echo "$others" | tr '\n' ' ')" >&2
    return 1
  fi
}
self_test() {
  local d; d="$(mktemp -d)"; trap 'rm -rf "$d"' RETURN
  if check_root "$d" 2>/dev/null; then echo "guard-mediametadata-foundation-only self-test failed (a missing scan root passed)" >&2; return 1; fi
  mkdir -p "$d/MediaMetadata/Sources/MediaMetadata"
  printf 'import Foundation\n' > "$d/MediaMetadata/Sources/MediaMetadata/A.swift"
  check_root "$d"
  printf '@preconcurrency import ImageIO\n' > "$d/MediaMetadata/Sources/MediaMetadata/B.swift"
  if check_root "$d" 2>/dev/null; then echo "guard-mediametadata-foundation-only self-test failed (an ImageIO import passed)" >&2; return 1; fi
  printf 'import Darwin\n' > "$d/MediaMetadata/Sources/MediaMetadata/B.swift"
  if check_root "$d" 2>/dev/null; then echo "guard-mediametadata-foundation-only self-test failed (a Darwin import passed)" >&2; return 1; fi
}
case "${1:-check}" in
  check) check_root "$ROOT_DIR" && echo "op=guard.mediametadataFoundationOnly phase=pass" ;;
  self-test) self_test && echo "op=guard.mediametadataFoundationOnly phase=selfTestPass" ;;
  *) echo "usage: $0 [check|self-test]" >&2; exit 2 ;;
esac
