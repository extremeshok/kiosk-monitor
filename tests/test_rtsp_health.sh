#!/usr/bin/env bash
# Tests for the VLC RTSP health path:
#
#  - vlc_rtsp_health_enabled gating (HEALTH_RTSP switch, ffprobe presence)
#  - probe_rtsp_url requires both rc=0 AND "video" stream metadata on stdout
#    (rejects audio-only or empty stdout when ffprobe exits 0)
#  - health_check_instance: vlc+rtsp probes for real; vlc+http and other
#    schemes keep the historic unconditional pass
#  - wait_for_url_ready_instance: the startup gate probes rtsp, returns as
#    soon as the source answers, and gives up after WAIT_FOR_RTSP_TIMEOUT
#
# ffprobe is faked with a PATH shim whose exit code follows MOCK_FFPROBE_RC
# and whose stdout (when rc=0) follows MOCK_FFPROBE_OUT (default: "video");
# `timeout` is stubbed as a function so the probe runs the shim directly.

# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
load_functions vlc_rtsp_health_enabled probe_rtsp_url health_check_instance wait_for_url_ready_instance

# shellcheck disable=SC2034 # consumed by loaded kiosk-monitor functions
declare -A INSTANCE_MODE=( [1]="vlc" [2]="vlc" [3]="chrome" )
# shellcheck disable=SC2034 # consumed by loaded kiosk-monitor functions
declare -A INSTANCE_URL=(
  [1]="rtsp://user:pass@203.0.113.7:8554/birdseye"
  [2]="http://203.0.113.7/stream.m3u8"
  [3]="http://203.0.113.7/ui"
)
HEALTH_RTSP="auto"
# shellcheck disable=SC2034 # consumed by loaded kiosk-monitor functions
HEALTH_TOTAL_TIMEOUT=1
# shellcheck disable=SC2034 # consumed by loaded kiosk-monitor functions
WAIT_FOR_URL_TIMEOUT=0
WAIT_FOR_RTSP_TIMEOUT=2

FAKEBIN=$(mktemp -d)
cat >"$FAKEBIN/ffprobe" <<'SHIM'
#!/usr/bin/env bash
if [ -n "${MOCK_FFPROBE_LOG:-}" ]; then
  printf '%s\n' "$*" >> "$MOCK_FFPROBE_LOG"
fi
rc="${MOCK_FFPROBE_RC:-0}"
if [ "$rc" -eq 0 ]; then
  out="${MOCK_FFPROBE_OUT-video}"
  [ -n "$out" ] && printf '%s\n' "$out"
fi
exit "$rc"
SHIM
chmod +x "$FAKEBIN/ffprobe"
EMPTY_BIN=$(mktemp -d)
REAL_PATH="$FAKEBIN:$PATH"
PATH="$REAL_PATH"
trap 'rm -rf "$FAKEBIN" "$EMPTY_BIN"; _summary' EXIT

timeout() { shift; "$@"; }
LOGGED=()
log_instance() { LOGGED+=("$1: $2"); }
export MOCK_FFPROBE_RC=0
unset MOCK_FFPROBE_OUT

# --- vlc_rtsp_health_enabled ---------------------------------------------
test_case "enabled with HEALTH_RTSP=auto + ffprobe present"
assert_succeeds "auto+ffprobe" vlc_rtsp_health_enabled

test_case "enabled with HEALTH_RTSP=true + ffprobe present"
HEALTH_RTSP="true"
assert_succeeds "true+ffprobe" vlc_rtsp_health_enabled
HEALTH_RTSP="auto"

test_case "disabled with HEALTH_RTSP=false"
HEALTH_RTSP="false"
assert_fails "off switch" vlc_rtsp_health_enabled
HEALTH_RTSP="auto"

test_case "disabled when ffprobe is not on PATH"
PATH="$EMPTY_BIN"
assert_fails "no ffprobe" vlc_rtsp_health_enabled
PATH="$REAL_PATH"

# --- probe_rtsp_url -------------------------------------------------------
test_case "probe passes when ffprobe delivers video stream metadata"
MOCK_FFPROBE_RC=0
unset MOCK_FFPROBE_OUT
assert_succeeds "stream up" probe_rtsp_url "rtsp://203.0.113.7/x"

test_case "probe fails when ffprobe exits 0 with empty stdout (no video stream)"
MOCK_FFPROBE_RC=0
export MOCK_FFPROBE_OUT=""
assert_fails "empty stdout" probe_rtsp_url "rtsp://203.0.113.7/x"

test_case "probe fails when ffprobe exits 0 with audio-only stream"
MOCK_FFPROBE_RC=0
export MOCK_FFPROBE_OUT="audio"
assert_fails "audio-only stream" probe_rtsp_url "rtsp://203.0.113.7/x"
unset MOCK_FFPROBE_OUT

test_case "probe fails when ffprobe cannot get a stream"
MOCK_FFPROBE_RC=1
assert_fails "stream down" probe_rtsp_url "rtsp://203.0.113.7/x"
MOCK_FFPROBE_RC=0

