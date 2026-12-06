#!/usr/bin/env bash
# Tests for wayland_settle_reroute — the post-launch labwc re-route "settle"
# added so a VLC surface that maps late (HEVC waiting for its first keyframe,
# after the launch-time nudge) still gets routed to its output instead of
# stranding that display on the desktop.
#
# Strategy: load the helper, then mock reload_labwc_window_rules (count calls)
# and sleep (no-op, record interval). Bash resolves function names at call
# time, so the mocks defined here override the real ones inside the helper.
# wayland_placement_verify_enabled is stubbed off (returns 1) for the
# pre-existing blind-nudge cases so they exercise the original open-loop
# behavior unchanged; a dedicated block further down flips it on to cover
# the probe-aware settle path.
#
# What's covered:
#  - off-Wayland (x11 / unset SESSION_TYPE): no nudges at all
#  - Wayland + single instance: exactly one immediate nudge, no settle loop
#  - Wayland + multi-instance: immediate nudge + WAYLAND_REROUTE_SETTLE_TICKS more
#  - SETTLE_TICKS=0: only the immediate nudge
#  - sleep uses WAYLAND_REROUTE_SETTLE_INTERVAL
#  - probe available: settle stops early once every instance confirms ok
#  - probe available: still-misplaced instances get a cursor warp each tick

# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
load_function wayland_settle_reroute

NUDGES=0
SLEEPS=0
LAST_SLEEP=""
reload_labwc_window_rules() { NUDGES=$((NUDGES + 1)); }
sleep() { SLEEPS=$((SLEEPS + 1)); LAST_SLEEP="$1"; }

# Probe support is off by default here; the dedicated block near the bottom
# of this file overrides these to cover the probe-aware path.
wayland_placement_verify_enabled() { return 1; }
declare -A INSTANCE_MODE=() INSTANCE_OUTPUT=() PLACEMENT_OK=()
REFRESH_CALLS=0
refresh_actual_placements() { REFRESH_CALLS=$((REFRESH_CALLS + 1)); return 0; }
instance_placement_ok() { [ "${PLACEMENT_OK[$1]:-0}" = "1" ]; }
WARPS=()
warp_cursor_to_output() { WARPS+=("$1"); }
debug() { :; }   # silence the probe-confirmed debug log line

reset() { NUDGES=0; SLEEPS=0; LAST_SLEEP=""; WARPS=(); REFRESH_CALLS=0; }

WAYLAND_REROUTE_SETTLE_TICKS=3
# shellcheck disable=SC2034 # consumed by wayland_settle_reroute
WAYLAND_REROUTE_SETTLE_INTERVAL=4

test_case "off-Wayland (x11): no nudges"
SESSION_TYPE="x11"; INSTANCES=(1 2); reset
wayland_settle_reroute
assert_eq "0" "$NUDGES"

test_case "unset SESSION_TYPE: no nudges"
SESSION_TYPE=""; INSTANCES=(1 2); reset
wayland_settle_reroute
assert_eq "0" "$NUDGES"

test_case "Wayland + single instance: one immediate nudge, no settle loop"
SESSION_TYPE="wayland"; INSTANCES=(1); reset
wayland_settle_reroute
assert_eq "1" "$NUDGES"
assert_eq "0" "$SLEEPS"

test_case "Wayland + 2 instances: immediate nudge + SETTLE_TICKS more"
SESSION_TYPE="wayland"; INSTANCES=(1 2); WAYLAND_REROUTE_SETTLE_TICKS=3; reset
wayland_settle_reroute
assert_eq "4" "$NUDGES"     # 1 immediate + 3 settle
assert_eq "3" "$SLEEPS"

test_case "settle loop sleeps the configured interval"
assert_eq "4" "$LAST_SLEEP"

test_case "Wayland + 2 instances, SETTLE_TICKS=0: only the immediate nudge"
SESSION_TYPE="wayland"; INSTANCES=(1 2); WAYLAND_REROUTE_SETTLE_TICKS=0; reset
wayland_settle_reroute
assert_eq "1" "$NUDGES"
assert_eq "0" "$SLEEPS"
WAYLAND_REROUTE_SETTLE_TICKS=3

# --- probe-aware settle (WAYLAND_PLACEMENT_VERIFY effectively on) ------
wayland_placement_verify_enabled() { return 0; }
# shellcheck disable=SC2034 # consumed by wayland_settle_reroute
SESSION_TYPE="wayland"
# shellcheck disable=SC2034 # consumed by wayland_settle_reroute
INSTANCES=(1 2)
# shellcheck disable=SC2034 # consumed by wayland_settle_reroute
INSTANCE_MODE=( [1]="vlc" [2]="vlc" )
# shellcheck disable=SC2034 # consumed by wayland_settle_reroute
INSTANCE_OUTPUT=( [1]="HDMI-A-1" [2]="HDMI-A-2" )

test_case "probe available + all placed ok: settle stops after the first tick"
PLACEMENT_OK=( [1]="1" [2]="1" ); WAYLAND_REROUTE_SETTLE_TICKS=3; reset
wayland_settle_reroute
assert_eq "1" "$NUDGES"      # just the immediate nudge; loop broke before re-nudging
assert_eq "1" "$SLEEPS"      # only the first tick's sleep ran before the break
assert_eq "1" "$REFRESH_CALLS"
assert_eq "0" "${#WARPS[@]}"

test_case "probe available + one instance still misplaced: warps every tick, no early break"
PLACEMENT_OK=( [1]="1" [2]="0" ); WAYLAND_REROUTE_SETTLE_TICKS=2; reset
wayland_settle_reroute
assert_eq "3" "$NUDGES"      # immediate + one per settle tick (2)
assert_eq "2" "$SLEEPS"
assert_eq "2" "${#WARPS[@]}"

test_case "probe available: only the misplaced instance's output gets warped"
assert_eq "HDMI-A-2" "${WARPS[0]}"

test_case "probe available: warp repeats each tick while still misplaced"
assert_eq "HDMI-A-2" "${WARPS[1]}"

# shellcheck disable=SC2034 # reset global consumed by wayland_settle_reroute
WAYLAND_REROUTE_SETTLE_TICKS=3
wayland_placement_verify_enabled() { return 1; }

trap _summary EXIT
