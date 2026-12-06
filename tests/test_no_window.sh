#!/usr/bin/env bash
# Tests for the 6.14.0 no-window detection + runtime snapshot. Placement
# verification (test_placement_verify.sh) answers "is the window on the
# right output?" but gave a *missing* window the benefit of the doubt — a
# VLC alive in --loop retry against a dead stream has no window at all, the
# output shows bare desktop, and every other check reads healthy. Pinned
# here:
#
#  - refresh_actual_placements now distinguishes "probe failed" (unknown)
#    from "probe succeeded and this vlc instance has no window" (absent)
#  - no_window_watchdog_step tick replay: grace window, streak counting,
#    reset on sighting/unknown, restart + reset at WAYLAND_NO_WINDOW_TICKS
#  - instance_runtime_verdict prioritises the most visible symptom
#  - write_runtime_state emits a parseable snapshot with the verdict

# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
load_functions wayland_placement_verify_enabled refresh_actual_placements \
  instance_placement_ok no_window_watchdog_step instance_runtime_verdict \
  write_runtime_state

# shellcheck disable=SC2034 # consumed by loaded kiosk-monitor functions
declare -A INSTANCE_CLASS=( [1]="kiosk-monitor-vlc-1" [2]="kiosk-monitor-vlc-2" [3]="kiosk-monitor-chrome-3" )
# shellcheck disable=SC2034 # consumed by loaded kiosk-monitor functions
declare -A INSTANCE_MODE=( [1]="vlc" [2]="vlc" [3]="chrome" )
# shellcheck disable=SC2034 # consumed by loaded kiosk-monitor functions
declare -A INSTANCE_OUTPUT=( [1]="HDMI-A-1" [2]="HDMI-A-2" [3]="" )
declare -A INSTANCE_ACTUAL_OUTPUT=()
declare -A INSTANCE_WINDOW_ABSENT=()
declare -A INSTANCE_NO_WINDOW_COUNT=()
declare -A INSTANCE_LAUNCHED_AT=()
declare -A INSTANCE_PID=()
declare -A INSTANCE_FAIL_COUNT=()
declare -A INSTANCE_STALL_COUNT=()
declare -A INSTANCE_PAUSED=()
declare -A INSTANCE_ON_WAITING_PAGE=()
INSTANCES=(1 2 3)
# shellcheck disable=SC2034 # consumed by loaded kiosk-monitor functions
SESSION_TYPE="wayland"
WAYLAND_PLACEMENT_VERIFY="auto"
# shellcheck disable=SC2034 # consumed by loaded kiosk-monitor functions
WAYLAND_NO_WINDOW_TICKS=3
WAYLAND_MAP_TIMEOUT=25
# shellcheck disable=SC2034 # consumed by write_runtime_state
SCRIPT_VERSION="test"

FAKEBIN=$(mktemp -d); printf '#!/usr/bin/env bash\n' >"$FAKEBIN/python3"; chmod +x "$FAKEBIN/python3"
PATH="$FAKEBIN:$PATH"
trap 'rm -rf "$FAKEBIN" "$STATE_DIR"; _summary' EXIT

MOCK_PROBE_OUTPUT=""
MOCK_PROBE_RC=0
wayland_probe_toplevel_outputs() { printf '%s' "$MOCK_PROBE_OUTPUT"; return "$MOCK_PROBE_RC"; }
RESTARTS=()
record_restart_instance() { RESTARTS+=("$1"); }
log_instance() { :; }
process_alive() { [ "${MOCK_ALIVE:-yes}" = "yes" ]; }
MOCK_ALIVE=yes

# --- refresh_actual_placements: absence vs unknown ------------------------
test_case "probe success with both windows -> both present"
MOCK_PROBE_OUTPUT=$'kiosk-monitor-vlc-1\tHDMI-A-1\nkiosk-monitor-vlc-2\tHDMI-A-2'
MOCK_PROBE_RC=0
refresh_actual_placements
assert_eq "no" "${INSTANCE_WINDOW_ABSENT[1]}"

test_case "probe success with both windows -> instance 2 present too"
assert_eq "no" "${INSTANCE_WINDOW_ABSENT[2]}"

