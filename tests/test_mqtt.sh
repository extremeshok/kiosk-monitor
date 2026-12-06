#!/usr/bin/env bash
# Offline test suite for v6.17.0 Home Assistant MQTT Auto-Discovery & Remote Control:
#   1. Config normalization, host validation, credential loading, and host allowlist
#   2. Security: remote-config denylist (all 13 MQTT_* keys, KV & JSON) and CDP flags
#   3. Live loopback MQTT 3.1.1 mock broker end-to-end tests (CONNECT/LWT/auth,
#      HA discovery, state sync, commands + QoS 1 PUBACK + 0600 queue + SIGUSR1,
#      rejected payloads, read-only & no-discovery modes, clean SIGTERM offline)
#   4. Watchdog command draining, popup auto-return, and display schedule boundary reset
#   5. CLI diagnostics: --status [--json] password masking and --doctor MQTT checks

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
  _load_frigate_credentials \
  _load_mqtt_credentials \
  _mqtt_effective_node_id \
  _mqtt_host_allowed \
  _valid_hhmm \
  _hhmm_to_min \
  _is_in_display_off_window \
  _display_schedule_boundary_check \
  apply_frigate_smart_defaults \
  _sanitize_uint_var \
  _normalize_tristate_var \
  normalize_config_values \
  main_init \
  merge_chromium_features \
  build_chrome_flags \
  setup_instances \
  _url_looks_like_media_for_vlc \
  _validate_instance_url \
  validate_runtime_config \
  _parse_remote_config \
  _apply_remote_parsed_file \
  _stop_mqtt_bridge \
  _start_mqtt_bridge \
  _mqtt_navigate_instance \
  _mqtt_check_nav_returns \
  _drain_mqtt_commands \
  restart_instance \
  _rotate_playlist_instance \
  handle_mqtt_wake_signal \
  write_runtime_state \
  _warn_runtime_state_once \
  instance_runtime_verdict

TMPDIR_MQTT=$(mktemp -d -t kiosk-mqtt-tests-XXXXXX)
MOCKBIN="$TMPDIR_MQTT/bin"
mkdir -p "$MOCKBIN"

BROKER_PID=""
SIG_CATCHER_PID=""
TCP_LISTENER_PID=""

cleanup_mqtt_tests() {
  _stop_mqtt_bridge 2>/dev/null || true
  local p
  for p in "${BROKER_PID:-}" "${SIG_CATCHER_PID:-}" "${TCP_LISTENER_PID:-}"; do
    if [ -n "$p" ]; then
      kill "$p" 2>/dev/null || true
      wait "$p" 2>/dev/null || true
    fi
  done
  rm -rf "$TMPDIR_MQTT"
  _summary
}
trap cleanup_mqtt_tests EXIT

# Offline PATH shims so --doctor / helpers never perform external network requests.
printf '#!/usr/bin/env bash\nexit 7\n' > "$MOCKBIN/curl"
printf '#!/usr/bin/env bash\nexit 1\n' > "$MOCKBIN/ffprobe"
chmod +x "$MOCKBIN/curl" "$MOCKBIN/ffprobe"
export PATH="$MOCKBIN:$PATH"

DEFAULT_BASE_URL="https://example.invalid"
DEFAULT_URL="http://frigate.local:5000/#birdseye"
LOG_DEFAULT="$TMPDIR_MQTT/kiosk.log"
SCRIPT_VERSION="6.17.0"
CONFIG_FILE="$TMPDIR_MQTT/local.conf"
STATE_WRITE_WARNED=""
PROFILE_PERSIST_ROOT="$TMPDIR_MQTT/runtime"
GUI_USER=""

LOGGED=()
log() { LOGGED+=("$*"); }
log_instance() { local id=$1; shift; LOGGED+=("[$id] $*"); }
debug_instance() { :; }
as_gui() { "$@"; }
chromium_distro_features() { printf '\n'; }
ensure_frigate_extension() { return 1; }
process_alive() { return 0; }
instance_placement_ok() { return 0; }

# ======================================================================
# 1. Config normalization, credential loading, and host allowlist
# ======================================================================

test_case "normalize_config_values: MQTT_PORT auto-defaults to 8883 under MQTT_TLS=true and validates bounds"
reset_config_defaults
MQTT_TLS="TRUE"
MQTT_PORT="1883"
normalize_config_values
assert_eq "true" "$MQTT_TLS"
assert_eq "8883" "$MQTT_PORT"

reset_config_defaults
MQTT_TLS="true"
MQTT_PORT=""
normalize_config_values
assert_eq "8883" "$MQTT_PORT"

reset_config_defaults
MQTT_TLS="true"
MQTT_PORT="8884"
normalize_config_values
assert_eq "8884" "$MQTT_PORT"

reset_config_defaults
MQTT_TLS="false"
MQTT_PORT=""
normalize_config_values
assert_eq "1883" "$MQTT_PORT"

reset_config_defaults
MQTT_TLS="true"
MQTT_PORT="99999"
warn_out=$(normalize_config_values 2>&1)
assert_match "invalid MQTT_PORT='99999'" "$warn_out"
normalize_config_values 2>/dev/null
assert_eq "8883" "$MQTT_PORT"

reset_config_defaults
MQTT_TLS="false"
MQTT_PORT="0"
normalize_config_values 2>/dev/null
assert_eq "1883" "$MQTT_PORT"

reset_config_defaults
MQTT_TLS="garbage"
MQTT_TLS_INSECURE="YES"
MQTT_ALLOW_COMMANDS="FALSE"
MQTT_ALLOW_NAVIGATE="nope"
normalize_config_values
assert_eq "false" "$MQTT_TLS"
assert_eq "false" "$MQTT_TLS_INSECURE"
assert_eq "false" "$MQTT_ALLOW_COMMANDS"
assert_eq "true" "$MQTT_ALLOW_NAVIGATE"

test_case "normalize_config_values: MQTT_HOST trimming and MQTT_TOPIC_PREFIX / MQTT_DISCOVERY_PREFIX / MQTT_NODE_ID sanitization"
reset_config_defaults
MQTT_HOST="  broker.lan  "
MQTT_TOPIC_PREFIX="///my+prefix/#test//kiosk///"
MQTT_DISCOVERY_PREFIX="/ha//custom+#/"
MQTT_NODE_ID="pi.kitchen 01/#$"
MQTT_NAVIGATE_ALLOWED_HOSTS=" Frigate.Local , , 192.168.1.50 , [FD00::1] "
normalize_config_values 2>/dev/null
assert_eq "broker.lan" "$MQTT_HOST"
assert_eq "myprefix/test/kiosk" "$MQTT_TOPIC_PREFIX"
assert_eq "ha/custom" "$MQTT_DISCOVERY_PREFIX"
assert_eq "pikitchen01" "$MQTT_NODE_ID"
assert_eq "frigate.local,192.168.1.50,[fd00::1]" "$MQTT_NAVIGATE_ALLOWED_HOSTS"

# Wholly invalid MQTT_TOPIC_PREFIX falls back to kiosk-monitor.
reset_config_defaults
MQTT_TOPIC_PREFIX="///+++###"
normalize_config_values 2>/dev/null
assert_eq "kiosk-monitor" "$MQTT_TOPIC_PREFIX"

# Explicit empty MQTT_DISCOVERY_PREFIX stays empty (disables HA discovery).
reset_config_defaults
MQTT_DISCOVERY_PREFIX=""
normalize_config_values
assert_eq "" "$MQTT_DISCOVERY_PREFIX"

test_case "_mqtt_effective_node_id: uses sanitized explicit ID or falls back to sanitized hostname"
MQTT_NODE_ID="wall_display-02"
assert_eq "wall_display-02" "$(_mqtt_effective_node_id)"
assert_eq "abc-123_Z" "$(_mqtt_effective_node_id "abc-123_Z/#$ !")"
assert_eq "kiosk" "$(_mqtt_effective_node_id "###///")"
MQTT_NODE_ID=""
host_node=$(_mqtt_effective_node_id)
assert_match '^[A-Za-z0-9_-]+$' "$host_node"

test_case "validate_runtime_config: rejects unsafe MQTT_HOST (leading dash or whitespace)"
reset_config_defaults
MODE="chrome"
URL="https://dash.local/"
MQTT_HOST="-oProxyCommand=evil"
assert_fails "leading dash MQTT_HOST rejected" validate_runtime_config 2>/dev/null
MQTT_HOST="broker.local extra"
assert_fails "whitespace in MQTT_HOST rejected" validate_runtime_config 2>/dev/null
MQTT_HOST="broker.local"
assert_succeeds "clean MQTT_HOST accepted" validate_runtime_config 2>/dev/null

test_case "_load_mqtt_credentials: loads raw password file without clobbering existing MQTT_PASSWORD"
RAW_PASS_FILE="$TMPDIR_MQTT/mqtt-raw.pass"
printf '# comment line\n\nrawPass!@#99\r\nsecond-line-ignored\n' > "$RAW_PASS_FILE"
chmod 0600 "$RAW_PASS_FILE"

reset_config_defaults
MQTT_PASSWORD_FILE="$RAW_PASS_FILE"
_load_mqtt_credentials
assert_eq "" "$MQTT_USER"
assert_eq "rawPass!@#99" "$MQTT_PASSWORD"

# Pre-set MQTT_PASSWORD takes precedence over file.
reset_config_defaults
MQTT_PASSWORD="already-set-password"
MQTT_PASSWORD_FILE="$RAW_PASS_FILE"
_load_mqtt_credentials
assert_eq "already-set-password" "$MQTT_PASSWORD"

