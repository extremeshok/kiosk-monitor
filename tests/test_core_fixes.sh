#!/usr/bin/env bash
# Core regression and feature tests covering v6.15.0 fixes and additions:
#  - resolve_chrome_launch_url + write_waiting_page (parent-shell state, clean URL, </script> escape)
#  - apply_frigate_smart_defaults + normalize_config_values idempotency ("None"/"Default" opt-outs)
#  - health_check_instance HTTP failure handling (never "000000", IGNORE_TLS_ERRORS -k)
#  - capture_output_hash / hash_ppm dark pixel handling with whitespace bytes (0x0a, 0x20, 0x09)
#  - CLEAN_RESET via INSTANCE_HEALTHY_SINCE & non-blocking INSTANCE_BACKOFF_UNTIL
#  - --doctor with invalid config (no silent set -e abort) & --version with bad MODE
#  - ensure_labwc_window_rules XML validity + no skipTaskbar="yes" + _heal_managed_labwc_rc_xml
#  - render_config_file / ensure_config_file CHROME_VIA_JSMPEG persistence
#  - New features: _instance_tree_rss_mb, _should_scheduled_recycle, _is_in_display_off_window,
#    CHROME_SCALE / CHROME_EXTRA_ARGS / IGNORE_TLS_ERRORS / DEVTOOLS_REMOTE_PORT offset,
#    --status --json password masking, and write_service_unit SERVICE_MEMORY_MAX.

# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

load_functions \
  reset_config_defaults \
  apply_legacy_config_aliases \
  is_frigate_birdseye_url \
  _load_frigate_credentials \
  _valid_hhmm \
  apply_frigate_smart_defaults \
  _sanitize_uint_var \
  _normalize_tristate_var \
  normalize_config_values \
  main_init \
  js_escape \
  write_waiting_page \
  resolve_chrome_launch_url \
  health_check_instance \
  _capture_output_ppm \
  _analyze_ppm_frame \
  capture_output_frame \
  capture_output_hash \
  record_restart_instance \
  instance_runtime_verdict \
  _validate_xml_file \
  _heal_managed_labwc_rc_xml \
  ensure_labwc_window_rules \
  quote_config_value \
  emit_config_line \
  render_config_file \
  set_or_append_conf_value \
  ensure_config_file \
  _instance_tree_rss_mb \
  _hhmm_to_min \
  _is_in_display_off_window \
  _should_scheduled_recycle \
  chromium_distro_features \
  merge_chromium_features \
  build_chrome_flags \
  write_service_unit

TMPDIR_CORE=$(mktemp -d -t kiosk-core-tests-XXXXXX)
MOCKBIN="$TMPDIR_CORE/bin"
mkdir -p "$MOCKBIN"
trap 'rm -rf "$TMPDIR_CORE"; _summary' EXIT

# Default offline curl & ffprobe shims (individual tests toggle behavior via env vars).
cat > "$MOCKBIN/curl" <<'SHIM'
#!/usr/bin/env bash
if [ -n "${MOCK_CURL_LOG:-}" ]; then
  printf '%s\n' "$*" >> "$MOCK_CURL_LOG"
fi
if [ -n "${MOCK_CURL_STDOUT:-}" ]; then
  printf '%s' "$MOCK_CURL_STDOUT"
fi
exit "${MOCK_CURL_RC:-7}"
SHIM
printf '#!/usr/bin/env bash\nexit 1\n' > "$MOCKBIN/ffprobe"
chmod +x "$MOCKBIN/curl" "$MOCKBIN/ffprobe"
export PATH="$MOCKBIN:$PATH"

LOGGED=()
log() { LOGGED+=("$*"); }
log_instance() { local id=$1; shift; LOGGED+=("[$id] $*"); printf 'STDOUT-LOG [%s] %s\n' "$id" "$*"; }
debug_instance() { :; }
as_gui() { "$@"; }

# ---- 1. resolve_chrome_launch_url & write_waiting_page ----------------

test_case "resolve_chrome_launch_url: sets INSTANCE_ON_WAITING_PAGE=yes and clean file:// URL when unreachable"
declare -A INSTANCE_URL=( [1]='http://frigate.test:5000/#birdseye?</script><x>' )
declare -A INSTANCE_MODE=( [1]="chrome" )
declare -A INSTANCE_PROFILE_DIR=( [1]="$TMPDIR_CORE/profile-1" )
declare -A INSTANCE_ON_WAITING_PAGE=( [1]="no" )
mkdir -p "${INSTANCE_PROFILE_DIR[1]}"
# shellcheck disable=SC2034 # consumed by loaded kiosk-monitor functions
WAIT_FOR_URL="true"
RESOLVED_LAUNCH_URL=""
MOCK_CURL_RC=7
MOCK_CURL_STDOUT="000"
export MOCK_CURL_RC MOCK_CURL_STDOUT