test_case "probe success, vlc-1 missing entirely -> absent"
MOCK_PROBE_OUTPUT=$'kiosk-monitor-vlc-2\tHDMI-A-2'
refresh_actual_placements
assert_eq "yes" "${INSTANCE_WINDOW_ABSENT[1]}"

test_case "probe success, vlc-1 missing -> the sighted instance stays present"
assert_eq "no" "${INSTANCE_WINDOW_ABSENT[2]}"

test_case "chrome instances are never marked"
assert_eq "" "${INSTANCE_WINDOW_ABSENT[3]}"

test_case "window listed with dash outputs counts as present (mapping in progress)"
MOCK_PROBE_OUTPUT=$'kiosk-monitor-vlc-1\t-\nkiosk-monitor-vlc-2\tHDMI-A-2'
refresh_actual_placements
assert_eq "no" "${INSTANCE_WINDOW_ABSENT[1]}"

test_case "probe failure -> unknown, never absence"
MOCK_PROBE_OUTPUT=""
MOCK_PROBE_RC=1
INSTANCE_WINDOW_ABSENT[1]="yes"
refresh_actual_placements || true
assert_eq "" "${INSTANCE_WINDOW_ABSENT[1]}"
MOCK_PROBE_RC=0

# --- no_window_watchdog_step (per-tick replay) ----------------------------
NOW=1000000
GRACE=$((WAYLAND_MAP_TIMEOUT + 35))
reset_step() {
  RESTARTS=()
  INSTANCE_NO_WINDOW_COUNT=( [1]=0 )
  INSTANCE_LAUNCHED_AT=( [1]=$((NOW - GRACE - 10)) )
  INSTANCE_WINDOW_ABSENT[1]="yes"
}

test_case "step: window present resets the streak (rc 0)"
reset_step
INSTANCE_WINDOW_ABSENT[1]="no"
INSTANCE_NO_WINDOW_COUNT[1]=2
assert_succeeds "present tick" no_window_watchdog_step 1 "$NOW"
assert_eq "0" "${INSTANCE_NO_WINDOW_COUNT[1]}"

test_case "step: unknown (probe hiccup) resets the streak too"
reset_step
INSTANCE_WINDOW_ABSENT[1]=""
INSTANCE_NO_WINDOW_COUNT[1]=2
assert_succeeds "unknown tick" no_window_watchdog_step 1 "$NOW"
assert_eq "0" "${INSTANCE_NO_WINDOW_COUNT[1]}"

test_case "step: absent inside the map grace is not judged"
reset_step
# shellcheck disable=SC2034 # consumed by no_window_watchdog_step
INSTANCE_LAUNCHED_AT[1]=$((NOW - GRACE + 5))
assert_succeeds "too fresh" no_window_watchdog_step 1 "$NOW"
assert_eq "0" "${INSTANCE_NO_WINDOW_COUNT[1]}"

test_case "step: confirmed absent past grace increments the streak"
reset_step
assert_succeeds "absent tick 1" no_window_watchdog_step 1 "$NOW"
assert_eq "1" "${INSTANCE_NO_WINDOW_COUNT[1]}"
assert_eq "0" "${#RESTARTS[@]}"

test_case "step: reaching WAYLAND_NO_WINDOW_TICKS restarts and resets (rc 1)"
reset_step
no_window_watchdog_step 1 "$NOW" || true
no_window_watchdog_step 1 "$NOW" || true
assert_fails "threshold tick" no_window_watchdog_step 1 "$NOW"
assert_eq "1" "${RESTARTS[0]}"
assert_eq "0" "${INSTANCE_NO_WINDOW_COUNT[1]}"

test_case "step: chrome instance is never judged"
reset_step
INSTANCE_WINDOW_ABSENT[3]="yes"
assert_succeeds "chrome skipped" no_window_watchdog_step 3 "$NOW"
assert_eq "0" "${#RESTARTS[@]}"
INSTANCE_WINDOW_ABSENT[3]=""

