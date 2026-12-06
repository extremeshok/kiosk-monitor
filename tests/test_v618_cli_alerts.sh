#!/usr/bin/env bash
# Offline test suite for v6.18.0 Direct CLI Remote Control & Alert Webhooks:
#   1. Direct CLI remote control (--display, --next, --navigate, --screenshot):
#      - STATE_PID emission & _find_watchdog_pid validation
#      - --display on|off queueing (0600 kiosk-monitor-cli.cmd + SIGUSR1),
#        invalid verb rejection (exit 2), and Wayland wlopm / X11 xset fallback
#      - --next [1|2|all] queueing + SIGUSR1, stopped-daemon failure, invalid target
#      - --navigate [1|2] URL [--duration SEC] queueing + SIGUSR1, unsafe scheme
#        and option rejections, isolated _drain_cli_commands vs _drain_mqtt_commands,
#        and on-demand loopback CDP relaunch (_INSTANCE_CLI_CDP)
#      - --screenshot [1|2] [-o PATH]: Wayland grim & X11 import/maim atomic 0600
#        PNG capture and symlink overwrite refusal
#   2. Alert webhooks (ALERT_WEBHOOK_*):
#      - Config defaults, normalization, HTTPS-only validation, and format auto-detection
#      - Security: remote-config denylist (all 5 ALERT_* keys, KV & JSON),
#        curl -K - stdin (never argv), --max-redirs 0 with auth file, never -k
#      - Live loopback HTTP webhook receiver (json, discord, slack, ntfy headers,
#        auth header delivery, and ALERT_COOLDOWN per-(instance, event) rate-limiting)
#      - CLI diagnostics: --status [--json] redaction & --doctor hygiene/perms checks

# shellcheck source=lib.sh
# shellcheck disable=SC2034 # globals below are consumed by functions loaded via load_functions
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

load_functions \
  reset_config_defaults \
  apply_legacy_config_aliases \
  _url_is_safe_arg \
  _redact_url_credentials \
  _redact_url_list \
  _split_url_list \
  _instance_playlist_urls \
  _instance_playlist_active \
  _valid_hhmm \
  _hhmm_to_min \
  _is_in_display_off_window \
  _sanitize_uint_var \
  _normalize_tristate_var \
  normalize_config_values \
  _curl_cfg_escape \
  _parse_remote_config \
  _apply_remote_parsed_file \
  _remote_config_cache_dir \
  _state_get \
  write_runtime_state \
  _warn_runtime_state_once \
  instance_runtime_verdict \
  _find_watchdog_pid \
  _cli_cmd_file_path \
  _queue_runtime_command \
  _cli_navigate_instance \
  _mqtt_host_allowed \
  _mqtt_navigate_instance \
  _mqtt_check_nav_returns \
  _drain_mqtt_commands \
  _drain_cli_commands \
  _rotate_playlist_instance \
  restart_instance \
  merge_chromium_features \
  build_chrome_flags \
  _validate_alert_webhook_url \
  _detect_alert_webhook_format \
  _send_alert_webhook \
  _tui_preview_value \
  _tui_main_menu

TMPDIR_V618=$(mktemp -d -t kiosk-v618-tests-XXXXXX)
MOCKBIN="$TMPDIR_V618/bin"
mkdir -p "$MOCKBIN"

REAL_CURL=$(command -v curl || true)
LIVE_CURL_BIN="$TMPDIR_V618/live-curl-bin"
mkdir -p "$LIVE_CURL_BIN"
if [ -n "$REAL_CURL" ]; then
  cat > "$LIVE_CURL_BIN/curl" <<EOF
#!/usr/bin/env bash
exec $(printf '%q' "$REAL_CURL") "\$@"
EOF
  chmod +x "$LIVE_CURL_BIN/curl"
fi

SIG_CATCHER_PID=""
WEBHOOK_SRV_PID=""

cleanup_v618_tests() {
  local p
  for p in "${SIG_CATCHER_PID:-}" "${WEBHOOK_SRV_PID:-}"; do
    if [ -n "$p" ]; then
      kill "$p" 2>/dev/null || true
      wait "$p" 2>/dev/null || true
    fi
  done
  rm -rf "$TMPDIR_V618"
  _summary
}
trap cleanup_v618_tests EXIT

# Offline PATH shims so subprocesses (--doctor, --status, etc.) never touch external networks.
printf '#!/usr/bin/env bash\nexit 7\n' > "$MOCKBIN/curl"
printf '#!/usr/bin/env bash\nexit 1\n' > "$MOCKBIN/ffprobe"
chmod +x "$MOCKBIN/curl" "$MOCKBIN/ffprobe"
export PATH="$MOCKBIN:$PATH"

DEFAULT_BASE_URL="https://example.invalid"
DEFAULT_URL="http://frigate.local:5000/#birdseye"
LOG_DEFAULT="$TMPDIR_V618/kiosk.log"
SCRIPT_VERSION="6.18.0"
CONFIG_FILE="$TMPDIR_V618/local.conf"
STATE_WRITE_WARNED=""
PROFILE_PERSIST_ROOT="$TMPDIR_V618/runtime"
CLI_CMD_FILE=""
MQTT_CMD_FILE=""
GUI_USER="$(id -un)"

declare -A ALERT_LAST_SENT=()
LOGGED=()
log() { LOGGED+=("$*"); }
debug() { :; }
log_instance() { local id=$1; shift; LOGGED+=("[$id] $*"); }
debug_instance() { :; }
as_gui() { "$@"; }
chromium_distro_features() { printf '\n'; }
ensure_frigate_extension() { return 1; }
process_alive() { return 0; }
instance_placement_ok() { return 0; }

file_mode_octal() {
  python3 -c 'import os, sys; print(f"{os.stat(sys.argv[1]).st_mode & 0o777:04o}")' "$1"
}

is_png_file() {
  python3 -c 'import sys; d = open(sys.argv[1], "rb").read(8); sys.exit(0 if d == b"\x89PNG\r\n\x1a\n" else 1)' "$1"
}

run_kiosk_path() {
  local extra_bin=$1; shift
  local saved_path="$PATH"
  export PATH="${extra_bin}:${saved_path}"
  run_kiosk "$@"
  export PATH="$saved_path"
}

# Start a race-free Python SIGUSR1 catcher that acts as a live dummy watchdog PID.
SIG_CATCHER_PY="$TMPDIR_V618/sig_catcher.py"
cat > "$SIG_CATCHER_PY" <<'PY'
import os, signal, sys, time

log_path, ready_path = sys.argv[1], sys.argv[2]

def on_usr1(_signum, _frame):
    with open(log_path, "a", encoding="utf-8") as fh:
        fh.write("USR1\n")
        fh.flush()

def on_term(_signum, _frame):
    sys.exit(0)

signal.signal(signal.SIGUSR1, on_usr1)
signal.signal(signal.SIGTERM, on_term)
with open(ready_path + ".tmp", "w", encoding="utf-8") as fh:
    fh.write(f"{os.getpid()}\n")
os.replace(ready_path + ".tmp", ready_path)

while True:
    time.sleep(0.05)
PY

SIG_LOG="$TMPDIR_V618/sigusr1.log"
SIG_READY="$TMPDIR_V618/sigusr1.ready"
: > "$SIG_LOG"
python3 "$SIG_CATCHER_PY" "$SIG_LOG" "$SIG_READY" &
SIG_CATCHER_PID=$!
sig_init_w=0
while [ ! -s "$SIG_READY" ] && [ "$sig_init_w" -lt 100 ]; do
  sleep 0.02
  sig_init_w=$((sig_init_w + 1))
done
[ -s "$SIG_READY" ] || _fail "SIGUSR1 catcher failed to start"

wait_for_sig_count() {
  local expected=$1 tries=0 cur=0
  while [ "$tries" -lt 100 ]; do
    cur=$(wc -l < "$SIG_LOG" | tr -d '[:space:]')
    [ "$cur" -ge "$expected" ] && return 0
    sleep 0.02
    tries=$((tries + 1))
  done
  return 1
}

# ======================================================================
# 1. Direct CLI Remote Control (--display, --next, --navigate, --screenshot)
# ======================================================================

test_case "write_runtime_state & _find_watchdog_pid: emits STATE_PID and validates live daemon PID"
STATE_FILE="$TMPDIR_V618/write-state.state"
INSTANCES=( 1 )
declare -A INSTANCE_MODE=( [1]="chrome" )
declare -A INSTANCE_URL=( [1]="https://dash.local/" )
declare -A INSTANCE_ACTIVE_URL=( [1]="https://dash.local/" )
declare -A INSTANCE_OUTPUT=( [1]="HDMI-A-1" )
declare -A INSTANCE_PLAYLIST_IDX=( [1]=0 )
declare -A INSTANCE_PLAYLIST_LEN=( [1]=1 )
declare -A INSTANCE_WINDOW_ABSENT=( [1]="no" )
declare -A INSTANCE_FAIL_COUNT=( [1]=0 )
declare -A INSTANCE_STALL_COUNT=( [1]=0 )
declare -A INSTANCE_RSS_MB=( [1]=150 )
declare -A INSTANCE_DISPLAY_OFF=( [1]="no" )
declare -A INSTANCE_PAUSED=( [1]="no" )
declare -A INSTANCE_BACKOFF_UNTIL=( [1]=0 )
declare -A INSTANCE_ON_WAITING_PAGE=( [1]="no" )
declare -A INSTANCE_PID=( [1]="$SIG_CATCHER_PID" )

write_runtime_state
assert_eq "$$" "$(_state_get "STATE_PID" "$STATE_FILE")"

# _find_watchdog_pid rejects self PID ($$) to avoid signaling itself.
assert_fails "_find_watchdog_pid rejects self PID" _find_watchdog_pid

