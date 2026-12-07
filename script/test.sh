#!/usr/bin/env bash
# test-without-building reuses whatever script/build.sh (build-for-testing)
# last produced in build/DerivedData; run that first, or this has nothing to
# test against.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$ROOT_DIR/script/lib/xcode.sh"
source "$ROOT_DIR/script/lib/run-context.sh"
source "$ROOT_DIR/script/lib/build-folder.sh"
source "$ROOT_DIR/script/lib/test-failures.sh"

otos_require_full_xcode
otos_hold_build_folder "$ROOT_DIR/build/DerivedData" test

LOG_FILE="$(otos_log_file "$ROOT_DIR" test test)"
echo "Capturing test output to $LOG_FILE"

# OTOS_SCALE_TEST gates the on-disk ~25k-asset projection scale test — it is
# materially slower than the default suite, so it stays skipped
# unless requested. xcodebuild does not forward shell environment variables to a
# UI-hosted XCTest bundle; the Otos.xcscheme's LaunchAction EnvironmentVariables
# entry substitutes `$(OTOS_SCALE_TEST)`, which only resolves when passed as a
# trailing build-setting-style argument here, not as an inherited env var.
#
# OTOS_ONLY_TESTING narrows the run to space-separated `<Bundle>/<Suite>`
# identifiers (script/check.sh --only). A narrowed run is iteration feedback, not
# verification evidence.
#
# MediaMetadata's tests run as its package's own (`swift test`, the Xcode toolchain): Xcode
# builds the package for the app, but xcodebuild refuses a referenced package's test target
# in the app's scheme (ADR 0079). A full run and CI's last shard run all of them;
# `MediaMetadataTests/<Suite>` identifiers narrow them.
#
# macOS ships bash 3.2, where `"${ARR[@]}"` on a zero-element array is an unbound
# -variable error under `set -u`; the argument array therefore always starts
# non-empty and only grows.
# The ceiling catches runaway growth, not the suite's own peak: under full parallel load the
# host measured 2.85-2.9 GB for about 15 s and fell back to 1.7 GB, with nothing leaked
# (docs/research/2026-11-19-test-host-peak-under-parallel-load.md). It sits about 40% above
# that peak, as 2,048 MB once sat above the 1.4 GB measured on 2026-11-15.
TEST_HOST_FOOTPRINT_LIMIT_MB="${OTOS_TEST_HOST_FOOTPRINT_LIMIT_MB:-4096}"

test_host_descendants() {
  local parent="$1"
  local child
  for child in $(pgrep -P "$parent" 2>/dev/null || true); do
    echo "$child"
    test_host_descendants "$child"
  done
}

physical_footprint_mb() {
  local pid="$1"
  footprint -p "$pid" 2>/dev/null | awk '
    /Footprint:/ && $0 !~ /peak/ {
      for (i = 1; i <= NF; i++) {
        if ($i == "Footprint:") {
          number = $(i + 1)
          unit = $(i + 2)
          if (unit == "GB" || unit == "G") number *= 1024
          else if (unit == "KB" || unit == "K") number /= 1024
          printf "%.0f\n", number
          exit
        }
      }
    }
  '
}

monitored_test_pids() {
  local xcodebuild_pid="$1"
  echo "$xcodebuild_pid"
  test_host_descendants "$xcodebuild_pid"
}

monitor_test_host_footprint() {
  local xcodebuild_pid="$1"
  local monitor_file="$2"
  local pids_file="$3"

  while kill -0 "$xcodebuild_pid" >/dev/null 2>&1; do
    local pid footprint_mb last_test host_pid
    for pid in $(monitored_test_pids "$xcodebuild_pid" | sort -u); do
      echo "$pid" >> "$pids_file"
      footprint_mb="$(physical_footprint_mb "$pid")"
      if [[ -n "$footprint_mb" && "$footprint_mb" -gt "$TEST_HOST_FOOTPRINT_LIMIT_MB" ]]; then
        last_test="$(grep -E 'started\.|Test Case.*started|◇ Test.*started' "$LOG_FILE" | tail -n 1 || true)"
        {
          echo "Test-host resource ceiling exceeded."
          echo "pid=$pid footprint_mb=$footprint_mb limit_mb=$TEST_HOST_FOOTPRINT_LIMIT_MB"
          echo "last_test=${last_test:-unknown}"
        } > "$monitor_file"
        for host_pid in $(monitored_test_pids "$xcodebuild_pid" | sort -u); do
          [[ "$host_pid" == "$xcodebuild_pid" ]] && continue
          kill "$host_pid" >/dev/null 2>&1 || true
        done
        kill "$xcodebuild_pid" >/dev/null 2>&1 || true
        return 1
      fi
    done
    # time: measurement — samples the test host's memory footprint
    sleep 2
  done
  return 0
}