# Capture any stdout produced by log_instance; RESOLVED_LAUNCH_URL itself must stay pure.
resolve_chrome_launch_url 1 >/dev/null
assert_eq "yes" "${INSTANCE_ON_WAITING_PAGE[1]}"
assert_eq "file://${INSTANCE_PROFILE_DIR[1]}/kiosk-monitor-waiting-1.html" "$RESOLVED_LAUNCH_URL"
assert_no_match 'STDOUT-LOG' "$RESOLVED_LAUNCH_URL"

test_case "write_waiting_page: writes HTML inside profile dir and escapes </script>"
waiting_html="${INSTANCE_PROFILE_DIR[1]}/kiosk-monitor-waiting-1.html"
[ -f "$waiting_html" ] && _pass || _fail "waiting page not found at $waiting_html"
waiting_body=$(cat "$waiting_html")
assert_match '<h1>Waiting for target</h1>' "$waiting_body"
assert_match '<\\/script>' "$waiting_body"
assert_match '&lt;/script&gt;' "$waiting_body"

test_case "resolve_chrome_launch_url: returns target URL and INSTANCE_ON_WAITING_PAGE=no when reachable"
MOCK_CURL_RC=0
MOCK_CURL_STDOUT="200"
export MOCK_CURL_RC MOCK_CURL_STDOUT
resolve_chrome_launch_url 1 >/dev/null
assert_eq "no" "${INSTANCE_ON_WAITING_PAGE[1]}"
assert_eq "${INSTANCE_URL[1]}" "$RESOLVED_LAUNCH_URL"

# ---- 2. apply_frigate_smart_defaults + normalize_config_values --------

# shellcheck disable=SC2034 # constants referenced by reset_config_defaults
DEFAULT_URL="http://frigate.local:5000/#birdseye"
# shellcheck disable=SC2034 # constants referenced by reset_config_defaults
DEFAULT_BASE_URL="https://raw.githubusercontent.com/extremeshok/kiosk-monitor/main"
# shellcheck disable=SC2034 # constants referenced by reset_config_defaults
LOG_DEFAULT="/dev/shm/kiosk.log"

test_case "smart defaults + normalize: FRIGATE_DARK_MODE=None & FRIGATE_THEME=None survive repeated passes"
reset_config_defaults
MODE="chrome"
URL="http://frigate.local:5000/#birdseye"
FRIGATE_DARK_MODE="None"
FRIGATE_THEME="None"
main_init
assert_eq "" "$FRIGATE_DARK_MODE"
assert_eq "" "$FRIGATE_THEME"
assert_eq "yes" "$_FRIGATE_DARK_EXPLICIT_NONE"
assert_eq "yes" "$_FRIGATE_THEME_EXPLICIT_NONE"
# Second pass must NOT resurrect Dark / High Contrast.
main_init
assert_eq "" "$FRIGATE_DARK_MODE"
assert_eq "" "$FRIGATE_THEME"
assert_eq "true" "$FRIGATE_BIRDSEYE_AUTO_FILL"

test_case "smart defaults + normalize: FRIGATE_THEME=Default opt-out survives repeated passes"
reset_config_defaults
MODE="chrome"
URL="http://frigate.local:5000/#birdseye"
FRIGATE_DARK_MODE="System"
FRIGATE_THEME="Default"
main_init
main_init
assert_eq "system" "$FRIGATE_DARK_MODE"
assert_eq "" "$FRIGATE_THEME"

test_case "smart defaults + normalize: unset knobs get Birdseye defaults on first pass"
reset_config_defaults
# shellcheck disable=SC2034 # consumed by main_init / apply_frigate_smart_defaults
MODE="chrome"
# shellcheck disable=SC2034 # consumed by main_init / apply_frigate_smart_defaults
URL="http://frigate.local:5000/#birdseye"
main_init
assert_eq "true" "$FRIGATE_BIRDSEYE_AUTO_FILL"
assert_eq "dark" "$FRIGATE_DARK_MODE"
assert_eq "high-contrast" "$FRIGATE_THEME"

test_case "normalize_config_values: sanitizes invalid scale, schedule, display times, and uints"
reset_config_defaults
CHROME_SCALE="not-a-number"
RESTART_SCHEDULE="99:99"
DISPLAY_OFF_AT="25:00"
DISPLAY_ON_AT="bad"
INSTANCE_MAX_MEM_MB="-50"
normalize_config_values 2>/dev/null
assert_eq "" "$CHROME_SCALE"
assert_eq "" "$RESTART_SCHEDULE"
assert_eq "" "$DISPLAY_OFF_AT"
assert_eq "" "$DISPLAY_ON_AT"
assert_eq "0" "$INSTANCE_MAX_MEM_MB"

# ---- 3. health_check_instance HTTP path (never "000000") --------------

test_case "health_check_instance: failed curl printing 000 logs HTTP 000 (never 000000)"
INSTANCE_MODE[1]="chrome"
INSTANCE_URL[1]="http://frigate.test:5000/#birdseye"
IGNORE_TLS_ERRORS="false"
LOGGED=()
MOCK_CURL_RC=7
MOCK_CURL_STDOUT="000"
MOCK_CURL_LOG="$TMPDIR_CORE/health-curl.log"
: > "$MOCK_CURL_LOG"
export MOCK_CURL_RC MOCK_CURL_STDOUT MOCK_CURL_LOG
assert_fails "unreachable HTTP fails" health_check_instance 1 >/dev/null
assert_match 'last HTTP 000\)' "${LOGGED[*]}"
assert_no_match '000000' "${LOGGED[*]}"