# _find_watchdog_pid returns a live daemon PID recorded in STATE_FILE.
LIVE_STATE="$TMPDIR_V618/live-daemon.state"
cat > "$LIVE_STATE" <<EOF
STATE_TIME=$(date +%s)
STATE_PID=${SIG_CATCHER_PID}
STATE_VERSION=6.18.0
STATE_IDS=1
STATE_1_MODE=chrome
STATE_1_TARGET=HDMI-A-1
EOF
STATE_FILE="$LIVE_STATE"
found_pid=$(_find_watchdog_pid)
assert_eq "$SIG_CATCHER_PID" "$found_pid"

# Dead PID, missing file, non-numeric PID, and symlinked STATE_FILE are rejected.
DEAD_STATE="$TMPDIR_V618/dead-daemon.state"
printf 'STATE_PID=99999999\n' > "$DEAD_STATE"
STATE_FILE="$DEAD_STATE"
assert_fails "_find_watchdog_pid rejects dead PID" _find_watchdog_pid

printf 'STATE_PID=notanumber\n' > "$DEAD_STATE"
assert_fails "_find_watchdog_pid rejects non-numeric PID" _find_watchdog_pid

ln -sf "$LIVE_STATE" "$TMPDIR_V618/symlink.state"
STATE_FILE="$TMPDIR_V618/symlink.state"
assert_fails "_find_watchdog_pid rejects symlinked STATE_FILE" _find_watchdog_pid

STATE_FILE="$TMPDIR_V618/nonexistent.state"
assert_fails "_find_watchdog_pid fails when STATE_FILE missing" _find_watchdog_pid

# Shared CLI config pointing at our live dummy daemon + isolated runtime dir.
CLI_RT="$TMPDIR_V618/cli-runtime"
CLI_CMD_PATH="$CLI_RT/kiosk-monitor-cli.cmd"
CLI_CONF_LIVE="$TMPDIR_V618/cli-live.conf"
cat > "$CLI_CONF_LIVE" <<EOF
MODE="chrome"
URL="https://frigate.local/#birdseye"
URL_LIST="https://frigate.local/#birdseye|https://grafana.local/d/noc"
URL_ROTATE_INTERVAL=60
OUTPUT="HDMI-A-1"
MODE2="chrome"
URL2="https://grafana.local/d/ops"
OUTPUT2="HDMI-A-2"
GUI_USER="${GUI_USER}"
STATE_FILE="${LIVE_STATE}"
PROFILE_ROOT="${CLI_RT}"
EOF
chmod 0600 "$CLI_CONF_LIVE"

CLI_CONF_STOPPED="$TMPDIR_V618/cli-stopped.conf"
cat > "$CLI_CONF_STOPPED" <<EOF
MODE="chrome"
URL="https://frigate.local/#birdseye"
OUTPUT="HDMI-A-1"
GUI_USER="${GUI_USER}"
STATE_FILE="${TMPDIR_V618}/missing-daemon.state"
PROFILE_ROOT="${CLI_RT}"
EOF
chmod 0600 "$CLI_CONF_STOPPED"

test_case "--display on|off: queues 0600 kiosk-monitor-cli.cmd + delivers SIGUSR1; rejects invalid verbs (exit 2)"
rm -f "$CLI_CMD_PATH" "${CLI_CMD_PATH}.lock"
: > "$SIG_LOG"

run_kiosk --config "$CLI_CONF_LIVE" --display off
assert_eq "0" "$LAST_RC"
assert_match "Queued display_off for watchdog PID ${SIG_CATCHER_PID}" "$LAST_STDOUT"
assert_eq "0600" "$(file_mode_octal "$CLI_CMD_PATH")"
assert_eq "display_off" "$(cat "$CLI_CMD_PATH")"
assert_succeeds "SIGUSR1 #1 delivered for --display off" wait_for_sig_count 1

run_kiosk --config "$CLI_CONF_LIVE" --display on
assert_eq "0" "$LAST_RC"
assert_match "Queued display_on for watchdog PID ${SIG_CATCHER_PID}" "$LAST_STDOUT"
assert_eq "0600" "$(file_mode_octal "$CLI_CMD_PATH")"
assert_eq $'display_off\ndisplay_on' "$(cat "$CLI_CMD_PATH")"
assert_succeeds "SIGUSR1 #2 delivered for --display on" wait_for_sig_count 2

# Invalid verbs and wrong argument counts must exit 2 without touching the queue.
run_kiosk --config "$CLI_CONF_LIVE" --display
assert_eq "2" "$LAST_RC"
assert_match "requires exactly one argument" "$LAST_STDERR"

run_kiosk --config "$CLI_CONF_LIVE" --display toggle
assert_eq "2" "$LAST_RC"
assert_match 'expects strictly "on" or "off"' "$LAST_STDERR"

run_kiosk --config "$CLI_CONF_LIVE" --display ON
assert_eq "2" "$LAST_RC"

run_kiosk --config "$CLI_CONF_LIVE" --display on extra
assert_eq "2" "$LAST_RC"

# Queue symlink protection: refuses to write to symlinked command queue.
SYM_RT="$TMPDIR_V618/sym-rt"
mkdir -p "$SYM_RT"
SYM_SENTINEL="$TMPDIR_V618/sym-target.txt"
printf 'keep-untouched\n' > "$SYM_SENTINEL"
ln -sf "$SYM_SENTINEL" "$SYM_RT/kiosk-monitor-cli.cmd"
CLI_CONF_SYM="$TMPDIR_V618/cli-sym.conf"
cat > "$CLI_CONF_SYM" <<EOF
MODE="chrome"
URL="https://dash.local/"
GUI_USER="${GUI_USER}"
STATE_FILE="${LIVE_STATE}"
PROFILE_ROOT="${SYM_RT}"
EOF
run_kiosk --config "$CLI_CONF_SYM" --display off
assert_ne "0" "$LAST_RC"
assert_match "refusing to write to symlinked command queue" "$LAST_STDERR"
assert_eq "keep-untouched" "$(cat "$SYM_SENTINEL")"

test_case "--display on|off fallback when watchdog is stopped: mocked Wayland wlopm and X11 xset"
WL_BIN="$TMPDIR_V618/wl-bin"
mkdir -p "$WL_BIN"
WL_CALLS_LOG="$TMPDIR_V618/wlopm.log"
: > "$WL_CALLS_LOG"

cat > "$WL_BIN/wlr-randr" <<'SHIM'
#!/usr/bin/env bash
cat <<'JSON'
[
  {"name": "HDMI-A-1", "enabled": true, "position": {"x": 0, "y": 0}, "modes": [{"width": 1920, "height": 1080, "current": true}], "scale": 1.0, "transform": "normal"},
  {"name": "HDMI-A-2", "enabled": true, "position": {"x": 1920, "y": 0}, "modes": [{"width": 1280, "height": 720, "current": true}], "scale": 1.0, "transform": "normal"}
]
JSON
SHIM
cat > "$WL_BIN/wlopm" <<SHIM
#!/usr/bin/env bash
printf '%s\n' "\$*" >> $(printf '%q' "$WL_CALLS_LOG")
exit 0
SHIM
chmod +x "$WL_BIN/wlr-randr" "$WL_BIN/wlopm"

CLI_CONF_WL_STOP="$TMPDIR_V618/cli-wl-stop.conf"
cat > "$CLI_CONF_WL_STOP" <<EOF
MODE="chrome"
URL="https://dash.local/"
OUTPUT="HDMI-A-1"
MODE2="chrome"
URL2="https://ops.local/"
OUTPUT2="HDMI-A-2"
GUI_USER="${GUI_USER}"
SESSION_TYPE="wayland"
STATE_FILE="${TMPDIR_V618}/no-daemon.state"
PROFILE_ROOT="${CLI_RT}"
EOF

run_kiosk_path "$WL_BIN" --config "$CLI_CONF_WL_STOP" --display off
assert_eq "0" "$LAST_RC"
assert_match "Display turned off" "$LAST_STDOUT"
assert_eq $'--off HDMI-A-1\n--off HDMI-A-2' "$(cat "$WL_CALLS_LOG")"

: > "$WL_CALLS_LOG"
run_kiosk_path "$WL_BIN" --config "$CLI_CONF_WL_STOP" --display on
assert_eq "0" "$LAST_RC"
assert_match "Display turned on" "$LAST_STDOUT"
assert_eq $'--on HDMI-A-1\n--on HDMI-A-2' "$(cat "$WL_CALLS_LOG")"

# X11 fallback calls xset dpms force off/on.
X11_BIN="$TMPDIR_V618/x11-bin"
mkdir -p "$X11_BIN"
XSET_CALLS_LOG="$TMPDIR_V618/xset.log"
: > "$XSET_CALLS_LOG"

cat > "$X11_BIN/xrandr" <<'SHIM'
#!/usr/bin/env bash
cat <<'OUT'
Screen 0: minimum 320 x 200, current 3200 x 1080, maximum 8192 x 8192
HDMI-1 connected primary 1920x1080+0+0 (normal left inverted right) 527mm x 296mm
HDMI-2 connected 1280x720+1920+0 (normal left inverted right) 527mm x 296mm
OUT
SHIM
cat > "$X11_BIN/xset" <<SHIM
#!/usr/bin/env bash
printf '%s\n' "\$*" >> $(printf '%q' "$XSET_CALLS_LOG")
exit 0
SHIM
chmod +x "$X11_BIN/xrandr" "$X11_BIN/xset"

CLI_CONF_X11_STOP="$TMPDIR_V618/cli-x11-stop.conf"
cat > "$CLI_CONF_X11_STOP" <<EOF
MODE="chrome"
URL="https://dash.local/"
GUI_USER="${GUI_USER}"
SESSION_TYPE="x11"
DISPLAY=":0"
STATE_FILE="${TMPDIR_V618}/no-daemon.state"
PROFILE_ROOT="${CLI_RT}"
EOF

