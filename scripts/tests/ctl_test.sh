#!/usr/bin/env bash
# Tests for keys-layer-ctl decision logic. No root, touches nothing outside a temp dir.
#   ./scripts/tests/ctl_test.sh
# shellcheck disable=SC2030,SC2031,SC2034,SC2329
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
CTL="${HERE}/../keys-layer-ctl"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
fails=0

# check NAME EXPECTED_RC EXPECTED_SUBSTRING FUNCTION — runs FUNCTION in a fresh shell
# with ctl sourced under its own `set -euo pipefail`.
check() {
  local name="$1" want_rc="$2" want="$3" fn="$4" out rc
  out="$( (source "$CTL"; "$fn") 2>&1)"
  rc=$?
  if [[ "$rc" -eq "$want_rc" && "$out" == *"$want"* ]]; then
    echo "ok   $name"
  else
    echo "FAIL $name: rc=$rc (want $want_rc), output: $out"
    fails=$((fails + 1))
  fi
}

stub_setup() { # stub_setup EXIT_CODE
  printf '#!/bin/bash\necho setup-ran\nexit %s\n' "$1" > "$T/setup.sh"
  resolve_virtualhid_setup() { echo "$T/setup.sh"; }
}

healthy_driver_is_left_alone() {
  stub_setup 0
  virtualhid_files_present() { true; }
  virtualhid_daemon_running() { true; }
  driver_enabled() { true; }
  [[ -z "$(ensure_virtualhid 2>&1)" ]]
}

# The daemon survives in memory after its files are deleted; must still be repaired.
missing_files_trigger_repair() {
  stub_setup 0
  virtualhid_files_present() { false; }
  virtualhid_daemon_running() { true; }
  driver_enabled() { true; }
  ensure_virtualhid
}

offline_repair_keeps_working_daemon() {
  stub_setup 1
  virtualhid_files_present() { false; }
  virtualhid_daemon_running() { true; }
  driver_enabled() { true; }
  ensure_virtualhid
}

failed_setup_is_an_error() {
  stub_setup 1
  virtualhid_files_present() { false; }
  virtualhid_daemon_running() { false; }
  driver_enabled() { false; }
  ensure_virtualhid
}

unapproved_driver_exits_3() {
  stub_setup 0
  virtualhid_files_present() { true; }
  virtualhid_daemon_running() { true; }
  driver_enabled() { false; }
  ensure_virtualhid
}

stub_old_daemon() {
  pgrep() { echo 42; }
  ps() { echo "29-15:31:20"; }
  sleep() { :; }
  launchctl() { echo "launchctl $*"; }
}

# Restarting a daemon whose binary is gone would leave remapping dead.
stale_refresh_skips_deleted_binary() {
  stub_old_daemon
  VHID_DAEMON="$T/missing"
  [[ -z "$(refresh_stale_virtualhid 2>&1)" ]]
}

stale_refresh_restarts_old_daemon() {
  stub_old_daemon
  VHID_DAEMON=/bin/ls
  refresh_stale_virtualhid
}

# Used to abort "on" silently: pgrep's failure tripped set -e.
stale_refresh_survives_no_daemon() {
  pgrep() { return 1; }
  VHID_DAEMON=/bin/ls
  refresh_stale_virtualhid
  echo survived
}

# The denial is logged before the "running" banner.
denial_before_banner_is_seen() {
  LOG="$T/log"
  printf '%s\n' "keys-layer starting" "IOHIDDeviceOpen error: not permitted X" \
    "keys-layer (DriverKit) running — x" > "$LOG"
  session_denied_privacy
}

denial_from_older_session_is_ignored() {
  LOG="$T/log"
  printf '%s\n' "keys-layer starting" "IOHIDDeviceOpen error: not permitted X" \
    "keys-layer starting" "keys-layer (DriverKit) running — x" > "$LOG"
  session_denied_privacy
}

off_does_not_match_by_path() {
  launchctl() { :; }
  sleep() { :; }
  pgrep() { return 1; }
  resolve_home() { echo "$T"; }
  pkill() { echo "$*" >> "$T/pkill"; }
  : > "$T/pkill"
  cmd_off >/dev/null
  cat "$T/pkill"
  ! grep -q -- '-f' "$T/pkill"
}

check "healthy driver left alone"               0 ""                healthy_driver_is_left_alone
check "deleted driver files repaired"           0 "setup-ran"       missing_files_trigger_repair
check "offline repair keeps running daemon"     0 "using the running daemon" offline_repair_keeps_working_daemon
check "failed driver setup is an error"         1 "setup failed"    failed_setup_is_an_error
check "unapproved driver exits 3"               3 "Allow the driver" unapproved_driver_exits_3
check "stale refresh skips deleted binary"      0 ""                stale_refresh_skips_deleted_binary
check "stale refresh restarts old daemon"       0 "kickstart -k"    stale_refresh_restarts_old_daemon
check "stale refresh survives missing daemon"   0 "survived"        stale_refresh_survives_no_daemon
check "privacy denial before banner is seen"    0 ""                denial_before_banner_is_seen
check "older session's denial ignored"          1 ""                denial_from_older_session_is_ignored
check "off kills by exact name only"            0 "-9 -x keys-layer" off_does_not_match_by_path

[[ "$fails" -eq 0 ]] && echo "all passed" || { echo "$fails failed"; exit 1; }
