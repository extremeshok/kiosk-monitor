#!/usr/bin/env bash
# Offline tests for v6.19.0:
#  - V2 (R1-R3) BT.601/BT.709 2x2-quadrant chroma-corruption engine (8-bit & 16-bit Q16 P6 PPM + XWD fallback)
#  - _corrupt_detect_active_for_instance scoping (auto/true/false, playlists, popups, CORRUPT_RETRIES=0)
#  - _corrupt_cooldown_seconds progression & non-blocking record_restart_instance delay
#  - instance_runtime_verdict (restarting, corrupt-video precedence) & write_runtime_state STATE_<id>_CORRUPT
#  - _state_get '=' preservation & --status --json fields
#  - _curl_cfg_escape C0/DEL stripping & _send_alert_webhook corrupt_stream + cooldown
#  - _parse_remote_config CORRUPT_DETECT & CORRUPT_RETRIES (41-key allowlist)
#  - reset_config_defaults / normalize_config_values / render_config_file round-trip
#  - contrib/frigate-birdseye-watchdog.sh exact container matching, validation, and --dry-run

# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

load_functions \
  reset_config_defaults \
  apply_legacy_config_aliases \
  is_frigate_birdseye_url \
  _frigate_extract_origin \
  _valid_hhmm \
  _sanitize_uint_var \
  _normalize_tristate_var \
  normalize_config_values \
  _corrupt_cooldown_seconds \
  _corrupt_detect_active_for_instance \
  _capture_output_ppm \
  _analyze_ppm_frame \
  capture_output_frame \
  capture_output_hash \
  record_restart_instance \
  instance_runtime_verdict \
  write_runtime_state \
  _state_get \
  _url_is_safe_arg \
  _curl_cfg_escape \
  _validate_alert_webhook_url \
  _detect_alert_webhook_format \
  _send_alert_webhook \
  _parse_remote_config \
  quote_config_value \
  emit_config_line \
  write_effective_config_file

TMPDIR_619=$(mktemp -d -t kiosk-v619-tests-XXXXXX)
FAKEBIN="$TMPDIR_619/bin"
mkdir -p "$FAKEBIN"
trap 'rm -rf "$TMPDIR_619"; _summary' EXIT

LOGGED=()
log() { LOGGED+=("$*"); }
debug() { :; }
log_instance() { local id=$1; shift; LOGGED+=("[$id] $*"); }
debug_instance() { :; }
as_gui() { "$@"; }
need_cmd() { :; }
stop_instance() { STOPPED+=("$1"); }
launch_instance() { LAUNCHED+=("$1"); }
refresh_outputs() { return 0; }
process_alive() { [ "${MOCK_ALIVE:-yes}" = "yes" ]; }
instance_placement_ok() { [ "${MOCK_PLACEMENT_OK:-yes}" = "yes" ]; }