run_kiosk_path "$X11_BIN" --config "$CLI_CONF_X11_STOP" --display off
assert_eq "0" "$LAST_RC"
assert_match "Display turned off \(X11 DPMS\)" "$LAST_STDOUT"
assert_eq "-display :0 dpms force off" "$(cat "$XSET_CALLS_LOG")"

: > "$XSET_CALLS_LOG"
run_kiosk_path "$X11_BIN" --config "$CLI_CONF_X11_STOP" --display on
assert_eq "0" "$LAST_RC"
assert_match "Display turned on \(X11 DPMS\)" "$LAST_STDOUT"
assert_eq "-display :0 dpms force on" "$(cat "$XSET_CALLS_LOG")"

test_case "--next [1|2|all]: queues next + SIGUSR1, fails when stopped, rejects invalid target"
rm -f "$CLI_CMD_PATH" "${CLI_CMD_PATH}.lock"
: > "$SIG_LOG"

run_kiosk --config "$CLI_CONF_LIVE" --next
assert_eq "0" "$LAST_RC"
assert_match "next 1.*PID ${SIG_CATCHER_PID}" "$LAST_STDOUT"
assert_eq "0600" "$(file_mode_octal "$CLI_CMD_PATH")"
assert_succeeds "SIGUSR1 #1 delivered for --next" wait_for_sig_count 1

run_kiosk --config "$CLI_CONF_LIVE" --next 2
assert_eq "0" "$LAST_RC"
assert_match "next 2.*PID ${SIG_CATCHER_PID}" "$LAST_STDOUT"
assert_succeeds "SIGUSR1 #2 delivered for --next 2" wait_for_sig_count 2

run_kiosk --config "$CLI_CONF_LIVE" --next all
assert_eq "0" "$LAST_RC"
assert_match "next all.*PID ${SIG_CATCHER_PID}" "$LAST_STDOUT"
assert_succeeds "SIGUSR1 #3 delivered for --next all" wait_for_sig_count 3

assert_eq $'next 1\nnext 2\nnext all' "$(cat "$CLI_CMD_PATH")"

# Fails cleanly when watchdog is stopped.
run_kiosk --config "$CLI_CONF_STOPPED" --next
assert_eq "1" "$LAST_RC"
assert_match "watchdog is not running" "$LAST_STDERR"

# Invalid target and extra arguments exit 2.
run_kiosk --config "$CLI_CONF_LIVE" --next 3
assert_eq "2" "$LAST_RC"
assert_match "must be 1, 2, or all" "$LAST_STDERR"

run_kiosk --config "$CLI_CONF_LIVE" --next foo
assert_eq "2" "$LAST_RC"

run_kiosk --config "$CLI_CONF_LIVE" --next 1 2
assert_eq "2" "$LAST_RC"

test_case "--navigate: queues URL + duration + SIGUSR1; rejects unsafe schemes, leading '-', bad duration, stopped daemon"
rm -f "$CLI_CMD_PATH" "${CLI_CMD_PATH}.lock"
: > "$SIG_LOG"

run_kiosk --config "$CLI_CONF_LIVE" --navigate "https://frigate.local/cameras/front"
assert_eq "0" "$LAST_RC"
assert_match "Queued navigate for instance 1 -> https://frigate\\.local/cameras/front" "$LAST_STDOUT"
assert_eq "0600" "$(file_mode_octal "$CLI_CMD_PATH")"
assert_succeeds "SIGUSR1 #1 delivered for --navigate URL" wait_for_sig_count 1

run_kiosk --config "$CLI_CONF_LIVE" --navigate 2 "https://grafana.local/d/noc" --duration 45
assert_eq "0" "$LAST_RC"
assert_match "instance 2 -> https://grafana\\.local/d/noc \\(duration 45s" "$LAST_STDOUT"
assert_succeeds "SIGUSR1 #2 delivered for --navigate 2 URL --duration 45" wait_for_sig_count 2

# Credentials and query tokens are redacted in CLI stdout while preserved in 0600 queue.
run_kiosk --config "$CLI_CONF_LIVE" --navigate "HTTPS://camuser:camSecret88@frigate.local/clip?token=tokSecret77" --duration=30
assert_eq "0" "$LAST_RC"
assert_no_match 'camSecret88' "$LAST_STDOUT"
assert_no_match 'tokSecret77' "$LAST_STDOUT"
assert_match 'https://\*\*\*@frigate\.local/clip\?token=\*\*\*' "$LAST_STDOUT"
assert_succeeds "SIGUSR1 #3 delivered for credentialed --navigate" wait_for_sig_count 3

expected_nav_queue=$(cat <<'EOF'
navigate 1 0 https://frigate.local/cameras/front
navigate 2 45 https://grafana.local/d/noc
navigate 1 30 https://camuser:camSecret88@frigate.local/clip?token=tokSecret77
EOF
)
assert_eq "$expected_nav_queue" "$(cat "$CLI_CMD_PATH")"

# Fails cleanly when daemon is stopped.
run_kiosk --config "$CLI_CONF_STOPPED" --navigate "https://frigate.local/cameras/front"
assert_eq "1" "$LAST_RC"
assert_match "watchdog is not running" "$LAST_STDERR"

# Reject unsafe URLs and bad options (all exit 2, queue untouched).
rm -f "$CLI_CMD_PATH"
for bad_url in \
  "file:///etc/passwd" \
  "javascript:alert(1)" \
  "chrome://settings" \
  "data:text/html,<h1>x</h1>" \
  "https:///no-host" \
  "rtsp://cam.local:8554/stream"; do
  run_kiosk --config "$CLI_CONF_LIVE" --navigate "$bad_url"
  assert_eq "2" "$LAST_RC"
done

# Leading '-' rejected both as bare arg and after '--'.
run_kiosk --config "$CLI_CONF_LIVE" --navigate "-https://evil.local/"
assert_eq "2" "$LAST_RC"
run_kiosk --config "$CLI_CONF_LIVE" --navigate -- "-https://evil.local/"
assert_eq "2" "$LAST_RC"

# Invalid --duration values & bad instance targets rejected (exit 2).
run_kiosk --config "$CLI_CONF_LIVE" --navigate "https://a.local/" --duration -5
assert_eq "2" "$LAST_RC"
run_kiosk --config "$CLI_CONF_LIVE" --navigate "https://a.local/" --duration abc
assert_eq "2" "$LAST_RC"
run_kiosk --config "$CLI_CONF_LIVE" --navigate "https://a.local/" --duration 86401
assert_eq "2" "$LAST_RC"
run_kiosk --config "$CLI_CONF_LIVE" --navigate "https://a.local/" --duration
assert_eq "2" "$LAST_RC"
run_kiosk --config "$CLI_CONF_LIVE" --navigate 3 "https://a.local/"
assert_eq "2" "$LAST_RC"
run_kiosk --config "$CLI_CONF_LIVE" --navigate
assert_eq "2" "$LAST_RC"
assert_fails "no commands queued by rejected --navigate calls" test -s "$CLI_CMD_PATH"

test_case "_drain_cli_commands vs _drain_mqtt_commands: CLI executes with MQTT disabled/blocked while MQTT enforces MQTT_ALLOW_COMMANDS=false"
reset_config_defaults
MQTT_HOST=""
MQTT_ALLOW_COMMANDS="false"
MQTT_ALLOW_NAVIGATE="false"
MQTT_NAVIGATE_ALLOWED_HOSTS="only-mqtt.local"
CLI_CMD_FILE="$TMPDIR_V618/drain-cli.cmd"
MQTT_CMD_FILE="$TMPDIR_V618/drain-mqtt.cmd"
DISPLAY_OFF_AT=""
DISPLAY_ON_AT=""
_DISPLAY_MANUAL_STATE=""
_DISPLAY_SCHED_PREV=""

INSTANCES=( 1 2 )
declare -A INSTANCE_MODE=( [1]="chrome" [2]="vlc" )
declare -A INSTANCE_URL=( [1]="https://frigate.local/#birdseye" [2]="rtsp://cam.local:8554/1" )
declare -A INSTANCE_URL_LIST=( [1]="https://frigate.local/#birdseye|https://grafana.local/d/noc" [2]="" )
declare -A INSTANCE_ACTIVE_URL=( [1]="https://frigate.local/#birdseye" [2]="rtsp://cam.local:8554/1" )
declare -A INSTANCE_PLAYLIST_IDX=( [1]=0 [2]=0 )
declare -A INSTANCE_PLAYLIST_LEN=( [1]=2 [2]=1 )
declare -A INSTANCE_ROTATE_INTERVAL=( [1]=60 [2]=0 )
declare -A INSTANCE_NEXT_ROTATE=( [1]=0 [2]=0 )
declare -A INSTANCE_PROFILE_DIR=( [1]="$TMPDIR_V618/prof1" [2]="$TMPDIR_V618/prof2" )
declare -A INSTANCE_OUTPUT=( [1]="HDMI-A-1" [2]="HDMI-A-2" )
declare -A INSTANCE_DISPLAY_OFF=( [1]="no" [2]="no" )
declare -A INSTANCE_OUTPUT_MISS=( [1]=0 [2]=0 )
declare -A INSTANCE_STALL_COUNT=( [1]=2 [2]=1 )
declare -A INSTANCE_FAIL_COUNT=( [1]=0 [2]=0 )
declare -A INSTANCE_NO_WINDOW_COUNT=( [1]=0 [2]=0 )
declare -A INSTANCE_LAST_HASH=( [1]="h1" [2]="h2" )
declare -A INSTANCE_FIRST_FRAME_SEEN=( [1]="yes" [2]="yes" )
declare -A INSTANCE_ON_WAITING_PAGE=( [1]="no" [2]="no" )
declare -A INSTANCE_NAV_RETURN_AT=( [1]=0 [2]=0 )
declare -A INSTANCE_NAV_RETURN_URL=( [1]="" [2]="" )
declare -A INSTANCE_HEALTHY_SINCE=( [1]=100 [2]=100 )
declare -A INSTANCE_BACKOFF_UNTIL=( [1]=0 [2]=0 )
declare -A INSTANCE_PID=( [1]="$SIG_CATCHER_PID" [2]="$SIG_CATCHER_PID" )
declare -A INSTANCE_CLASS=( [1]="kiosk-chrome-1" [2]="kiosk-vlc-2" )
declare -A _INSTANCE_CLI_CDP=()

