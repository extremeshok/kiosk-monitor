#!/usr/bin/env bash
# Offline feature and security tests for v6.16.0:
#   1. Cross-NVR reliability & security:
#      - health_check_instance HTTP 401/403 acceptance (HEALTH_ACCEPT_AUTH_REQUIRED)
#      - _redact_url_credentials, _redact_url_list, _url_is_safe_arg
#      - STALL_RETRIES=0 / VLC_STALL_RETRIES=0 survival & instance_runtime_verdict
#      - --doctor UniFi Protect rtsps://...:7441/...?enableSrtp warning hint
#   2. Playlist rotation:
#      - URL_LIST / URL_LIST_2 parsing & setup_instances
#      - build_chrome_flags internal localhost CDP vs explicit DEVTOOLS_REMOTE_PORT
#      - Live local Python TCP/WebSocket mock server testing _chrome_cdp_navigate
#        (DevToolsActivePort, no Origin header, Page.navigate) + _rotate_playlist_instance
#      - ensure_frigate_extension manifest scoping on mixed playlists (Frigate | Grafana)
#      - --status --json playlist fields & --doctor playlist vs stall-window warning
#   3. Remote config sync security & lifecycle:
#      - _parse_remote_config strict KEY=VALUE & flat JSON -> NUL-delimited allowlist
#      - Hard security rejections (denylisted keys, shell expansion, disallowed schemes)
#      - Transport & rollout (HTTPS-only default, {hostname} sanitization, SHA256,
#        ETag 304 no-op, canonical effective-hash no-op, auth stdin, atomic 0600 cache,
#        offline fallback, --status --json remote_config fields)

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
  _frigate_extract_origin \
  _frigate_api_get \
  _frigate_verify_origin \
  is_frigate_birdseye_url \
  is_frigate_url \
  _load_frigate_credentials \
  _valid_hhmm \
  apply_frigate_smart_defaults \
  _sanitize_uint_var \
  _normalize_tristate_var \
  normalize_config_values \
  main_init \
  regex_escape \
  js_escape \
  derive_match_pattern \
  ensure_frigate_extension \
  write_waiting_page \
  chromium_distro_features \
  merge_chromium_features \
  build_chrome_flags \
  _chrome_cdp_navigate \
  _rotate_playlist_instance \
  instance_runtime_verdict \
  write_runtime_state \
  _warn_runtime_state_once \
  vlc_rtsp_health_enabled \
  probe_rtsp_url \
  health_check_instance \
  setup_instances \
  _url_looks_like_media_for_vlc \
  _validate_instance_url \
  validate_runtime_config \
  _curl_cfg_escape \
  _discover_http_get \
  _doctor_check_vlc_rtsp_streams \
  _expand_remote_config_url \
  _parse_remote_config \
  _apply_remote_parsed_file \
  _remote_config_cache_dir \
  _remote_config_atomic_write \
  _remote_config_write_meta \
  _remote_config_verify_sha256 \
  _remote_config_fetch_and_validate \
  _remote_config_save_cache \
  _apply_remote_config_overlay \
  _doctor_check_playlist

TMPDIR_V616=$(mktemp -d -t kiosk-v616-tests-XXXXXX)
MOCKBIN="$TMPDIR_V616/bin"
mkdir -p "$MOCKBIN"
CDP_SERVER_PID=""
cleanup_v616() {
  if [ -n "${CDP_SERVER_PID:-}" ]; then
    kill "$CDP_SERVER_PID" 2>/dev/null || true
    wait "$CDP_SERVER_PID" 2>/dev/null || true
  fi
  rm -rf "$TMPDIR_V616"
  _summary
}
trap cleanup_v616 EXIT

# Offline curl shim supporting health checks, remote config sync, and default offline fail.
cat > "$MOCKBIN/curl" <<'SHIM'
#!/usr/bin/env bash
mode="${MOCK_CURL_MODE:-offline}"
url="${@: -1}"
if [ -n "${MOCK_CURL_ARGV_LOG:-}" ]; then
  printf '%s\n' "$*" >> "$MOCK_CURL_ARGV_LOG"
fi
has_k_stdin=0; hdr_out=""; body_out=""
prev=""
for arg in "$@"; do
  case "$prev" in
    -K|--config) [ "$arg" = "-" ] && has_k_stdin=1 ;;
    -D) hdr_out="$arg" ;;
    -o) body_out="$arg" ;;
  esac
  prev="$arg"
done
stdin_data=""
if [ "$has_k_stdin" -eq 1 ]; then
  stdin_data=$(cat)
  if [ -n "${MOCK_CURL_STDIN_LOG:-}" ]; then
    printf 'URL=%s\n%s\n---\n' "$url" "$stdin_data" >> "$MOCK_CURL_STDIN_LOG"
  fi
fi

case "$mode" in
  health)
    if [ -n "${MOCK_HEALTH_FAIL_PATTERN:-}" ] && [[ "$url" == *"$MOCK_HEALTH_FAIL_PATTERN"* ]]; then
      printf '503'
      exit 0
    fi
    if [ "${MOCK_CURL_RC:-0}" -ne 0 ]; then
      printf '%s' "${MOCK_CURL_STDOUT:-000}"
      exit "${MOCK_CURL_RC}"
    fi
    printf '%s' "${MOCK_CURL_STDOUT:-200}"
    exit 0
    ;;
  remote)
    if [ "${MOCK_REMOTE_RC:-0}" -ne 0 ]; then
      exit "${MOCK_REMOTE_RC}"
    fi
    if [ -n "${MOCK_REMOTE_MATCH_ETAG:-}" ] \
       && [[ "${stdin_data//\\\"/\"}" == *"If-None-Match: ${MOCK_REMOTE_MATCH_ETAG}"* ]]; then
      [ -n "$hdr_out" ] && printf 'HTTP/1.1 304 Not Modified\r\nETag: %s\r\n\r\n' "$MOCK_REMOTE_MATCH_ETAG" > "$hdr_out"
      printf '304'
      exit 0
    fi
    if [ -n "$hdr_out" ]; then
      printf '%b' "${MOCK_REMOTE_HEADERS:-HTTP/1.1 200 OK\r\n\r\n}" > "$hdr_out"
    fi
    if [ -n "$body_out" ] && [ -n "${MOCK_REMOTE_BODY_FILE:-}" ] && [ -f "$MOCK_REMOTE_BODY_FILE" ]; then
      cp "$MOCK_REMOTE_BODY_FILE" "$body_out"
    fi
    printf '%s' "${MOCK_REMOTE_CODE:-200}"
    exit 0
    ;;
  discover-ok)
    printf '{"ok":true}\n'
    exit 0
    ;;
  frigate-probe)
    has_w=0
    for arg in "$@"; do
      [ "$arg" = "-w" ] && has_w=1
    done
    case "$url" in
      http://coldboot-frigate.lan:5000/api/version)
        if [ "${MOCK_FRIGATE_ONLINE:-no}" = "yes" ]; then
          printf '0.18.2\n'
          exit 0
        fi
        exit 7 ;;
      http://coldboot-frigate.lan:5000/*)
        [ "${MOCK_FRIGATE_ONLINE:-no}" = "yes" ] && exit 22
        exit 7 ;;
      http://non-frigate-http.lan:5000/*)
        [ "$has_w" -eq 1 ] && { printf '404'; exit 0; }
        exit 22 ;;
      *) exit 7 ;;
    esac
    ;;
  *)
    exit 7
    ;;
esac
SHIM

cat > "$MOCKBIN/ffprobe" <<'SHIM'
#!/usr/bin/env bash
exit "${MOCK_FFPROBE_RC:-1}"
SHIM

cat > "$MOCKBIN/hostname" <<'SHIM'
#!/usr/bin/env bash
if [ -n "${MOCK_HOSTNAME:-}" ]; then
  printf '%s\n' "$MOCK_HOSTNAME"
  exit 0
fi
printf 'kiosk-node-01\n'
SHIM

chmod +x "$MOCKBIN/curl" "$MOCKBIN/ffprobe" "$MOCKBIN/hostname"
export PATH="$MOCKBIN:$PATH"

# Constants referenced by reset_config_defaults / write_runtime_state.
# shellcheck disable=SC2034
DEFAULT_BASE_URL="https://example.invalid"
# shellcheck disable=SC2034
DEFAULT_URL="http://frigate.local:5000/#birdseye"
# shellcheck disable=SC2034
LOG_DEFAULT="$TMPDIR_V616/kiosk.log"
# shellcheck disable=SC2034
SCRIPT_VERSION="6.16.0"
# shellcheck disable=SC2034
CONFIG_FILE="$TMPDIR_V616/local.conf"
# shellcheck disable=SC2034
STATE_WRITE_WARNED=""
declare -A _FRIGATE_ORIGIN_CACHE=()

LOGGED=()
log() { LOGGED+=("$*"); }
log_instance() { local id=$1; shift; LOGGED+=("[$id] $*"); }
debug_instance() { :; }
as_gui() { "$@"; }
process_alive() { [ "${MOCK_PROC_ALIVE:-yes}" = "yes" ]; }
instance_placement_ok() { return 0; }
RECORDED_RESTARTS=0
record_restart_instance() { RECORDED_RESTARTS=$((RECORDED_RESTARTS + 1)); }

# ======================================================================
# 1. Cross-NVR reliability & security
# ======================================================================