# shellcheck disable=SC2034 # consumed by loaded kiosk-monitor functions
DEFAULT_URL="http://frigate.local:5000/#birdseye"
# shellcheck disable=SC2034 # consumed by loaded kiosk-monitor functions
DEFAULT_BASE_URL="https://raw.githubusercontent.com/extremeshok/kiosk-monitor/HEAD"
# shellcheck disable=SC2034 # consumed by loaded kiosk-monitor functions
LOG_DEFAULT="/dev/shm/kiosk.log"
# shellcheck disable=SC2034 # consumed by loaded kiosk-monitor functions
SCRIPT_VERSION="6.19.0"
# shellcheck disable=SC2034 # consumed by loaded kiosk-monitor functions
SESSION_TYPE="wayland"
# shellcheck disable=SC2034 # consumed by loaded kiosk-monitor functions
SCREEN_SAMPLE_MODE="sample"
# shellcheck disable=SC2034 # consumed by loaded kiosk-monitor functions
SCREEN_SAMPLE_BYTES=524288
# shellcheck disable=SC2034 # consumed by loaded kiosk-monitor functions
RESTART_WINDOW=600
# shellcheck disable=SC2034 # consumed by loaded kiosk-monitor functions
MAX_RESTARTS=10
# shellcheck disable=SC2034 # consumed by loaded kiosk-monitor functions
HEALTH_RETRIES=6
# shellcheck disable=SC2034 # consumed by loaded kiosk-monitor functions
STALL_RETRIES=3
CORRUPT_DETECT="auto"
CORRUPT_RETRIES=3
# shellcheck disable=SC2034 # consumed by loaded kiosk-monitor functions
MODE="vlc"
# shellcheck disable=SC2034 # consumed by loaded kiosk-monitor functions
MODE2=""
# shellcheck disable=SC2034 # consumed by loaded kiosk-monitor functions
INSTANCES=( 1 )
declare -A INSTANCE_MODE=( [1]="vlc" )
declare -A INSTANCE_URL=( [1]="rtsp://127.0.0.1:8554/birdseye" )
declare -A INSTANCE_ACTIVE_URL=( [1]="rtsp://127.0.0.1:8554/birdseye" )
# shellcheck disable=SC2034 # consumed by loaded kiosk-monitor functions
declare -A INSTANCE_OUTPUT=( [1]="HDMI-A-1" )
# shellcheck disable=SC2034 # consumed by loaded kiosk-monitor functions
declare -A INSTANCE_PID=( [1]="1234" )
# shellcheck disable=SC2034 # consumed by loaded kiosk-monitor functions
declare -A INSTANCE_LAST_HASH=()
declare -A INSTANCE_STALL_COUNT=( [1]=0 )
declare -A INSTANCE_CORRUPT_COUNT=( [1]=0 )
# shellcheck disable=SC2034 # consumed by loaded kiosk-monitor functions
declare -A INSTANCE_CORRUPT_STREAK=( [1]=0 )
# shellcheck disable=SC2034 # consumed by loaded kiosk-monitor functions
declare -A INSTANCE_CORRUPT_COOLDOWN_UNTIL=( [1]=0 )
declare -A INSTANCE_RELAUNCH_AT=( [1]=0 )
declare -A INSTANCE_FAIL_COUNT=( [1]=0 )
# shellcheck disable=SC2034 # consumed by loaded kiosk-monitor functions
declare -A INSTANCE_FIRST_FRAME_SEEN=( [1]="yes" )
# shellcheck disable=SC2034 # consumed by loaded kiosk-monitor functions
declare -A INSTANCE_HEALTHY_SINCE=( [1]=0 )
declare -A INSTANCE_BACKOFF_UNTIL=( [1]=0 )
declare -A INSTANCE_RESTART_LOG=()
declare -A INSTANCE_PAUSED=( [1]="no" )
declare -A INSTANCE_DISPLAY_OFF=( [1]="no" )
declare -A INSTANCE_WINDOW_ABSENT=( [1]="no" )
# shellcheck disable=SC2034 # consumed by loaded kiosk-monitor functions
declare -A INSTANCE_ACTUAL_OUTPUT=( [1]="HDMI-A-1" )
# shellcheck disable=SC2034 # consumed by loaded kiosk-monitor functions
declare -A INSTANCE_ON_WAITING_PAGE=( [1]="no" )
declare -A INSTANCE_IS_FRIGATE=( [1]="no" )
declare -A _FRIGATE_ORIGIN_CACHE=()
declare -A ALERT_LAST_SENT=()

# ---- 1. Synthetic P6 PPM fixtures for V2 chroma-corruption engine --------
python3 - "$TMPDIR_619" <<'PY'
import os, struct, sys

out_dir = sys.argv[1]
W, H = 200, 120

def write_ppm(name, pixel_fn, mv=255):
    path = os.path.join(out_dir, name)
    buf = bytearray()
    for y in range(H):
        for x in range(W):
            r, g, b = pixel_fn(x, y)
            if mv == 65535:
                buf.extend(struct.pack(">HHH", r << 8, g << 8, b << 8))
            else:
                buf.extend((r, g, b))
    with open(path, "wb") as fh:
        fh.write(f"P6\n{W} {H}\n{mv}\n".encode("ascii"))
        fh.write(buf)