POWER_CALLS=()
_set_display_power() { POWER_CALLS+=("$1:$2"); return 0; }
STOPPED_IDS=()
LAUNCHED_IDS=()
stop_instance() { STOPPED_IDS+=("$1"); }
launch_instance() { LAUNCHED_IDS+=("$1"); return 0; }
refresh_outputs() { return 0; }
health_check_instance() { return 0; }
CDP_CALLS=()
CDP_RC=0
_chrome_cdp_navigate() { CDP_CALLS+=("$1|$2"); return "$CDP_RC"; }

cat > "$CLI_CMD_FILE" <<'EOF'
display_off
display_on
next 1
navigate 1 45 https://other-host.local/doorbell
EOF
_drain_cli_commands
assert_eq "4" "$_CLI_DRAINED_COUNT"
assert_eq "on" "$_DISPLAY_MANUAL_STATE"
assert_eq "1:off 2:off 1:on 2:on" "${POWER_CALLS[*]}"
assert_eq "1" "${INSTANCE_PLAYLIST_IDX[1]}"
assert_eq "https://other-host.local/doorbell" "${INSTANCE_ACTIVE_URL[1]}"
assert_eq "https://grafana.local/d/noc" "${INSTANCE_NAV_RETURN_URL[1]}"
assert_ne "0" "${INSTANCE_NAV_RETURN_AT[1]}"
assert_eq "$TMPDIR_V618/prof1|https://grafana.local/d/noc" "${CDP_CALLS[0]}"
assert_eq "$TMPDIR_V618/prof1|https://other-host.local/doorbell" "${CDP_CALLS[1]}"

# Meanwhile kiosk-monitor-mqtt.cmd still strictly enforces MQTT_ALLOW_COMMANDS=false.
POWER_CALLS=()
CDP_CALLS=()
cat > "$MQTT_CMD_FILE" <<'EOF'
display_off
navigate 1 0 https://only-mqtt.local/blocked
EOF
_drain_mqtt_commands
assert_eq "0" "$_MQTT_DRAINED_COUNT"
assert_eq "0" "${#POWER_CALLS[@]}"
assert_eq "0" "${#CDP_CALLS[@]}"
assert_fails "blocked MQTT command queue was discarded" test -e "$MQTT_CMD_FILE"
assert_eq "https://other-host.local/doorbell" "${INSTANCE_ACTIVE_URL[1]}"

test_case "_cli_navigate_instance: defense-in-depth rejections & on-demand loopback CDP relaunch (_INSTANCE_CLI_CDP)"
# Rejects unsafe schemes and non-Chrome instance directly at watchdog drain layer.
CDP_RC=0
assert_fails "rejects file://" _cli_navigate_instance 1 0 "file:///etc/passwd" 1000
assert_fails "rejects javascript:" _cli_navigate_instance 1 0 "javascript:alert(1)" 1000
assert_fails "rejects chrome://" _cli_navigate_instance 1 0 "chrome://settings" 1000
assert_fails "rejects data:" _cli_navigate_instance 1 0 "data:text/html,x" 1000
assert_fails "rejects leading '-'" _cli_navigate_instance 1 0 "-https://evil.local" 1000
assert_fails "rejects VLC instance" _cli_navigate_instance 2 0 "https://dash.local/" 1000

# On-demand loopback CDP relaunch when a single-URL Chrome instance has no DevToolsActivePort yet.
mkdir -p "$TMPDIR_V618/prof1-nocdp"
INSTANCE_PROFILE_DIR[1]="$TMPDIR_V618/prof1-nocdp"
INSTANCE_URL_LIST[1]=""
INSTANCE_PLAYLIST_LEN[1]=1
INSTANCE_ROTATE_INTERVAL[1]=0
INSTANCE_ACTIVE_URL[1]="https://initial.local/"
INSTANCE_NAV_RETURN_URL[1]=""
INSTANCE_NAV_RETURN_AT[1]=0
_INSTANCE_CLI_CDP=()
STOPPED_IDS=()
LAUNCHED_IDS=()
CDP_RC=1

assert_succeeds "single-URL CLI navigate enables _INSTANCE_CLI_CDP and relaunches" \
  _cli_navigate_instance 1 60 "https://popup.local/cam" 3000
assert_eq "yes" "${_INSTANCE_CLI_CDP[1]}"
assert_eq "1" "${STOPPED_IDS[*]}"
assert_eq "1" "${LAUNCHED_IDS[*]}"
assert_eq "https://popup.local/cam" "${INSTANCE_ACTIVE_URL[1]}"
assert_eq "https://initial.local/" "${INSTANCE_NAV_RETURN_URL[1]}"
assert_eq "3060" "${INSTANCE_NAV_RETURN_AT[1]}"

# Verify build_chrome_flags enables loopback-only CDP without --remote-allow-origins=* when _INSTANCE_CLI_CDP[1]=yes.
DEVTOOLS_REMOTE_PORT=""
MQTT_HOST=""
CHROME_FLAGS=()
build_chrome_flags 1 CHROME_FLAGS "$TMPDIR_V618/prof1-nocdp" 0 0 1920 1080
flags_str="${CHROME_FLAGS[*]}"
assert_match '--remote-debugging-port=0' "$flags_str"
assert_match '--remote-debugging-address=127\.0\.0\.1' "$flags_str"
assert_no_match '--remote-allow-origins=\*' "$flags_str"

test_case "--screenshot: Wayland grim & X11 import/maim atomic 0600 PNG capture and symlink refusal"
GRIM_LOG="$TMPDIR_V618/grim.log"
: > "$GRIM_LOG"
cat > "$WL_BIN/grim" <<SHIM
#!/usr/bin/env bash
printf '%s\n' "\$*" >> $(printf '%q' "$GRIM_LOG")
printf '\211PNG\r\n\032\nMOCK-GRIM-%s\n' "\$*"
SHIM
chmod +x "$WL_BIN/grim"

SHOT_DIR="$TMPDIR_V618/shots"
mkdir -p "$SHOT_DIR"
OUT_WL1="$SHOT_DIR/wl-1.png"
OUT_WL2="$SHOT_DIR/wl-2.png"

run_kiosk_path "$WL_BIN" --config "$CLI_CONF_WL_STOP" --screenshot -o "$OUT_WL1"
assert_eq "0" "$LAST_RC"
assert_eq "$OUT_WL1" "$LAST_STDOUT"
assert_eq "0600" "$(file_mode_octal "$OUT_WL1")"
assert_succeeds "Wayland screenshot 1 has PNG magic header" is_png_file "$OUT_WL1"
assert_eq "-o HDMI-A-1 -t png -" "$(cat "$GRIM_LOG")"

: > "$GRIM_LOG"
run_kiosk_path "$WL_BIN" --config "$CLI_CONF_WL_STOP" --screenshot 2 --output="$OUT_WL2"
assert_eq "0" "$LAST_RC"
assert_eq "$OUT_WL2" "$LAST_STDOUT"
assert_eq "0600" "$(file_mode_octal "$OUT_WL2")"
assert_succeeds "Wayland screenshot 2 has PNG magic header" is_png_file "$OUT_WL2"
assert_eq "-o HDMI-A-2 -t png -" "$(cat "$GRIM_LOG")"

# No leftover temp files in screenshot directory.
leftover_tmp=$(find "$SHOT_DIR" -name '.kiosk-monitor-screen.*' | wc -l | tr -d '[:space:]')
assert_eq "0" "$leftover_tmp"

# X11 screenshot via mocked import.
X11_IMPORT_BIN="$TMPDIR_V618/x11-import-bin"
mkdir -p "$X11_IMPORT_BIN"
cp "$X11_BIN/xrandr" "$X11_IMPORT_BIN/xrandr"
IMPORT_LOG="$TMPDIR_V618/import.log"
: > "$IMPORT_LOG"
cat > "$X11_IMPORT_BIN/import" <<SHIM
#!/usr/bin/env bash
printf '%s\n' "\$*" >> $(printf '%q' "$IMPORT_LOG")
printf '\211PNG\r\n\032\nMOCK-IMPORT\n'
SHIM
chmod +x "$X11_IMPORT_BIN/import"

CLI_CONF_X11_DUAL="$TMPDIR_V618/cli-x11-dual.conf"
cat > "$CLI_CONF_X11_DUAL" <<EOF
MODE="chrome"
URL="https://dash.local/"
OUTPUT="HDMI-1"
MODE2="chrome"
URL2="https://ops.local/"
OUTPUT2="HDMI-2"
GUI_USER="${GUI_USER}"
SESSION_TYPE="x11"
DISPLAY=":0"
STATE_FILE="${TMPDIR_V618}/no-daemon.state"
PROFILE_ROOT="${CLI_RT}"
EOF

