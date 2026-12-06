#!/usr/bin/env bash
# Tests for the Wayland placement-verification helpers added in 6.13.0 to
# close the loop on the cursor-placement / window-rule nudging in
# test_cursor_routing.sh and test_wayland_reroute.sh. Those nudge and hope;
# nothing previously checked whether a fullscreen VLC actually ended up on
# its target output. A VLC surface that remaps after an RTSP hiccup lands
# under wherever the cursor last parked (the primary output), and labwc
# can't MoveToOutput a fullscreen window afterwards — so a bad remap used to
# stay wrong forever with the watchdog none the wiser.
#
# Strategy: load the helpers and mock wayland_probe_toplevel_outputs (the
# actual Wayland-wire-protocol probe) with a shell function that emits
# fixture "title<TAB>outputs" lines, the same way it would report ground
# truth from the compositor.
#
# Covered:
#  - wayland_placement_verify_enabled gating (session type, off switch,
#    python3 present — stub via PATH fakebin like test_cursor_routing.sh
#    does for wlrctl)
#  - refresh_actual_placements parsing: correct / swapped / multi-output /
#    missing-instance / probe-failure fixtures
#  - instance_placement_ok truth table (ok, wrong, unknown → ok)
#  - placement_watchdog_step tick replay, following test_connect_grace.sh's
#    approach of driving the watchdog branch tick-by-tick: good tick resets
#    the counter, first bad tick fires the cheap correction and skips the
#    rest of the tick, the threshold triggers a restart + counter reset,
#    unknown placement never counts

# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
load_functions wayland_placement_verify_enabled refresh_actual_placements instance_placement_ok placement_watchdog_step

# shellcheck disable=SC2034 # consumed by loaded kiosk-monitor functions
declare -A INSTANCE_CLASS=( [1]="kiosk-monitor-vlc-1" [2]="kiosk-monitor-vlc-2" [3]="kiosk-monitor-chrome-3" )
# shellcheck disable=SC2034 # consumed by loaded kiosk-monitor functions
declare -A INSTANCE_MODE=( [1]="vlc" [2]="vlc" [3]="chrome" )
declare -A INSTANCE_OUTPUT=( [1]="HDMI-A-1" [2]="HDMI-A-2" [3]="" )
declare -A INSTANCE_ACTUAL_OUTPUT=()
declare -A INSTANCE_MISPLACED_COUNT=()
declare -A INSTANCE_LAUNCHED_AT=()
INSTANCES=(1 2 3)
SESSION_TYPE="wayland"
WAYLAND_PLACEMENT_VERIFY="auto"
# shellcheck disable=SC2034 # consumed by placement_watchdog_step
WAYLAND_PLACEMENT_BAD_TICKS=2

# Stub python3 so `command -v python3` succeeds without needing a real
# interpreter reachable on PATH (mocking wayland_probe_toplevel_outputs below
# means it's never actually executed).
FAKEBIN=$(mktemp -d); printf '#!/usr/bin/env bash\n' >"$FAKEBIN/python3"; chmod +x "$FAKEBIN/python3"
EMPTY_BIN=$(mktemp -d)
REAL_PATH="$FAKEBIN:$PATH"
PATH="$REAL_PATH"
trap 'rm -rf "$FAKEBIN" "$EMPTY_BIN"; _summary' EXIT

# Mock the ground-truth probe: emits $MOCK_PROBE_OUTPUT, exits $MOCK_PROBE_RC.
MOCK_PROBE_OUTPUT=""
MOCK_PROBE_RC=0
wayland_probe_toplevel_outputs() { printf '%s' "$MOCK_PROBE_OUTPUT"; return "$MOCK_PROBE_RC"; }

# --- wayland_placement_verify_enabled -----------------------------------
test_case "enabled on wayland + auto + python3 present"
SESSION_TYPE="wayland"; WAYLAND_PLACEMENT_VERIFY="auto"
assert_succeeds "enabled" wayland_placement_verify_enabled

test_case "disabled off-wayland"
SESSION_TYPE="x11"
assert_fails "x11" wayland_placement_verify_enabled
# shellcheck disable=SC2034 # reset global consumed by loaded functions
SESSION_TYPE="wayland"

test_case "disabled when WAYLAND_PLACEMENT_VERIFY=false"
WAYLAND_PLACEMENT_VERIFY="false"
assert_fails "off switch" wayland_placement_verify_enabled
WAYLAND_PLACEMENT_VERIFY="auto"