# Every test case's folder is `OtosTests-<pid>-<uuid>` in the per-user temporary folder, and
# the test process removes its own, at each test's end and again at exit (OtosTests/
# TestScope.swift). A folder of this run's test processes that is still there once they
# have ended is a leak: it fails the run, and is reported by count and size.
fail_on_leaked_test_folders() {
  local pids_file="$1"
  local temp leaked=0 kilobytes=0 entry name pid size
  temp="$(/usr/bin/getconf DARWIN_USER_TEMP_DIR)"
  for entry in "$temp"OtosTests-*; do
    [[ -d "$entry" ]] || continue
    name="${entry##*/}"
    pid="${name#OtosTests-}"
    pid="${pid%%-*}"
    [[ "$pid" =~ ^[0-9]+$ ]] || continue
    grep -qx "$pid" "$pids_file" || continue
    kill -0 "$pid" >/dev/null 2>&1 && continue
    size="$(/usr/bin/du -sk "$entry" | cut -f1)"
    leaked=$((leaked + 1))
    kilobytes=$((kilobytes + size))
  done
  if (( leaked > 0 )); then
    echo "op=test.tempLeak phase=failed folders=$leaked kilobytes=$kilobytes — a test process left its OtosTests-<pid>-* folders behind (TestTemporaryFolders removes them at exit; a host that was killed never reaches it)" >&2
    return 1
  fi
  echo "op=test.tempLeak phase=clean processes=$(sort -u "$pids_file" | wc -l | tr -d ' ')"
}

run_tests_with_footprint_guard() {
  local monitor_file pids_file
  monitor_file="$(mktemp)"
  pids_file="$(mktemp)"

  local args=(
    -project "$ROOT_DIR/Otos.xcodeproj"
    -scheme Otos
    -configuration Debug
    -destination "platform=macOS"
    -derivedDataPath "$ROOT_DIR/build/DerivedData"
    -enableCodeCoverage NO
    test-without-building
  )
  local identifier
  for identifier in $APP_ONLY_TESTING; do
    args+=("-only-testing:$identifier")
  done
  # OTOS_TEST_ITERATIONS=<n> with `check.sh --only` runs the named suites up to n times and
  # stops at the first failure (the Repeat A Suite workflow): how a cloud session, whose
  # only Mac is CI, reproduces a failure that shows only sometimes. It never retries a
  # failure into a pass.
  if [[ -n "${OTOS_TEST_ITERATIONS:-}" ]]; then
    if [[ ! "$OTOS_TEST_ITERATIONS" =~ ^[1-9][0-9]*$ || -z "$APP_ONLY_TESTING" ]]; then
      echo "op=test.iterations phase=refused value=$OTOS_TEST_ITERATIONS reason=needsAPositiveCountAndOnly" >&2
      return 1
    fi
    args+=(-test-iterations "$OTOS_TEST_ITERATIONS" -run-tests-until-failure)
    echo "op=test.iterations count=$OTOS_TEST_ITERATIONS untilFailure=yes"
  fi
  # OTOS_TEST_SHARD=<k>/<n> runs shard k of the suite (CI runs the n shards side by side,
  # ADR 0044 item 17): script/lib/test-shards.py names its filters, and the last shard
  # runs everything the others do not.
  if [[ -n "${OTOS_TEST_SHARD:-}" ]]; then
    local shard_filters filter
    if ! shard_filters="$(/usr/bin/python3 -I "$ROOT_DIR/script/lib/test-shards.py" \
      "$ROOT_DIR/OtosTests" "${OTOS_TEST_SHARD%/*}" "${OTOS_TEST_SHARD#*/}")"; then
      echo "op=test.shard phase=failed shard=$OTOS_TEST_SHARD" >&2
      return 1
    fi
    while IFS= read -r filter; do
      [[ -n "$filter" ]] && args+=("$filter")
    done <<< "$shard_filters"
    echo "op=test.shard shard=$OTOS_TEST_SHARD filters=$(printf '%s\n' "$shard_filters" | grep -c .)"
  fi
  if [[ -n "${OTOS_SCALE_TEST:-}" ]]; then
    echo "OTOS_SCALE_TEST set: including the on-disk projection scale test."
    args+=("OTOS_SCALE_TEST=$OTOS_SCALE_TEST")
  fi
  # OTOS_TEXT_READING_LIVE=1 includes the readings by the system's own text model
  # (SearchTextLiveReadingTests), whose cold first load can take many minutes.
  if [[ -n "${OTOS_TEXT_READING_LIVE:-}" ]]; then
    echo "OTOS_TEXT_READING_LIVE set: including the live text readings."
    args+=("OTOS_TEXT_READING_LIVE=$OTOS_TEXT_READING_LIVE")
  fi
  # What a crash report must be newer than to belong to this run.
  local crash_since
  crash_since="$(mktemp)"
  xcodebuild "${args[@]}" > "$LOG_FILE" 2>&1 &
  local xcodebuild_pid="$!"
  monitor_test_host_footprint "$xcodebuild_pid" "$monitor_file" "$pids_file" &
  local monitor_pid="$!"
  local test_status=0
  wait "$xcodebuild_pid" || test_status=$?
  kill "$monitor_pid" >/dev/null 2>&1 || true
  wait "$monitor_pid" >/dev/null 2>&1 || true
  cat "$LOG_FILE"
  if [[ "$test_status" -ne 0 ]]; then
    local reasons
    reasons="$(otos_print_test_failure_reasons "$LOG_FILE")"
    echo "$reasons"
    if [[ "$reasons" == *"message=Crash: "* ]]; then
      otos_report_test_host_crashes "$LOG_FILE" "$crash_since"
    fi
  fi
  rm -f "$crash_since"
  # `-only-testing:` matches by suite (type) name, not by file name, and a name
  # that matches nothing runs nothing and succeeds. A narrowed suite that ran no
  # test case is a wrong name, never a pass. Only a case that passed, failed or recorded
  # an expected failure (a `withKnownIssue` that held) ran: a gated suite reports every
  # case `skipped on`, and a skip executed nothing.
  for identifier in $APP_ONLY_TESTING; do
    local suite="${identifier#*/}"
    if ! grep -qE "Test case '${suite}/[^']*' (passed|failed|recorded an expected failure) on " "$LOG_FILE"; then
      echo "op=test.scope phase=noTestsRan suite=$suite — no test of a suite by that name passed or failed: the name matches no suite (suites are type names, not file names), or every case in it was skipped" >&2
      test_status=1
    fi
  done
  if [[ -s "$monitor_file" ]]; then
    cat "$monitor_file" >&2
    test_status=1
  fi
  fail_on_leaked_test_folders "$pids_file" || test_status=1
  rm -f "$monitor_file" "$pids_file"
  return "$test_status"
}