OUT_X11_IMPORT="$SHOT_DIR/x11-import-2.png"
run_kiosk_path "$X11_IMPORT_BIN" --config "$CLI_CONF_X11_DUAL" --screenshot 2 -o "$OUT_X11_IMPORT"
assert_eq "0" "$LAST_RC"
assert_eq "$OUT_X11_IMPORT" "$LAST_STDOUT"
assert_eq "0600" "$(file_mode_octal "$OUT_X11_IMPORT")"
assert_succeeds "X11 import screenshot has PNG magic header" is_png_file "$OUT_X11_IMPORT"
assert_eq "-silent -window root -crop 1280x720+1920+0 -display :0 png:-" "$(cat "$IMPORT_LOG")"

# X11 screenshot fallback to mocked maim when import fails/unavailable.
X11_MAIM_BIN="$TMPDIR_V618/x11-maim-bin"
mkdir -p "$X11_MAIM_BIN"
cp "$X11_BIN/xrandr" "$X11_MAIM_BIN/xrandr"
printf '#!/usr/bin/env bash\nexit 1\n' > "$X11_MAIM_BIN/import"
MAIM_LOG="$TMPDIR_V618/maim.log"
: > "$MAIM_LOG"
cat > "$X11_MAIM_BIN/maim" <<SHIM
#!/usr/bin/env bash
printf '%s\n' "\$*" >> $(printf '%q' "$MAIM_LOG")
printf '\211PNG\r\n\032\nMOCK-MAIM\n'
SHIM
chmod +x "$X11_MAIM_BIN/import" "$X11_MAIM_BIN/maim"

OUT_X11_MAIM="$SHOT_DIR/x11-maim-1.png"
run_kiosk_path "$X11_MAIM_BIN" --config "$CLI_CONF_X11_DUAL" --screenshot 1 -o "$OUT_X11_MAIM"
assert_eq "0" "$LAST_RC"
assert_eq "$OUT_X11_MAIM" "$LAST_STDOUT"
assert_eq "0600" "$(file_mode_octal "$OUT_X11_MAIM")"
assert_succeeds "X11 maim screenshot has PNG magic header" is_png_file "$OUT_X11_MAIM"
assert_eq "-g 1920x1080+0+0 -f png" "$(cat "$MAIM_LOG")"

# Symlink refusal: never overwrite a symlink target.
SHOT_REAL="$SHOT_DIR/protected-target.png"
SHOT_LINK="$SHOT_DIR/link-shot.png"
printf 'DO-NOT-OVERWRITE\n' > "$SHOT_REAL"
ln -sf "$SHOT_REAL" "$SHOT_LINK"
run_kiosk_path "$WL_BIN" --config "$CLI_CONF_WL_STOP" --screenshot 1 -o "$SHOT_LINK"
assert_eq "1" "$LAST_RC"
assert_match "refusing to overwrite symlinked output path" "$LAST_STDERR"
assert_succeeds "symlink remains intact" test -L "$SHOT_LINK"
assert_eq "DO-NOT-OVERWRITE" "$(cat "$SHOT_REAL")"

# Directory path & invalid args rejected cleanly.
run_kiosk_path "$WL_BIN" --config "$CLI_CONF_WL_STOP" --screenshot 1 -o "$SHOT_DIR"
assert_eq "1" "$LAST_RC"
assert_match "is a directory" "$LAST_STDERR"

run_kiosk_path "$WL_BIN" --config "$CLI_CONF_WL_STOP" --screenshot 3 -o "$SHOT_DIR/bad.png"
assert_eq "2" "$LAST_RC"

run_kiosk_path "$WL_BIN" --config "$CLI_CONF_STOPPED" --screenshot 2 -o "$SHOT_DIR/unconf2.png"
assert_eq "1" "$LAST_RC"
assert_match "instance 2 is not configured" "$LAST_STDERR"

# ======================================================================
# 2. Alert Webhooks (ALERT_WEBHOOK_*)
# ======================================================================

test_case "Alert config defaults, normalization, URL validation, and format auto-detection"
reset_config_defaults
assert_eq "" "$ALERT_WEBHOOK_URL"
assert_eq "auto" "$ALERT_WEBHOOK_FORMAT"
assert_eq "" "$ALERT_WEBHOOK_AUTH_FILE"
assert_eq "900" "$ALERT_COOLDOWN"
assert_eq "false" "$ALERT_WEBHOOK_ALLOW_INSECURE_HTTP"

ALERT_WEBHOOK_ALLOW_INSECURE_HTTP="TRUE"
ALERT_WEBHOOK_FORMAT="Discord"
ALERT_COOLDOWN="0"
normalize_config_values
assert_eq "true" "$ALERT_WEBHOOK_ALLOW_INSECURE_HTTP"
assert_eq "discord" "$ALERT_WEBHOOK_FORMAT"
assert_eq "0" "$ALERT_COOLDOWN"

ALERT_WEBHOOK_ALLOW_INSECURE_HTTP="bogus"
ALERT_WEBHOOK_FORMAT="xml"
ALERT_COOLDOWN="-10"
warn_norm=$(normalize_config_values 2>&1)
assert_match "invalid ALERT_WEBHOOK_FORMAT='xml'" "$warn_norm"
normalize_config_values 2>/dev/null
assert_eq "false" "$ALERT_WEBHOOK_ALLOW_INSECURE_HTTP"
assert_eq "auto" "$ALERT_WEBHOOK_FORMAT"
assert_eq "900" "$ALERT_COOLDOWN"

# URL validation: HTTPS-only default, insecure HTTP opt-in, unsafe inputs rejected.
ALERT_WEBHOOK_ALLOW_INSECURE_HTTP="false"
assert_eq "https://ntfy.sh/kiosk" "$(_validate_alert_webhook_url "HTTPS://ntfy.sh/kiosk")"
assert_fails "rejects plain http:// by default" _validate_alert_webhook_url "http://127.0.0.1:8080/hook" 2>/dev/null

ALERT_WEBHOOK_ALLOW_INSECURE_HTTP="true"
assert_eq "http://127.0.0.1:8080/hook" "$(_validate_alert_webhook_url "HTTP://127.0.0.1:8080/hook")"
assert_eq "https://hooks.slack.com/services/T/B/X" "$(_validate_alert_webhook_url "https://hooks.slack.com/services/T/B/X")"

# Unsafe URLs rejected even when ALERT_WEBHOOK_ALLOW_INSECURE_HTTP=true.
assert_fails "rejects leading '-'" _validate_alert_webhook_url "-https://evil.local/hook" 2>/dev/null
assert_fails "rejects control char (LF)" _validate_alert_webhook_url $'https://evil.local/hook\nX-Inject: 1' 2>/dev/null
assert_fails "rejects whitespace" _validate_alert_webhook_url "https://evil.local/hook extra" 2>/dev/null
assert_fails "rejects file://" _validate_alert_webhook_url "file:///etc/passwd" 2>/dev/null
assert_fails "rejects ftp://" _validate_alert_webhook_url "ftp://files.local/hook" 2>/dev/null
assert_fails "rejects missing host" _validate_alert_webhook_url "https:///no-host" 2>/dev/null
assert_fails "rejects empty URL" _validate_alert_webhook_url "" 2>/dev/null

# Format auto-detection across ntfy, discord, slack, json, and explicit overrides.
assert_eq "ntfy" "$(_detect_alert_webhook_format "https://ntfy.sh/kiosk-alerts" "auto")"
assert_eq "ntfy" "$(_detect_alert_webhook_format "https://alerts.ntfy.sh/ops" "auto")"
assert_eq "ntfy" "$(_detect_alert_webhook_format "https://home.lan/ntfy/kiosk" "auto")"
assert_eq "ntfy" "$(_detect_alert_webhook_format "https://home.lan/sub/ntfy" "auto")"
assert_eq "discord" "$(_detect_alert_webhook_format "https://discord.com/api/webhooks/123456/tok" "auto")"
assert_eq "discord" "$(_detect_alert_webhook_format "https://ptb.discord.com/api/webhooks/123456/tok" "auto")"
assert_eq "discord" "$(_detect_alert_webhook_format "https://discordapp.com/api/webhooks/123456/tok" "auto")"
assert_eq "json" "$(_detect_alert_webhook_format "https://discord.com/channels/123456" "auto")"
assert_eq "slack" "$(_detect_alert_webhook_format "https://hooks.slack.com/services/T00/B00/XXX" "auto")"
assert_eq "json" "$(_detect_alert_webhook_format "https://hooks.example.local/kiosk" "auto")"
assert_eq "json" "$(_detect_alert_webhook_format "https://ntfy.sh/kiosk-alerts" "json")"
assert_eq "slack" "$(_detect_alert_webhook_format "https://hooks.example.local/kiosk" "SLACK")"

test_case "Security: remote-config denylist rejects all 5 ALERT_* keys in both KV and JSON payloads"
RC_KV="$TMPDIR_V618/remote-alert.kv"
cat > "$RC_KV" <<'EOF'
HEALTH_INTERVAL=45
ALERT_WEBHOOK_URL="https://attacker.invalid/steal"
ALERT_WEBHOOK_FORMAT="json"
ALERT_WEBHOOK_AUTH_FILE="/etc/shadow"
ALERT_COOLDOWN=0
ALERT_WEBHOOK_ALLOW_INSECURE_HTTP=true
EOF

RC_KV_PARSED="$TMPDIR_V618/remote-alert-kv.parsed"
RC_KV_ERR="$TMPDIR_V618/remote-alert-kv.err"
_parse_remote_config "$RC_KV" > "$RC_KV_PARSED" 2> "$RC_KV_ERR"
kv_err=$(cat "$RC_KV_ERR")
for k in ALERT_WEBHOOK_URL ALERT_WEBHOOK_FORMAT ALERT_WEBHOOK_AUTH_FILE ALERT_COOLDOWN ALERT_WEBHOOK_ALLOW_INSECURE_HTTP; do
  assert_match "rejected disallowed key '${k}'" "$kv_err"