test_case "_load_mqtt_credentials: loads MQTT_USER/MQTT_PASSWORD KV file (quoted, CRLF, comments) without clobbering"
KV_PASS_FILE="$TMPDIR_MQTT/mqtt-kv.pass"
printf '# broker credentials\nMQTT_USER = "ha_kiosk"\r\nMQTT_PASSWORD = '\''s3cr3t=pass!'\''\r\n' > "$KV_PASS_FILE"
chmod 0600 "$KV_PASS_FILE"

reset_config_defaults
MQTT_PASSWORD_FILE="$KV_PASS_FILE"
_load_mqtt_credentials
assert_eq "ha_kiosk" "$MQTT_USER"
assert_eq "s3cr3t=pass!" "$MQTT_PASSWORD"

# Inline MQTT_USER preserved while MQTT_PASSWORD loaded from file.
reset_config_defaults
MQTT_USER="override_user"
MQTT_PASSWORD_FILE="$KV_PASS_FILE"
_load_mqtt_credentials
assert_eq "override_user" "$MQTT_USER"
assert_eq "s3cr3t=pass!" "$MQTT_PASSWORD"

# Missing file is a clean no-op.
reset_config_defaults
MQTT_PASSWORD_FILE="$TMPDIR_MQTT/does-not-exist.pass"
assert_succeeds "missing password file does not error" _load_mqtt_credentials
assert_eq "" "$MQTT_PASSWORD"

test_case "_mqtt_host_allowed: strict exact host matching (case-insensitive, IPv4, IPv6, rejects suffix/prefix tricks)"
MQTT_NAVIGATE_ALLOWED_HOSTS=""
assert_succeeds "empty allowlist allows any host" _mqtt_host_allowed "https://anything.example/page"

MQTT_NAVIGATE_ALLOWED_HOSTS="frigate.local, 192.168.1.50, [fd00::1]"
assert_succeeds "exact hostname match" _mqtt_host_allowed "http://frigate.local:5000/#birdseye"
assert_succeeds "case-insensitive hostname match" _mqtt_host_allowed "HTTPS://FRIGATE.LOCAL/live"
assert_succeeds "URL with credentials strips userinfo" _mqtt_host_allowed "https://user:pass@frigate.local:8971/cam"
assert_succeeds "exact IPv4 match" _mqtt_host_allowed "http://192.168.1.50:8123/lovelace"
assert_succeeds "exact IPv6 match" _mqtt_host_allowed "http://[FD00::1]:5000/cam"

assert_fails "rejects unrelated host" _mqtt_host_allowed "https://evil.example/cam"
assert_fails "rejects suffix spoof" _mqtt_host_allowed "https://frigate.local.evil.com/cam"
assert_fails "rejects subdomain spoof" _mqtt_host_allowed "https://sub.frigate.local/cam"
assert_fails "rejects prefix spoof" _mqtt_host_allowed "https://evil-frigate.local/cam"
assert_fails "rejects IPv4 prefix spoof" _mqtt_host_allowed "http://192.168.1.501/cam"
assert_fails "rejects empty host" _mqtt_host_allowed "http:///nohost"

# ======================================================================
# 2. Security: _parse_remote_config denylist & build_chrome_flags CDP
# ======================================================================

ALL_13_MQTT_KEYS=(
  MQTT_HOST
  MQTT_PORT
  MQTT_TLS
  MQTT_TLS_INSECURE
  MQTT_USER
  MQTT_PASSWORD
  MQTT_PASSWORD_FILE
  MQTT_TOPIC_PREFIX
  MQTT_DISCOVERY_PREFIX
  MQTT_NODE_ID
  MQTT_ALLOW_COMMANDS
  MQTT_ALLOW_NAVIGATE
  MQTT_NAVIGATE_ALLOWED_HOSTS
)

test_case "_parse_remote_config: rejects all 13 MQTT_* keys in KEY=VALUE payloads"
KV_REMOTE="$TMPDIR_MQTT/remote-mqtt.conf"
cat > "$KV_REMOTE" <<'EOF'
URL="https://dash.local/ok"
MQTT_HOST="evil-broker.example"
MQTT_PORT="1884"
MQTT_TLS="true"
MQTT_TLS_INSECURE="true"
MQTT_USER="attacker"
MQTT_PASSWORD="stolen"
MQTT_PASSWORD_FILE="/etc/shadow"
MQTT_TOPIC_PREFIX="evil/prefix"
MQTT_DISCOVERY_PREFIX="evil-ha"
MQTT_NODE_ID="spoofed"
MQTT_ALLOW_COMMANDS="true"
MQTT_ALLOW_NAVIGATE="true"
MQTT_NAVIGATE_ALLOWED_HOSTS="evil.example"
EOF

KV_PARSED="$TMPDIR_MQTT/remote-mqtt-kv.parsed"
KV_ERR="$TMPDIR_MQTT/remote-mqtt-kv.err"
LOCAL_BASE_MODE="chrome"
LOCAL_BASE_MODE2=""
assert_succeeds "KV payload with allowed URL + rejected MQTT_* parses allowed keys only" \
  _parse_remote_config "$KV_REMOTE" > "$KV_PARSED" 2> "$KV_ERR"

kv_stderr=$(cat "$KV_ERR")
for k in "${ALL_13_MQTT_KEYS[@]}"; do
  assert_match "rejected disallowed key '${k}'" "$kv_stderr"
done

reset_config_defaults
MQTT_HOST="local-broker.lan"
MQTT_PORT="1883"
MQTT_PASSWORD="local-secret"
MQTT_NAVIGATE_ALLOWED_HOSTS="frigate.local"
_apply_remote_parsed_file "$KV_PARSED"
assert_eq "https://dash.local/ok" "$URL"
assert_eq "local-broker.lan" "$MQTT_HOST"
assert_eq "1883" "$MQTT_PORT"
assert_eq "local-secret" "$MQTT_PASSWORD"
assert_eq "frigate.local" "$MQTT_NAVIGATE_ALLOWED_HOSTS"

test_case "_parse_remote_config: rejects all 13 MQTT_* keys in JSON payloads"
JSON_REMOTE="$TMPDIR_MQTT/remote-mqtt.json"
cat > "$JSON_REMOTE" <<'EOF'
{
  "URL": "https://dash.local/json-ok",
  "MQTT_HOST": "evil-broker.example",
  "MQTT_PORT": 1884,
  "MQTT_TLS": true,
  "MQTT_TLS_INSECURE": true,
  "MQTT_USER": "attacker",
  "MQTT_PASSWORD": "stolen",
  "MQTT_PASSWORD_FILE": "/etc/shadow",
  "MQTT_TOPIC_PREFIX": "evil/prefix",
  "MQTT_DISCOVERY_PREFIX": "evil-ha",
  "MQTT_NODE_ID": "spoofed",
  "MQTT_ALLOW_COMMANDS": true,
  "MQTT_ALLOW_NAVIGATE": true,
  "MQTT_NAVIGATE_ALLOWED_HOSTS": "evil.example"
}
EOF

JSON_PARSED="$TMPDIR_MQTT/remote-mqtt-json.parsed"
JSON_ERR="$TMPDIR_MQTT/remote-mqtt-json.err"
assert_succeeds "JSON payload parses allowed keys and drops all 13 MQTT_* keys" \
  _parse_remote_config "$JSON_REMOTE" > "$JSON_PARSED" 2> "$JSON_ERR"

json_stderr=$(cat "$JSON_ERR")
for k in "${ALL_13_MQTT_KEYS[@]}"; do
  assert_match "rejected disallowed key '${k}'" "$json_stderr"
done

parsed_keys=$(python3 - "$JSON_PARSED" <<'PY'
import sys
with open(sys.argv[1], "rb") as fh:
    parts = fh.read().split(b"\x00")
keys = [parts[i].decode("utf-8") for i in range(0, len(parts) - 1, 2)]
print(",".join(keys))
PY
)
assert_eq "URL" "$parsed_keys"

test_case "build_chrome_flags: loopback CDP enabled iff MQTT_HOST + MQTT_ALLOW_COMMANDS + MQTT_ALLOW_NAVIGATE, without --remote-allow-origins"
reset_config_defaults
MODE="chrome"
URL="https://dash.local/"
SESSION_TYPE="wayland"
DEVTOOLS_AUTO_OPEN="false"
DEVTOOLS_REMOTE_PORT=""
declare -A INSTANCE_MODE=( [1]="chrome" )
declare -A INSTANCE_CLASS=( [1]="kiosk-1" )
declare -A INSTANCE_PLAYLIST_LEN=( [1]=1 )
declare -A INSTANCE_ROTATE_INTERVAL=( [1]=0 )

MQTT_HOST="127.0.0.1"
MQTT_ALLOW_COMMANDS="true"
MQTT_ALLOW_NAVIGATE="true"
declare -a F_ON=()
build_chrome_flags 1 F_ON "$TMPDIR_MQTT/p1" 0 0 1920 1080
f_on_str=" ${F_ON[*]} "
assert_match ' --remote-debugging-port=0 ' "$f_on_str"
assert_match ' --remote-debugging-address=127\.0\.0\.1 ' "$f_on_str"
assert_no_match '--remote-allow-origins=' "$f_on_str"