test_case "health_check_instance: IGNORE_TLS_ERRORS=true passes -k and HTTP 200 succeeds"
: > "$MOCK_CURL_LOG"
IGNORE_TLS_ERRORS="true"
MOCK_CURL_RC=0
MOCK_CURL_STDOUT="200"
export MOCK_CURL_RC MOCK_CURL_STDOUT
assert_succeeds "HTTPS 200 with -k" health_check_instance 1 >/dev/null
assert_match '(^|[[:space:]])-k([[:space:]]|$)' "$(cat "$MOCK_CURL_LOG")"
unset MOCK_CURL_LOG

# ---- 4. hash_ppm via capture_output_hash (whitespace pixel bytes) -----

test_case "hash_ppm: preserves leading whitespace pixel bytes (0x0a, 0x20, 0x09) after maxval"
# Write a 4x4 P6 PPM where pixel (0,0) has RGB bytes 0x0a, 0x20, 0x09 (LF, SPACE, TAB).
PPM_A="$TMPDIR_CORE/frame-a.ppm"
PPM_B="$TMPDIR_CORE/frame-b.ppm"
python3 - "$PPM_A" "$PPM_B" <<'PY'
import sys
header = b"P6\n# dark top-left pixel test\n4 4\n255\n"
# 16 pixels * 3 bytes = 48 bytes; pixel 0 starts with LF, SPACE, TAB, CR
pix_a = bytearray([0x0a, 0x20, 0x09, 0x0d, 0x20, 0x0a] + [0x11] * (48 - 6))
pix_b = bytearray(pix_a)
pix_b[0] = 0x0b  # change only the very first pixel byte (0x0a -> 0x0b)
open(sys.argv[1], "wb").write(header + pix_a)
open(sys.argv[2], "wb").write(header + pix_b)
PY

MOCK_PPM="$PPM_A"
as_gui() {
  if [ "${1:-}" = "grim" ]; then
    cat "$MOCK_PPM"
    return 0
  fi
  "$@"
}

# shellcheck disable=SC2034 # consumed by capture_output_hash
SESSION_TYPE="wayland"
# shellcheck disable=SC2034 # consumed by capture_output_hash
SCREEN_SAMPLE_MODE="sample"
# shellcheck disable=SC2034 # consumed by capture_output_hash
SCREEN_SAMPLE_BYTES=524288
declare -A INSTANCE_OUTPUT=( [1]="HDMI-A-1" )

expected_a=$(python3 - "$PPM_A" <<'PY'
import hashlib, sys
data = open(sys.argv[1], "rb").read()
# Header ends after "255\n"
body = data.split(b"255\n", 1)[1]
# 4x4 sample mode hashes top-left 2x2 (rows 0..1, first 2*3=6 bytes per row)
h = hashlib.sha256()
h.update(body[0:6])
h.update(body[12:18])
print(h.hexdigest())
PY
)
hash_a=$(capture_output_hash 1)
assert_eq "$expected_a" "$hash_a"

MOCK_PPM="$PPM_B"
hash_b=$(capture_output_hash 1)
assert_ne "$hash_a" "$hash_b"

# Restore default as_gui
as_gui() { "$@"; }

# ---- 5. CLEAN_RESET (INSTANCE_HEALTHY_SINCE) & non-blocking backoff ---

test_case "record_restart_instance: triggers non-blocking INSTANCE_BACKOFF_UNTIL without sleeping"
# shellcheck disable=SC2034 # consumed by record_restart_instance
RESTART_WINDOW=600
# shellcheck disable=SC2034 # consumed by record_restart_instance
MAX_RESTARTS=2
declare -A INSTANCE_RESTART_LOG=( [1]="" )
# shellcheck disable=SC2034 # consumed by record_restart_instance / instance_runtime_verdict
declare -A INSTANCE_LAST_HASH=( [1]="oldhash" )
# shellcheck disable=SC2034 # consumed by record_restart_instance / instance_runtime_verdict
declare -A INSTANCE_STALL_COUNT=( [1]=3 )
# shellcheck disable=SC2034 # consumed by record_restart_instance / instance_runtime_verdict
declare -A INSTANCE_FAIL_COUNT=( [1]=2 )
declare -A INSTANCE_FIRST_FRAME_SEEN=( [1]="yes" )
declare -A INSTANCE_HEALTHY_SINCE=( [1]=12345 )
declare -A INSTANCE_BACKOFF_UNTIL=( [1]=0 )
# shellcheck disable=SC2034 # consumed by instance_runtime_verdict
declare -A INSTANCE_PAUSED=( [1]="no" )
declare -A INSTANCE_DISPLAY_OFF=( [1]="no" )
# shellcheck disable=SC2034 # consumed by instance_runtime_verdict
declare -A INSTANCE_PID=( [1]="999" )
# shellcheck disable=SC2034 # consumed by instance_runtime_verdict
declare -A INSTANCE_WINDOW_ABSENT=( [1]="no" )
# shellcheck disable=SC2034 # consumed by instance_runtime_verdict
declare -A INSTANCE_ACTUAL_OUTPUT=( [1]="HDMI-A-1" )