test_case "health_check_instance: accepts HTTP 401 and 403 when HEALTH_ACCEPT_AUTH_REQUIRED=true"
declare -A INSTANCE_MODE=( [1]="chrome" )
declare -A INSTANCE_URL=( [1]="https://unifi.local/protect/liveview" )
declare -A INSTANCE_ACTIVE_URL=( [1]="" )
ARGV_LOG="$TMPDIR_V616/health-argv.log"
: > "$ARGV_LOG"
export MOCK_CURL_MODE="health" MOCK_CURL_RC=0 MOCK_CURL_ARGV_LOG="$ARGV_LOG"
HEALTH_ACCEPT_AUTH_REQUIRED="true"

MOCK_CURL_STDOUT="401" export MOCK_CURL_STDOUT
assert_succeeds "HTTP 401 accepted" health_check_instance 1
assert_match ' -- https://unifi\.local/protect/liveview' "$(cat "$ARGV_LOG")"

MOCK_CURL_STDOUT="403" export MOCK_CURL_STDOUT
assert_succeeds "HTTP 403 accepted" health_check_instance 1

test_case "health_check_instance: rejects HTTP 401 and 403 when HEALTH_ACCEPT_AUTH_REQUIRED=false"
HEALTH_ACCEPT_AUTH_REQUIRED="false"
MOCK_CURL_STDOUT="401" export MOCK_CURL_STDOUT
assert_fails "HTTP 401 rejected" health_check_instance 1
MOCK_CURL_STDOUT="403" export MOCK_CURL_STDOUT
assert_fails "HTTP 403 rejected" health_check_instance 1

test_case "health_check_instance: rejects 500, 502, and 000 even when HEALTH_ACCEPT_AUTH_REQUIRED=true"
# shellcheck disable=SC2034 # read by health_check_instance
HEALTH_ACCEPT_AUTH_REQUIRED="true"
MOCK_CURL_STDOUT="500" export MOCK_CURL_STDOUT
assert_fails "HTTP 500 rejected" health_check_instance 1
MOCK_CURL_STDOUT="502" export MOCK_CURL_STDOUT
assert_fails "HTTP 502 rejected" health_check_instance 1
MOCK_CURL_RC=7 MOCK_CURL_STDOUT="000" export MOCK_CURL_RC MOCK_CURL_STDOUT
assert_fails "curl failure 000 rejected" health_check_instance 1
MOCK_CURL_RC=0 MOCK_CURL_STDOUT="200" export MOCK_CURL_RC MOCK_CURL_STDOUT
unset MOCK_CURL_ARGV_LOG

test_case "_redact_url_credentials: redacts user:pass@ and sensitive query params while preserving clean URLs"
assert_eq "rtsp://***@192.168.1.50:8554/birdseye" \
  "$(_redact_url_credentials "rtsp://admin:s3cr3t@192.168.1.50:8554/birdseye")"
assert_eq "https://***@nvr.local:8971/#birdseye" \
  "$(_redact_url_credentials "https://viewer:p@ss:w0rd@nvr.local:8971/#birdseye")"
assert_eq "https://dash.local/view?group=ops&token=***&api_key=***&mode=kiosk#top" \
  "$(_redact_url_credentials "https://dash.local/view?group=ops&token=tok123&api_key=key456&mode=kiosk#top")"
assert_eq "https://api.local/x?API_KEY=***&access_token=***&password=***&secret=***" \
  "$(_redact_url_credentials "https://api.local/x?API_KEY=A1&access_token=B2&password=C3&secret=D4")"
assert_eq "http://frigate.local:5000/#birdseye" \
  "$(_redact_url_credentials "http://frigate.local:5000/#birdseye")"
assert_eq "http://go2rtc.local:1984/stream.html?src=cam1&mode=webrtc,mse" \
  "$(_redact_url_credentials "http://go2rtc.local:1984/stream.html?src=cam1&mode=webrtc,mse")"

test_case "_redact_url_list: redacts credentials and tokens across pipe-delimited lists"
assert_eq "https://***@a.local/1?token=***|http://b.local/2?group=main&api_key=***" \
  "$(_redact_url_list " https://u:p@a.local/1?token=abc | http://b.local/2?group=main&api_key=xyz ")"

test_case "_url_is_safe_arg: rejects leading '-', control chars, spaces, and empty string"
assert_succeeds "clean https URL" _url_is_safe_arg "https://example.local:8443/path?a=1#frag"
assert_succeeds "clean rtsp URL" _url_is_safe_arg "rtsp://192.168.1.10:7447/token123"
assert_fails "empty string" _url_is_safe_arg ""
assert_fails "leading dash flag" _url_is_safe_arg "-o/tmp/pwn"
assert_fails "leading double-dash flag" _url_is_safe_arg "--gpu-launcher=id"
assert_fails "embedded space" _url_is_safe_arg "https://example.local/a b"
assert_fails "embedded tab" _url_is_safe_arg $'https://example.local/a\tb'
assert_fails "embedded newline" _url_is_safe_arg $'https://example.local/a\nb'
assert_fails "embedded CR" _url_is_safe_arg $'https://example.local/a\rb'

test_case "STALL_RETRIES=0 & VLC_STALL_RETRIES=0: survive normalize_config_values and disable stalling verdict"
reset_config_defaults
STALL_RETRIES=0
VLC_STALL_RETRIES=0
norm_err=$(normalize_config_values 2>&1)
assert_eq "0" "$STALL_RETRIES"
assert_eq "0" "$VLC_STALL_RETRIES"
assert_eq "" "$norm_err"

declare -A INSTANCE_DISPLAY_OFF=( [1]="no" )
declare -A INSTANCE_PAUSED=( [1]="no" )
declare -A INSTANCE_BACKOFF_UNTIL=( [1]=0 )
declare -A INSTANCE_PID=( [1]=12345 )
declare -A INSTANCE_WINDOW_ABSENT=( [1]="no" )
declare -A INSTANCE_FAIL_COUNT=( [1]=0 )
declare -A INSTANCE_STALL_COUNT=( [1]=50 )
declare -A INSTANCE_STALL_THRESHOLD=( [1]=0 )
declare -A INSTANCE_ON_WAITING_PAGE=( [1]="no" )
MOCK_PROC_ALIVE="yes"
assert_eq "healthy" "$(instance_runtime_verdict 1)"

INSTANCE_STALL_THRESHOLD[1]=3
INSTANCE_STALL_COUNT[1]=2
assert_eq "stalling" "$(instance_runtime_verdict 1)"

test_case "--doctor: warns on UniFi Protect rtsps://...:7441/...?enableSrtp and skips warning on rtsp://:7447"
DOC_WARNS=()
DOC_OKS=()
DOC_ERRS=()
doctor_ok() { DOC_OKS+=("$*"); }
doctor_warn() { DOC_WARNS+=("$*"); }
doctor_error() { DOC_ERRS+=("$*"); }

INSTANCES=( 1 )
INSTANCE_MODE=( [1]="vlc" )
INSTANCE_URL=( [1]="rtsps://192.168.1.10:7441/AbCdEf123456?enableSrtp" )
# shellcheck disable=SC2034 # consumed by vlc_rtsp_health_enabled
HEALTH_RTSP="false"
_doctor_check_vlc_rtsp_streams
assert_match 'UniFi Protect URL uses rtsps://\.\.\.:7441/\.\.\.\?enableSrtp' "${DOC_WARNS[*]}"
assert_match 'rtsp://<host>:7447/<token>' "${DOC_WARNS[*]}"

DOC_WARNS=()
INSTANCE_URL=( [1]="rtsp://192.168.1.10:7447/AbCdEf123456" )
_doctor_check_vlc_rtsp_streams
assert_no_match 'UniFi Protect URL uses' "${DOC_WARNS[*]}"

# Subprocess --doctor end-to-end check (100% offline with mocked curl/ffprobe)
UNIFI_DOC_CONF="$TMPDIR_V616/unifi-doctor.conf"
cat > "$UNIFI_DOC_CONF" <<'CONF'
MODE="vlc"
URL="rtsps://192.168.1.10:7441/TokAbc123?enableSrtp"
HEALTH_RTSP="false"
GUI_USER=""
CONF
export MOCK_CURL_MODE="offline"
run_kiosk --config "$UNIFI_DOC_CONF" --doctor
assert_match '\[warn\].*UniFi Protect URL uses rtsps://\.\.\.:7441/\.\.\.\?enableSrtp' "$LAST_STDOUT"
assert_match '7441 -> 7447' "$LAST_STDOUT"

# ======================================================================
# 2. Playlist rotation
# ======================================================================

test_case "URL_LIST & URL_LIST_2: pipe-delimited parsing, setup_instances, and _instance_playlist_active"
reset_config_defaults
MODE="chrome"
URL="http://fallback.local/"
URL_LIST=" https://dash1.local/a | | https://dash2.local/b | https://dash3.local/c "
URL_ROTATE_INTERVAL=45
MODE2="chrome"
URL2="http://fallback2.local/"
URL_LIST_2="https://noc1.local/ | https://noc2.local/"
URL_ROTATE_INTERVAL_2=60
# shellcheck disable=SC2034 # consumed by setup_instances
PROFILE_RUNTIME_ROOT="$TMPDIR_V616/profiles"