MQTT_ALLOW_COMMANDS="false"
MQTT_ALLOW_NAVIGATE="true"
declare -a F_NOCMD=()
build_chrome_flags 1 F_NOCMD "$TMPDIR_MQTT/p1" 0 0 1920 1080
assert_no_match '--remote-debugging-port' " ${F_NOCMD[*]} "
assert_no_match '--remote-debugging-address' " ${F_NOCMD[*]} "

MQTT_ALLOW_COMMANDS="true"
MQTT_ALLOW_NAVIGATE="false"
declare -a F_NONAV=()
build_chrome_flags 1 F_NONAV "$TMPDIR_MQTT/p1" 0 0 1920 1080
assert_no_match '--remote-debugging-port' " ${F_NONAV[*]} "
assert_no_match '--remote-debugging-address' " ${F_NONAV[*]} "

MQTT_HOST=""
MQTT_ALLOW_COMMANDS="true"
MQTT_ALLOW_NAVIGATE="true"
declare -a F_NOHOST=()
build_chrome_flags 1 F_NOHOST "$TMPDIR_MQTT/p1" 0 0 1920 1080
assert_no_match '--remote-debugging-port' " ${F_NOHOST[*]} "

MQTT_HOST="127.0.0.1"
DEVTOOLS_REMOTE_PORT="9222"
declare -a F_EXPLICIT=()
build_chrome_flags 1 F_EXPLICIT "$TMPDIR_MQTT/p1" 0 0 1920 1080
assert_match ' --remote-debugging-port=9222 ' " ${F_EXPLICIT[*]} "
assert_no_match ' --remote-debugging-port=0 ' " ${F_EXPLICIT[*]} "
DEVTOOLS_REMOTE_PORT=""

# ======================================================================
# 3. Live local Python stdlib mock MQTT 3.1.1 broker (127.0.0.1 ephemeral)
# ======================================================================

MOCK_BROKER_PY="$TMPDIR_MQTT/mock_mqtt_broker.py"
cat > "$MOCK_BROKER_PY" <<'PY'
import json, os, select, socket, struct, sys

port_file, events_file, inject_dir = sys.argv[1], sys.argv[2], sys.argv[3]
os.makedirs(inject_dir, exist_ok=True)

def encode_rem_len(n):
    out = bytearray()
    while True:
        b = n % 128
        n //= 128
        if n > 0:
            b |= 0x80
        out.append(b)
        if n == 0:
            break
    return bytes(out)

def encode_str(s):
    raw = s.encode("utf-8")
    return struct.pack("!H", len(raw)) + raw

def read_str(data, pos):
    slen = struct.unpack("!H", data[pos:pos + 2])[0]
    pos += 2
    val = data[pos:pos + slen].decode("utf-8", "replace")
    return val, pos + slen

def pop_packet(buf):
    if len(buf) < 2:
        return None
    hdr = buf[0]
    mult = 1
    rem_len = 0
    idx = 1
    while True:
        if idx >= len(buf):
            return None
        b = buf[idx]
        idx += 1
        rem_len += (b & 0x7F) * mult
        if (b & 0x80) == 0:
            break
        mult *= 128
    total = idx + rem_len
    if len(buf) < total:
        return None
    body = bytes(buf[idx:total])
    del buf[:total]
    return hdr, body

def build_publish(topic, payload, qos=0, packet_id=1):
    hdr = 0x30 | ((qos & 0x03) << 1)
    body = encode_str(topic)
    if qos > 0:
        body += struct.pack("!H", packet_id)
    body += payload.encode("utf-8")
    return bytes([hdr]) + encode_rem_len(len(body)) + body

def record(ev):
    with open(events_file, "a", encoding="utf-8") as fh:
        fh.write(json.dumps(ev) + "\n")
        fh.flush()

srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
srv.bind(("127.0.0.1", 0))
port = srv.getsockname()[1]
srv.listen(8)

with open(port_file + ".tmp", "w", encoding="utf-8") as fh:
    fh.write(f"{port}\n")
os.replace(port_file + ".tmp", port_file)

while True:
    try:
        conn, _ = srv.accept()
    except OSError:
        break
    conn.setblocking(False)
    buf = bytearray()
    try:
        while True:
            # Flush any queued server->client PUBLISH files.
            for fname in sorted(os.listdir(inject_dir)):
                if not fname.endswith(".json"):
                    continue
                fpath = os.path.join(inject_dir, fname)
                try:
                    with open(fpath, "r", encoding="utf-8") as fh:
                        msg = json.load(fh)
                    os.unlink(fpath)
                except OSError:
                    continue
                pkt = build_publish(
                    msg["topic"],
                    msg.get("payload", ""),
                    qos=int(msg.get("qos", 0)),
                    packet_id=int(msg.get("packet_id", 1)),
                )
                conn.setblocking(True)
                conn.sendall(pkt)
                conn.setblocking(False)

            rlist, _, _ = select.select([conn], [], [], 0.02)
            if not rlist:
                continue
            try:
                chunk = conn.recv(65536)
            except BlockingIOError:
                continue
            if not chunk:
                break
            buf.extend(chunk)
            disconnected = False
            while True:
                pkt = pop_packet(buf)
                if pkt is None:
                    break
                hdr, body = pkt
                ptype = hdr >> 4
                if ptype == 1:  # CONNECT
                    proto, pos = read_str(body, 0)
                    level = body[pos]
                    flags = body[pos + 1]
                    keepalive = struct.unpack("!H", body[pos + 2:pos + 4])[0]
                    pos += 4
                    client_id, pos = read_str(body, pos)
                    will_topic = will_msg = ""
                    if flags & 0x04:
                        will_topic, pos = read_str(body, pos)
                        will_msg, pos = read_str(body, pos)
                    user = password = ""
                    if flags & 0x80:
                        user, pos = read_str(body, pos)
                    if flags & 0x40:
                        password, pos = read_str(body, pos)
                    record({
                        "type": "connect",
                        "proto": proto,
                        "level": level,
                        "clean_session": bool(flags & 0x02),
                        "will_flag": bool(flags & 0x04),
                        "will_retain": bool(flags & 0x20),
                        "keepalive": keepalive,
                        "client_id": client_id,
                        "will_topic": will_topic,
                        "will_msg": will_msg,
                        "user": user,
                        "password": password,
                    })
                    conn.setblocking(True)
                    conn.sendall(b"\x20\x02\x00\x00")
                    conn.setblocking(False)
                elif ptype == 8:  # SUBSCRIBE
                    pkt_id = struct.unpack("!H", body[:2])[0]
                    pos = 2
                    topics = []
                    while pos < len(body):
                        tf, pos = read_str(body, pos)
                        qos = body[pos]
                        pos += 1
                        topics.append({"filter": tf, "qos": qos})
                    record({"type": "subscribe", "packet_id": pkt_id, "topics": topics})
                    suback = b"\x90" + encode_rem_len(2 + len(topics)) + struct.pack("!H", pkt_id) + bytes([0] * len(topics))
                    conn.setblocking(True)
                    conn.sendall(suback)
                    conn.setblocking(False)
                elif ptype == 3:  # PUBLISH
                    qos = (hdr >> 1) & 0x03
                    retain = bool(hdr & 0x01)
                    topic, pos = read_str(body, 0)
                    pkt_id = None
                    if qos > 0:
                        pkt_id = struct.unpack("!H", body[pos:pos + 2])[0]
                        pos += 2
                    payload = body[pos:].decode("utf-8", "replace")
                    record({
                        "type": "publish",
                        "topic": topic,
                        "payload": payload,
                        "retain": retain,
                        "qos": qos,
                        "packet_id": pkt_id,
                    })
                    if qos == 1 and pkt_id is not None:
                        conn.setblocking(True)
                        conn.sendall(b"\x40\x02" + struct.pack("!H", pkt_id))
                        conn.setblocking(False)
                elif ptype == 4:  # PUBACK
                    pkt_id = struct.unpack("!H", body[:2])[0]
                    record({"type": "puback", "packet_id": pkt_id})
                elif ptype == 12:  # PINGREQ
                    record({"type": "pingreq"})
                    conn.setblocking(True)
                    conn.sendall(b"\xD0\x00")
                    conn.setblocking(False)
                elif ptype == 14:  # DISCONNECT
                    record({"type": "disconnect"})
                    disconnected = True
                    break
            if disconnected:
                break
    except Exception:
        pass
    finally:
        try:
            conn.close()
        except OSError:
            pass
PY

SIG_CATCHER_PY="$TMPDIR_MQTT/sig_catcher.py"
cat > "$SIG_CATCHER_PY" <<'PY'
import os, signal, sys, time

out_path, ready_path = sys.argv[1], sys.argv[2]
fd = os.open(out_path, os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o600)
stop = False

def _on_usr1(_s, _f):
    try:
        os.write(fd, b"USR1\n")
    except OSError:
        pass

def _on_stop(_s, _f):
    global stop
    stop = True

signal.signal(signal.SIGUSR1, _on_usr1)
signal.signal(signal.SIGTERM, _on_stop)
signal.signal(signal.SIGINT, _on_stop)

with open(ready_path + ".tmp", "w", encoding="utf-8") as fh:
    fh.write(f"{os.getpid()}\n")
os.replace(ready_path + ".tmp", ready_path)

while not stop:
    time.sleep(0.05)
os.close(fd)
PY

_start_mock_broker() {
  local dir=$1
  mkdir -p "$dir/inject"
  : > "$dir/events.jsonl"
  rm -f "$dir/port"
  python3 "$MOCK_BROKER_PY" "$dir/port" "$dir/events.jsonl" "$dir/inject" &
  BROKER_PID=$!
  local w=0
  while [ ! -s "$dir/port" ] && [ "$w" -lt 100 ]; do
    sleep 0.03
    w=$((w + 1))
  done
  [ -s "$dir/port" ] || _fail "mock MQTT broker failed to bind"
}