SLEEP_CALLED=0
sleep() { SLEEP_CALLED=$((SLEEP_CALLED + 1)); }
stop_instance() { :; }
refresh_outputs() { return 0; }
LAUNCH_CALLS=0
launch_instance() { LAUNCH_CALLS=$((LAUNCH_CALLS + 1)); return 0; }
process_alive() { return 0; }
instance_placement_ok() { return 0; }

# 2 restarts stay within MAX_RESTARTS=2 (relaunch happens, no backoff).
record_restart_instance 1 >/dev/null
record_restart_instance 1 >/dev/null
assert_eq "2" "$LAUNCH_CALLS"
assert_eq "0" "${INSTANCE_BACKOFF_UNTIL[1]}"
assert_eq "0" "${INSTANCE_HEALTHY_SINCE[1]}"
assert_eq "no" "${INSTANCE_FIRST_FRAME_SEEN[1]}"

# 3rd restart exceeds MAX_RESTARTS=2 -> sets non-blocking backoff, does NOT sleep or launch.
now_before=$(date +%s)
record_restart_instance 1 >/dev/null
assert_eq "0" "$SLEEP_CALLED"
assert_eq "2" "$LAUNCH_CALLS"
[ "${INSTANCE_BACKOFF_UNTIL[1]}" -ge $((now_before + 295)) ] && _pass || _fail "backoff timestamp too low: ${INSTANCE_BACKOFF_UNTIL[1]}"
assert_eq "" "${INSTANCE_RESTART_LOG[1]}"

test_case "instance_runtime_verdict: reports 'backoff' while INSTANCE_BACKOFF_UNTIL > 0"
assert_eq "backoff" "$(instance_runtime_verdict 1)"

test_case "CLEAN_RESET: watchdog clears restart history via INSTANCE_HEALTHY_SINCE"
assert_succeeds "CLEAN_RESET uses INSTANCE_HEALTHY_SINCE" \
  grep -q 'now - INSTANCE_HEALTHY_SINCE\[\$id\]' "$SCRIPT"
unset -f sleep

# ---- 6. --doctor & --version with invalid config ----------------------

test_case "--version works cleanly even when config has bad MODE and missing URL2"
BAD_CONF="$TMPDIR_CORE/bad.conf"
cat > "$BAD_CONF" <<'CONF'
MODE="invalid-mode"
URL=""
MODE2="vlc"
URL2=""
GUI_USER=""
CONF
MOCK_CURL_RC=7
MOCK_CURL_STDOUT=""
export MOCK_CURL_RC MOCK_CURL_STDOUT
run_kiosk --config "$BAD_CONF" --version
assert_eq "0" "$LAST_RC"
assert_match '^[0-9]+\.[0-9]+\.[0-9]+$' "$LAST_STDOUT"

test_case "--doctor with invalid config does NOT abort under set -e and prints summary + errors"
run_kiosk --config "$BAD_CONF" --doctor
assert_ne "0" "$LAST_RC"
assert_match 'Doctor summary: [2-9][0-9]* error\(s\), [0-9]+ warning\(s\)' "$LAST_STDOUT"
assert_match '\[error\] MODE must be' "$LAST_STDOUT"
assert_match '\[error\] URL2 is required' "$LAST_STDOUT"
assert_match '\[error\] runtime config has errors' "$LAST_STDOUT"

# ---- 7. ensure_labwc_window_rules + no skipTaskbar + _heal_managed_labwc_rc_xml

test_case "ensure_labwc_window_rules: valid XML, keeps serverDecoration/skipWindowSwitcher, omits skipTaskbar"
# shellcheck disable=SC2034 # consumed by ensure_labwc_window_rules
SESSION_TYPE="wayland"
# shellcheck disable=SC2034 # consumed by ensure_labwc_window_rules
GUI_USER="testuser"
# shellcheck disable=SC2034 # consumed by ensure_labwc_window_rules
INSTANCES=(1 2)
# shellcheck disable=SC2034 # consumed by ensure_labwc_window_rules
INSTANCE_MODE=( [1]="chrome" [2]="vlc" )
# shellcheck disable=SC2034 # consumed by ensure_labwc_window_rules
INSTANCE_OUTPUT=( [1]="HDMI-A-1" [2]="HDMI-A-2" )
# shellcheck disable=SC2034 # consumed by ensure_labwc_window_rules
INSTANCE_CLASS=( [1]="kiosk-monitor-chrome-1" [2]="kiosk-monitor-vlc-2" )
# shellcheck disable=SC2034 # consumed by ensure_labwc_window_rules
OUTPUT="HDMI-A-1"
# shellcheck disable=SC2034 # consumed by ensure_labwc_window_rules
OUTPUT2="HDMI-A-2"