# The package's suite on macOS: built under build/MediaMetadata, its output in its own log.
# OTOS_TEST_ITERATIONS repeats it as it repeats the app's suites, stopping at the first failure.
run_mediametadata_tests() {
  local log_file args=(test --package-path "$ROOT_DIR/MediaMetadata" --scratch-path "$ROOT_DIR/build/MediaMetadata")
  log_file="$(otos_log_file "$ROOT_DIR" test mediametadata)"
  local identifier
  for identifier in $PACKAGE_ONLY_TESTING; do
    args+=(--filter "MediaMetadataTests.${identifier#*/}")
  done
  local iterations="${OTOS_TEST_ITERATIONS:-1}" iteration=0 status=0
  echo "op=test.mediametadata phase=start iterations=$iterations log=$log_file"
  while (( status == 0 && iteration < iterations )); do
    iteration=$((iteration + 1))
    xcrun swift "${args[@]}" > "$log_file" 2>&1 || status=$?
    cat "$log_file"
  done
  # A filter that matches no test case runs nothing and succeeds: a wrong name, never a pass.
  for identifier in $PACKAGE_ONLY_TESTING; do
    local suite="${identifier#*/}"
    if ! grep -qE "Test Case '-\[MediaMetadataTests\.${suite} [^]]*\]' (passed|failed)" "$log_file"; then
      echo "op=test.scope phase=noTestsRan suite=$suite — no test of a suite by that name passed or failed in MediaMetadata" >&2
      status=1
    fi
  done
  echo "op=test.mediametadata phase=$([[ $status == 0 ]] && echo pass || echo failed) iterations=$iteration"
  return "$status"
}

# Which runs this invocation makes: the app's suites, the package's, or both.
APP_ONLY_TESTING=""
PACKAGE_ONLY_TESTING=""
for identifier in ${OTOS_ONLY_TESTING:-}; do
  case "$identifier" in
    MediaMetadataTests/*) PACKAGE_ONLY_TESTING="${PACKAGE_ONLY_TESTING:+$PACKAGE_ONLY_TESTING }$identifier" ;;
    *) APP_ONLY_TESTING="${APP_ONLY_TESTING:+$APP_ONLY_TESTING }$identifier" ;;
  esac
done
run_app=yes
run_package=yes
if [[ -n "${OTOS_ONLY_TESTING:-}" ]]; then
  [[ -n "$APP_ONLY_TESTING" ]] || run_app=no
  [[ -n "$PACKAGE_ONLY_TESTING" ]] || run_package=no
elif [[ -n "${OTOS_TEST_SHARD:-}" && "${OTOS_TEST_SHARD%/*}" != "${OTOS_TEST_SHARD#*/}" ]]; then
  run_package=no
fi

overall_status=0
if [[ "$run_app" == yes ]]; then
  run_tests_with_footprint_guard || overall_status=$?
fi
if [[ "$run_package" == yes ]]; then
  run_mediametadata_tests || overall_status=1
fi
exit "$overall_status"