_stop_mock_broker() {
  if [ -n "${BROKER_PID:-}" ]; then
    kill "$BROKER_PID" 2>/dev/null || true
    wait "$BROKER_PID" 2>/dev/null || true
    BROKER_PID=""
  fi
}

_inject_mqtt_publish() {
  local dir=$1 seq=$2 topic=$3 payload=$4 qos=${5:-0} pkt_id=${6:-1}
  python3 - "$dir/inject" "$seq" "$topic" "$payload" "$qos" "$pkt_id" <<'PY'
import json, os, sys
idir, seq, topic, payload, qos, pkt_id = sys.argv[1:]
tmp = os.path.join(idir, f".{seq}.tmp")
dst = os.path.join(idir, f"{seq}.json")
with open(tmp, "w", encoding="utf-8") as fh:
    json.dump({"topic": topic, "payload": payload, "qos": int(qos), "packet_id": int(pkt_id)}, fh)
os.replace(tmp, dst)
PY
}

_wait_for_broker_cond() {
  local events_file=$1 py_expr=$2 timeout_s=${3:-5.0}
  python3 - "$events_file" "$py_expr" "$timeout_s" <<'PY'
import json, sys, time
path, expr, timeout = sys.argv[1], sys.argv[2], float(sys.argv[3])
deadline = time.monotonic() + timeout
while True:
    events = []
    try:
        with open(path, "r", encoding="utf-8") as fh:
            for ln in fh:
                ln = ln.strip()
                if ln:
                    events.append(json.loads(ln))
    except OSError:
        pass
    if eval(expr, {"events": events, "json": json}):
        sys.exit(0)
    if time.monotonic() >= deadline:
        sys.exit(1)
    time.sleep(0.02)
PY
}

# Start SIGUSR1 catcher helper for bridge signal delivery tests.
SIG_LOG="$TMPDIR_MQTT/sigusr1.log"
SIG_READY="$TMPDIR_MQTT/sigusr1.ready"
: > "$SIG_LOG"
python3 "$SIG_CATCHER_PY" "$SIG_LOG" "$SIG_READY" &
SIG_CATCHER_PID=$!
sig_w=0
while [ ! -s "$SIG_READY" ] && [ "$sig_w" -lt 100 ]; do
  sleep 0.03
  sig_w=$((sig_w + 1))
done
[ -s "$SIG_READY" ] || _fail "SIGUSR1 catcher did not start"

_start_bridge_logged() {
  local parent_pid=$1 log_file=$2
  _start_mqtt_bridge "$parent_pid" > "$log_file" 2>&1
}

# --- Scenario 3a: Full bridge with auth, HA discovery, state sync, commands, QoS 1 PUBACK, SIGUSR1, rejected payloads ---

test_case "MQTT bridge: CONNECT (auth+LWT), SUBSCRIBE, HA discovery, availability online, and state sync"
SC1_DIR="$TMPDIR_MQTT/sc1"
_start_mock_broker "$SC1_DIR"
SC1_PORT=$(cat "$SC1_DIR/port")

reset_config_defaults
STATE_FILE="$SC1_DIR/kiosk.state"
cat > "$STATE_FILE" <<EOF
STATE_TIME=$(date +%s)
STATE_VERSION=6.17.0
STATE_IDS=1 2
STATE_DISPLAY_POWER=ON
STATE_1_MODE=chrome
STATE_1_TARGET=HDMI-A-1
STATE_1_ACTUAL=HDMI-A-1
STATE_1_WINDOW=mapped
STATE_1_HEALTH_FAILS=0
STATE_1_STALL=0
STATE_1_RSS_MB=245
STATE_1_ACTIVE_URL=http://frigate.local:5000/#birdseye
STATE_1_PLAYLIST_INDEX=1
STATE_1_PLAYLIST_TOTAL=2
STATE_1_VERDICT=healthy
STATE_2_MODE=vlc
STATE_2_TARGET=HDMI-A-2
STATE_2_ACTUAL=HDMI-A-2
STATE_2_WINDOW=mapped
STATE_2_HEALTH_FAILS=0
STATE_2_STALL=1
STATE_2_RSS_MB=110
STATE_2_ACTIVE_URL=rtsp://***@192.168.1.50:8554/birdseye
STATE_2_PLAYLIST_INDEX=1
STATE_2_PLAYLIST_TOTAL=1
STATE_2_VERDICT=healthy
EOF

PROFILE_PERSIST_ROOT="$SC1_DIR/runtime"
MQTT_CMD_FILE="$SC1_DIR/runtime/mqtt.cmd"
MQTT_HOST="127.0.0.1"
MQTT_PORT="$SC1_PORT"
MQTT_TLS="false"
MQTT_USER="kioskuser"
MQTT_PASSWORD="kioskSecret!42"
MQTT_TOPIC_PREFIX="lab/kiosk"
MQTT_DISCOVERY_PREFIX="homeassistant"
MQTT_NODE_ID="pi-wall-1"
MQTT_ALLOW_COMMANDS="true"
MQTT_ALLOW_NAVIGATE="true"
MQTT_NAVIGATE_ALLOWED_HOSTS="frigate.local,192.168.1.50"

declare -A INSTANCE_MODE=( [1]="chrome" [2]="vlc" )
declare -A INSTANCE_URL_LIST=( [1]="http://frigate.local:5000/#birdseye|http://grafana.local:3000/d/1" [2]="" )

assert_succeeds "start MQTT bridge" _start_bridge_logged "$SIG_CATCHER_PID" "$SC1_DIR/bridge.log"
assert_succeeds "bridge subscribes and publishes initial state" \
  _wait_for_broker_cond "$SC1_DIR/events.jsonl" \
  'any(e["type"] == "subscribe" for e in events) and any(e["type"] == "publish" and e["topic"] == "lab/kiosk/pi-wall-1/state" for e in events)'

# Secret config file is unlinked by the bridge on startup and never appears in argv.
assert_fails "temporary 0600 bridge config unlinked after startup" test -e "$MQTT_BRIDGE_CFG"
bridge_argv=$(ps -p "$MQTT_BRIDGE_PID" -o args= 2>/dev/null || true)
assert_no_match 'kioskSecret!42' "$bridge_argv"

sc1_init_ok=$(python3 - "$SC1_DIR/events.jsonl" <<'PY'
import json, sys

events = [json.loads(ln) for ln in open(sys.argv[1], encoding="utf-8") if ln.strip()]

connects = [e for e in events if e["type"] == "connect"]
assert len(connects) == 1, connects
c = connects[0]
assert c["proto"] == "MQTT" and c["level"] == 4, c
assert c["clean_session"] is True, c
assert c["client_id"] == "kiosk-monitor-pi-wall-1", c
assert c["user"] == "kioskuser" and c["password"] == "kioskSecret!42", c
assert c["will_flag"] is True and c["will_retain"] is True, c
assert c["will_topic"] == "lab/kiosk/pi-wall-1/availability", c
assert c["will_msg"] == "offline", c

subs = [e for e in events if e["type"] == "subscribe"]
assert len(subs) == 1, subs
assert subs[0]["topics"] == [{"filter": "lab/kiosk/pi-wall-1/cmd/#", "qos": 0}], subs[0]

pubs = {e["topic"]: e for e in events if e["type"] == "publish"}

# Availability online retained.
av = pubs["lab/kiosk/pi-wall-1/availability"]
assert av["payload"] == "online" and av["retain"] is True, av

# Home Assistant Auto-Discovery topics (all retained).
expected_disc = {
    "homeassistant/sensor/kiosk_monitor_pi-wall-1/status_1/config": "Display 1 Status",
    "homeassistant/sensor/kiosk_monitor_pi-wall-1/memory_1/config": "Display 1 Memory",
    "homeassistant/sensor/kiosk_monitor_pi-wall-1/status_2/config": "Display 2 Status",
    "homeassistant/sensor/kiosk_monitor_pi-wall-1/memory_2/config": "Display 2 Memory",
    "homeassistant/switch/kiosk_monitor_pi-wall-1/display/config": "Display Power",
    "homeassistant/button/kiosk_monitor_pi-wall-1/restart_1/config": "Restart Display 1",
    "homeassistant/button/kiosk_monitor_pi-wall-1/restart_2/config": "Restart Display 2",
    "homeassistant/button/kiosk_monitor_pi-wall-1/next_1/config": "Next Slide 1",
}
for topic, name in expected_disc.items():
    assert topic in pubs, f"missing discovery topic {topic}; got {sorted(pubs.keys())}"
    assert pubs[topic]["retain"] is True, topic
    cfg = json.loads(pubs[topic]["payload"])
    assert cfg["name"] == name, (topic, cfg)
    assert cfg["availability_topic"] == "lab/kiosk/pi-wall-1/availability", cfg
    assert cfg["device"]["identifiers"] == ["kiosk_monitor_pi-wall-1"], cfg
    assert cfg["device"]["sw_version"] == "6.17.0", cfg

# Instance 2 has no playlist, so next_2 discovery must NOT be published.
assert "homeassistant/button/kiosk_monitor_pi-wall-1/next_2/config" not in pubs

# State sync from STATE_FILE.
st1 = json.loads(pubs["lab/kiosk/pi-wall-1/state/1"]["payload"])
assert st1["verdict"] == "healthy" and st1["rss_mb"] == 245, st1
assert st1["playlist_index"] == 1 and st1["playlist_total"] == 2, st1
st2 = json.loads(pubs["lab/kiosk/pi-wall-1/state/2"]["payload"])
assert st2["mode"] == "vlc" and st2["rss_mb"] == 110, st2
assert pubs["lab/kiosk/pi-wall-1/state/display"]["payload"] == "ON"
summary = json.loads(pubs["lab/kiosk/pi-wall-1/state"]["payload"])
assert summary["node_id"] == "pi-wall-1" and summary["display_power"] == "ON", summary
assert "1" in summary["instances"] and "2" in summary["instances"], summary
print("OK")
PY
)
assert_eq "OK" "$sc1_init_ok"