PKILL_LOG_FILE="$TMPDIR_CORE/pkill.log"
: > "$PKILL_LOG_FILE"
pkill() { printf '%s\n' "$*" >> "$PKILL_LOG_FILE"; return 0; }
gui_user_home() { printf '%s\n' "$TMPDIR_CORE/home"; }

rc_path="$TMPDIR_CORE/labwc/rc.xml"
KIOSK_LABWC_RC_XML="$rc_path" ensure_labwc_window_rules
assert_succeeds "generated rc.xml is valid XML" _validate_xml_file "$rc_path"
rc_content=$(cat "$rc_path")
assert_match '^<\?xml version="1\.0" encoding="UTF-8"\?>' "$(head -n 1 "$rc_path")"
assert_match 'identifier="kiosk-monitor-chrome-1"' "$rc_content"
assert_match 'title="kiosk-monitor-vlc-2"' "$rc_content"
assert_match 'serverDecoration="no"' "$rc_content"
assert_match 'skipWindowSwitcher="yes"' "$rc_content"
assert_no_match 'skipTaskbar' "$rc_content"

test_case "_heal_managed_labwc_rc_xml: heals broken v6.14.0 line-1-nudge + strips skipTaskbar + dismisses labnag"
broken_rc="$TMPDIR_CORE/labwc/broken-rc.xml"
cat > "$broken_rc" <<'XML'
<!-- kiosk-monitor: relayout-nudge: 2026-05-12T10:00:00.000000000 -->
<?xml version="1.0" encoding="UTF-8"?>
<!-- kiosk-monitor: managed rc.xml — remove this comment to opt out of auto-management -->
<labwc_config>
  <windowRules>
    <windowRule title="kiosk-monitor-vlc-2" serverDecoration="no" skipTaskbar="yes" skipWindowSwitcher="yes">
      <action name="MoveToOutput" output="HDMI-A-2"/>
    </windowRule>
  </windowRules>
</labwc_config>
XML
assert_fails "broken rc.xml invalid before heal" _validate_xml_file "$broken_rc"
: > "$PKILL_LOG_FILE"
heal_out=$(KIOSK_LABWC_RC_XML="$broken_rc" _heal_managed_labwc_rc_xml "testuser")
assert_succeeds "healed rc.xml valid XML" _validate_xml_file "$broken_rc"
assert_no_match 'skipTaskbar' "$(cat "$broken_rc")"
assert_match 'skipWindowSwitcher="yes"' "$(cat "$broken_rc")"
assert_match 'Healed broken labwc rc\.xml' "$heal_out"
assert_match '-x labnag' "$(cat "$PKILL_LOG_FILE")"
assert_match 'SIGHUP -u testuser -x labwc' "$(cat "$PKILL_LOG_FILE")"

test_case "_heal_managed_labwc_rc_xml: also strips skipTaskbar from already-valid managed rc.xml"
valid_skip_rc="$TMPDIR_CORE/labwc/valid-skip-rc.xml"
cat > "$valid_skip_rc" <<'XML'
<?xml version="1.0" encoding="UTF-8"?>
<!-- kiosk-monitor: managed rc.xml — remove this comment to opt out of auto-management -->
<labwc_config>
  <windowRules>
    <windowRule title="kiosk-monitor-vlc-2" serverDecoration="no" skipTaskbar="yes" skipWindowSwitcher="yes">
      <action name="MoveToOutput" output="HDMI-A-2"/>
    </windowRule>
  </windowRules>
</labwc_config>
XML
: > "$PKILL_LOG_FILE"
heal_out=$(KIOSK_LABWC_RC_XML="$valid_skip_rc" _heal_managed_labwc_rc_xml "testuser")
assert_succeeds "stripped rc.xml still valid XML" _validate_xml_file "$valid_skip_rc"
assert_no_match 'skipTaskbar' "$(cat "$valid_skip_rc")"
assert_match 'skipWindowSwitcher="yes"' "$(cat "$valid_skip_rc")"
assert_match 'removed skipTaskbar' "$heal_out"
assert_no_match '-x labnag' "$(cat "$PKILL_LOG_FILE")"

test_case "_heal_managed_labwc_rc_xml: ignores unmanaged rc.xml"
unmanaged_rc="$TMPDIR_CORE/labwc/unmanaged-rc.xml"
cat > "$unmanaged_rc" <<'XML'
<?xml version="1.0" encoding="UTF-8"?>
<labwc_config>
  <windowRules><windowRule title="mine" skipTaskbar="yes"/></windowRules>
</labwc_config>
XML
KIOSK_LABWC_RC_XML="$unmanaged_rc" _heal_managed_labwc_rc_xml "testuser" >/dev/null
assert_match 'skipTaskbar="yes"' "$(cat "$unmanaged_rc")"
unset -f pkill

# ---- 8. render_config_file / ensure_config_file persists CHROME_VIA_JSMPEG