declare -A INSTANCE_URL_LIST=() INSTANCE_ROTATE_INTERVAL=() INSTANCE_ACTIVE_URL=() \
  INSTANCE_PLAYLIST_LEN=() INSTANCE_PLAYLIST_IDX=() INSTANCE_NEXT_ROTATE=() \
  INSTANCE_FRIGATE_MATCHES=() INSTANCE_OUTPUT=() INSTANCE_FORCE_RESOLUTION=() \
  INSTANCE_FORCE_ROTATION=() INSTANCE_LAST_HASH=() INSTANCE_FIRST_FRAME_SEEN=() \
  INSTANCE_HEALTHY_SINCE=() INSTANCE_RESTART_LOG=() INSTANCE_OUTPUT_MISS=() \
  INSTANCE_NO_WINDOW_COUNT=() INSTANCE_IS_FRIGATE=() INSTANCE_JSMPEG=() \
  INSTANCE_JSMPEG_REASON=() INSTANCE_RSS_MB=() INSTANCE_LAST_RECYCLE_DAY=() \
  INSTANCE_CLASS=() INSTANCE_PROFILE_DIR=() INSTANCE_MATCH=()

setup_instances
assert_eq "3" "${INSTANCE_PLAYLIST_LEN[1]}"
assert_eq "https://dash1.local/a" "${INSTANCE_URL[1]}"
assert_eq "https://dash1.local/a" "${INSTANCE_ACTIVE_URL[1]}"
assert_eq "0" "${INSTANCE_PLAYLIST_IDX[1]}"
assert_eq "45" "${INSTANCE_ROTATE_INTERVAL[1]}"
assert_eq "2" "${INSTANCE_PLAYLIST_LEN[2]}"
assert_eq "https://noc1.local/" "${INSTANCE_URL[2]}"
assert_eq "60" "${INSTANCE_ROTATE_INTERVAL[2]}"
assert_succeeds "instance 1 playlist active" _instance_playlist_active 1
assert_succeeds "instance 2 playlist active" _instance_playlist_active 2

# Inactive cases: interval=0, single URL, or vlc mode.
INSTANCE_ROTATE_INTERVAL[2]=0
assert_fails "interval=0 disables playlist" _instance_playlist_active 2
INSTANCE_ROTATE_INTERVAL[2]=60
INSTANCE_PLAYLIST_LEN[2]=1
assert_fails "single slide disables playlist" _instance_playlist_active 2
INSTANCE_PLAYLIST_LEN[2]=2
INSTANCE_MODE[2]="vlc"
assert_fails "vlc mode disables playlist" _instance_playlist_active 2
INSTANCE_MODE[2]="chrome"

test_case "build_chrome_flags: playlist enables localhost-only CDP without --remote-allow-origins=*, preserves explicit port"
chromium_distro_features() { printf '\n'; }
# Disable extension loading for this flag test by leaving Frigate knobs blank.
FRIGATE_BIRDSEYE_AUTO_FILL="false"
FRIGATE_HIDE_CHROME="false"
FRIGATE_DARK_MODE=""
FRIGATE_THEME=""
CHROME_VIA_JSMPEG="false"
FRIGATE_USER=""
FRIGATE_PASSWORD=""
# shellcheck disable=SC2034
SESSION_TYPE="wayland"
# shellcheck disable=SC2034
DEVTOOLS_AUTO_OPEN="false"
DEVTOOLS_REMOTE_PORT=""

declare -a PL_FLAGS=()
build_chrome_flags 1 PL_FLAGS "$TMPDIR_V616/p1" 0 0 1920 1080
pl_joined=" ${PL_FLAGS[*]} "
assert_match ' --remote-debugging-port=0 ' "$pl_joined"
assert_match ' --remote-debugging-address=127\.0\.0\.1 ' "$pl_joined"
assert_no_match '--remote-allow-origins=' "$pl_joined"

# Explicit DEVTOOLS_REMOTE_PORT takes precedence (with per-instance offset).
DEVTOOLS_REMOTE_PORT="9222"
declare -a EX_FLAGS1=() EX_FLAGS2=()
build_chrome_flags 1 EX_FLAGS1 "$TMPDIR_V616/p1" 0 0 1920 1080
build_chrome_flags 2 EX_FLAGS2 "$TMPDIR_V616/p2" 1920 0 1920 1080
assert_match ' --remote-debugging-port=9222 ' " ${EX_FLAGS1[*]} "
assert_no_match ' --remote-debugging-port=0 ' " ${EX_FLAGS1[*]} "
assert_match ' --remote-debugging-port=9223 ' " ${EX_FLAGS2[*]} "

# Inactive playlist + empty DEVTOOLS_REMOTE_PORT adds no remote-debugging flags.
DEVTOOLS_REMOTE_PORT=""
INSTANCE_PLAYLIST_LEN[2]=1
declare -a NO_CDP_FLAGS=()
build_chrome_flags 2 NO_CDP_FLAGS "$TMPDIR_V616/p2" 1920 0 1920 1080
assert_no_match '--remote-debugging-port' " ${NO_CDP_FLAGS[*]} "

test_case "_chrome_cdp_navigate: live local Python TCP/WebSocket mock server (DevToolsActivePort, no Origin, Page.navigate)"
CDP_PORT_FILE="$TMPDIR_V616/cdp-server-port"
CDP_EVENTS_FILE="$TMPDIR_V616/cdp-events.jsonl"
CDP_MODE_FILE="$TMPDIR_V616/cdp-reply-mode"
printf 'ok\n' > "$CDP_MODE_FILE"
: > "$CDP_EVENTS_FILE"

python3 - "$CDP_PORT_FILE" "$CDP_EVENTS_FILE" "$CDP_MODE_FILE" <<'PY' &
import base64, hashlib, json, os, socket, struct, sys

port_file, events_file, mode_file = sys.argv[1], sys.argv[2], sys.argv[3]
srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
srv.bind(("127.0.0.1", 0))
port = srv.getsockname()[1]
srv.listen(16)

with open(port_file + ".tmp", "w", encoding="utf-8") as fh:
    fh.write(f"{port}\n")
os.replace(port_file + ".tmp", port_file)

def recv_exact(conn, buf, n):
    while len(buf) < n:
        chunk = conn.recv(65536)
        if not chunk:
            raise EOFError()
        buf.extend(chunk)
    out = bytes(buf[:n])
    del buf[:n]
    return out

def send_ws_text(conn, obj):
    payload = json.dumps(obj).encode("utf-8")
    n = len(payload)
    hdr = bytearray([0x81])
    if n < 126:
        hdr.append(n)
    elif n < 65536:
        hdr.append(126)
        hdr.extend(struct.pack("!H", n))
    else:
        hdr.append(127)
        hdr.extend(struct.pack("!Q", n))
    conn.sendall(bytes(hdr) + payload)