test_case "MQTT bridge: propagates STATE_FILE updates automatically on mtime change"
cat > "${STATE_FILE}.tmp" <<EOF
STATE_TIME=$(date +%s)
STATE_VERSION=6.17.0
STATE_IDS=1 2
STATE_DISPLAY_POWER=OFF
STATE_1_MODE=chrome
STATE_1_TARGET=HDMI-A-1
STATE_1_ACTUAL=HDMI-A-1
STATE_1_WINDOW=mapped
STATE_1_HEALTH_FAILS=0
STATE_1_STALL=0
STATE_1_RSS_MB=312
STATE_1_ACTIVE_URL=http://frigate.local:5000/#birdseye
STATE_1_PLAYLIST_INDEX=2
STATE_1_PLAYLIST_TOTAL=2
STATE_1_VERDICT=display-off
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
STATE_2_VERDICT=display-off
EOF
mv -f "${STATE_FILE}.tmp" "$STATE_FILE"
python3 -c 'import os, sys, time; t = time.time() + 5; os.utime(sys.argv[1], (t, t))' "$STATE_FILE"

assert_succeeds "updated state published to broker" \
  _wait_for_broker_cond "$SC1_DIR/events.jsonl" \
  'any(e["type"] == "publish" and e["topic"] == "lab/kiosk/pi-wall-1/state/display" and e["payload"] == "OFF" for e in events) and any(e["type"] == "publish" and e["topic"] == "lab/kiosk/pi-wall-1/state/1" and json.loads(e["payload"]).get("rss_mb") == 312 for e in events)'

test_case "MQTT bridge: valid commands (QoS 0 & QoS 1 PUBACK), 0600 cmd file, SIGUSR1, and rejected payloads"
: > "$SIG_LOG"

# Valid commands (including plain URL, JSON with duration, clamping, and URL credential redaction in bridge log).
_inject_mqtt_publish "$SC1_DIR" "001" "lab/kiosk/pi-wall-1/cmd/display" "OFF" 1 11
_inject_mqtt_publish "$SC1_DIR" "002" "lab/kiosk/pi-wall-1/cmd/display" "ON" 0 0
_inject_mqtt_publish "$SC1_DIR" "003" "lab/kiosk/pi-wall-1/cmd/restart" "1" 1 12
_inject_mqtt_publish "$SC1_DIR" "004" "lab/kiosk/pi-wall-1/cmd/next" "1" 0 0
_inject_mqtt_publish "$SC1_DIR" "005" "lab/kiosk/pi-wall-1/cmd/navigate" "http://frigate.local:5000/cameras/front" 0 0
_inject_mqtt_publish "$SC1_DIR" "006" "lab/kiosk/pi-wall-1/cmd/navigate" '{"instance":2,"url":"https://192.168.1.50/doorbell","duration":45}' 1 13
_inject_mqtt_publish "$SC1_DIR" "007" "lab/kiosk/pi-wall-1/cmd/navigate" '{"instance":1,"url":"https://camuser:camSecret88@frigate.local/clip?token=tok77","duration":999999}' 1 14
_inject_mqtt_publish "$SC1_DIR" "008" "lab/kiosk/pi-wall-1/cmd/restart" "all" 0 0
_inject_mqtt_publish "$SC1_DIR" "009" "lab/kiosk/pi-wall-1/cmd/next" "all" 0 0

# Rejected payloads (all QoS 1 so waiting for PUBACK proves bridge processed and discarded every one).
_inject_mqtt_publish "$SC1_DIR" "010" "lab/kiosk/pi-wall-1/cmd/navigate" "file:///etc/passwd" 1 21
_inject_mqtt_publish "$SC1_DIR" "011" "lab/kiosk/pi-wall-1/cmd/navigate" "javascript:alert(1)" 1 22
_inject_mqtt_publish "$SC1_DIR" "012" "lab/kiosk/pi-wall-1/cmd/navigate" "--evil-flag" 1 23
_inject_mqtt_publish "$SC1_DIR" "013" "lab/kiosk/pi-wall-1/cmd/navigate" "https://evil.example/phish" 1 24
_inject_mqtt_publish "$SC1_DIR" "014" "lab/kiosk/pi-wall-1/cmd/navigate" "https://frigate.local.evil.com/spoof" 1 25
_inject_mqtt_publish "$SC1_DIR" "015" "lab/kiosk/pi-wall-1/cmd/navigate" '{"instance":9,"url":"http://frigate.local/bad"}' 1 26
_inject_mqtt_publish "$SC1_DIR" "016" "lab/kiosk/pi-wall-1/cmd/navigate" '{"instance":1,"url":"http://frigate.local/bad","duration":true}' 1 27
_inject_mqtt_publish "$SC1_DIR" "017" "lab/kiosk/pi-wall-1/cmd/display" "TOGGLE" 1 28
_inject_mqtt_publish "$SC1_DIR" "018" "lab/kiosk/pi-wall-1/cmd/restart" "99" 1 29

assert_succeeds "QoS 1 PUBACKs returned for valid and rejected publishes" \
  _wait_for_broker_cond "$SC1_DIR/events.jsonl" \
  '{11, 12, 13, 14, 21, 22, 23, 24, 25, 26, 27, 28, 29}.issubset({e["packet_id"] for e in events if e["type"] == "puback"})'

assert_succeeds "command file exists" test -f "$MQTT_CMD_FILE"
cmd_perm=$(python3 -c 'import os, sys; print(oct(os.stat(sys.argv[1]).st_mode & 0o777))' "$MQTT_CMD_FILE")
assert_eq "0o600" "$cmd_perm"

expected_cmds=$(cat <<'EOF'
display_off
display_on
restart 1
next 1
navigate 1 0 http://frigate.local:5000/cameras/front
navigate 2 45 https://192.168.1.50/doorbell
navigate 1 86400 https://camuser:camSecret88@frigate.local/clip?token=tok77
restart all
next all
EOF
)
actual_cmds=$(cat "$MQTT_CMD_FILE")
assert_eq "$expected_cmds" "$actual_cmds"

# Bridge log redacts URL credentials and query tokens.
bridge_log=$(cat "$SC1_DIR/bridge.log")
assert_no_match 'camSecret88' "$bridge_log"
assert_no_match 'tok77' "$bridge_log"
assert_match 'https://\*\*\*@frigate\.local/clip\?token=\*\*\*' "$bridge_log"

# Verify SIGUSR1 delivered to parent PID.
sig_wait=0
while [ "$(wc -l < "$SIG_LOG" | tr -d '[:space:]')" -lt 1 ] && [ "$sig_wait" -lt 50 ]; do
  sleep 0.02
  sig_wait=$((sig_wait + 1))
done
sig_count=$(wc -l < "$SIG_LOG" | tr -d '[:space:]')
[ "$sig_count" -ge 1 ] && _pass || _fail "expected >=1 SIGUSR1 signal, got $sig_count"

test_case "MQTT bridge: clean SIGTERM publishes retained availability=offline and DISCONNECT"
_stop_mqtt_bridge
assert_succeeds "offline + DISCONNECT sent on clean stop" \
  _wait_for_broker_cond "$SC1_DIR/events.jsonl" \
  'any(e["type"] == "publish" and e["topic"] == "lab/kiosk/pi-wall-1/availability" and e["payload"] == "offline" and e["retain"] is True for e in events) and any(e["type"] == "disconnect" for e in events)'
_stop_mock_broker

# --- Scenario 3b: MQTT_ALLOW_COMMANDS=false (read-only sensors, no SUBSCRIBE, ignores cmd/#) ---

test_case "MQTT bridge: MQTT_ALLOW_COMMANDS=false omits SUBSCRIBE/controls and ignores injected commands"
SC2_DIR="$TMPDIR_MQTT/sc2"
_start_mock_broker "$SC2_DIR"
SC2_PORT=$(cat "$SC2_DIR/port")

reset_config_defaults
PROFILE_PERSIST_ROOT="$SC2_DIR/runtime"
MQTT_CMD_FILE="$SC2_DIR/runtime/mqtt.cmd"
MQTT_HOST="127.0.0.1"
MQTT_PORT="$SC2_PORT"
MQTT_NODE_ID="readonly-node"
MQTT_TOPIC_PREFIX="kiosk-monitor"
MQTT_DISCOVERY_PREFIX="homeassistant"
MQTT_ALLOW_COMMANDS="false"
MQTT_ALLOW_NAVIGATE="true"
declare -A INSTANCE_MODE=( [1]="chrome" )
declare -A INSTANCE_URL_LIST=( [1]="https://a.local/|https://b.local/" )
STATE_FILE="$SC1_DIR/kiosk.state"