test_case "render_config_file & ensure_config_file: persist CHROME_VIA_JSMPEG"
# Portable shim for BSD sed (macOS) when set_or_append_conf_value runs `sed -i <expr> <file>`.
if ! command sed --version >/dev/null 2>&1; then
  sed() {
    if [ "${1:-}" = "-i" ]; then
      shift
      command sed -i '' "$@"
    else
      command sed "$@"
    fi
  }
fi
# shellcheck disable=SC2034 # consumed by render_config_file / ensure_config_file
CONFIG_DIR="$TMPDIR_CORE/conf"
CONFIG_FILE="$CONFIG_DIR/kiosk-monitor.conf"
# shellcheck disable=SC2034 # consumed by render_config_file
DEFAULT_URL="http://frigate.local:5000/#birdseye"
reset_config_defaults
render_config_file
assert_succeeds "rendered config passes bash -n" bash -n "$CONFIG_FILE"
assert_succeeds "render_config_file writes CHROME_VIA_JSMPEG='auto'" grep -qxF "CHROME_VIA_JSMPEG='auto'" "$CONFIG_FILE"

ensure_config_file "http://frigate.local:5000/#birdseye" "pi" "chrome" "HDMI-A-1" "" "" "" "true"
assert_succeeds "updated config passes bash -n" bash -n "$CONFIG_FILE"
assert_succeeds "ensure_config_file persists CHROME_VIA_JSMPEG='true'" grep -qxF "CHROME_VIA_JSMPEG='true'" "$CONFIG_FILE"
unset -f sed 2>/dev/null || true

# ---- 9a. INSTANCE_MAX_MEM_MB RSS check helper -------------------------

test_case "_instance_tree_rss_mb: non-numeric / empty PID returns 0"
assert_eq "0" "$(_instance_tree_rss_mb "")"
assert_eq "0" "$(_instance_tree_rss_mb "not-a-pid")"

test_case "_instance_tree_rss_mb: sums process tree RSS in MiB and deduplicates shared roots"
# Run the exact embedded Python body from _instance_tree_rss_mb against a
# synthetic /proc tree so this exercises the real logic on both macOS and Linux.
rss_test_out=$(python3 - "$SCRIPT" <<'PY'
import builtins, io, os, re, sys

src = open(sys.argv[1], "r", encoding="utf-8").read()
m = re.search(r"_instance_tree_rss_mb\(\) \{.*?<<'PY'.*?\n(.*?)\nPY\n", src, re.S)
assert m, "could not locate _instance_tree_rss_mb python block"
py_code = m.group(1)

fake_proc = {
    "100": "Name:\tchromium\nPPid:\t1\nVmRSS:\t10240 kB\n",
    "101": "Name:\trenderer\nPPid:\t100\nVmRSS:\t20480 kB\n",
    "102": "Name:\tgpu\nPPid:\t101\nVmRSS:\t30720 kB\n",
    "200": "Name:\tunrelated\nPPid:\t1\nVmRSS:\t99999 kB\n",
}

orig_listdir = os.listdir
orig_open = builtins.open
buf = io.StringIO()
orig_stdout, orig_argv = sys.stdout, sys.argv
try:
    os.listdir = lambda p: list(fake_proc.keys()) if p == "/proc" else orig_listdir(p)
    def fake_open(p, *a, **kw):
        if isinstance(p, str) and p.startswith("/proc/") and p.endswith("/status"):
            pid = p.split("/")[2]
            if pid in fake_proc:
                return io.StringIO(fake_proc[pid])
            raise FileNotFoundError(p)
        return orig_open(p, *a, **kw)
    builtins.open = fake_open
    sys.stdout = buf
    # Pass duplicate root 100 and child 101 to verify dedup: (10240+20480+30720)//1024 = 60 MiB
    sys.argv = ["_", "100", "101", "100"]
    exec(compile(py_code, "<_instance_tree_rss_mb>", "exec"), {})
finally:
    os.listdir = orig_listdir
    builtins.open = orig_open
    sys.stdout = orig_stdout
    sys.argv = orig_argv
print(buf.getvalue().strip())
PY
)
assert_eq "60" "$rss_test_out"

if [ -d /proc ]; then
  test_case "_instance_tree_rss_mb: live /proc check returns positive MiB for current shell"
  live_rss=$(_instance_tree_rss_mb "$$")
  assert_match '^[0-9]+$' "$live_rss"
  [ "$live_rss" -ge 1 ] && _pass || _fail "expected >=1 MiB on Linux /proc, got $live_rss"
fi

# ---- 9b. RESTART_SCHEDULE window + stagger logic ----------------------