test_case "disabled when python3 is not on PATH"
PATH="$EMPTY_BIN"
assert_fails "no python3" wayland_placement_verify_enabled
PATH="$REAL_PATH"

# --- refresh_actual_placements ------------------------------------------
test_case "refresh_actual_placements: correct placement"
MOCK_PROBE_OUTPUT=$'kiosk-monitor-vlc-1\tHDMI-A-1\nkiosk-monitor-vlc-2\tHDMI-A-2'
MOCK_PROBE_RC=0
assert_succeeds "probe ok" refresh_actual_placements
assert_eq "HDMI-A-1" "${INSTANCE_ACTUAL_OUTPUT[1]}"

test_case "refresh_actual_placements: correct placement (instance 2)"
assert_eq "HDMI-A-2" "${INSTANCE_ACTUAL_OUTPUT[2]}"

test_case "refresh_actual_placements: chrome instance is never populated"
assert_eq "" "${INSTANCE_ACTUAL_OUTPUT[3]}"

test_case "refresh_actual_placements: swapped placement"
MOCK_PROBE_OUTPUT=$'kiosk-monitor-vlc-1\tHDMI-A-2\nkiosk-monitor-vlc-2\tHDMI-A-1'
refresh_actual_placements
assert_eq "HDMI-A-2" "${INSTANCE_ACTUAL_OUTPUT[1]}"

test_case "refresh_actual_placements: swapped placement (instance 2)"
assert_eq "HDMI-A-1" "${INSTANCE_ACTUAL_OUTPUT[2]}"

test_case "refresh_actual_placements: multi-output line"
MOCK_PROBE_OUTPUT=$'kiosk-monitor-vlc-1\tHDMI-A-1,HDMI-A-2'
refresh_actual_placements
assert_eq "HDMI-A-1,HDMI-A-2" "${INSTANCE_ACTUAL_OUTPUT[1]}"

test_case "refresh_actual_placements: instance missing from probe output is cleared"
assert_eq "" "${INSTANCE_ACTUAL_OUTPUT[2]}"

test_case "refresh_actual_placements: dash means no output attached yet"
MOCK_PROBE_OUTPUT=$'kiosk-monitor-vlc-1\t-'
refresh_actual_placements
assert_eq "-" "${INSTANCE_ACTUAL_OUTPUT[1]}"

test_case "refresh_actual_placements: probe failure clears everything and fails"
MOCK_PROBE_OUTPUT=""
MOCK_PROBE_RC=1
INSTANCE_ACTUAL_OUTPUT[1]="HDMI-A-1"
INSTANCE_ACTUAL_OUTPUT[2]="HDMI-A-2"
assert_fails "probe failed" refresh_actual_placements
assert_eq "" "${INSTANCE_ACTUAL_OUTPUT[1]}"

test_case "refresh_actual_placements: probe failure clears instance 2 too"
assert_eq "" "${INSTANCE_ACTUAL_OUTPUT[2]}"
MOCK_PROBE_RC=0

# --- instance_placement_ok ----------------------------------------------
test_case "instance_placement_ok: actual matches target -> ok"
INSTANCE_OUTPUT[1]="HDMI-A-1"; INSTANCE_ACTUAL_OUTPUT[1]="HDMI-A-1"
assert_succeeds "matches" instance_placement_ok 1

test_case "instance_placement_ok: target present among multiple outputs -> ok"
INSTANCE_ACTUAL_OUTPUT[1]="HDMI-A-2,HDMI-A-1"
assert_succeeds "multi-output match" instance_placement_ok 1

test_case "instance_placement_ok: actual on a different output -> wrong"
INSTANCE_ACTUAL_OUTPUT[1]="HDMI-A-2"
assert_fails "swapped" instance_placement_ok 1

test_case "instance_placement_ok: empty reading -> unknown, benefit of the doubt"
INSTANCE_ACTUAL_OUTPUT[1]=""
assert_succeeds "unknown (empty)" instance_placement_ok 1

test_case "instance_placement_ok: dash reading -> unknown, benefit of the doubt"
INSTANCE_ACTUAL_OUTPUT[1]="-"
assert_succeeds "unknown (dash)" instance_placement_ok 1

test_case "instance_placement_ok: no target output configured -> ok regardless"
INSTANCE_OUTPUT[9]=""; INSTANCE_ACTUAL_OUTPUT[9]="HDMI-A-1"
assert_succeeds "auto-pick instance" instance_placement_ok 9