assert_succeeds "start read-only MQTT bridge" _start_bridge_logged "$SIG_CATCHER_PID" "$SC2_DIR/bridge.log"
assert_succeeds "read-only bridge connects and publishes state" \
  _wait_for_broker_cond "$SC2_DIR/events.jsonl" \
  'any(e["type"] == "publish" and e["topic"] == "kiosk-monitor/readonly-node/state" for e in events)'

_inject_mqtt_publish "$SC2_DIR" "001" "kiosk-monitor/readonly-node/cmd/display" "OFF" 1 31
_inject_mqtt_publish "$SC2_DIR" "002" "kiosk-monitor/readonly-node/cmd/navigate" "https://a.local/pop" 1 32
assert_succeeds "read-only bridge PUBACKs QoS 1 without acting" \
  _wait_for_broker_cond "$SC2_DIR/events.jsonl" \
  '{31, 32}.issubset({e["packet_id"] for e in events if e["type"] == "puback"})'

sc2_ok=$(python3 - "$SC2_DIR/events.jsonl" <<'PY'
import json, sys
events = [json.loads(ln) for ln in open(sys.argv[1], encoding="utf-8") if ln.strip()]
assert not any(e["type"] == "subscribe" for e in events), "must not SUBSCRIBE when MQTT_ALLOW_COMMANDS=false"
pub_topics = {e["topic"] for e in events if e["type"] == "publish"}
assert "homeassistant/sensor/kiosk_monitor_readonly-node/status_1/config" in pub_topics
assert "homeassistant/sensor/kiosk_monitor_readonly-node/memory_1/config" in pub_topics
assert not any("/switch/" in t or "/button/" in t for t in pub_topics), pub_topics
print("OK")
PY
)
assert_eq "OK" "$sc2_ok"
assert_fails "no command file written when MQTT_ALLOW_COMMANDS=false" test -s "$MQTT_CMD_FILE"

_stop_mqtt_bridge
_stop_mock_broker

# --- Scenario 3c: MQTT_ALLOW_NAVIGATE=false & MQTT_DISCOVERY_PREFIX="" ---

test_case "MQTT bridge: MQTT_DISCOVERY_PREFIX='' disables discovery and MQTT_ALLOW_NAVIGATE=false ignores cmd/navigate"
SC3_DIR="$TMPDIR_MQTT/sc3"
_start_mock_broker "$SC3_DIR"
SC3_PORT=$(cat "$SC3_DIR/port")

reset_config_defaults
PROFILE_PERSIST_ROOT="$SC3_DIR/runtime"
MQTT_CMD_FILE="$SC3_DIR/runtime/mqtt.cmd"
MQTT_HOST="127.0.0.1"
MQTT_PORT="$SC3_PORT"
MQTT_NODE_ID="nodisc-node"
MQTT_TOPIC_PREFIX="kiosk-monitor"
MQTT_DISCOVERY_PREFIX=""
MQTT_ALLOW_COMMANDS="true"
MQTT_ALLOW_NAVIGATE="false"
declare -A INSTANCE_MODE=( [1]="chrome" )
declare -A INSTANCE_URL_LIST=( [1]="" )
STATE_FILE="$SC1_DIR/kiosk.state"

assert_succeeds "start no-discovery no-navigate bridge" _start_bridge_logged "$SIG_CATCHER_PID" "$SC3_DIR/bridge.log"
assert_succeeds "bridge subscribes and publishes state" \
  _wait_for_broker_cond "$SC3_DIR/events.jsonl" \
  'any(e["type"] == "subscribe" for e in events) and any(e["type"] == "publish" and e["topic"] == "kiosk-monitor/nodisc-node/state" for e in events)'

_inject_mqtt_publish "$SC3_DIR" "001" "kiosk-monitor/nodisc-node/cmd/navigate" "https://frigate.local/cam" 1 41
_inject_mqtt_publish "$SC3_DIR" "002" "kiosk-monitor/nodisc-node/cmd/display" "OFF" 1 42
assert_succeeds "PUBACK received for navigate and display" \
  _wait_for_broker_cond "$SC3_DIR/events.jsonl" \
  '{41, 42}.issubset({e["packet_id"] for e in events if e["type"] == "puback"})'

sc3_ok=$(python3 - "$SC3_DIR/events.jsonl" <<'PY'
import json, sys
events = [json.loads(ln) for ln in open(sys.argv[1], encoding="utf-8") if ln.strip()]
pub_topics = [e["topic"] for e in events if e["type"] == "publish"]
assert not any(t.endswith("/config") or t.startswith("homeassistant/") for t in pub_topics), pub_topics
print("OK")
PY
)
assert_eq "OK" "$sc3_ok"
assert_eq "display_off" "$(cat "$MQTT_CMD_FILE")"

_stop_mqtt_bridge
_stop_mock_broker

# ======================================================================
# 4. Watchdog command draining, popup auto-return, and schedule boundary
# ======================================================================

test_case "handle_mqtt_wake_signal: sets _MQTT_WAKE=1"
_MQTT_WAKE=0
handle_mqtt_wake_signal
assert_eq "1" "$_MQTT_WAKE"

test_case "_drain_mqtt_commands: display_off, display_on, restart, next, and navigate with popup tracking"
reset_config_defaults
MQTT_ALLOW_COMMANDS="true"
MQTT_ALLOW_NAVIGATE="true"
MQTT_NAVIGATE_ALLOWED_HOSTS="frigate.local,grafana.local"
MQTT_CMD_FILE="$TMPDIR_MQTT/drain.cmd"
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
declare -A INSTANCE_PROFILE_DIR=( [1]="$TMPDIR_MQTT/prof1" [2]="$TMPDIR_MQTT/prof2" )
declare -A INSTANCE_OUTPUT=( [1]="HDMI-A-1" [2]="HDMI-A-2" )
declare -A INSTANCE_DISPLAY_OFF=( [1]="no" [2]="no" )
declare -A INSTANCE_OUTPUT_MISS=( [1]=2 [2]=1 )
declare -A INSTANCE_STALL_COUNT=( [1]=3 [2]=2 )
declare -A INSTANCE_FAIL_COUNT=( [1]=1 [2]=1 )
declare -A INSTANCE_NO_WINDOW_COUNT=( [1]=2 [2]=1 )
declare -A INSTANCE_LAST_HASH=( [1]="abc" [2]="def" )
declare -A INSTANCE_FIRST_FRAME_SEEN=( [1]="yes" [2]="yes" )
declare -A INSTANCE_ON_WAITING_PAGE=( [1]="no" [2]="no" )
declare -A INSTANCE_NAV_RETURN_AT=( [1]=0 [2]=0 )
declare -A INSTANCE_NAV_RETURN_URL=( [1]="" [2]="" )
declare -A INSTANCE_HEALTHY_SINCE=( [1]=100 [2]=100 )
declare -A INSTANCE_BACKOFF_UNTIL=( [1]=200 [2]=200 )

# Mock hardware/browser effectors to observe exact calls offline.
POWER_CALLS=()
_set_display_power() { POWER_CALLS+=("$1:$2"); return 0; }

STOPPED_IDS=()
LAUNCHED_IDS=()
stop_instance() { STOPPED_IDS+=("$1"); }
launch_instance() { LAUNCHED_IDS+=("$1"); return 0; }
refresh_outputs() { return 0; }
capture_output_hash() { printf 'newhash\n'; }
health_check_instance() { return 0; }

CDP_CALLS=()
_chrome_cdp_navigate() { CDP_CALLS+=("$1|$2"); return 0; }

# 4a: display_off and display_on
printf 'display_off\n' > "$MQTT_CMD_FILE"
_drain_mqtt_commands
assert_eq "1" "$_MQTT_DRAINED_COUNT"
assert_eq "off" "$_DISPLAY_MANUAL_STATE"
assert_eq "yes" "${INSTANCE_DISPLAY_OFF[1]}"
assert_eq "yes" "${INSTANCE_DISPLAY_OFF[2]}"
assert_eq "0" "${INSTANCE_STALL_COUNT[1]}"
assert_eq "1:off 2:off" "${POWER_CALLS[*]}"

POWER_CALLS=()
printf 'display_on\n' > "$MQTT_CMD_FILE"
_drain_mqtt_commands
assert_eq "1" "$_MQTT_DRAINED_COUNT"
assert_eq "on" "$_DISPLAY_MANUAL_STATE"
assert_eq "no" "${INSTANCE_DISPLAY_OFF[1]}"
assert_eq "no" "${INSTANCE_DISPLAY_OFF[2]}"
assert_eq "1:on 2:on" "${POWER_CALLS[*]}"

# 4b: restart 1 (also verifies real restart_instance clears popup return URL)
INSTANCE_ACTIVE_URL[1]="https://frigate.local/cameras/popup"
INSTANCE_NAV_RETURN_URL[1]="https://frigate.local/#birdseye"
INSTANCE_NAV_RETURN_AT[1]=9999999999
printf 'restart 1\n' > "$MQTT_CMD_FILE"
_drain_mqtt_commands
assert_eq "1" "$_MQTT_DRAINED_COUNT"
assert_eq "1" "${STOPPED_IDS[*]}"
assert_eq "1" "${LAUNCHED_IDS[*]}"
assert_eq "https://frigate.local/#birdseye" "${INSTANCE_ACTIVE_URL[1]}"
assert_eq "" "${INSTANCE_NAV_RETURN_URL[1]}"
assert_eq "0" "${INSTANCE_NAV_RETURN_AT[1]}"