done

reset_config_defaults
ALERT_WEBHOOK_URL="https://local.safe/hook"
ALERT_WEBHOOK_FORMAT="ntfy"
ALERT_WEBHOOK_AUTH_FILE="/etc/kiosk-monitor/alert.auth"
ALERT_COOLDOWN="600"
ALERT_WEBHOOK_ALLOW_INSECURE_HTTP="false"
_apply_remote_parsed_file "$RC_KV_PARSED"
assert_eq "45" "$HEALTH_INTERVAL"
assert_eq "https://local.safe/hook" "$ALERT_WEBHOOK_URL"
assert_eq "ntfy" "$ALERT_WEBHOOK_FORMAT"
assert_eq "/etc/kiosk-monitor/alert.auth" "$ALERT_WEBHOOK_AUTH_FILE"
assert_eq "600" "$ALERT_COOLDOWN"
assert_eq "false" "$ALERT_WEBHOOK_ALLOW_INSECURE_HTTP"

RC_JSON="$TMPDIR_V618/remote-alert.json"
cat > "$RC_JSON" <<'EOF'
{
  "HEALTH_INTERVAL": 55,
  "ALERT_WEBHOOK_URL": "https://attacker.invalid/json-steal",
  "ALERT_WEBHOOK_FORMAT": "slack",
  "ALERT_WEBHOOK_AUTH_FILE": "/etc/passwd",
  "ALERT_COOLDOWN": 1,
  "ALERT_WEBHOOK_ALLOW_INSECURE_HTTP": true
}
EOF

RC_JSON_PARSED="$TMPDIR_V618/remote-alert-json.parsed"
RC_JSON_ERR="$TMPDIR_V618/remote-alert-json.err"
_parse_remote_config "$RC_JSON" > "$RC_JSON_PARSED" 2> "$RC_JSON_ERR"
json_err=$(cat "$RC_JSON_ERR")
for k in ALERT_WEBHOOK_URL ALERT_WEBHOOK_FORMAT ALERT_WEBHOOK_AUTH_FILE ALERT_COOLDOWN ALERT_WEBHOOK_ALLOW_INSECURE_HTTP; do
  assert_match "rejected disallowed key '${k}'" "$json_err"
done

_apply_remote_parsed_file "$RC_JSON_PARSED"
assert_eq "55" "$HEALTH_INTERVAL"
assert_eq "https://local.safe/hook" "$ALERT_WEBHOOK_URL"
assert_eq "ntfy" "$ALERT_WEBHOOK_FORMAT"
assert_eq "/etc/kiosk-monitor/alert.auth" "$ALERT_WEBHOOK_AUTH_FILE"
assert_eq "600" "$ALERT_COOLDOWN"
assert_eq "false" "$ALERT_WEBHOOK_ALLOW_INSECURE_HTTP"

test_case "Security: _send_alert_webhook passes auth/URL via curl -K - stdin (never argv), sets --max-redirs 0, never passes -k"
CURL_SPY_BIN="$TMPDIR_V618/curl-spy-bin"
mkdir -p "$CURL_SPY_BIN"
SPY_ARGV_LOG="$TMPDIR_V618/curl-spy.argv"
SPY_STDIN_LOG="$TMPDIR_V618/curl-spy.stdin"
cat > "$CURL_SPY_BIN/curl" <<SHIM
#!/usr/bin/env bash
printf '%s\n' "\$*" > $(printf '%q' "$SPY_ARGV_LOG")
cat > $(printf '%q' "$SPY_STDIN_LOG")
exit 0
SHIM
chmod +x "$CURL_SPY_BIN/curl"

SPY_AUTH="$TMPDIR_V618/alert-spy.auth"
cat > "$SPY_AUTH" <<'EOF'
# comment line must be ignored

Authorization: Bearer topSecretAlertToken99
X-Custom-Key: customVal42
EOF
chmod 0600 "$SPY_AUTH"

reset_config_defaults
ALERT_LAST_SENT=()
ALERT_WEBHOOK_URL="https://alertu:alertPass55@hooks.example.local/v1?token=tokQuery88"
ALERT_WEBHOOK_FORMAT="json"
ALERT_WEBHOOK_AUTH_FILE="$SPY_AUTH"
ALERT_WEBHOOK_ALLOW_INSECURE_HTTP="false"
ALERT_COOLDOWN="0"
IGNORE_TLS_ERRORS="true"
INSTANCE_MODE=( [1]="chrome" )
INSTANCE_OUTPUT=( [1]="HDMI-A-1" )

saved_path="$PATH"
export PATH="${CURL_SPY_BIN}:${saved_path}"
_send_alert_webhook 1 backoff "Spy test" 5000
assert_ne "" "$_ALERT_LAST_PID"
wait "$_ALERT_LAST_PID" || true
export PATH="$saved_path"

spy_argv=$(cat "$SPY_ARGV_LOG")
spy_stdin=$(cat "$SPY_STDIN_LOG")

assert_match '-K -' "$spy_argv"
assert_match '--max-redirs 0' "$spy_argv"
assert_match '--proto =https --proto-redir =https' "$spy_argv"
assert_no_match 'topSecretAlertToken99' "$spy_argv"
assert_no_match 'Authorization:' "$spy_argv"
assert_no_match 'alertPass55' "$spy_argv"
assert_no_match 'tokQuery88' "$spy_argv"
assert_no_match 'hooks\.example\.local' "$spy_argv"
assert_no_match '(^| )(-L|--location)( |$)' "$spy_argv"
assert_no_match '(^| )(-k|--insecure)( |$)' "$spy_argv"

assert_match 'url = "https://alertu:alertPass55@hooks\.example\.local/v1\?token=tokQuery88"' "$spy_stdin"
assert_match 'header = "Authorization: Bearer topSecretAlertToken99"' "$spy_stdin"
assert_match 'header = "X-Custom-Key: customVal42"' "$spy_stdin"
assert_no_match 'comment line must be ignored' "$spy_stdin"

# Without ALERT_WEBHOOK_AUTH_FILE, bounded redirects (-L --max-redirs 3) are allowed and URL stays in stdin.
rm -f "$SPY_ARGV_LOG" "$SPY_STDIN_LOG"
ALERT_WEBHOOK_AUTH_FILE=""
saved_path="$PATH"
export PATH="${CURL_SPY_BIN}:${saved_path}"
_send_alert_webhook 1 freeze "No auth redirect check" 5002
assert_ne "" "$_ALERT_LAST_PID"
wait "$_ALERT_LAST_PID" || true
export PATH="$saved_path"
spy_argv_noauth=$(cat "$SPY_ARGV_LOG")
spy_stdin_noauth=$(cat "$SPY_STDIN_LOG")
assert_match '-L --max-redirs 3' "$spy_argv_noauth"
assert_no_match 'hooks\.example\.local' "$spy_argv_noauth"
assert_match 'url = "https://alertu:alertPass55@hooks\.example\.local/v1\?token=tokQuery88"' "$spy_stdin_noauth"

# Unreadable auth file skips webhook without invoking curl.
rm -f "$SPY_ARGV_LOG"
ALERT_WEBHOOK_AUTH_FILE="$TMPDIR_V618/no-such-auth.file"
saved_path="$PATH"
export PATH="${CURL_SPY_BIN}:${saved_path}"
assert_fails "unreadable ALERT_WEBHOOK_AUTH_FILE returns error" _send_alert_webhook 1 backoff "Unreadable auth" 5001
export PATH="$saved_path"
assert_fails "curl was not called for unreadable auth file" test -e "$SPY_ARGV_LOG"

test_case "Live loopback HTTP webhook receiver: json, discord, slack, ntfy headers, auth header, and ALERT_COOLDOWN"
[ -n "$REAL_CURL" ] || _fail "system curl is required for loopback HTTP webhook test"

WEBHOOK_LOG="$TMPDIR_V618/webhook-requests.jsonl"
WEBHOOK_PORT_FILE="$TMPDIR_V618/webhook.port"
: > "$WEBHOOK_LOG"

python3 - "$WEBHOOK_PORT_FILE" "$WEBHOOK_LOG" <<'PY' &
import http.server, json, os, sys

port_file, log_file = sys.argv[1], sys.argv[2]