while True:
    try:
        conn, _ = srv.accept()
    except OSError:
        break
    try:
        conn.settimeout(5.0)
        buf = bytearray()
        while b"\r\n\r\n" not in buf:
            chunk = conn.recv(4096)
            if not chunk:
                break
            buf.extend(chunk)
        if b"\r\n\r\n" not in buf:
            conn.close()
            continue
        idx = buf.index(b"\r\n\r\n")
        raw_hdr = bytes(buf[:idx]).decode("iso-8859-1", "replace")
        buf = buf[idx + 4:]
        lines = raw_hdr.split("\r\n")
        req_parts = lines[0].split()
        path = req_parts[1] if len(req_parts) >= 2 else "/"
        headers = {}
        for ln in lines[1:]:
            if ":" in ln:
                k, v = ln.split(":", 1)
                headers[k.strip().lower()] = v.strip()

        if path == "/json/list":
            targets = [
                {
                    "type": "page",
                    "url": "devtools://devtools/bundled/inspector.html",
                    "webSocketDebuggerUrl": f"ws://127.0.0.1:{port}/devtools/page/DEVTOOLS",
                },
                {
                    "type": "page",
                    "url": "chrome-extension://abcdef/bg.html",
                    "webSocketDebuggerUrl": f"ws://127.0.0.1:{port}/devtools/page/EXT",
                },
                {
                    "type": "page",
                    "url": "https://dash1.local/a",
                    "webSocketDebuggerUrl": f"ws://127.0.0.1:{port}/devtools/page/TARGET1",
                },
            ]
            body = json.dumps(targets).encode("utf-8")
            resp = (
                "HTTP/1.1 200 OK\r\n"
                "Content-Type: application/json\r\n"
                f"Content-Length: {len(body)}\r\n"
                "Connection: close\r\n\r\n"
            ).encode("ascii") + body
            conn.sendall(resp)
            conn.close()
            continue

        ws_key = headers.get("sec-websocket-key", "")
        accept = base64.b64encode(
            hashlib.sha1((ws_key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").encode("ascii")).digest()
        ).decode("ascii")
        conn.sendall(
            (
                "HTTP/1.1 101 Switching Protocols\r\n"
                "Upgrade: websocket\r\n"
                "Connection: Upgrade\r\n"
                f"Sec-WebSocket-Accept: {accept}\r\n\r\n"
            ).encode("ascii")
        )
        b1, b2 = recv_exact(conn, buf, 2)
        masked = (b2 & 0x80) != 0
        length = b2 & 0x7F
        if length == 126:
            length = struct.unpack("!H", recv_exact(conn, buf, 2))[0]
        elif length == 127:
            length = struct.unpack("!Q", recv_exact(conn, buf, 8))[0]
        mkey = recv_exact(conn, buf, 4) if masked else None
        payload = recv_exact(conn, buf, length)
        if mkey:
            payload = bytes(b ^ mkey[i & 3] for i, b in enumerate(payload))
        cmd = json.loads(payload.decode("utf-8"))
        with open(events_file, "a", encoding="utf-8") as ef:
            ef.write(json.dumps({"path": path, "headers": headers, "cmd": cmd}) + "\n")
        mode = "ok"
        try:
            with open(mode_file, "r", encoding="utf-8") as mf:
                mode = mf.read().strip() or "ok"
        except OSError:
            pass
        cid = cmd.get("id", 1)
        if mode == "cdp-error":
            send_ws_text(conn, {"id": cid, "error": {"code": -32000, "message": "failed"}})
        elif mode == "error-text":
            send_ws_text(conn, {"id": cid, "result": {"frameId": "F1", "errorText": "net::ERR_FAILED"}})
        else:
            send_ws_text(conn, {"id": cid, "result": {"frameId": "F1"}})
    except Exception:
        pass
    finally:
        try:
            conn.close()
        except Exception:
            pass
PY
CDP_SERVER_PID=$!

# Wait up to 3s for mock CDP server to write its ephemeral port.
cdp_wait=0
while [ ! -s "$CDP_PORT_FILE" ] && [ "$cdp_wait" -lt 60 ]; do
  sleep 0.05
  cdp_wait=$((cdp_wait + 1))
done
[ -s "$CDP_PORT_FILE" ] && _pass || _fail "mock CDP server did not start"
CDP_PORT=$(cat "$CDP_PORT_FILE")

CDP_PROFILE="$TMPDIR_V616/cdp-profile"
mkdir -p "$CDP_PROFILE"
printf '%s\n/devtools/browser/mock-id\n' "$CDP_PORT" > "$CDP_PROFILE/DevToolsActivePort"

assert_succeeds "CDP navigate succeeds" _chrome_cdp_navigate "$CDP_PROFILE" "https://dash2.local/slide-two?k=1"

cdp_verify=$(python3 - "$CDP_EVENTS_FILE" <<'PY'
import json, sys
with open(sys.argv[1], "r", encoding="utf-8") as fh:
    ev = json.loads(fh.readline())
assert ev["path"] == "/devtools/page/TARGET1", ev
assert "origin" not in ev["headers"], f"Origin header must not be sent: {ev['headers']}"
assert ev["cmd"]["method"] == "Page.navigate", ev["cmd"]
assert ev["cmd"]["params"]["url"] == "https://dash2.local/slide-two?k=1", ev["cmd"]
print("OK")
PY
)
assert_eq "OK" "$cdp_verify"

test_case "_chrome_cdp_navigate: rejects disallowed schemes and reports CDP error / errorText failures"
assert_fails "file:// rejected" _chrome_cdp_navigate "$CDP_PROFILE" "file:///etc/passwd"
assert_fails "javascript: rejected" _chrome_cdp_navigate "$CDP_PROFILE" "javascript:alert(1)"
assert_fails "leading dash rejected" _chrome_cdp_navigate "$CDP_PROFILE" "--evil"

printf 'cdp-error\n' > "$CDP_MODE_FILE"
assert_fails "CDP error fails navigate" _chrome_cdp_navigate "$CDP_PROFILE" "https://dash2.local/err"
printf 'error-text\n' > "$CDP_MODE_FILE"
assert_fails "CDP result.errorText fails navigate" _chrome_cdp_navigate "$CDP_PROFILE" "https://dash2.local/err2"
printf 'ok\n' > "$CDP_MODE_FILE"

test_case "_rotate_playlist_instance: skips unreachable slide, navigates via CDP, and resets stall counters"
: > "$CDP_EVENTS_FILE"
INSTANCE_PROFILE_DIR[1]="$CDP_PROFILE"
INSTANCE_PLAYLIST_IDX[1]=0
INSTANCE_ACTIVE_URL[1]="https://dash1.local/a"
INSTANCE_LAST_HASH[1]="deadbeef"
INSTANCE_STALL_COUNT[1]=2
INSTANCE_FAIL_COUNT[1]=1
INSTANCE_FIRST_FRAME_SEEN[1]="yes"
INSTANCE_ON_WAITING_PAGE[1]="no"
export MOCK_CURL_MODE="health" MOCK_CURL_RC=0 MOCK_CURL_STDOUT="200" MOCK_HEALTH_FAIL_PATTERN="dash2.local"

assert_succeeds "rotate skips slide 2 and lands on slide 3" _rotate_playlist_instance 1 1000
assert_eq "2" "${INSTANCE_PLAYLIST_IDX[1]}"
assert_eq "https://dash3.local/c" "${INSTANCE_ACTIVE_URL[1]}"
assert_eq "" "${INSTANCE_LAST_HASH[1]}"
assert_eq "0" "${INSTANCE_STALL_COUNT[1]}"
assert_eq "0" "${INSTANCE_FAIL_COUNT[1]}"
assert_eq "1045" "${INSTANCE_NEXT_ROTATE[1]}"

rot_url=$(python3 - "$CDP_EVENTS_FILE" <<'PY'
import json, sys
with open(sys.argv[1], "r", encoding="utf-8") as fh:
    ev = json.loads(fh.readline())
print(ev["cmd"]["params"]["url"])
PY
)
assert_eq "https://dash3.local/c" "$rot_url"

# When CDP fails, _rotate_playlist_instance falls back to record_restart_instance.
printf 'cdp-error\n' > "$CDP_MODE_FILE"
RECORDED_RESTARTS=0
assert_fails "CDP failure returns 1 to trigger restart" _rotate_playlist_instance 1 1050
assert_eq "1" "$RECORDED_RESTARTS"
assert_eq "0" "${INSTANCE_PLAYLIST_IDX[1]}"
assert_eq "https://dash1.local/a" "${INSTANCE_ACTIVE_URL[1]}"
unset MOCK_HEALTH_FAIL_PATTERN

# Done with live CDP server.
kill "$CDP_SERVER_PID" 2>/dev/null || true
wait "$CDP_SERVER_PID" 2>/dev/null || true
CDP_SERVER_PID=""

test_case "ensure_frigate_extension: mixed playlist (Frigate | Grafana) scopes manifest strictly to Frigate origin"
INSTANCES=( 1 )
INSTANCE_IS_FRIGATE=( [1]="" )
INSTANCE_FRIGATE_MATCHES=( [1]="" )
INSTANCE_URL=( [1]="http://frigate.local:5000/#birdseye" )
INSTANCE_URL_LIST=( [1]="http://frigate.local:5000/#birdseye | http://grafana.local:3000/d/noc" )
INSTANCE_PROFILE_DIR=( [1]="$TMPDIR_V616/ext-mixed-1" )
INSTANCE_OUTPUT=( [1]="HDMI-A-1" )
# shellcheck disable=SC2034
declare -A OUTPUT_GEOMETRY=( [HDMI-A-1]="0 0 1920 1080" )
FRIGATE_BIRDSEYE_MATCH_PATTERN=""
FRIGATE_BIRDSEYE_EXTENSION_DIR=""
FRIGATE_BIRDSEYE_AUTO_FILL="true"
FRIGATE_HIDE_CHROME="true"
FRIGATE_DARK_MODE="dark"
FRIGATE_THEME="high-contrast"
FRIGATE_THEME_STORAGE_KEY="frigate-ui-theme"
FRIGATE_COLOR_STORAGE_KEY="frigate-ui-color-scheme"
CHROME_VIA_JSMPEG="false"
INSTANCE_JSMPEG=( [1]="false" )
FRIGATE_USER=""
FRIGATE_PASSWORD=""
export MOCK_CURL_MODE="offline"
_FRIGATE_ORIGIN_CACHE=()

ext_dir=$(ensure_frigate_extension 1 2>/dev/null)
assert_succeeds "manifest.json created" test -f "$ext_dir/manifest.json"
manifest_check=$(python3 - "$ext_dir/manifest.json" <<'PY'
import json, sys
with open(sys.argv[1], "r", encoding="utf-8") as fh:
    m = json.load(fh)
matches = m["content_scripts"][0]["matches"]
assert matches == ["http://frigate.local:5000/*"], matches
print("OK")
PY
)
assert_eq "OK" "$manifest_check"

# Reverse order (Grafana | Frigate) must still scope strictly to Frigate origin.
INSTANCE_URL=( [1]="http://grafana.local:3000/d/noc" )
INSTANCE_URL_LIST=( [1]="http://grafana.local:3000/d/noc | http://frigate.local:5000/#birdseye" )
INSTANCE_PROFILE_DIR=( [1]="$TMPDIR_V616/ext-mixed-2" )
ext_dir2=$(ensure_frigate_extension 1 2>/dev/null)
manifest_check2=$(python3 - "$ext_dir2/manifest.json" <<'PY'
import json, sys
with open(sys.argv[1], "r", encoding="utf-8") as fh:
    m = json.load(fh)
matches = m["content_scripts"][0]["matches"]
assert matches == ["http://frigate.local:5000/*"], matches
print("OK")
PY
)
assert_eq "OK" "$manifest_check2"

# Non-Frigate playlist (Grafana | Uptime) must NOT emit an extension at all.
INSTANCE_URL=( [1]="http://grafana.local:3000/d/noc" )
INSTANCE_URL_LIST=( [1]="http://grafana.local:3000/d/noc | http://uptime.local:3001/status" )
INSTANCE_PROFILE_DIR=( [1]="$TMPDIR_V616/ext-non-frigate" )
assert_fails "non-Frigate playlist creates no extension" ensure_frigate_extension 1 2>/dev/null

test_case "write_runtime_state & --status --json: expose redacted active_url, playlist_index, playlist_total"
PL_STATE="$TMPDIR_V616/playlist.state"
STATE_FILE="$PL_STATE"
INSTANCES=( 1 )
INSTANCE_MODE=( [1]="chrome" )
INSTANCE_URL=( [1]="https://u:topsecret@dash1.local/?token=tokA" )
INSTANCE_ACTIVE_URL=( [1]="https://u:topsecret@dash2.local/?api_key=keyB" )
INSTANCE_PLAYLIST_IDX=( [1]=1 )
INSTANCE_PLAYLIST_LEN=( [1]=3 )
INSTANCE_OUTPUT=( [1]="HDMI-A-1" )
# shellcheck disable=SC2034
INSTANCE_ACTUAL_OUTPUT=( [1]="HDMI-A-1" )
INSTANCE_WINDOW_ABSENT=( [1]="no" )
INSTANCE_FAIL_COUNT=( [1]=0 )
INSTANCE_STALL_COUNT=( [1]=0 )
INSTANCE_STALL_THRESHOLD=( [1]=0 )
INSTANCE_RSS_MB=( [1]=310 )
INSTANCE_DISPLAY_OFF=( [1]="no" )
INSTANCE_PAUSED=( [1]="no" )
INSTANCE_BACKOFF_UNTIL=( [1]=0 )
INSTANCE_PID=( [1]=4242 )
INSTANCE_ON_WAITING_PAGE=( [1]="no" )
# shellcheck disable=SC2034
REMOTE_CONFIG_STATUS="ok"
# shellcheck disable=SC2034
REMOTE_CONFIG_SOURCE="remote"
# shellcheck disable=SC2034
REMOTE_CONFIG_LAST_SYNC=1700001234
# shellcheck disable=SC2034
REMOTE_CONFIG_LAST_URL="https://rcuser:rcpass@fleet.example/kiosk.conf?token=rcsecret"
write_runtime_state
state_body=$(cat "$PL_STATE")
assert_no_match 'topsecret|keyB|rcpass|rcsecret' "$state_body"
assert_match 'STATE_1_ACTIVE_URL=https://\*\*\*@dash2\.local/\?api_key=\*\*\*' "$state_body"
assert_match 'STATE_1_PLAYLIST_INDEX=2' "$state_body"
assert_match 'STATE_1_PLAYLIST_TOTAL=3' "$state_body"

PL_CONF="$TMPDIR_V616/playlist-status.conf"
cat > "$PL_CONF" <<EOF
MODE="chrome"
URL="https://u:topsecret@dash1.local/?token=tokA"
URL_LIST="https://u:topsecret@dash1.local/?token=tokA | https://u:topsecret@dash2.local/?api_key=keyB | https://dash3.local/"
URL_ROTATE_INTERVAL=60
HEALTH_ACCEPT_AUTH_REQUIRED="false"
REMOTE_CONFIG_URL="https://rcuser:rcpass@fleet.example/kiosk.conf?token=rcsecret"
REMOTE_CONFIG_INTERVAL=120
STATE_FILE="$PL_STATE"
GUI_USER=""
EOF

run_kiosk --config "$PL_CONF" --status --json
assert_eq "0" "$LAST_RC"
assert_no_match 'topsecret|tokA|keyB|rcpass|rcsecret' "$LAST_STDOUT"
assert_no_match 'topsecret|tokA|keyB|rcpass|rcsecret' "$LAST_STDERR"

status_json_ok=$(KM_JSON="$LAST_STDOUT" python3 - <<'PY'
import json, os
d = json.loads(os.environ["KM_JSON"])
inst = d["instances"][0]
assert inst["url"] == "https://***@dash1.local/?token=***", inst
assert inst["url_list"] == [
    "https://***@dash1.local/?token=***",
    "https://***@dash2.local/?api_key=***",
    "https://dash3.local/",
], inst["url_list"]
assert inst["url_rotate_interval"] == 60, inst
rt = inst["runtime"]
assert rt["active_url"] == "https://***@dash2.local/?api_key=***", rt
assert rt["playlist_index"] == 2, rt
assert rt["playlist_total"] == 3, rt
assert d["limits"]["health_accept_auth_required"] is False, d["limits"]
rc = d["remote_config"]
assert rc["enabled"] is True, rc
assert rc["url"] == "https://***@fleet.example/kiosk.conf?token=***", rc
assert rc["interval"] == 120, rc
assert rc["allow_insecure_http"] is False, rc
assert rc["status"] == "ok", rc
assert rc["source"] == "remote", rc
assert rc["last_sync"] == 1700001234, rc
print("OK")
PY
)
assert_eq "OK" "$status_json_ok"

test_case "--doctor: warns when URL_ROTATE_INTERVAL > HEALTH_INTERVAL * STALL_RETRIES, silent when STALL_RETRIES=0"
DOC_WARNS=()
DOC_OKS=()
DOC_ERRS=()
INSTANCES=( 1 )
INSTANCE_MODE=( [1]="chrome" )
INSTANCE_PLAYLIST_LEN=( [1]=3 )
INSTANCE_ROTATE_INTERVAL=( [1]=120 )
HEALTH_INTERVAL=30
STALL_RETRIES=3
INSTANCE_STALL_THRESHOLD=( [1]=3 )
_doctor_check_playlist
assert_match 'URL_ROTATE_INTERVAL \(120s\) > HEALTH_INTERVAL\*STALL_RETRIES \(90s\)' "${DOC_WARNS[*]}"

DOC_WARNS=()
INSTANCE_STALL_THRESHOLD=( [1]=0 )
STALL_RETRIES=0
_doctor_check_playlist
assert_eq "0" "${#DOC_WARNS[@]}"

DOC_WARNS=()
INSTANCE_ROTATE_INTERVAL=( [1]=0 )
_doctor_check_playlist
assert_match 'rotation interval is 0' "${DOC_WARNS[*]}"

# Subprocess --doctor end-to-end check for playlist stall-window warning.
PL_DOC_CONF="$TMPDIR_V616/pl-doctor.conf"
cat > "$PL_DOC_CONF" <<'CONF'
MODE="chrome"
URL_LIST="https://a.local/ | https://b.local/"
URL_ROTATE_INTERVAL=180
HEALTH_INTERVAL=30
STALL_RETRIES=3
GUI_USER=""
CONF
run_kiosk --config "$PL_DOC_CONF" --doctor
assert_match '\[warn\].*URL_ROTATE_INTERVAL \(180s\) > HEALTH_INTERVAL\*STALL_RETRIES \(90s\)' "$LAST_STDOUT"

# ======================================================================
# 3. Remote config sync security & lifecycle
# ======================================================================

test_case "_parse_remote_config: parses strict KEY=VALUE and flat JSON into identical NUL-delimited allowlisted pairs"
KV_FILE="$TMPDIR_V616/remote.conf"
JSON_FILE="$TMPDIR_V616/remote.json"
cat > "$KV_FILE" <<'EOF'
# Fleet remote config
MODE="chrome"
URL='https://dash.example/home'
URL_LIST="https://dash.example/home | https://dash.example/metrics"
URL_ROTATE_INTERVAL=60
STALL_RETRIES=0
HEALTH_ACCEPT_AUTH_REQUIRED=true
CHROME_SCALE=1.25
DISPLAY_OFF_AT="22:30"
DISPLAY_ON_AT="06:15" # trailing comment
EOF

cat > "$JSON_FILE" <<'EOF'
{
  "MODE": "chrome",
  "URL": "https://dash.example/home",
  "URL_LIST": "https://dash.example/home | https://dash.example/metrics",
  "URL_ROTATE_INTERVAL": 60,
  "STALL_RETRIES": 0,
  "HEALTH_ACCEPT_AUTH_REQUIRED": true,
  "CHROME_SCALE": 1.25,
  "DISPLAY_OFF_AT": "22:30",
  "DISPLAY_ON_AT": "06:15"
}
EOF

PARSED_KV="$TMPDIR_V616/parsed-kv.bin"
PARSED_JSON="$TMPDIR_V616/parsed-json.bin"
assert_succeeds "KEY=VALUE parses cleanly" _parse_remote_config "$KV_FILE" > "$PARSED_KV"
assert_succeeds "JSON parses cleanly" _parse_remote_config "$JSON_FILE" > "$PARSED_JSON"
assert_eq "$(sha256sum "$PARSED_KV" | awk '{print $1}')" "$(sha256sum "$PARSED_JSON" | awk '{print $1}')"

reset_config_defaults
_apply_remote_parsed_file "$PARSED_JSON"
assert_eq "chrome" "$MODE"
assert_eq "https://dash.example/home" "$URL"
assert_eq "60" "$URL_ROTATE_INTERVAL"
assert_eq "0" "$STALL_RETRIES"
assert_eq "1.25" "$CHROME_SCALE"
assert_eq "22:30" "$DISPLAY_OFF_AT"
assert_eq "06:15" "$DISPLAY_ON_AT"

test_case "_parse_remote_config: hard-denies all denylisted keys in KEY=VALUE and JSON without applying them"
DENY_KV="$TMPDIR_V616/deny.conf"
DENY_JSON="$TMPDIR_V616/deny.json"
cat > "$DENY_KV" <<'EOF'
URL="https://safe.example/"
SESSION_READY_CMD="id"
CHROMIUM_BIN="/tmp/evil"
VLC_BIN="/tmp/evil-vlc"
CHROME_EXTRA_ARGS="--gpu-launcher=id"
VLC_EXTRA_ARGS="--extraintf=http"
GUI_USER="root"
BASE_URL="https://evil.example"
PROFILE_ARCHIVE="/tmp/evil.tgz"
FRIGATE_PASSWORD="leaked"
IGNORE_TLS_ERRORS="true"
REMOTE_CONFIG_URL="https://evil.example/loop.conf"
REMOTE_CONFIG_ALLOW_INSECURE_HTTP="true"
DEVTOOLS_REMOTE_PORT="9222"
EOF

cat > "$DENY_JSON" <<'EOF'
{
  "URL": "https://safe.example/",
  "SESSION_READY_CMD": "id",
  "CHROMIUM_BIN": "/tmp/evil",
  "VLC_BIN": "/tmp/evil-vlc",
  "CHROME_EXTRA_ARGS": "--gpu-launcher=id",
  "VLC_EXTRA_ARGS": "--extraintf=http",
  "GUI_USER": "root",
  "BASE_URL": "https://evil.example",
  "PROFILE_ARCHIVE": "/tmp/evil.tgz",
  "FRIGATE_PASSWORD": "leaked",
  "IGNORE_TLS_ERRORS": true,
  "REMOTE_CONFIG_URL": "https://evil.example/loop.conf",
  "REMOTE_CONFIG_ALLOW_INSECURE_HTTP": true,
  "DEVTOOLS_REMOTE_PORT": 9222
}
EOF

DENY_OUT_KV="$TMPDIR_V616/deny-kv.bin"
DENY_ERR_KV="$TMPDIR_V616/deny-kv.err"
DENY_OUT_JSON="$TMPDIR_V616/deny-json.bin"
DENY_ERR_JSON="$TMPDIR_V616/deny-json.err"

assert_succeeds "KEY=VALUE ignores denylisted keys" _parse_remote_config "$DENY_KV" > "$DENY_OUT_KV" 2> "$DENY_ERR_KV"
assert_succeeds "JSON ignores denylisted keys" _parse_remote_config "$DENY_JSON" > "$DENY_OUT_JSON" 2> "$DENY_ERR_JSON"

for dk in SESSION_READY_CMD CHROMIUM_BIN VLC_BIN CHROME_EXTRA_ARGS VLC_EXTRA_ARGS \
          GUI_USER BASE_URL PROFILE_ARCHIVE FRIGATE_PASSWORD IGNORE_TLS_ERRORS \
          REMOTE_CONFIG_URL REMOTE_CONFIG_ALLOW_INSECURE_HTTP DEVTOOLS_REMOTE_PORT; do
  assert_match "rejected disallowed key '${dk}'" "$(cat "$DENY_ERR_KV")"
  assert_match "rejected disallowed key '${dk}'" "$(cat "$DENY_ERR_JSON")"
done

reset_config_defaults
SESSION_READY_CMD="orig-safe"
CHROMIUM_BIN="/usr/bin/chromium"
IGNORE_TLS_ERRORS="false"
REMOTE_CONFIG_URL="https://fleet.example/real.conf"
_apply_remote_parsed_file "$DENY_OUT_KV"
assert_eq "https://safe.example/" "$URL"
assert_eq "orig-safe" "$SESSION_READY_CMD"
assert_eq "/usr/bin/chromium" "$CHROMIUM_BIN"
assert_eq "false" "$IGNORE_TLS_ERRORS"
assert_eq "https://fleet.example/real.conf" "$REMOTE_CONFIG_URL"

test_case "_parse_remote_config: rejects shell expansion (\$(id), backticks, \${HOME}) and unquoted metachars"
BAD_PAYLOAD="$TMPDIR_V616/bad-payload"
# shellcheck disable=SC2016 # literal shell-injection payloads under test
for bad_line in \
  'URL="https://a.example/$(id)"' \
  'URL="https://a.example/`id`"' \
  'URL="https://a.example/${HOME}"' \
  '{"URL": "https://a.example/$(id)"}' \
  '{"URL": "https://a.example/`id`"}' \
  '{"URL": "https://a.example/${HOME}"}' \
  'URL=https://a.example/;id' \
  '{"URL": ["https://nested.example/"]}'; do
  printf '%s\n' "$bad_line" > "$BAD_PAYLOAD"
  assert_fails "rejects $bad_line" _parse_remote_config "$BAD_PAYLOAD" >/dev/null 2>&1
done

test_case "_parse_remote_config: rejects disallowed URL schemes and leading-dash flags, allows rtsp only in vlc mode"
for bad_url in \
  'file:///etc/passwd' \
  'javascript:alert(1)' \
  'chrome://settings' \
  'data:text/html,<script>alert(1)</script>' \
  '--gpu-launcher=id' \
  'rtsp://cam.local:8554/stream'; do
  printf 'MODE="chrome"\nURL="%s"\n' "$bad_url" > "$BAD_PAYLOAD"
  assert_fails "chrome URL rejects $bad_url" _parse_remote_config "$BAD_PAYLOAD" >/dev/null 2>&1
  printf 'MODE="chrome"\nURL_LIST="https://ok.local/|%s"\n' "$bad_url" > "$BAD_PAYLOAD"
  assert_fails "chrome URL_LIST rejects $bad_url" _parse_remote_config "$BAD_PAYLOAD" >/dev/null 2>&1
done

printf 'MODE="vlc"\nURL="rtsp://cam.local:8554/stream"\n' > "$BAD_PAYLOAD"
assert_succeeds "vlc mode allows rtsp://" _parse_remote_config "$BAD_PAYLOAD" >/dev/null

test_case "_expand_remote_config_url: enforces HTTPS-only default, opt-in HTTP, and sanitizes {hostname}"
REMOTE_CONFIG_ALLOW_INSECURE_HTTP="false"
assert_fails "rejects http:// by default" _expand_remote_config_url "http://fleet.example/kiosk.conf" 2>/dev/null
assert_fails "rejects file:// scheme" _expand_remote_config_url "file:///etc/kiosk.conf" 2>/dev/null
assert_fails "rejects leading dash" _expand_remote_config_url "-https://fleet.example/kiosk.conf" 2>/dev/null

MOCK_HOSTNAME='-lobby;id$(whoami)' export MOCK_HOSTNAME
expanded=$(_expand_remote_config_url "https://fleet.example/nodes/{hostname}.conf")
assert_eq "https://fleet.example/nodes/lobbyidwhoami.conf" "$expanded"
unset MOCK_HOSTNAME

REMOTE_CONFIG_ALLOW_INSECURE_HTTP="true"
expanded_http=$(_expand_remote_config_url "http://fleet.example/nodes/{hostname}.conf")
assert_eq "http://fleet.example/nodes/kiosk-node-01.conf" "$expanded_http"
REMOTE_CONFIG_ALLOW_INSECURE_HTTP="false"

test_case "REMOTE_CONFIG_INTERVAL: clamped to >=60 when non-zero, 0 preserved"
reset_config_defaults
REMOTE_CONFIG_INTERVAL=15
normalize_config_values 2>/dev/null
assert_eq "60" "$REMOTE_CONFIG_INTERVAL"
REMOTE_CONFIG_INTERVAL=0
normalize_config_values 2>/dev/null
assert_eq "0" "$REMOTE_CONFIG_INTERVAL"

test_case "_remote_config_verify_sha256: verifies matching digest and rejects mismatch or malformed hash"
SHA_SAMPLE="$TMPDIR_V616/sha-sample.conf"
printf 'URL="https://sha.example/"\n' > "$SHA_SAMPLE"
GOOD_SHA=$(sha256sum "$SHA_SAMPLE" | awk '{print $1}')
GOOD_SHA_UPPER=$(printf '%s' "$GOOD_SHA" | tr '[:lower:]' '[:upper:]')
REMOTE_CONFIG_SHA256="$GOOD_SHA_UPPER"
assert_succeeds "matching uppercase SHA256 passes" _remote_config_verify_sha256 "$SHA_SAMPLE"
REMOTE_CONFIG_SHA256="0000000000000000000000000000000000000000000000000000000000000000"
assert_fails "mismatched SHA256 rejected" _remote_config_verify_sha256 "$SHA_SAMPLE"
REMOTE_CONFIG_SHA256="not-a-valid-sha256"
assert_fails "malformed SHA256 rejected" _remote_config_verify_sha256 "$SHA_SAMPLE"
REMOTE_CONFIG_SHA256=""

test_case "remote-config rollout lifecycle: HTTPS-only, auth via stdin, SHA256, ETag 304 no-op, canonical hash no-op, reload on change, atomic cache & offline fallback"
RC_CACHE_DIR="$TMPDIR_V616/rc-cache"
mkdir -p "$RC_CACHE_DIR"
RC_LOCAL_CONF="$TMPDIR_V616/rc-local.conf"
cat > "$RC_LOCAL_CONF" <<'CONF'
MODE="chrome"
URL="https://local-fallback.example/"
CONF
CONFIG_FILE="$RC_LOCAL_CONF"

RC_AUTH_FILE="$TMPDIR_V616/rc-auth.hdr"
printf '# auth header\nAuthorization: Bearer fleet-secret-token-xyz\n' > "$RC_AUTH_FILE"
chmod 0600 "$RC_AUTH_FILE"

RC_BODY_V1="$TMPDIR_V616/rc-body-v1.conf"
printf 'MODE="chrome"\nURL="https://v1.example/dash"\nSTALL_RETRIES=0\n' > "$RC_BODY_V1"
RC_V1_SHA=$(sha256sum "$RC_BODY_V1" | awk '{print $1}')

RC_BODY_V1_JSON="$TMPDIR_V616/rc-body-v1.json"
printf '{"MODE": "chrome", "URL": "https://v1.example/dash", "STALL_RETRIES": 0}\n' > "$RC_BODY_V1_JSON"

RC_BODY_V2="$TMPDIR_V616/rc-body-v2.conf"
printf 'MODE="chrome"\nURL="https://v2.example/dash"\nSTALL_RETRIES=0\n' > "$RC_BODY_V2"

RC_ARGV_LOG="$TMPDIR_V616/rc-argv.log"
RC_STDIN_LOG="$TMPDIR_V616/rc-stdin.log"
: > "$RC_ARGV_LOG"
: > "$RC_STDIN_LOG"

reset_config_defaults
# shellcheck disable=SC2034
PROFILE_PERSIST_ROOT="$RC_CACHE_DIR"
REMOTE_CONFIG_URL="https://fleet.example/nodes/{hostname}.conf"
REMOTE_CONFIG_AUTH_FILE="$RC_AUTH_FILE"
REMOTE_CONFIG_SHA256="$RC_V1_SHA"
REMOTE_CONFIG_ALLOW_INSECURE_HTTP="false"
# Even with IGNORE_TLS_ERRORS=true locally, remote config fetch must NOT pass -k.
IGNORE_TLS_ERRORS="true"

export MOCK_CURL_MODE="remote" MOCK_CURL_ARGV_LOG="$RC_ARGV_LOG" MOCK_CURL_STDIN_LOG="$RC_STDIN_LOG"
export MOCK_REMOTE_RC=0 MOCK_REMOTE_CODE=200 MOCK_REMOTE_BODY_FILE="$RC_BODY_V1"
export MOCK_REMOTE_HEADERS='HTTP/1.1 200 OK\r\nETag: "etag-v1"\r\nLast-Modified: Sun, 06 Dec 2026 08:00:00 GMT\r\n\r\n'
unset MOCK_REMOTE_MATCH_ETAG

# 1) Initial startup fetch: passes SHA256, enforces --proto =https, no -k, auth via stdin only, writes cache.
_apply_remote_config_overlay startup
assert_eq "https://v1.example/dash" "$URL"
assert_eq "0" "$STALL_RETRIES"
assert_eq "ok" "$REMOTE_CONFIG_STATUS"
assert_eq "remote" "$REMOTE_CONFIG_SOURCE"
assert_succeeds "cache file created" test -f "$RC_CACHE_DIR/remote-config.cache"
assert_succeeds "etag file created" test -f "$RC_CACHE_DIR/remote-config.etag"
assert_succeeds "meta file created" test -f "$RC_CACHE_DIR/remote-config.meta"
assert_match -- '--proto =https --proto-redir =https' "$(cat "$RC_ARGV_LOG")"
assert_no_match '(^| )-k( |$)|--insecure' "$(cat "$RC_ARGV_LOG")"
assert_no_match 'fleet-secret-token-xyz' "$(cat "$RC_ARGV_LOG")"
assert_match 'header = "Authorization: Bearer fleet-secret-token-xyz"' "$(cat "$RC_STDIN_LOG")"

# 2) Poll with matching ETag -> HTTP 304 -> no-op (returns 0, not 10).
: > "$RC_STDIN_LOG"
export MOCK_REMOTE_MATCH_ETAG='"etag-v1"'
poll_rc=0
_apply_remote_config_overlay poll || poll_rc=$?
assert_eq "0" "$poll_rc"
assert_eq "not-modified" "$REMOTE_CONFIG_STATUS"
assert_match 'If-None-Match: \\"etag-v1\\"' "$(cat "$RC_STDIN_LOG")"

# 3) Poll returning HTTP 200 with JSON representation of the EXACT same allowlisted config -> canonical hash matches -> no-op (0).
unset MOCK_REMOTE_MATCH_ETAG
REMOTE_CONFIG_SHA256=""
export MOCK_REMOTE_BODY_FILE="$RC_BODY_V1_JSON"
export MOCK_REMOTE_HEADERS='HTTP/1.1 200 OK\r\nETag: "etag-v1-json"\r\n\r\n'
poll_rc=0
_apply_remote_config_overlay poll || poll_rc=$?
assert_eq "0" "$poll_rc"
assert_eq "ok" "$REMOTE_CONFIG_STATUS"

# 4) Poll with SHA256 mismatch -> rejected, keeps cache & applied hash intact, returns 0 with error status.
REMOTE_CONFIG_SHA256="ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff"
export MOCK_REMOTE_BODY_FILE="$RC_BODY_V2"
poll_rc=0
_apply_remote_config_overlay poll || poll_rc=$?
assert_eq "0" "$poll_rc"
assert_eq "error" "$REMOTE_CONFIG_STATUS"
assert_no_match 'v2\.example' "$(cat "$RC_CACHE_DIR/remote-config.cache")"

# 5) Poll with genuine config change (v2) -> returns 10 (triggers reload) and updates cache atomically.
REMOTE_CONFIG_SHA256=""
export MOCK_REMOTE_BODY_FILE="$RC_BODY_V2"
export MOCK_REMOTE_HEADERS='HTTP/1.1 200 OK\r\nETag: "etag-v2"\r\n\r\n'
poll_rc=0
_apply_remote_config_overlay poll || poll_rc=$?
assert_eq "10" "$poll_rc"
assert_eq "ok" "$REMOTE_CONFIG_STATUS"
assert_eq "remote" "$REMOTE_CONFIG_SOURCE"
assert_match 'v2\.example/dash' "$(cat "$RC_CACHE_DIR/remote-config.cache")"

# 6) Cold-boot offline startup -> remote unreachable (curl rc=7) -> falls back to cached v2 config.
URL="https://local-fallback.example/"
STALL_RETRIES=3
export MOCK_REMOTE_RC=7
_apply_remote_config_overlay startup
assert_eq "cached-fallback" "$REMOTE_CONFIG_STATUS"
assert_eq "cache" "$REMOTE_CONFIG_SOURCE"
assert_eq "https://v2.example/dash" "$URL"
assert_eq "0" "$STALL_RETRIES"

# ======================================================================
# 4. Security & hardening regressions (#38 items 1-6, 8 & #42)
# ======================================================================

test_case "regression #38.1: custom auth headers disable redirects in _discover_http_get and _remote_config_fetch_and_validate"
REDIR_ARGV_LOG="$TMPDIR_V616/redir-argv.log"
export MOCK_CURL_ARGV_LOG="$REDIR_ARGV_LOG"

# _discover_http_get omits -L when api_key is set, keeps -L when api_key is empty.
: > "$REDIR_ARGV_LOG"
export MOCK_CURL_MODE="discover-ok"
assert_succeeds "discover with api_key succeeds" _discover_http_get "https://unifi.local/proxy/protect/integration/v1/cameras" 5 "true" "" "" "secret-api-key"
assert_no_match '(^| )-L( |$)|--location' "$(cat "$REDIR_ARGV_LOG")"
assert_no_match 'secret-api-key' "$(cat "$REDIR_ARGV_LOG")"

: > "$REDIR_ARGV_LOG"
assert_succeeds "discover without api_key succeeds" _discover_http_get "http://go2rtc.local:1984/api/streams" 5 "false" "" "" ""
assert_match '(^| )-L( |$)' "$(cat "$REDIR_ARGV_LOG")"

# _remote_config_fetch_and_validate uses --max-redirs 0 (no -L) when REMOTE_CONFIG_AUTH_FILE is set.
: > "$REDIR_ARGV_LOG"
export MOCK_CURL_MODE="remote" MOCK_REMOTE_RC=0 MOCK_REMOTE_CODE=200 MOCK_REMOTE_BODY_FILE="$RC_BODY_V1"
export MOCK_REMOTE_HEADERS='HTTP/1.1 200 OK\r\n\r\n'
REMOTE_CONFIG_URL="https://fleet.example/node.conf"
REMOTE_CONFIG_AUTH_FILE="$RC_AUTH_FILE"
REMOTE_CONFIG_SHA256=""
REMOTE_CONFIG_ALLOW_INSECURE_HTTP="false"
assert_succeeds "remote fetch with auth file succeeds" _remote_config_fetch_and_validate "$RC_CACHE_DIR" "$TMPDIR_V616/r1.parsed" "$TMPDIR_V616/r1.raw"
assert_match -- '--max-redirs 0' "$(cat "$REDIR_ARGV_LOG")"
assert_no_match '(^| )-L( |$)' "$(cat "$REDIR_ARGV_LOG")"

: > "$REDIR_ARGV_LOG"
REMOTE_CONFIG_AUTH_FILE=""
assert_succeeds "remote fetch without auth file allows bounded redirects" _remote_config_fetch_and_validate "$RC_CACHE_DIR" "$TMPDIR_V616/r2.parsed" "$TMPDIR_V616/r2.raw"
assert_match -- '-L --max-redirs 5' "$(cat "$REDIR_ARGV_LOG")"
unset MOCK_CURL_ARGV_LOG

test_case "regression #38.2: _parse_remote_config evaluates schemes against LOCAL_BASE_MODE, not mutated live MODE"
RTSP_ONLY_PAYLOAD="$TMPDIR_V616/rtsp-only.conf"
printf 'URL="rtsp://cam.local:8554/birdseye"\n' > "$RTSP_ONLY_PAYLOAD"

# Policy-bypass guard: local config is chrome, live MODE was previously mutated to vlc by an earlier remote payload.
LOCAL_BASE_MODE="chrome"
LOCAL_BASE_MODE2=""
MODE="vlc"
assert_fails "blocks rtsp:// when true LOCAL_BASE_MODE=chrome despite live MODE=vlc" \
  _parse_remote_config "$RTSP_ONLY_PAYLOAD" >/dev/null 2>&1

# Functional symmetry: local config is vlc, live MODE was previously mutated to chrome.
LOCAL_BASE_MODE="vlc"
MODE="chrome"
assert_succeeds "allows rtsp:// when true LOCAL_BASE_MODE=vlc despite live MODE=chrome" \
  _parse_remote_config "$RTSP_ONLY_PAYLOAD" >/dev/null
LOCAL_BASE_MODE=""
LOCAL_BASE_MODE2=""

test_case "regression #38.3: mixed-playlist Frigate auto-login sets TARGET_URL to Frigate slide even via INSTANCE_FRIGATE_MATCHES"
INSTANCES=( 1 )
INSTANCE_IS_FRIGATE=( [1]="yes" )
INSTANCE_FRIGATE_MATCHES=( [1]="https://frigate.local:8971/*" )
INSTANCE_URL=( [1]="http://grafana.local:3000/d/noc" )
INSTANCE_URL_LIST=( [1]="http://grafana.local:3000/d/noc | https://frigate.local:8971/#birdseye" )
INSTANCE_PROFILE_DIR=( [1]="$TMPDIR_V616/ext-autologin" )
INSTANCE_OUTPUT=( [1]="HDMI-A-1" )
FRIGATE_BIRDSEYE_MATCH_PATTERN=""
FRIGATE_BIRDSEYE_EXTENSION_DIR=""
FRIGATE_BIRDSEYE_AUTO_FILL="true"
FRIGATE_HIDE_CHROME="false"
FRIGATE_DARK_MODE=""
FRIGATE_THEME=""
CHROME_VIA_JSMPEG="false"
INSTANCE_JSMPEG=( [1]="false" )
FRIGATE_USER="viewer"
FRIGATE_PASSWORD="secret-login-pass"
export MOCK_CURL_MODE="offline"
_FRIGATE_ORIGIN_CACHE=()

ext_dir_al=$(ensure_frigate_extension 1 2>/dev/null)
assert_succeeds "frigate-helper.js created" test -f "$ext_dir_al/frigate-helper.js"
helper_js=$(cat "$ext_dir_al/frigate-helper.js")
assert_match 'TARGET_URL[[:space:]]*=[[:space:]]*"https://frigate\.local:8971/#birdseye"' "$helper_js"
assert_no_match 'TARGET_URL[[:space:]]*=[[:space:]]*"http://grafana\.local:3000' "$helper_js"
FRIGATE_USER=""
FRIGATE_PASSWORD=""

test_case "regression #38.4: cold-boot transport failure does NOT negative-cache _FRIGATE_ORIGIN_CACHE"
_FRIGATE_ORIGIN_CACHE=()
export MOCK_CURL_MODE="frigate-probe" MOCK_FRIGATE_ONLINE="no"
assert_fails "offline Frigate fails initial verify" is_frigate_url "http://coldboot-frigate.lan:5000/"
assert_eq "" "${_FRIGATE_ORIGIN_CACHE[http://coldboot-frigate.lan:5000]:-}"

export MOCK_FRIGATE_ONLINE="yes"
assert_succeeds "Frigate succeeds after coming online" is_frigate_url "http://coldboot-frigate.lan:5000/"
assert_eq "yes" "${_FRIGATE_ORIGIN_CACHE[http://coldboot-frigate.lan:5000]:-}"

assert_fails "non-Frigate HTTP 404 fails verify" is_frigate_url "http://non-frigate-http.lan:5000/"
assert_eq "no" "${_FRIGATE_ORIGIN_CACHE[http://non-frigate-http.lan:5000]:-}"
unset MOCK_FRIGATE_ONLINE

test_case "regression #38.5: write_waiting_page creates 0600 file and redacts visible URL"
WAIT_PROFILE="$TMPDIR_V616/wait-profile"
mkdir -p "$WAIT_PROFILE"
INSTANCE_PROFILE_DIR=( [1]="$WAIT_PROFILE" )
wait_uri=$(write_waiting_page 1 "https://viewer:waitSecret99@nvr.local/live?token=tokWait88")
wait_path="${wait_uri#file://}"
assert_succeeds "waiting page exists" test -f "$wait_path"
wait_perm=$(python3 -c 'import os, sys; print(oct(os.stat(sys.argv[1]).st_mode & 0o777))' "$wait_path")
assert_eq "0o600" "$wait_perm"
wait_html=$(cat "$wait_path")
assert_match '<div class="url">https://\*\*\*@nvr\.local/live\?token=\*\*\*</div>' "$wait_html"

test_case "regression #38.6: _parse_remote_config normalizes uppercase URL schemes to lowercase"
UPPER_PAYLOAD="$TMPDIR_V616/upper-schemes.conf"
cat > "$UPPER_PAYLOAD" <<'EOF'
MODE="chrome"
URL="HTTPS://Upper.Example/Dash"
URL_LIST="HTTP://A.Local/1 | HTTPS://B.Local/2"
MODE2="vlc"
URL2="RTSP://Cam.Local:8554/Live"
EOF
UPPER_PARSED="$TMPDIR_V616/upper-schemes.parsed"
reset_config_defaults
assert_succeeds "uppercase schemes accepted and normalized" _parse_remote_config "$UPPER_PAYLOAD" > "$UPPER_PARSED"
_apply_remote_parsed_file "$UPPER_PARSED"
assert_eq "https://Upper.Example/Dash" "$URL"
assert_eq "http://A.Local/1|https://B.Local/2" "$URL_LIST"
assert_eq "rtsp://Cam.Local:8554/Live" "$URL2"

test_case "regression #38.8: --status --json surfaces remote-enabled Instance 2 from STATE_FILE when local MODE2 is blank"
REM2_STATE="$TMPDIR_V616/rem2.state"
cat > "$REM2_STATE" <<EOF
STATE_TIME=$(date +%s)
STATE_VERSION=6.16.0
STATE_IDS=1 2
STATE_REMOTE_STATUS=ok
STATE_REMOTE_SOURCE=remote
STATE_REMOTE_LAST_SYNC=1700002222
STATE_1_MODE=chrome
STATE_1_TARGET=HDMI-A-1
STATE_1_ACTUAL=HDMI-A-1
STATE_1_WINDOW=mapped
STATE_1_HEALTH_FAILS=0
STATE_1_STALL=0
STATE_1_RSS_MB=250
STATE_1_ACTIVE_URL=https://slide1.local/
STATE_1_PLAYLIST_INDEX=1
STATE_1_PLAYLIST_TOTAL=1
STATE_1_VERDICT=healthy
STATE_2_MODE=vlc
STATE_2_TARGET=HDMI-A-2
STATE_2_ACTUAL=HDMI-A-2
STATE_2_WINDOW=mapped
STATE_2_HEALTH_FAILS=0
STATE_2_STALL=0
STATE_2_RSS_MB=115
STATE_2_ACTIVE_URL=rtsp://***@192.168.1.50:8554/birdseye
STATE_2_PLAYLIST_INDEX=1
STATE_2_PLAYLIST_TOTAL=1
STATE_2_VERDICT=healthy
EOF

REM2_CONF="$TMPDIR_V616/rem2.conf"
cat > "$REM2_CONF" <<EOF
MODE="chrome"
URL="https://slide1.local/"
STATE_FILE="$REM2_STATE"
GUI_USER=""
EOF

run_kiosk --config "$REM2_CONF" --status --json
assert_eq "0" "$LAST_RC"
rem2_ok=$(KM_JSON="$LAST_STDOUT" python3 - <<'PY'
import json, os
d = json.loads(os.environ["KM_JSON"])
assert len(d["instances"]) == 2, d["instances"]
i2 = d["instances"][1]
assert i2["id"] == 2, i2
assert i2["mode"] == "vlc", i2
assert i2["output"] == "HDMI-A-2", i2
assert i2["url"] == "rtsp://***@192.168.1.50:8554/birdseye", i2
assert i2["runtime"]["verdict"] == "healthy", i2["runtime"]
assert i2["runtime"]["active_url"] == "rtsp://***@192.168.1.50:8554/birdseye", i2["runtime"]
print("OK")
PY
)
assert_eq "OK" "$rem2_ok"

test_case "regression #42: --status redacts RTSP/HTTP credentials in systemctl status CGroup output"
cat > "$MOCKBIN/systemctl" <<'SHIM'
#!/usr/bin/env bash
case "${1:-}" in
  status)
    cat <<'OUT'
● kiosk-monitor.service - Kiosk Monitor
   Active: active (running)
   CGroup: /system.slice/kiosk-monitor.service
           └─2345 /usr/bin/vlc --fullscreen -- rtsp://admin:superSecretRtspPass@192.0.2.22:8554/birdseye
OUT
    exit 0 ;;
  is-active)  printf 'active\n'; exit 0 ;;
  is-enabled) printf 'enabled\n'; exit 0 ;;
esac
exit 0
SHIM
chmod +x "$MOCKBIN/systemctl"

run_kiosk --config "$REM2_CONF" --status
assert_eq "0" "$LAST_RC"
assert_no_match 'superSecretRtspPass' "$LAST_STDOUT"
assert_no_match 'superSecretRtspPass' "$LAST_STDERR"
assert_match 'rtsp://\*\*\*@192\.0\.2\.22:8554/birdseye' "$LAST_STDOUT"
rm -f "$MOCKBIN/systemctl"