# --- placement_watchdog_step (per-tick replay) ---------------------------
# Mock the reactions so a tick records what it would have done instead of
# touching a compositor or relaunching anything.
WARPS=()
NUDGES=()
RESTARTS=()
warp_cursor_to_output() { WARPS+=("$1"); }
reload_labwc_window_rules() { NUDGES+=("${1:-}"); }
record_restart_instance() { RESTARTS+=("$1"); }
log_instance() { :; }   # silence

# NOW is an arbitrary fixed epoch; instances launched at NOW-60 are safely
# past the 10-second judge-not-yet window.
NOW=1000000
reset_step() {
  WARPS=(); NUDGES=(); RESTARTS=()
  INSTANCE_MISPLACED_COUNT=( [2]=0 )
  INSTANCE_LAUNCHED_AT=( [2]=$((NOW - 60)) )
  INSTANCE_ACTUAL_OUTPUT=( [2]="HDMI-A-1" )   # wrong: instance 2 targets HDMI-A-2
}

test_case "step: good tick resets the misplaced counter and proceeds (rc 0)"
reset_step
INSTANCE_ACTUAL_OUTPUT[2]="HDMI-A-2"
INSTANCE_MISPLACED_COUNT[2]=1
assert_succeeds "good tick" placement_watchdog_step 2 "$NOW"
assert_eq "0" "${INSTANCE_MISPLACED_COUNT[2]}"
assert_eq "0" "${#RESTARTS[@]}"

test_case "step: first bad tick increments, warps + nudges, skips the rest (rc 1)"
reset_step
assert_fails "misplaced tick handled" placement_watchdog_step 2 "$NOW"
assert_eq "1" "${INSTANCE_MISPLACED_COUNT[2]}"
assert_eq "HDMI-A-2" "${WARPS[0]}"
assert_eq "2" "${NUDGES[0]}"
assert_eq "0" "${#RESTARTS[@]}"

test_case "step: reaching WAYLAND_PLACEMENT_BAD_TICKS restarts and resets the counter"
reset_step
placement_watchdog_step 2 "$NOW" || true     # bad tick 1: cheap correction
placement_watchdog_step 2 "$NOW" || true     # bad tick 2: threshold
assert_eq "2" "${RESTARTS[0]}"
assert_eq "0" "${INSTANCE_MISPLACED_COUNT[2]}"

test_case "step: second bad tick does not re-fire the cheap correction"
assert_eq "1" "${#WARPS[@]}"

test_case "step: unknown placement (probe gave no reading) never increments"
reset_step
INSTANCE_ACTUAL_OUTPUT[2]=""
assert_succeeds "unknown tick" placement_watchdog_step 2 "$NOW"
assert_eq "0" "${INSTANCE_MISPLACED_COUNT[2]}"
assert_eq "0" "${#WARPS[@]}"
assert_eq "0" "${#RESTARTS[@]}"

test_case "step: instance still inside its launch window is not judged"
reset_step
# shellcheck disable=SC2034 # consumed by placement_watchdog_step
INSTANCE_LAUNCHED_AT[2]=$((NOW - 5))
assert_succeeds "too fresh" placement_watchdog_step 2 "$NOW"
assert_eq "0" "${INSTANCE_MISPLACED_COUNT[2]}"

test_case "step: chrome instance is never judged"
reset_step
INSTANCE_ACTUAL_OUTPUT[3]="HDMI-A-1"; INSTANCE_OUTPUT[3]="HDMI-A-2"
assert_succeeds "chrome skipped" placement_watchdog_step 3 "$NOW"
assert_eq "0" "${#RESTARTS[@]}"
# shellcheck disable=SC2034 # reset global consumed by loaded functions
INSTANCE_OUTPUT[3]=""

test_case "step: single-instance setup is never judged"
reset_step
INSTANCES=(2)
assert_succeeds "single instance" placement_watchdog_step 2 "$NOW"
assert_eq "0" "${INSTANCE_MISPLACED_COUNT[2]}"
# shellcheck disable=SC2034 # reset global consumed by loaded functions
INSTANCES=(1 2 3)

test_case "step: verification disabled -> no-op (rc 0)"
reset_step
WAYLAND_PLACEMENT_VERIFY="false"
assert_succeeds "disabled" placement_watchdog_step 2 "$NOW"
assert_eq "0" "${INSTANCE_MISPLACED_COUNT[2]}"
# shellcheck disable=SC2034 # reset global consumed by loaded functions
WAYLAND_PLACEMENT_VERIFY="auto"