# 4c: next 1 advances playlist slide 0 -> 1 via CDP
CDP_CALLS=()
printf 'next 1\n' > "$MQTT_CMD_FILE"
_drain_mqtt_commands
assert_eq "1" "$_MQTT_DRAINED_COUNT"
assert_eq "1" "${INSTANCE_PLAYLIST_IDX[1]}"
assert_eq "https://grafana.local/d/noc" "${INSTANCE_ACTIVE_URL[1]}"
assert_eq "$TMPDIR_MQTT/prof1|https://grafana.local/d/noc" "${CDP_CALLS[0]}"

# 4d: navigate via _drain_mqtt_commands + defense-in-depth rejection of unsafe / disallowed URLs
CDP_CALLS=()
cat > "$MQTT_CMD_FILE" <<'EOF'
navigate 1 30 https://frigate.local/cameras/front
navigate 1 30 file:///etc/passwd
navigate 1 30 https://evil.example/nope
navigate 2 30 https://frigate.local/vlc-ignored
EOF
_drain_mqtt_commands
assert_eq "1" "$_MQTT_DRAINED_COUNT"
assert_eq "https://frigate.local/cameras/front" "${INSTANCE_ACTIVE_URL[1]}"
assert_eq "https://grafana.local/d/noc" "${INSTANCE_NAV_RETURN_URL[1]}"
assert_eq "1" "${#CDP_CALLS[@]}"

# 4e: MQTT_ALLOW_COMMANDS=false deletes command file without executing anything
MQTT_ALLOW_COMMANDS="false"
POWER_CALLS=()
printf 'display_off\n' > "$MQTT_CMD_FILE"
_drain_mqtt_commands
assert_eq "0" "$_MQTT_DRAINED_COUNT"
assert_eq "0" "${#POWER_CALLS[@]}"
assert_fails "cmd file removed when MQTT_ALLOW_COMMANDS=false" test -e "$MQTT_CMD_FILE"
MQTT_ALLOW_COMMANDS="true"

test_case "_mqtt_navigate_instance & _mqtt_check_nav_returns: overlapping timed popups preserve original URL and auto-return on expiry"
CDP_CALLS=()
INSTANCE_ACTIVE_URL[1]="https://grafana.local/d/noc"
INSTANCE_NAV_RETURN_URL[1]=""
INSTANCE_NAV_RETURN_AT[1]=0

# Popup #1 at t=1000 for 30s -> expires at 1030.
assert_succeeds "first timed popup succeeds" _mqtt_navigate_instance 1 30 "https://frigate.local/cameras/front" 1000
assert_eq "https://frigate.local/cameras/front" "${INSTANCE_ACTIVE_URL[1]}"
assert_eq "https://grafana.local/d/noc" "${INSTANCE_NAV_RETURN_URL[1]}"
assert_eq "1030" "${INSTANCE_NAV_RETURN_AT[1]}"

# Overlapping Popup #2 at t=1010 for 40s -> extends return to 1050 while preserving original pre-popup URL.
assert_succeeds "overlapping popup preserves original return URL" _mqtt_navigate_instance 1 40 "https://frigate.local/cameras/back" 1010
assert_eq "https://frigate.local/cameras/back" "${INSTANCE_ACTIVE_URL[1]}"
assert_eq "https://grafana.local/d/noc" "${INSTANCE_NAV_RETURN_URL[1]}"
assert_eq "1050" "${INSTANCE_NAV_RETURN_AT[1]}"

# Before expiry (t=1049): stays on popup.
CDP_CALLS=()
_mqtt_check_nav_returns 1049
assert_eq "0" "$_MQTT_NAV_RETURNED"
assert_eq "https://frigate.local/cameras/back" "${INSTANCE_ACTIVE_URL[1]}"
assert_eq "0" "${#CDP_CALLS[@]}"

# At expiry (t=1050): restores original pre-popup URL via CDP and clears timer.
_mqtt_check_nav_returns 1050
assert_eq "1" "$_MQTT_NAV_RETURNED"
assert_eq "https://grafana.local/d/noc" "${INSTANCE_ACTIVE_URL[1]}"
assert_eq "" "${INSTANCE_NAV_RETURN_URL[1]}"
assert_eq "0" "${INSTANCE_NAV_RETURN_AT[1]}"
assert_eq "$TMPDIR_MQTT/prof1|https://grafana.local/d/noc" "${CDP_CALLS[0]}"

# Subsequent tick is a clean no-op.
CDP_CALLS=()
_mqtt_check_nav_returns 1060
assert_eq "0" "$_MQTT_NAV_RETURNED"
assert_eq "0" "${#CDP_CALLS[@]}"

# Permanent navigate (duration=0) cancels an active timed popup return timer.
assert_succeeds "start timed popup" _mqtt_navigate_instance 1 60 "https://frigate.local/cameras/temp" 2000
assert_eq "2060" "${INSTANCE_NAV_RETURN_AT[1]}"
assert_succeeds "permanent navigate clears return timer" _mqtt_navigate_instance 1 0 "https://frigate.local/cameras/perm" 2010
assert_eq "0" "${INSTANCE_NAV_RETURN_AT[1]}"
assert_eq "" "${INSTANCE_NAV_RETURN_URL[1]}"
assert_eq "https://frigate.local/cameras/perm" "${INSTANCE_ACTIVE_URL[1]}"

# restart all restarts both configured instances.
STOPPED_IDS=()
LAUNCHED_IDS=()
printf 'restart all\n' > "$MQTT_CMD_FILE"
_drain_mqtt_commands
assert_eq "1" "$_MQTT_DRAINED_COUNT"
assert_eq "1 2" "${STOPPED_IDS[*]}"
assert_eq "1 2" "${LAUNCHED_IDS[*]}"

test_case "_display_schedule_boundary_check: resets manual MQTT display override only when schedule crosses boundary"
DISPLAY_OFF_AT="22:00"
DISPLAY_ON_AT="07:00"
_DISPLAY_SCHED_PREV=""
_DISPLAY_MANUAL_STATE="off"

# First check during scheduled-on window records prev=on without clearing manual override.
_display_schedule_boundary_check "21:30"
assert_eq "on" "$_DISPLAY_SCHED_PREV"
assert_eq "off" "$_DISPLAY_MANUAL_STATE"

# Still inside scheduled-on window -> manual override persists.
_display_schedule_boundary_check "21:59"
assert_eq "on" "$_DISPLAY_SCHED_PREV"
assert_eq "off" "$_DISPLAY_MANUAL_STATE"

# Crosses on -> off boundary at 22:00 -> manual override cleared.
_display_schedule_boundary_check "22:00"
assert_eq "off" "$_DISPLAY_SCHED_PREV"
assert_eq "" "$_DISPLAY_MANUAL_STATE"

# Operator turns display on manually during off-window; persists across midnight until 07:00.
_DISPLAY_MANUAL_STATE="on"
_display_schedule_boundary_check "02:30"
assert_eq "off" "$_DISPLAY_SCHED_PREV"
assert_eq "on" "$_DISPLAY_MANUAL_STATE"

# Crosses off -> on boundary at 07:00 -> manual override cleared.
_display_schedule_boundary_check "07:00"
assert_eq "on" "$_DISPLAY_SCHED_PREV"
assert_eq "" "$_DISPLAY_MANUAL_STATE"

# ======================================================================
# 5. CLI diagnostics: --status [--json] and --doctor
# ======================================================================

test_case "--status --json: includes mqtt object, auto-defaults TLS port 8883, and masks MQTT_PASSWORD as '***'"
STATUS_STATE="$TMPDIR_MQTT/status.state"
cat > "$STATUS_STATE" <<EOF
STATE_TIME=$(date +%s)
STATE_VERSION=6.17.0
STATE_IDS=1
STATE_DISPLAY_POWER=ON
STATE_MQTT_ENABLED=true
STATE_MQTT_BRIDGE_RUNNING=true
STATE_MQTT_BRIDGE_PID=12345
STATE_MQTT_NODE_ID=wall01
STATE_1_MODE=chrome
STATE_1_TARGET=HDMI-A-1
STATE_1_ACTUAL=HDMI-A-1
STATE_1_WINDOW=mapped
STATE_1_HEALTH_FAILS=0
STATE_1_STALL=0
STATE_1_RSS_MB=200
STATE_1_ACTIVE_URL=https://dash.local/
STATE_1_PLAYLIST_INDEX=1
STATE_1_PLAYLIST_TOTAL=1
STATE_1_VERDICT=healthy
EOF

STATUS_CONF="$TMPDIR_MQTT/status-mqtt.conf"
cat > "$STATUS_CONF" <<EOF
MODE="chrome"
URL="https://dash.local/"
STATE_FILE="$STATUS_STATE"
GUI_USER=""
MQTT_HOST="broker.local"
MQTT_TLS=true
MQTT_USER="ha_user"
MQTT_PASSWORD="superSecretMqttPassword99"
MQTT_TOPIC_PREFIX="home/kiosk"
MQTT_DISCOVERY_PREFIX="homeassistant"
MQTT_NODE_ID="wall01"
MQTT_ALLOW_COMMANDS=true
MQTT_ALLOW_NAVIGATE=true
MQTT_NAVIGATE_ALLOWED_HOSTS="frigate.local,192.168.1.50"
EOF
chmod 0600 "$STATUS_CONF"

run_kiosk --config "$STATUS_CONF" --status --json
assert_eq "0" "$LAST_RC"
assert_no_match 'superSecretMqttPassword99' "$LAST_STDOUT"
assert_no_match 'superSecretMqttPassword99' "$LAST_STDERR"