test_case "step: verification disabled -> no-op"
reset_step
WAYLAND_PLACEMENT_VERIFY="false"
assert_succeeds "disabled" no_window_watchdog_step 1 "$NOW"
assert_eq "0" "${INSTANCE_NO_WINDOW_COUNT[1]}"
# shellcheck disable=SC2034 # reset global consumed by loaded functions
WAYLAND_PLACEMENT_VERIFY="auto"

# --- instance_runtime_verdict --------------------------------------------
reset_verdict() {
  MOCK_ALIVE=yes
  # shellcheck disable=SC2034 # consumed by instance_runtime_verdict
  INSTANCE_PID[1]="123"
  INSTANCE_PAUSED[1]="no"
  INSTANCE_WINDOW_ABSENT[1]="no"
  INSTANCE_FAIL_COUNT[1]=0
  INSTANCE_STALL_COUNT[1]=0
  # shellcheck disable=SC2034 # consumed by instance_runtime_verdict
  INSTANCE_ON_WAITING_PAGE[1]="no"
  INSTANCE_ACTUAL_OUTPUT[1]="HDMI-A-1"
}

test_case "verdict: all good -> healthy"
reset_verdict
assert_eq "healthy" "$(instance_runtime_verdict 1)"

test_case "verdict: paused output wins"
reset_verdict
# shellcheck disable=SC2034 # consumed by instance_runtime_verdict
INSTANCE_PAUSED[1]="yes"
assert_eq "output-disconnected" "$(instance_runtime_verdict 1)"

test_case "verdict: dead process beats window state"
reset_verdict
MOCK_ALIVE=no
INSTANCE_WINDOW_ABSENT[1]="yes"
assert_eq "process-down" "$(instance_runtime_verdict 1)"

test_case "verdict: absent window beats source failures"
reset_verdict
INSTANCE_WINDOW_ABSENT[1]="yes"
INSTANCE_FAIL_COUNT[1]=3
assert_eq "no-window" "$(instance_runtime_verdict 1)"

test_case "verdict: persistent source failures beat wrong output"
reset_verdict
INSTANCE_FAIL_COUNT[1]=3
INSTANCE_ACTUAL_OUTPUT[1]="HDMI-A-2"
assert_eq "source-unreachable" "$(instance_runtime_verdict 1)"

test_case "verdict: a single failed probe does not flag a healthy feed"
reset_verdict
# shellcheck disable=SC2034 # consumed by instance_runtime_verdict
INSTANCE_FAIL_COUNT[1]=1
assert_eq "healthy" "$(instance_runtime_verdict 1)"

test_case "verdict: wrong output"
reset_verdict
# shellcheck disable=SC2034 # consumed by instance_runtime_verdict
INSTANCE_ACTUAL_OUTPUT[1]="HDMI-A-2"
assert_eq "wrong-output" "$(instance_runtime_verdict 1)"

test_case "verdict: persistent stall (half the restart threshold)"
reset_verdict
INSTANCE_STALL_COUNT[1]=2
assert_eq "stalling" "$(instance_runtime_verdict 1)"

test_case "verdict: one static frame on an idle camera stays healthy"
reset_verdict
# shellcheck disable=SC2034 # consumed by instance_runtime_verdict
INSTANCE_STALL_COUNT[1]=1
assert_eq "healthy" "$(instance_runtime_verdict 1)"

# --- write_runtime_state --------------------------------------------------
STATE_DIR=$(mktemp -d)
STATE_FILE="$STATE_DIR/state"

test_case "snapshot: written atomically with verdict and window state"
reset_verdict
INSTANCES=(1)
INSTANCE_WINDOW_ABSENT[1]="yes"
write_runtime_state
assert_match "STATE_1_VERDICT=no-window" "$(cat "$STATE_FILE")"

test_case "snapshot: window absence spelled out"
assert_match "STATE_1_WINDOW=absent" "$(cat "$STATE_FILE")"

test_case "snapshot: carries the instance list"
assert_match "STATE_IDS=1" "$(cat "$STATE_FILE")"

test_case "snapshot: healthy instance reads healthy"
reset_verdict
write_runtime_state
assert_match "STATE_1_VERDICT=healthy" "$(cat "$STATE_FILE")"
# shellcheck disable=SC2034 # reset global consumed by loaded functions
INSTANCES=(1 2 3)