test_case "_should_scheduled_recycle: honors uptime guard, window, daily dedup, and instance-2 stagger"
declare -A INSTANCE_LAST_RECYCLE_DAY=()
# shellcheck disable=SC2034 # consumed by _should_scheduled_recycle
RESTART_SCHEDULE="03:00"
assert_fails "uptime < 300s skipped" _should_scheduled_recycle 1 120 "2026-12-06" "03:00" "10"
assert_succeeds "instance 1 recycles inside window" _should_scheduled_recycle 1 600 "2026-12-06" "03:00" "10"
assert_fails "instance 2 staggered +60s (not yet due at 03:00:30)" _should_scheduled_recycle 2 600 "2026-12-06" "03:00" "30"
assert_succeeds "instance 2 due at 03:01:05" _should_scheduled_recycle 2 600 "2026-12-06" "03:01" "05"
assert_fails "past 10-min window (03:11:00)" _should_scheduled_recycle 1 600 "2026-12-06" "03:11" "00"
# shellcheck disable=SC2034 # consumed by _should_scheduled_recycle
INSTANCE_LAST_RECYCLE_DAY[1]="2026-12-06"
assert_fails "already recycled today" _should_scheduled_recycle 1 600 "2026-12-06" "03:02" "00"
# Midnight wrap: schedule 23:59, instance 2 staggers to 00:00 next day.
# shellcheck disable=SC2034 # consumed by _should_scheduled_recycle
RESTART_SCHEDULE="23:59"
assert_succeeds "midnight wrap stagger for instance 2" _should_scheduled_recycle 2 600 "2026-12-07" "00:00" "30"

# ---- 9c. DISPLAY_OFF_AT / DISPLAY_ON_AT window logic ------------------

test_case "_is_in_display_off_window: overnight window (22:00 -> 06:00)"
assert_succeeds "22:00 inclusive start" _is_in_display_off_window "22:00" "06:00" "22:00"
assert_succeeds "23:30 inside overnight" _is_in_display_off_window "22:00" "06:00" "23:30"
assert_succeeds "02:15 inside overnight" _is_in_display_off_window "22:00" "06:00" "02:15"
assert_fails "06:00 exclusive end" _is_in_display_off_window "22:00" "06:00" "06:00"
assert_fails "12:00 outside overnight" _is_in_display_off_window "22:00" "06:00" "12:00"

test_case "_is_in_display_off_window: daytime window (13:00 -> 15:00)"
assert_succeeds "13:00 inclusive start" _is_in_display_off_window "13:00" "15:00" "13:00"
assert_succeeds "14:30 inside daytime" _is_in_display_off_window "13:00" "15:00" "14:30"
assert_fails "15:00 exclusive end" _is_in_display_off_window "13:00" "15:00" "15:00"
assert_fails "12:59 before daytime" _is_in_display_off_window "13:00" "15:00" "12:59"

test_case "_is_in_display_off_window: rejects equal, empty, or invalid times"
assert_fails "equal times" _is_in_display_off_window "22:00" "22:00" "22:00"
assert_fails "empty off time" _is_in_display_off_window "" "06:00" "23:00"
assert_fails "invalid HH:MM" _is_in_display_off_window "25:99" "06:00" "23:00"

test_case "instance_runtime_verdict: reports display-off when INSTANCE_DISPLAY_OFF=yes"
INSTANCE_DISPLAY_OFF[1]="yes"
assert_eq "display-off" "$(instance_runtime_verdict 1)"
# shellcheck disable=SC2034 # reset global state
INSTANCE_DISPLAY_OFF[1]="no"

# ---- 9d. CHROME_SCALE / CHROME_EXTRA_ARGS / IGNORE_TLS_ERRORS / CDP ---

test_case "build_chrome_flags: assembles CHROME_SCALE, IGNORE_TLS_ERRORS, CHROME_EXTRA_ARGS (last), CDP offset"
chromium_distro_features() { printf '\n'; }
ensure_frigate_extension() { return 1; }
# shellcheck disable=SC2034 # consumed by build_chrome_flags
SESSION_TYPE="x11"
# shellcheck disable=SC2034 # consumed by build_chrome_flags
INSTANCE_CLASS=( [1]="kiosk-monitor-chrome-1" [2]="kiosk-monitor-chrome-2" )
# shellcheck disable=SC2034 # consumed by build_chrome_flags
DEVTOOLS_AUTO_OPEN="false"
# shellcheck disable=SC2034 # consumed by build_chrome_flags
DEVTOOLS_REMOTE_PORT="9222"
# shellcheck disable=SC2034 # consumed by build_chrome_flags
IGNORE_TLS_ERRORS="true"
# shellcheck disable=SC2034 # consumed by build_chrome_flags
CHROME_SCALE="1.5"
# shellcheck disable=SC2034 # consumed by build_chrome_flags
CHROME_EXTRA_ARGS="--mute-audio --disable-gpu-vsync"

declare -a FLAGS1=() FLAGS2=()
build_chrome_flags 1 FLAGS1 "$TMPDIR_CORE/p1" 0 0 1920 1080
build_chrome_flags 2 FLAGS2 "$TMPDIR_CORE/p2" 1920 0 1920 1080
j1=" ${FLAGS1[*]} "
j2=" ${FLAGS2[*]} "