status_json_ok=$(KM_JSON="$LAST_STDOUT" python3 - <<'PY'
import json, os
d = json.loads(os.environ["KM_JSON"])
m = d["mqtt"]
assert m["enabled"] is True, m
assert m["host"] == "broker.local", m
assert m["port"] == 8883, m
assert m["tls"] is True, m
assert m["tls_insecure"] is False, m
assert m["user"] == "ha_user", m
assert m["password"] == "***", m
assert m["topic_prefix"] == "home/kiosk", m
assert m["discovery_prefix"] == "homeassistant", m
assert m["node_id"] == "wall01", m
assert m["allow_commands"] is True, m
assert m["allow_navigate"] is True, m
assert m["navigate_allowed_hosts"] == ["frigate.local", "192.168.1.50"], m
assert m["bridge_running"] is True, m
print("OK")
PY
)
assert_eq "OK" "$status_json_ok"

# Human-readable --status also masks MQTT_PASSWORD.
run_kiosk --config "$STATUS_CONF" --status
assert_eq "0" "$LAST_RC"
assert_match 'Home Assistant / MQTT:' "$LAST_STDOUT"
assert_match 'password=\*\*\*' "$LAST_STDOUT"
assert_no_match 'superSecretMqttPassword99' "$LAST_STDOUT"

# Disabled MQTT config reports mqtt.enabled=false and password=null.
DISABLED_CONF="$TMPDIR_MQTT/status-mqtt-off.conf"
cat > "$DISABLED_CONF" <<EOF
MODE="chrome"
URL="https://dash.local/"
STATE_FILE="$TMPDIR_MQTT/no-such.state"
GUI_USER=""
EOF
run_kiosk --config "$DISABLED_CONF" --status --json
assert_eq "0" "$LAST_RC"
disabled_ok=$(KM_JSON="$LAST_STDOUT" python3 - <<'PY'
import json, os
m = json.loads(os.environ["KM_JSON"])["mqtt"]
assert m["enabled"] is False and m["host"] is None and m["password"] is None and m["bridge_running"] is False, m
print("OK")
PY
)
assert_eq "OK" "$disabled_ok"

# Credentials loaded via MQTT_PASSWORD_FILE are also masked as '***' in --status --json.
STATUS_PF="$TMPDIR_MQTT/status-creds.pass"
printf 'MQTT_USER="file_ha_user"\nMQTT_PASSWORD="fileSecretPassword77"\n' > "$STATUS_PF"
chmod 0600 "$STATUS_PF"
STATUS_PF_CONF="$TMPDIR_MQTT/status-mqtt-pf.conf"
cat > "$STATUS_PF_CONF" <<EOF
MODE="chrome"
URL="https://dash.local/"
STATE_FILE="$STATUS_STATE"
GUI_USER=""
MQTT_HOST="broker.local"
MQTT_PASSWORD_FILE="$STATUS_PF"
EOF
run_kiosk --config "$STATUS_PF_CONF" --status --json
assert_eq "0" "$LAST_RC"
assert_no_match 'fileSecretPassword77' "$LAST_STDOUT"
pf_status_ok=$(KM_JSON="$LAST_STDOUT" python3 - <<'PY'
import json, os
m = json.loads(os.environ["KM_JSON"])["mqtt"]
assert m["user"] == "file_ha_user" and m["password"] == "***", m
print("OK")
PY
)
assert_eq "OK" "$pf_status_ok"

test_case "--doctor: MQTT_HOST TCP reachability (local listener vs closed port), MQTT_PASSWORD_FILE perms, and world-readable config warning"
TCP_PORT_FILE="$TMPDIR_MQTT/doctor-tcp.port"
python3 - "$TCP_PORT_FILE" <<'PY' &
import os, socket, sys
srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
srv.bind(("127.0.0.1", 0))
port = srv.getsockname()[1]
srv.listen(8)
with open(sys.argv[1] + ".tmp", "w", encoding="utf-8") as fh:
    fh.write(f"{port}\n")
os.replace(sys.argv[1] + ".tmp", sys.argv[1])
while True:
    try:
        conn, _ = srv.accept()
        conn.close()
    except OSError:
        break
PY
TCP_LISTENER_PID=$!
tcp_w=0
while [ ! -s "$TCP_PORT_FILE" ] && [ "$tcp_w" -lt 100 ]; do
  sleep 0.03
  tcp_w=$((tcp_w + 1))
done
[ -s "$TCP_PORT_FILE" ] || _fail "local TCP listener did not start"
OPEN_PORT=$(cat "$TCP_PORT_FILE")

# Reserve and immediately close a loopback port so TCP connect fails with ECONNREFUSED.
CLOSED_PORT=$(python3 - <<'PY'
import socket
s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
s.bind(("127.0.0.1", 0))
p = s.getsockname()[1]
s.close()
print(p)
PY
)

# Case A: reachable local TCP broker + strict 0600 MQTT_PASSWORD_FILE + strict 0640 config.
DOC_PASS_STRICT="$TMPDIR_MQTT/doc-strict.pass"
printf 'strict-secret\n' > "$DOC_PASS_STRICT"
chmod 0600 "$DOC_PASS_STRICT"

DOC_CONF_OK="$TMPDIR_MQTT/doctor-ok.conf"
cat > "$DOC_CONF_OK" <<EOF
MODE="chrome"
URL="https://dash.local/"
GUI_USER=""
MQTT_HOST="127.0.0.1"
MQTT_PORT="$OPEN_PORT"
MQTT_PASSWORD_FILE="$DOC_PASS_STRICT"
MQTT_NODE_ID="doc-ok"
EOF
chmod 0600 "$DOC_CONF_OK"

run_kiosk --config "$DOC_CONF_OK" --doctor
assert_match "\\[ok\\] MQTT configured: 127\\.0\\.0\\.1:${OPEN_PORT}" "$LAST_STDOUT"
assert_match "\\[ok\\] MQTT_PASSWORD_FILE readable with restricted permissions: " "$LAST_STDOUT"
assert_match "\\[ok\\] MQTT broker 127\\.0\\.0\\.1:${OPEN_PORT} TCP reachable \\(plain\\)" "$LAST_STDOUT"
assert_no_match 'contains MQTT_PASSWORD and is world-readable' "$LAST_STDOUT"

# Case B: closed port + permissive 0644 MQTT_PASSWORD_FILE + world-readable 0644 config with inline MQTT_PASSWORD.
DOC_PASS_LOOSE="$TMPDIR_MQTT/doc-loose.pass"
printf 'loose-secret\n' > "$DOC_PASS_LOOSE"
chmod 0644 "$DOC_PASS_LOOSE"

DOC_CONF_WARN="$TMPDIR_MQTT/doctor-warn.conf"
cat > "$DOC_CONF_WARN" <<EOF
MODE="chrome"
URL="https://dash.local/"
GUI_USER=""
MQTT_HOST="127.0.0.1"
MQTT_PORT="$CLOSED_PORT"
MQTT_PASSWORD="inline-world-readable-secret"
MQTT_PASSWORD_FILE="$DOC_PASS_LOOSE"
MQTT_NODE_ID="doc-warn"
EOF
chmod 0644 "$DOC_CONF_WARN"

run_kiosk --config "$DOC_CONF_WARN" --doctor
assert_match "\\[warn\\] MQTT_PASSWORD_FILE .* has permissive mode 644" "$LAST_STDOUT"
assert_match "\\[warn\\] config file .* contains MQTT_PASSWORD and is world-readable \\(mode 644\\)" "$LAST_STDOUT"
assert_match "\\[warn\\] MQTT broker 127\\.0\\.0\\.1:${CLOSED_PORT} unreachable" "$LAST_STDOUT"
assert_no_match 'inline-world-readable-secret' "$LAST_STDOUT"

# Case C: restricted 0640 config with inline MQTT_PASSWORD suppresses world-readable warning.
DOC_CONF_0640="$TMPDIR_MQTT/doctor-0640.conf"
cat > "$DOC_CONF_0640" <<EOF
MODE="chrome"
URL="https://dash.local/"
GUI_USER=""
MQTT_HOST="127.0.0.1"
MQTT_PORT="$OPEN_PORT"
MQTT_PASSWORD="inline-restricted-secret"
EOF
chmod 0640 "$DOC_CONF_0640"

run_kiosk --config "$DOC_CONF_0640" --doctor
assert_match "\\[ok\\] MQTT broker 127\\.0\\.0\\.1:${OPEN_PORT} TCP reachable \\(plain\\)" "$LAST_STDOUT"
assert_no_match 'contains MQTT_PASSWORD and is world-readable' "$LAST_STDOUT"
assert_no_match 'inline-restricted-secret' "$LAST_STDOUT"

# Case D: unreadable/missing MQTT_PASSWORD_FILE reports [error].
DOC_CONF_ERR="$TMPDIR_MQTT/doctor-err.conf"
cat > "$DOC_CONF_ERR" <<EOF
MODE="chrome"
URL="https://dash.local/"
GUI_USER=""
MQTT_HOST="127.0.0.1"
MQTT_PORT="$OPEN_PORT"
MQTT_PASSWORD_FILE="$TMPDIR_MQTT/missing.pass"
EOF
chmod 0600 "$DOC_CONF_ERR"

run_kiosk --config "$DOC_CONF_ERR" --doctor
assert_match "\\[error\\] MQTT_PASSWORD_FILE is not readable:" "$LAST_STDOUT"

kill "$TCP_LISTENER_PID" 2>/dev/null || true
wait "$TCP_LISTENER_PID" 2>/dev/null || true
TCP_LISTENER_PID=""