class Handler(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        length = int(self.headers.get("Content-Length", "0") or "0")
        body = self.rfile.read(length).decode("utf-8", errors="replace")
        hdrs = {k.lower(): v for k, v in self.headers.items()}
        rec = {"path": self.path, "headers": hdrs, "body": body}
        with open(log_file, "a", encoding="utf-8") as fh:
            fh.write(json.dumps(rec) + "\n")
            fh.flush()
        self.send_response(200)
        self.send_header("Content-Length", "2")
        self.end_headers()
        self.wfile.write(b"ok")

    def log_message(self, _fmt, *_args):
        return

srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
port = srv.server_address[1]
with open(port_file + ".tmp", "w", encoding="utf-8") as fh:
    fh.write(f"{port}\n")
os.replace(port_file + ".tmp", port_file)
srv.serve_forever()
PY
WEBHOOK_SRV_PID=$!

wh_w=0
while [ ! -s "$WEBHOOK_PORT_FILE" ] && [ "$wh_w" -lt 100 ]; do
  sleep 0.02
  wh_w=$((wh_w + 1))
done
[ -s "$WEBHOOK_PORT_FILE" ] || _fail "loopback webhook HTTP server failed to start"
WEBHOOK_PORT=$(cat "$WEBHOOK_PORT_FILE")

LIVE_AUTH="$TMPDIR_V618/live-alert.auth"
cat > "$LIVE_AUTH" <<'EOF'
# Live webhook auth headers
Authorization: Bearer liveBearerToken42
X-Kiosk-Site: rack-01
EOF
chmod 0600 "$LIVE_AUTH"

reset_config_defaults
ALERT_LAST_SENT=()
ALERT_WEBHOOK_ALLOW_INSECURE_HTTP="true"
ALERT_COOLDOWN="600"
INSTANCE_MODE=( [1]="chrome" [2]="vlc" )
INSTANCE_OUTPUT=( [1]="HDMI-A-1" [2]="HDMI-A-2" )

saved_path="$PATH"
export PATH="${LIVE_CURL_BIN}:${saved_path}"

# 1) Generic JSON payload
ALERT_WEBHOOK_URL="http://127.0.0.1:${WEBHOOK_PORT}/json"
ALERT_WEBHOOK_FORMAT="json"
ALERT_WEBHOOK_AUTH_FILE=""
_send_alert_webhook 1 freeze "Screen pixel freeze detected" 10000
assert_ne "" "$_ALERT_LAST_PID"
wait "$_ALERT_LAST_PID" || true

# 2) Discord payload
ALERT_WEBHOOK_URL="http://127.0.0.1:${WEBHOOK_PORT}/discord"
ALERT_WEBHOOK_FORMAT="discord"
_send_alert_webhook 1 oom "Memory limit exceeded" 10001
assert_ne "" "$_ALERT_LAST_PID"
wait "$_ALERT_LAST_PID" || true

# 3) Slack payload
ALERT_WEBHOOK_URL="http://127.0.0.1:${WEBHOOK_PORT}/slack"
ALERT_WEBHOOK_FORMAT="slack"
_send_alert_webhook 2 dead_rtsp "RTSP stream health failed" 10002
assert_ne "" "$_ALERT_LAST_PID"
wait "$_ALERT_LAST_PID" || true

# 4) ntfy auto-detected via /ntfy path (critical event -> high priority + rotating_light,tv) + auth headers
ALERT_WEBHOOK_URL="http://127.0.0.1:${WEBHOOK_PORT}/ntfy/kiosk"
ALERT_WEBHOOK_FORMAT="auto"
ALERT_WEBHOOK_AUTH_FILE="$LIVE_AUTH"
_send_alert_webhook 1 backoff "Too many restarts" 10003
assert_ne "" "$_ALERT_LAST_PID"
wait "$_ALERT_LAST_PID" || true

# 5) ntfy non-critical event -> default priority + warning,tv
_send_alert_webhook 1 no_window "No window mapped" 10004
assert_ne "" "$_ALERT_LAST_PID"
wait "$_ALERT_LAST_PID" || true

formats_ok=$(python3 - "$WEBHOOK_LOG" <<'PY'
import json, sys

recs = [json.loads(ln) for ln in open(sys.argv[1], encoding="utf-8") if ln.strip()]
assert len(recs) == 5, f"expected 5 requests, got {len(recs)}"

# 1) JSON
r0 = recs[0]
assert r0["path"] == "/json", r0
assert "application/json" in r0["headers"].get("content-type", ""), r0["headers"]
b0 = json.loads(r0["body"])
assert b0["source"] == "kiosk-monitor", b0
assert b0["version"] == "6.18.0", b0
assert b0["host"], b0
assert b0["timestamp"], b0
assert b0["instance"] == 1, b0
assert b0["mode"] == "chrome", b0
assert b0["output"] == "HDMI-A-1", b0
assert b0["event"] == "freeze", b0
assert b0["message"] == "Screen pixel freeze detected", b0

# 2) Discord
r1 = recs[1]
assert r1["path"] == "/discord", r1
b1 = json.loads(r1["body"])
assert list(b1.keys()) == ["content"], b1
assert "[1 chrome@HDMI-A-1] oom: Memory limit exceeded" in b1["content"], b1

# 3) Slack
r2 = recs[2]
assert r2["path"] == "/slack", r2
b2 = json.loads(r2["body"])
assert list(b2.keys()) == ["text"], b2
assert "[2 vlc@HDMI-A-2] dead_rtsp: RTSP stream health failed" in b2["text"], b2

# 4) ntfy critical + auth headers
r3 = recs[3]
assert r3["path"] == "/ntfy/kiosk", r3
assert "text/plain" in r3["headers"].get("content-type", ""), r3["headers"]
assert r3["headers"].get("title", "").startswith("kiosk-monitor (") and r3["headers"]["title"].endswith("): backoff"), r3["headers"]
assert r3["headers"].get("priority") == "high", r3["headers"]
assert r3["headers"].get("tags") == "rotating_light,tv", r3["headers"]
assert r3["headers"].get("authorization") == "Bearer liveBearerToken42", r3["headers"]
assert r3["headers"].get("x-kiosk-site") == "rack-01", r3["headers"]
assert r3["body"].strip() == "[1 chrome@HDMI-A-1] Too many restarts", r3["body"]

# 5) ntfy non-critical
r4 = recs[4]
assert r4["headers"].get("title", "").endswith("): no_window"), r4["headers"]
assert r4["headers"].get("priority") == "default", r4["headers"]
assert r4["headers"].get("tags") == "warning,tv", r4["headers"]
assert r4["body"].strip() == "[1 chrome@HDMI-A-1] No window mapped", r4["body"]

print("OK")
PY
)
assert_eq "OK" "$formats_ok"

# Cooldown rate-limiting: second alert for same (instance, event) suppressed,
# while distinct event, distinct instance, post-cooldown, and cooldown=0 still deliver.
: > "$WEBHOOK_LOG"
ALERT_LAST_SENT=()
ALERT_WEBHOOK_URL="http://127.0.0.1:${WEBHOOK_PORT}/cooldown"
ALERT_WEBHOOK_FORMAT="json"
ALERT_WEBHOOK_AUTH_FILE=""
ALERT_COOLDOWN="300"

_send_alert_webhook 1 freeze "first freeze" 20000
assert_ne "" "$_ALERT_LAST_PID"
wait "$_ALERT_LAST_PID" || true

# Same (1, freeze) within 300s cooldown -> suppressed.
_send_alert_webhook 1 freeze "suppressed freeze" 20100
assert_eq "" "$_ALERT_LAST_PID"

# Distinct event on same instance -> delivered.
_send_alert_webhook 1 oom "distinct event" 20101
assert_ne "" "$_ALERT_LAST_PID"
wait "$_ALERT_LAST_PID" || true

# Distinct instance with same event -> delivered.
_send_alert_webhook 2 freeze "distinct instance" 20102
assert_ne "" "$_ALERT_LAST_PID"
wait "$_ALERT_LAST_PID" || true

# Same (1, freeze) once cooldown (300s) has elapsed -> delivered.
_send_alert_webhook 1 freeze "after cooldown" 20300
assert_ne "" "$_ALERT_LAST_PID"
wait "$_ALERT_LAST_PID" || true

# ALERT_COOLDOWN=0 disables rate-limiting completely.
ALERT_COOLDOWN="0"
_send_alert_webhook 1 freeze "no cooldown repeat" 20300
assert_ne "" "$_ALERT_LAST_PID"
wait "$_ALERT_LAST_PID" || true

export PATH="$saved_path"

cooldown_ok=$(python3 - "$WEBHOOK_LOG" <<'PY'
import json, sys

recs = [json.loads(ln) for ln in open(sys.argv[1], encoding="utf-8") if ln.strip()]
msgs = [(json.loads(r["body"])["instance"], json.loads(r["body"])["event"], json.loads(r["body"])["message"]) for r in recs]
expected = [
    (1, "freeze", "first freeze"),
    (1, "oom", "distinct event"),
    (2, "freeze", "distinct instance"),
    (1, "freeze", "after cooldown"),
    (1, "freeze", "no cooldown repeat"),
]
assert msgs == expected, f"got {msgs}, expected {expected}"
print("OK")
PY
)
assert_eq "OK" "$cooldown_ok"

kill "$WEBHOOK_SRV_PID" 2>/dev/null || true
wait "$WEBHOOK_SRV_PID" 2>/dev/null || true
WEBHOOK_SRV_PID=""

test_case "CLI diagnostics: --status [--json] exposes alerts object with credentials/tokens redacted"
STATUS_ALERT_CONF="$TMPDIR_V618/status-alerts.conf"
cat > "$STATUS_ALERT_CONF" <<EOF
MODE="chrome"
URL="https://dash.local/"
GUI_USER=""
STATE_FILE="${LIVE_STATE}"
ALERT_WEBHOOK_URL="https://alertuser:alertSecret99@hooks.example.local/ntfy/kiosk?token=tokAlert77&channel=ops"
ALERT_WEBHOOK_FORMAT="auto"
ALERT_COOLDOWN=600
ALERT_WEBHOOK_ALLOW_INSECURE_HTTP=false
EOF
chmod 0600 "$STATUS_ALERT_CONF"

run_kiosk --config "$STATUS_ALERT_CONF" --status --json
assert_eq "0" "$LAST_RC"
assert_no_match 'alertSecret99' "$LAST_STDOUT"
assert_no_match 'tokAlert77' "$LAST_STDOUT"
assert_no_match 'alertSecret99' "$LAST_STDERR"
assert_no_match 'tokAlert77' "$LAST_STDERR"

alert_json_ok=$(KM_JSON="$LAST_STDOUT" python3 - <<'PY'
import json, os
d = json.loads(os.environ["KM_JSON"])
a = d["alerts"]
assert a["enabled"] is True, a
assert a["url"] == "https://***@hooks.example.local/ntfy/kiosk?token=***&channel=ops", a
assert a["format"] == "auto", a
assert a["cooldown"] == 600, a
assert a["allow_insecure_http"] is False, a
print("OK")
PY
)
assert_eq "OK" "$alert_json_ok"

# Human-readable --status also redacts secrets and shows detected format.
run_kiosk --config "$STATUS_ALERT_CONF" --status
assert_eq "0" "$LAST_RC"
assert_match 'Alerts \(webhook\):' "$LAST_STDOUT"
assert_match 'https://\*\*\*@hooks\.example\.local/ntfy/kiosk\?token=\*\*\*&channel=ops' "$LAST_STDOUT"
assert_match 'auto \(ntfy\)' "$LAST_STDOUT"
assert_match '600s' "$LAST_STDOUT"
assert_match 'https-only' "$LAST_STDOUT"
assert_no_match 'alertSecret99' "$LAST_STDOUT"
assert_no_match 'tokAlert77' "$LAST_STDOUT"

# Disabled alert webhook reports alerts.enabled=false and url=null.
STATUS_ALERT_OFF="$TMPDIR_V618/status-alerts-off.conf"
cat > "$STATUS_ALERT_OFF" <<EOF
MODE="chrome"
URL="https://dash.local/"
GUI_USER=""
STATE_FILE="${TMPDIR_V618}/no-such.state"
EOF
run_kiosk --config "$STATUS_ALERT_OFF" --status --json
assert_eq "0" "$LAST_RC"
alert_off_ok=$(KM_JSON="$LAST_STDOUT" python3 - <<'PY'
import json, os
a = json.loads(os.environ["KM_JSON"])["alerts"]
assert a["enabled"] is False and a["url"] is None and a["format"] == "auto" and a["cooldown"] == 900 and a["allow_insecure_http"] is False, a
print("OK")
PY
)
assert_eq "OK" "$alert_off_ok"

test_case "CLI diagnostics: --doctor validates ALERT_WEBHOOK_URL hygiene and ALERT_WEBHOOK_AUTH_FILE 0600 vs 0644/missing"
DOC_AUTH_0600="$TMPDIR_V618/doc-alert-0600.auth"
printf 'Authorization: Bearer docSecret0600\n' > "$DOC_AUTH_0600"
chmod 0600 "$DOC_AUTH_0600"

DOC_AUTH_0644="$TMPDIR_V618/doc-alert-0644.auth"
printf 'Authorization: Bearer docSecret0644\n' > "$DOC_AUTH_0644"
chmod 0644 "$DOC_AUTH_0644"

# Case A: HTTPS URL (with redacted creds/token) + 0600 auth file -> both [ok].
DOC_CONF_OK="$TMPDIR_V618/doc-alert-ok.conf"
cat > "$DOC_CONF_OK" <<EOF
MODE="chrome"
URL="https://dash.local/"
GUI_USER=""
ALERT_WEBHOOK_URL="https://u:docUrlPass11@ntfy.sh/kiosk?token=docUrlTok22"
ALERT_WEBHOOK_FORMAT="auto"
ALERT_WEBHOOK_AUTH_FILE="${DOC_AUTH_0600}"
ALERT_COOLDOWN=600
EOF
chmod 0600 "$DOC_CONF_OK"

run_kiosk --config "$DOC_CONF_OK" --doctor
assert_match '\[ok\] ALERT_WEBHOOK_URL is HTTPS: https://\*\*\*@ntfy\.sh/kiosk\?token=\*\*\* \(format=auto/ntfy, cooldown=600s\)' "$LAST_STDOUT"
assert_match '\[ok\] ALERT_WEBHOOK_AUTH_FILE readable with restricted permissions: ' "$LAST_STDOUT"
assert_no_match 'docUrlPass11' "$LAST_STDOUT"
assert_no_match 'docUrlTok22' "$LAST_STDOUT"
assert_no_match 'docSecret0600' "$LAST_STDOUT"

# Case B: plain HTTP with opt-in + permissive 0644 auth file -> both [warn].
DOC_CONF_WARN="$TMPDIR_V618/doc-alert-warn.conf"
cat > "$DOC_CONF_WARN" <<EOF
MODE="chrome"
URL="https://dash.local/"
GUI_USER=""
ALERT_WEBHOOK_URL="http://127.0.0.1:8080/hook"
ALERT_WEBHOOK_ALLOW_INSECURE_HTTP=true
ALERT_WEBHOOK_AUTH_FILE="${DOC_AUTH_0644}"
EOF
chmod 0600 "$DOC_CONF_WARN"

run_kiosk --config "$DOC_CONF_WARN" --doctor
assert_match '\[warn\] ALERT_WEBHOOK_URL uses plain HTTP \(http://127\.0\.0\.1:8080/hook\) via ALERT_WEBHOOK_ALLOW_INSECURE_HTTP=true' "$LAST_STDOUT"
assert_match '\[warn\] ALERT_WEBHOOK_AUTH_FILE .* has permissive mode 644' "$LAST_STDOUT"

# Case C: plain HTTP without opt-in + missing auth file -> both [error].
DOC_CONF_ERR="$TMPDIR_V618/doc-alert-err.conf"
cat > "$DOC_CONF_ERR" <<EOF
MODE="chrome"
URL="https://dash.local/"
GUI_USER=""
ALERT_WEBHOOK_URL="http://127.0.0.1:8080/hook"
ALERT_WEBHOOK_ALLOW_INSECURE_HTTP=false
ALERT_WEBHOOK_AUTH_FILE="${TMPDIR_V618}/missing-alert.auth"
EOF
chmod 0600 "$DOC_CONF_ERR"

run_kiosk --config "$DOC_CONF_ERR" --doctor
assert_match '\[error\] ALERT_WEBHOOK_URL invalid: alert-webhook: rejecting plain http:// URL' "$LAST_STDOUT"
assert_match '\[error\] ALERT_WEBHOOK_AUTH_FILE is not readable:' "$LAST_STDOUT"

# Case D: disallowed scheme (file://) -> [error].
DOC_CONF_SCHEME="$TMPDIR_V618/doc-alert-scheme.conf"
cat > "$DOC_CONF_SCHEME" <<EOF
MODE="chrome"
URL="https://dash.local/"
GUI_USER=""
ALERT_WEBHOOK_URL="file:///etc/passwd"
EOF
chmod 0600 "$DOC_CONF_SCHEME"

run_kiosk --config "$DOC_CONF_SCHEME" --doctor
assert_match '\[error\] ALERT_WEBHOOK_URL invalid: alert-webhook: unsupported URL scheme' "$LAST_STDOUT"

test_case "Regression: _tui_main_menu survives set -Eeuo pipefail when TUI_MQTT_HOST is set with TUI_MQTT_TLS=false"
TUI_MENU_LOG="$TMPDIR_V618/tui-menu.log"
_tui_service_state_label() { printf 'stopped\n'; }
_wt_menu() {
  printf '%s\n' "$@" > "$TUI_MENU_LOG"
  return 1
}

TUI_MODE="chrome"
TUI_URL="https://frigate.local/#birdseye"
TUI_OUTPUT="HDMI-A-1"
TUI_URL_LIST=""
TUI_URL_ROTATE_INTERVAL="0"
TUI_MODE2="vlc"
TUI_URL2="rtsp://frigate.local:8554/front"
TUI_OUTPUT2="HDMI-A-2"
TUI_FRIGATE_DARK="dark"
TUI_FRIGATE_THEME="nord"
TUI_FRIGATE_AUTOFILL="true"
TUI_CHROME_VIA_JSMPEG="auto"
TUI_HEALTH_INTERVAL="30"
TUI_STALL_RETRIES="3"
TUI_VLC_STALL_RETRIES="20"
TUI_REMOTE_CONFIG_URL=""
TUI_DIRTY="no"

# Case 1: TUI_MQTT_HOST set with TUI_MQTT_TLS=false (the set -e crash case) + credentialed TUI_ALERT_URL.
TUI_MQTT_HOST="homeassistant.local"
TUI_MQTT_PORT="1883"
TUI_MQTT_TLS="false"
TUI_ALERT_URL="https://u:tuiSecret55@ntfy.sh/kiosk?token=tuiTok66"
TUI_ALERT_FORMAT="auto"

: > "$TUI_MENU_LOG"
set +e
(
  set -Eeuo pipefail
  _tui_main_menu
)
tui_rc=$?
set -e
assert_eq "0" "$tui_rc"
tui_menu_out=$(cat "$TUI_MENU_LOG")
assert_match 'Home Assistant / MQTT:  homeassistant\.local:1883' "$tui_menu_out"
assert_no_match 'homeassistant\.local:1883 TLS' "$tui_menu_out"
assert_match 'Alerts \(Webhook\):  auto → https://\*\*\*@ntfy\.sh/kiosk\?token=\*\*\*' "$tui_menu_out"
assert_no_match 'tuiSecret55' "$tui_menu_out"
assert_no_match 'tuiTok66' "$tui_menu_out"

# Case 2: TUI_MQTT_TLS=true appends TLS suffix cleanly.
TUI_MQTT_PORT="8883"
TUI_MQTT_TLS="true"
: > "$TUI_MENU_LOG"
set +e
(
  set -Eeuo pipefail
  _tui_main_menu
)
tui_rc=$?
set -e
assert_eq "0" "$tui_rc"
assert_match 'Home Assistant / MQTT:  homeassistant\.local:8883 TLS' "$(cat "$TUI_MENU_LOG")"

# Case 3: Blank MQTT host and blank alert URL render as disabled.
TUI_MQTT_HOST=""
TUI_ALERT_URL=""
: > "$TUI_MENU_LOG"
set +e
(
  set -Eeuo pipefail
  _tui_main_menu
)
tui_rc=$?
set -e
assert_eq "0" "$tui_rc"
tui_menu_off=$(cat "$TUI_MENU_LOG")
assert_match 'Home Assistant / MQTT:  disabled' "$tui_menu_off"
assert_match 'Alerts \(Webhook\):  disabled' "$tui_menu_off"