def border_72(rgb_fn):
    def inner(x, y):
        if x < 16 or x >= W - 16 or y < 8 or y >= H - 8:
            return (16, 16, 16)
        return rgb_fn(x, y)
    return inner

# True Positives
write_ppm("tp_dual_day.ppm", lambda x, y: (15, 195, 20) if ((x // 5 + y // 3) % 2 == 0) else (220, 40, 210))
write_ppm("tp_bt601_zero.ppm", border_72(lambda x, y: (0, 136, 0)))
write_ppm("tp_bt709_zero_77.ppm", border_72(lambda x, y: (0, 77, 0)))
write_ppm("tp_bt709_zero_84.ppm", border_72(lambda x, y: (0, 84, 0)))
write_ppm("tp_bt709_zero_96.ppm", border_72(lambda x, y: (0, 96, 0)))
write_ppm("tp_night_dark.ppm", border_72(lambda x, y: (0, 82, 0) if (y % 4 != 0) else (30, 30, 30)))
write_ppm("tp_night_bright.ppm", border_72(lambda x, y: (10, 115, 10) if (x % 3 == 0) else (25, 120, 25)))
write_ppm("tp_q16_corrupt.ppm", border_72(lambda x, y: (0, 84, 0)), mv=65535)

# True Negatives (adversarial false-positive torture cases)
write_ppm("tn_black.ppm", lambda x, y: (16, 16, 16))
write_ppm("tn_lawn.ppm", lambda x, y: (92, 138, 60) if y < 40 else ((65, 145, 45) if y < 80 else (25, 160, 65)))
write_ppm("tn_ir_pink.ppm", lambda x, y: (205, 135, 190) if (x % 2 == 0) else (215, 115, 195))
write_ppm("tn_ir_plus_grass.ppm", lambda x, y: (215, 115, 195) if x < W // 2 else (65, 145, 45))
write_ppm("tn_single_bad_tile.ppm", lambda x, y: ((10, 200, 10) if (x + y) % 2 == 0 else (220, 30, 220)) if (x < W // 2 and y < H // 2) else (120, 120, 120))
write_ppm("tn_grafana_noc.ppm", lambda x, y: (22, 163, 74) if y < H // 2 else (139, 92, 246))
write_ppm("tn_brand_tmobile.ppm", lambda x, y: (226, 0, 116))
write_ppm("tn_brand_twitch.ppm", lambda x, y: (145, 70, 255))
write_ppm("tn_brand_spotify.ppm", lambda x, y: (29, 185, 84))
write_ppm("tn_blurple_led.ppm", lambda x, y: (235, 25, 240))
write_ppm("tn_q16_clean.ppm", lambda x, y: (120, 122, 118), mv=65535)

# Tiny / degenerate PPMs
with open(os.path.join(out_dir, "tiny_4x4.ppm"), "wb") as fh:
    fh.write(b"P6\n4 4\n255\n" + bytes([0, 84, 0] * 16))
with open(os.path.join(out_dir, "one_1x1.ppm"), "wb") as fh:
    fh.write(b"P6\n1 1\n255\n\x70\x70\x70")
with open(os.path.join(out_dir, "trunc.ppm"), "wb") as fh:
    fh.write(b"P6\n100 100\n255\n\x00\x01\x02")
with open(os.path.join(out_dir, "fake.xwd"), "wb") as fh:
    fh.write(b"NOT_A_PPM_BINARY_XWD_PAYLOAD" * 8)
PY

_flag_of() {
  local line
  line=$(_analyze_ppm_frame "$TMPDIR_619/$1" 1)
  IFS=$'\t' read -r _h _c _d <<< "$line"
  printf '%s' "$_c"
}

for tp in tp_dual_day.ppm tp_bt601_zero.ppm tp_bt709_zero_77.ppm tp_bt709_zero_84.ppm \
          tp_bt709_zero_96.ppm tp_night_dark.ppm tp_night_bright.ppm tp_q16_corrupt.ppm tiny_4x4.ppm; do
  test_case "chroma TP: $tp detected as corrupt (1)"
  assert_eq "1" "$(_flag_of "$tp")"
done

for tn in tn_black.ppm tn_lawn.ppm tn_ir_pink.ppm tn_ir_plus_grass.ppm tn_single_bad_tile.ppm \
          tn_grafana_noc.ppm tn_brand_tmobile.ppm tn_brand_twitch.ppm tn_brand_spotify.ppm \
          tn_blurple_led.ppm tn_q16_clean.ppm one_1x1.ppm; do
  test_case "chroma TN: $tn stays clean (0)"
  assert_eq "0" "$(_flag_of "$tn")"
done

test_case "truncated PPM falls back cleanly to sha256 + skip"
assert_eq "skip" "$(_flag_of "trunc.ppm")"

test_case "non-P6 XWD binary falls back cleanly to sha256 + skip"
line_xwd=$(_analyze_ppm_frame "$TMPDIR_619/fake.xwd" 1)
IFS=$'\t' read -r xwd_h xwd_c _xwd_d <<< "$line_xwd"
assert_eq "skip" "$xwd_c"
assert_match '^[0-9a-f]{64}$' "$xwd_h"

test_case "capture_output_frame sets parent-shell globals; capture_output_hash prints bare sha256"
as_gui() {
  if [ "${1:-}" = "grim" ]; then cat "$TMPDIR_619/tp_bt709_zero_84.ppm"; return 0; fi
  "$@"
}
assert_succeeds "capture_output_frame" capture_output_frame 1 1
assert_eq "yes" "$CAPTURED_CORRUPT"
assert_match '^[0-9a-f]{64}$' "$CAPTURED_HASH"
assert_match '^cg:' "$CAPTURED_CORRUPT_DETAIL"
bare_h=$(capture_output_hash 1)
assert_eq "$CAPTURED_HASH" "$bare_h"
as_gui() { "$@"; }

# ---- 2. Scoping (_corrupt_detect_active_for_instance) --------------------
test_case "scope: auto enables for VLC"
CORRUPT_DETECT="auto"; CORRUPT_RETRIES=3
INSTANCE_MODE[1]="vlc"
assert_succeeds "vlc auto" _corrupt_detect_active_for_instance 1

test_case "scope: auto disables for non-Frigate Chrome"
INSTANCE_MODE[1]="chrome"
INSTANCE_URL[1]="https://grafana.example.com/d/noc"
# shellcheck disable=SC2034 # consumed by _corrupt_detect_active_for_instance
INSTANCE_ACTIVE_URL[1]="https://grafana.example.com/d/noc"
INSTANCE_IS_FRIGATE[1]="no"
assert_fails "generic chrome auto" _corrupt_detect_active_for_instance 1

test_case "scope: auto enables for Frigate Birdseye Chrome active URL"
INSTANCE_ACTIVE_URL[1]="http://frigate.local:5000/#birdseye"
assert_succeeds "frigate birdseye auto" _corrupt_detect_active_for_instance 1

test_case "scope: auto disables when Frigate Chrome popup/slide navigates to non-Frigate URL"
# shellcheck disable=SC2034 # consumed by _corrupt_detect_active_for_instance
INSTANCE_URL[1]="http://frigate.local:5000/#birdseye"
# shellcheck disable=SC2034 # consumed by _corrupt_detect_active_for_instance
INSTANCE_IS_FRIGATE[1]="yes"
INSTANCE_ACTIVE_URL[1]="https://homeassistant.local:8123/lovelace/main"
assert_fails "non-frigate popup" _corrupt_detect_active_for_instance 1

test_case "scope: auto enables when cached origin is verified Frigate"
INSTANCE_ACTIVE_URL[1]="http://frigate-cam.local:5000/?group=Front"
_FRIGATE_ORIGIN_CACHE["http://frigate-cam.local:5000"]="yes"
assert_succeeds "cached frigate origin" _corrupt_detect_active_for_instance 1

test_case "scope: true enables for generic Chrome; false & CORRUPT_RETRIES=0 disable"
# shellcheck disable=SC2034 # consumed by _corrupt_detect_active_for_instance
INSTANCE_ACTIVE_URL[1]="https://grafana.example.com/d/noc"
CORRUPT_DETECT="true"
assert_succeeds "true forces on" _corrupt_detect_active_for_instance 1
CORRUPT_DETECT="false"
assert_fails "false forces off" _corrupt_detect_active_for_instance 1
CORRUPT_DETECT="true"; CORRUPT_RETRIES=0
assert_fails "retries=0 disables" _corrupt_detect_active_for_instance 1
CORRUPT_DETECT="auto"; CORRUPT_RETRIES=3

# ---- 3. Cooldown progression & non-blocking delayed relaunch -------------
test_case "cooldown progression: 1->300, 2->900, 3->1800, 10->1800"
assert_eq "300"  "$(_corrupt_cooldown_seconds 1)"
assert_eq "900"  "$(_corrupt_cooldown_seconds 2)"
assert_eq "1800" "$(_corrupt_cooldown_seconds 3)"
assert_eq "1800" "$(_corrupt_cooldown_seconds 10)"

test_case "record_restart_instance with delay=3 sets INSTANCE_RELAUNCH_AT without sleeping or launching"
SLEEP_CALLED=0
sleep() { SLEEP_CALLED=$((SLEEP_CALLED + 1)); }
STOPPED=(); LAUNCHED=()
# shellcheck disable=SC2034 # consumed by record_restart_instance
INSTANCE_RESTART_LOG[1]=""
INSTANCE_CORRUPT_COUNT[1]=3
INSTANCE_RELAUNCH_AT[1]=0
record_restart_instance 1 3
assert_eq "0" "$SLEEP_CALLED"
assert_eq "0" "${#LAUNCHED[@]}"
assert_eq "1" "${STOPPED[0]}"
assert_eq "0" "${INSTANCE_CORRUPT_COUNT[1]}"
[ "${INSTANCE_RELAUNCH_AT[1]}" -gt 0 ] && _pass || _fail "INSTANCE_RELAUNCH_AT not set"

test_case "record_restart_instance with default delay=0 launches immediately without sleeping"
STOPPED=(); LAUNCHED=()
INSTANCE_RELAUNCH_AT[1]=0
record_restart_instance 1
assert_eq "0" "$SLEEP_CALLED"
assert_eq "1" "${LAUNCHED[0]}"
assert_eq "0" "${INSTANCE_RELAUNCH_AT[1]}"
unset -f sleep

# ---- 4. Verdict precedence, state snapshot, _state_get & --status --json -
test_case "verdict: restarting while INSTANCE_RELAUNCH_AT > 0"
# shellcheck disable=SC2034 # consumed by instance_runtime_verdict
INSTANCE_DISPLAY_OFF[1]="no"
# shellcheck disable=SC2034 # consumed by instance_runtime_verdict
INSTANCE_PAUSED[1]="no"
# shellcheck disable=SC2034 # consumed by instance_runtime_verdict
INSTANCE_BACKOFF_UNTIL[1]=0
INSTANCE_RELAUNCH_AT[1]=9999999999; MOCK_ALIVE=no
assert_eq "restarting" "$(instance_runtime_verdict 1)"

test_case "verdict: corrupt-video at 2/3, healthy at 1/3, healthy when CORRUPT_RETRIES=0"
# shellcheck disable=SC2034 # consumed by instance_runtime_verdict
INSTANCE_RELAUNCH_AT[1]=0
MOCK_ALIVE=yes
# shellcheck disable=SC2034 # consumed by instance_runtime_verdict
INSTANCE_WINDOW_ABSENT[1]="no"
# shellcheck disable=SC2034 # consumed by instance_runtime_verdict
INSTANCE_FAIL_COUNT[1]=0
MOCK_PLACEMENT_OK=yes
# shellcheck disable=SC2034 # consumed by instance_runtime_verdict
INSTANCE_STALL_COUNT[1]=2
CORRUPT_RETRIES=3; INSTANCE_CORRUPT_COUNT[1]=2
assert_eq "corrupt-video" "$(instance_runtime_verdict 1)"
# shellcheck disable=SC2034 # consumed by instance_runtime_verdict
INSTANCE_CORRUPT_COUNT[1]=1
# shellcheck disable=SC2034 # consumed by instance_runtime_verdict
INSTANCE_STALL_COUNT[1]=0
assert_eq "healthy" "$(instance_runtime_verdict 1)"
INSTANCE_CORRUPT_COUNT[1]=5; CORRUPT_RETRIES=0
assert_eq "healthy" "$(instance_runtime_verdict 1)"
CORRUPT_RETRIES=3

test_case "verdict: wrong-output beats corrupt-video"
MOCK_PLACEMENT_OK=no; INSTANCE_CORRUPT_COUNT[1]=3
assert_eq "wrong-output" "$(instance_runtime_verdict 1)"
MOCK_PLACEMENT_OK=yes

test_case "write_runtime_state emits STATE_1_CORRUPT and _state_get preserves '=' in values"
STATE_FILE="$TMPDIR_619/kiosk.state"
INSTANCE_CORRUPT_COUNT[1]=2
write_runtime_state
assert_match '^STATE_1_CORRUPT=2$' "$(grep '^STATE_1_CORRUPT=' "$STATE_FILE")"
printf 'STATE_TEST_EQ=http://example.com/?a=1&b=2\n' >> "$STATE_FILE"
assert_eq "http://example.com/?a=1&b=2" "$(_state_get STATE_TEST_EQ "$STATE_FILE")"

test_case "--status --json exposes corrupt_count, corrupt_detect, and corrupt_retries"
CONF_619="$TMPDIR_619/test.conf"
cat > "$CONF_619" <<CONF
GUI_USER="pi"
MODE="vlc"
URL="rtsp://192.0.2.10:8554/birdseye"
CORRUPT_DETECT="true"
CORRUPT_RETRIES=4
STATE_FILE="$STATE_FILE"
CONF
run_kiosk --config "$CONF_619" --status --json
assert_eq "0" "$LAST_RC"
python3 - "$LAST_STDOUT" <<'PY'
import json, sys
d = json.loads(sys.argv[1])
assert d["version"] == "6.19.0", d["version"]
assert d["limits"]["corrupt_detect"] == "true", d["limits"]
assert d["limits"]["corrupt_retries"] == 4, d["limits"]
assert d["instances"][0]["runtime"]["corrupt_count"] == 2, d["instances"][0]["runtime"]
PY
_pass

# ---- 5. Alert webhook hardening & corrupt_stream event -------------------
test_case "_curl_cfg_escape strips C0/DEL control chars and escapes quotes/backslashes"
esc=$(_curl_cfg_escape $'ok\x01\x07\x1b\x7f"\\end')
assert_eq 'ok\"\\end' "$esc"

test_case "_send_alert_webhook handles corrupt_stream with % metrics and cooldown"
cat > "$FAKEBIN/curl" <<'SHIM'
#!/usr/bin/env bash
cat > "${MOCK_CURL_STDIN}"
for a in "$@"; do
  if [ "$a" = "--data-binary" ]; then shift; fi
done
printf '%s\n' "$*" >> "${MOCK_CURL_ARGS}"
# Copy payload file referenced by @path
for a in "$@"; do
  case "$a" in @*) cp "${a#@}" "${MOCK_CURL_BODY}" ;; esac
done
exit 0
SHIM
chmod +x "$FAKEBIN/curl"
ORIG_PATH="$PATH"
export PATH="$FAKEBIN:$ORIG_PATH"
export MOCK_CURL_STDIN="$TMPDIR_619/curl.stdin"
export MOCK_CURL_ARGS="$TMPDIR_619/curl.args"
export MOCK_CURL_BODY="$TMPDIR_619/curl.body"
: > "$MOCK_CURL_ARGS"
# shellcheck disable=SC2034 # consumed by _send_alert_webhook
ALERT_WEBHOOK_URL="https://alerts.example.com/hook"
# shellcheck disable=SC2034 # consumed by _send_alert_webhook
ALERT_WEBHOOK_FORMAT="json"
# shellcheck disable=SC2034 # consumed by _send_alert_webhook
ALERT_WEBHOOK_AUTH_FILE=""
# shellcheck disable=SC2034 # consumed by _send_alert_webhook
ALERT_COOLDOWN=900
# shellcheck disable=SC2034 # consumed by _send_alert_webhook
ALERT_WEBHOOK_ALLOW_INSECURE_HTTP="false"
# shellcheck disable=SC2034 # consumed by _send_alert_webhook
ALERT_LAST_SENT=()
# shellcheck disable=SC2034 # consumed by _send_alert_webhook
INSTANCE_MODE[1]="vlc"
_send_alert_webhook 1 "corrupt_stream" $'cg:1.0% sg:5.4%\n\x07extra' 1000
wait "$_ALERT_LAST_PID"
python3 - "$MOCK_CURL_BODY" <<'PY'
import json, sys
body = json.load(open(sys.argv[1]))
assert body["event"] == "corrupt_stream", body
assert "5.4%" in body["message"], body
assert "\x07" not in body["message"] and "\n" not in body["message"], body
PY
_pass
# Second send within cooldown must not fire a second curl call
_send_alert_webhook 1 "corrupt_stream" "repeat" 1100
assert_eq "" "$_ALERT_LAST_PID"
assert_eq "1" "$(wc -l < "$MOCK_CURL_ARGS" | tr -d ' ')"
export PATH="$ORIG_PATH"

# ---- 6. Remote config allowlist (41 keys) & config round-trip ------------
test_case "_parse_remote_config accepts CORRUPT_DETECT (case-normalized) and CORRUPT_RETRIES"
RC_FILE="$TMPDIR_619/remote.conf"
cat > "$RC_FILE" <<'RC'
CORRUPT_DETECT="TRUE"
CORRUPT_RETRIES=5
RC
parsed=$(_parse_remote_config "$RC_FILE" | tr '\0' ' ')
assert_match 'CORRUPT_DETECT true CORRUPT_RETRIES 5' "$parsed"

test_case "_parse_remote_config rejects invalid CORRUPT_DETECT and out-of-range CORRUPT_RETRIES"
printf 'CORRUPT_DETECT="maybe"\n' > "$RC_FILE"
assert_fails "invalid CORRUPT_DETECT" _parse_remote_config "$RC_FILE" 2>/dev/null
printf 'CORRUPT_RETRIES=99999\n' > "$RC_FILE"
assert_fails "CORRUPT_RETRIES out of range" _parse_remote_config "$RC_FILE" 2>/dev/null

test_case "reset/normalize/write_effective_config_file round-trips CORRUPT_DETECT and CORRUPT_RETRIES"
reset_config_defaults
assert_eq "auto" "$CORRUPT_DETECT"
assert_eq "3" "$CORRUPT_RETRIES"
CORRUPT_DETECT="INVALID"
CORRUPT_RETRIES="-7"
normalize_config_values 2>/dev/null
assert_eq "auto" "$CORRUPT_DETECT"
assert_eq "3" "$CORRUPT_RETRIES"
CONFIG_DIR="$TMPDIR_619/etc"
CONFIG_FILE="$CONFIG_DIR/kiosk-monitor.conf"
# shellcheck disable=SC2034 # consumed by write_effective_config_file
GUI_USER="pi"
write_effective_config_file "$CONFIG_FILE"
rendered=$(cat "$CONFIG_FILE")
assert_match "CORRUPT_DETECT='auto'" "$rendered"
assert_match "CORRUPT_RETRIES='3'" "$rendered"

# ---- 7. contrib/frigate-birdseye-watchdog.sh -----------------------------
WD_SCRIPT="$TESTS_DIR/../contrib/frigate-birdseye-watchdog.sh"

test_case "watchdog: --help succeeds"
assert_succeeds "watchdog help" bash "$WD_SCRIPT" --help >/dev/null

test_case "watchdog: rejects invalid container name"
assert_fails "bad container" bash "$WD_SCRIPT" --container "frigate;id" 2>/dev/null

if command -v ffmpeg >/dev/null 2>&1; then
  test_case "watchdog: --dry-run detects corrupt JPEG and passes clean JPEG"
  ffmpeg -hide_banner -loglevel error -y -i "$TMPDIR_619/tp_bt709_zero_84.ppm" "$TMPDIR_619/corrupt.jpg"
  ffmpeg -hide_banner -loglevel error -y -i "$TMPDIR_619/tn_lawn.ppm" "$TMPDIR_619/clean.jpg"
  WDPY_DIR="$TMPDIR_619/wdweb"
  mkdir -p "$WDPY_DIR"
  cp "$TMPDIR_619/corrupt.jpg" "$WDPY_DIR/corrupt.jpg"
  cp "$TMPDIR_619/clean.jpg" "$WDPY_DIR/clean.jpg"
  # Mock docker that only lists frigate-notify (must NOT match --container frigate!)
  cat > "$FAKEBIN/docker" <<'SHIM'
#!/usr/bin/env bash
if [ "${1:-}" = "ps" ]; then
  printf 'frigate-notify\n'
  exit 0
fi
printf 'MOCK_DOCKER_EXEC_CALLED\n' >&2
exit 99
SHIM
  chmod +x "$FAKEBIN/docker"
  wd_out=$(PATH="$FAKEBIN:$ORIG_PATH" XDG_RUNTIME_DIR="$TMPDIR_619/rt" bash "$WD_SCRIPT" --container frigate --confirm-delay 0 --dry-run 2>&1)
  assert_no_match 'MOCK_DOCKER_EXEC_CALLED' "$wd_out"
  # Host-URL dry-run against local file://? No, HTTP server on ephemeral loopback port.
  srv_port=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()')
  python3 -m http.server "$srv_port" --bind 127.0.0.1 --directory "$WDPY_DIR" >/dev/null 2>&1 &
  srv_pid=$!
  sleep 0.3
  set +e
  XDG_RUNTIME_DIR="$TMPDIR_619/rt" bash "$WD_SCRIPT" --host-url "http://127.0.0.1:${srv_port}/clean.jpg" --recovery-cmd "true" --confirm-delay 0 --dry-run >/dev/null 2>&1
  rc_clean=$?
  XDG_RUNTIME_DIR="$TMPDIR_619/rt" bash "$WD_SCRIPT" --host-url "http://127.0.0.1:${srv_port}/corrupt.jpg" --recovery-cmd "true" --confirm-delay 0 --dry-run >/dev/null 2>&1
  rc_corrupt=$?
  set -e
  kill "$srv_pid" 2>/dev/null || true
  wait "$srv_pid" 2>/dev/null || true
  assert_eq "0" "$rc_clean"
  assert_eq "1" "$rc_corrupt"
else
  test_case "watchdog: exact container-name match ignores sidecar substring"
  cat > "$FAKEBIN/docker" <<'SHIM'
#!/usr/bin/env bash
if [ "${1:-}" = "ps" ]; then
  printf 'frigate-notify\n'
  exit 0
fi
printf 'MOCK_DOCKER_EXEC_CALLED\n' >&2
exit 99
SHIM
  chmod +x "$FAKEBIN/docker"
  wd_out=$(PATH="$FAKEBIN:$ORIG_PATH" XDG_RUNTIME_DIR="$TMPDIR_619/rt" bash "$WD_SCRIPT" --container frigate --confirm-delay 0 --dry-run 2>&1)
  assert_no_match 'MOCK_DOCKER_EXEC_CALLED' "$wd_out"
fi