assert_match ' --ozone-platform=x11 ' "$j1"
assert_match ' --ignore-certificate-errors ' "$j1"
assert_match ' --force-device-scale-factor=1\.5 ' "$j1"
assert_match ' --remote-debugging-port=9222 ' "$j1"
assert_match ' --remote-debugging-port=9223 ' "$j2"
# Extra args must be placed LAST so operator overrides win.
assert_eq "--disable-gpu-vsync" "${FLAGS1[${#FLAGS1[@]}-1]}"
assert_eq "--mute-audio" "${FLAGS1[${#FLAGS1[@]}-2]}"

# ---- 9e. --status --json valid JSON + password masking ----------------

test_case "--status --json: emits valid JSON with runtime RSS and masks FRIGATE_PASSWORD as ***"
STATUS_STATE="$TMPDIR_CORE/status.state"
cat > "$STATUS_STATE" <<EOF
STATE_TIME=$(date +%s)
STATE_VERSION=6.15.0
STATE_IDS=1
STATE_1_MODE=chrome
STATE_1_TARGET=HDMI-A-1
STATE_1_ACTUAL=HDMI-A-1
STATE_1_WINDOW=mapped
STATE_1_HEALTH_FAILS=0
STATE_1_STALL=0
STATE_1_RSS_MB=420
STATE_1_VERDICT=healthy
EOF
STATUS_CONF="$TMPDIR_CORE/status.conf"
cat > "$STATUS_CONF" <<EOF
MODE="chrome"
URL="https://frigate.local:8971/#birdseye"
OUTPUT="HDMI-A-1"
GUI_USER=""
FRIGATE_USER="viewer"
FRIGATE_PASSWORD="super-secret-password"
IGNORE_TLS_ERRORS="true"
CHROME_SCALE="1.25"
INSTANCE_MAX_MEM_MB="1024"
RESTART_SCHEDULE="03:00"
DISPLAY_OFF_AT="22:00"
DISPLAY_ON_AT="06:00"
SERVICE_MEMORY_MAX="2G"
STATE_FILE="$STATUS_STATE"
EOF

run_kiosk --config "$STATUS_CONF" --status --json
assert_eq "0" "$LAST_RC"
assert_no_match 'super-secret-password' "$LAST_STDOUT"
assert_no_match 'super-secret-password' "$LAST_STDERR"

json_check=$(KM_JSON="$LAST_STDOUT" python3 - <<'PY'
import json, os
d = json.loads(os.environ["KM_JSON"])
assert d["frigate"]["auth_user"] == "viewer", d["frigate"]
assert d["frigate"]["auth_password"] == "***", d["frigate"]
assert d["frigate"]["ignore_tls_errors"] is True, d["frigate"]
assert d["limits"]["instance_max_mem_mb"] == 1024, d["limits"]
assert d["limits"]["service_memory_max"] == "2G", d["limits"]
assert d["limits"]["chrome_scale"] == "1.25", d["limits"]
assert d["schedules"]["restart_schedule"] == "03:00", d["schedules"]
assert d["schedules"]["display_off_at"] == "22:00", d["schedules"]
assert d["schedules"]["display_on_at"] == "06:00", d["schedules"]
assert d["instances"][0]["runtime"]["rss_mb"] == 420, d["instances"]
assert d["instances"][0]["runtime"]["verdict"] == "healthy", d["instances"]
print("OK")
PY
)
assert_eq "OK" "$json_check"

# ---- 9f. write_service_unit with SERVICE_MEMORY_MAX -------------------

test_case "write_service_unit: emits MemoryMax + OOMPolicy=continue when SERVICE_MEMORY_MAX is set"
# shellcheck disable=SC2034 # consumed by write_service_unit
INSTALL_DIR="/usr/local/bin"
# shellcheck disable=SC2034 # consumed by write_service_unit
SERVICE_PATH="$TMPDIR_CORE/kiosk-monitor.service"
# shellcheck disable=SC2034 # consumed by write_service_unit
SERVICE_MEMORY_MAX="2G"
write_service_unit "spbe" "/run/user/1000" "wayland-0" "$SERVICE_PATH" ""
unit_text=$(cat "$SERVICE_PATH")
assert_succeeds "User=spbe present" grep -qxF "User=spbe" "$SERVICE_PATH"
assert_succeeds "Environment=GUI_USER=spbe present" grep -qxF "Environment=GUI_USER=spbe" "$SERVICE_PATH"
assert_succeeds "MemoryMax=2G present" grep -qxF "MemoryMax=2G" "$SERVICE_PATH"
assert_succeeds "OOMPolicy=continue present" grep -qxF "OOMPolicy=continue" "$SERVICE_PATH"
assert_no_match '%i' "$unit_text"

test_case "write_service_unit: omits MemoryMax / OOMPolicy when SERVICE_MEMORY_MAX is empty"
# shellcheck disable=SC2034 # consumed by write_service_unit
SERVICE_MEMORY_MAX=""
write_service_unit "spbe" "/run/user/1000" "wayland-0" "$SERVICE_PATH" ""
unit_text=$(cat "$SERVICE_PATH")
assert_no_match 'MemoryMax=' "$unit_text"
assert_no_match 'OOMPolicy=' "$unit_text"