# --- health_check_instance ------------------------------------------------
test_case "vlc+rtsp: healthy source passes"
MOCK_FFPROBE_RC=0
unset MOCK_FFPROBE_OUT
assert_succeeds "rtsp up" health_check_instance 1

test_case "vlc+rtsp: audio-only / empty-stdout rc=0 fails health check"
MOCK_FFPROBE_RC=0
export MOCK_FFPROBE_OUT=""
assert_fails "rtsp no video" health_check_instance 1
unset MOCK_FFPROBE_OUT

test_case "vlc+rtsp: dead source fails the health check"
MOCK_FFPROBE_RC=1
assert_fails "rtsp down" health_check_instance 1

test_case "vlc+rtsp: failure is logged with the URL"
assert_match "RTSP probe failed" "${LOGGED[*]}"
LOGGED=()

test_case "vlc+rtsp: HEALTH_RTSP=false restores the historic pass"
HEALTH_RTSP="false"
assert_succeeds "opted out" health_check_instance 1
HEALTH_RTSP="auto"

test_case "vlc+rtsp: no ffprobe restores the historic pass"
PATH="$EMPTY_BIN"
assert_succeeds "no prober" health_check_instance 1
PATH="$REAL_PATH"

test_case "vlc+http keeps the historic unconditional pass even when probing is on"
MOCK_FFPROBE_RC=1
assert_succeeds "vlc+http untouched" health_check_instance 2
MOCK_FFPROBE_RC=0

# --- wait_for_url_ready_instance -----------------------------------------
test_case "startup gate: rtsp source already up returns immediately (rc 0)"
MOCK_FFPROBE_RC=0
LOGGED=()
assert_succeeds "up at boot" wait_for_url_ready_instance 1
assert_match "reachable" "${LOGGED[*]}"

test_case "startup gate: dead rtsp source gives up after WAIT_FOR_RTSP_TIMEOUT (rc 1)"
MOCK_FFPROBE_RC=1
LOGGED=()
START=$SECONDS
assert_fails "capped wait" wait_for_url_ready_instance 1
ELAPSED=$((SECONDS - START))
test_case "startup gate: capped wait actually waited about WAIT_FOR_RTSP_TIMEOUT seconds"
if [ "$ELAPSED" -ge "$WAIT_FOR_RTSP_TIMEOUT" ] && [ "$ELAPSED" -le "$((WAIT_FOR_RTSP_TIMEOUT + 3))" ]; then
  assert_eq "bounded" "bounded"
else
  assert_eq "~${WAIT_FOR_RTSP_TIMEOUT}s" "${ELAPSED}s"
fi

test_case "startup gate: the give-up is logged"
assert_match "continuing anyway" "${LOGGED[*]}"
MOCK_FFPROBE_RC=0

test_case "startup gate: rtsp probing disabled -> no gate (rc 0, instant)"
HEALTH_RTSP="false"
MOCK_FFPROBE_RC=1
assert_succeeds "no gate when disabled" wait_for_url_ready_instance 1
# shellcheck disable=SC2034 # reset global state
HEALTH_RTSP="auto"

test_case "startup gate: vlc+http never gates (rc 0, instant)"
assert_succeeds "vlc+http skipped" wait_for_url_ready_instance 2
MOCK_FFPROBE_RC=0

# --- mapped-window ffprobe skip ------------------------------------------
test_case "vlc+rtsp: skips ffprobe when Wayland window is confirmed mapped"
declare -A INSTANCE_WINDOW_ABSENT=( [1]="no" )
MOCK_FFPROBE_LOG="$FAKEBIN/ffprobe.log"
: > "$MOCK_FFPROBE_LOG"
export MOCK_FFPROBE_LOG
MOCK_FFPROBE_RC=1
assert_succeeds "mapped window skips probe" health_check_instance 1
assert_eq "0" "$(wc -l < "$MOCK_FFPROBE_LOG" | tr -d ' ')"

test_case "vlc+rtsp: invokes ffprobe when window is absent"
INSTANCE_WINDOW_ABSENT[1]="yes"
: > "$MOCK_FFPROBE_LOG"
assert_fails "absent window probes" health_check_instance 1
assert_eq "1" "$(wc -l < "$MOCK_FFPROBE_LOG" | tr -d ' ')"

test_case "vlc+rtsp: invokes ffprobe when window state is unknown"
INSTANCE_WINDOW_ABSENT[1]=""
: > "$MOCK_FFPROBE_LOG"
assert_fails "unknown window probes" health_check_instance 1
assert_eq "1" "$(wc -l < "$MOCK_FFPROBE_LOG" | tr -d ' ')"

test_case "startup gate: forces ffprobe even if INSTANCE_WINDOW_ABSENT is stale 'no'"
# shellcheck disable=SC2034 # consumed by health_check_instance
INSTANCE_WINDOW_ABSENT[1]="no"
: > "$MOCK_FFPROBE_LOG"
MOCK_FFPROBE_RC=0
assert_succeeds "startup gate forces probe" wait_for_url_ready_instance 1
assert_eq "1" "$(wc -l < "$MOCK_FFPROBE_LOG" | tr -d ' ')"
unset MOCK_FFPROBE_LOG
