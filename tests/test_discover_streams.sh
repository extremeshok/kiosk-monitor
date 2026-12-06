#!/usr/bin/env bash
# Tests for --discover-streams:
#   - Probe order: Frigate (/api/go2rtc/streams -> /api/config) -> standalone go2rtc
#     (/api/streams + /api/config YAML) -> MediaMTX (/v3/paths/list + /v3/config/global/get)
#     -> Viseron (/api/v1/cameras) -> UniFi Protect Integration API
#   - --rtsp-port override & Docker port-mapping note (exempting 80/443/5000/8971)
#   - WebUI views (/#birdseye, /?group=<Name>, /#<cam>) + /api/version
#   - RTSP credentials, masked '*' password guard, birdseye.restream + idle_heartbeat_fps notes
#   - Authenticated HTTPS :8971 (--user/--password/--insecure), HTTP 401 & TLS error hints
#   - Secret hygiene: Basic Auth and X-API-KEY passed via curl -K - stdin (never argv)

# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMPDIR=$(mktemp -d)
trap 'rm -rf "$TMPDIR"; _summary' EXIT
ARGV_LOG="$TMPDIR/curl-argv.log"
STDIN_LOG="$TMPDIR/curl-stdin.log"
: > "$ARGV_LOG"
: > "$STDIN_LOG"

cat >"$TMPDIR/curl" <<EOF
#!/usr/bin/env bash
url=\${@: -1}
printf '%s\n' "\$*" >> "$ARGV_LOG"
has_w=0; has_k=0; has_csrf=0; is_post=0; has_k_stdin=0; cookie_jar=""; cookie_read=""
prev=""
for arg in "\$@"; do
  case "\$prev" in
    -c) cookie_jar="\$arg" ;;
    -b) cookie_read="\$arg" ;;
    -K|--config) [ "\$arg" = "-" ] && has_k_stdin=1 ;;
  esac
  case "\$arg" in
    -w) has_w=1 ;;
    -k) has_k=1 ;;
    POST) is_post=1 ;;
    "X-CSRF-TOKEN: 1") has_csrf=1 ;;
  esac
  prev="\$arg"
done
cfg_stdin=""
if [ "\$has_k_stdin" -eq 1 ]; then
  cfg_stdin=\$(cat)
  printf 'URL=%s\n%s\n---\n' "\$url" "\$cfg_stdin" >> "$STDIN_LOG"
fi

case "\$url" in
  # Frigate with /api/go2rtc/streams populated
  http://test-frigate-proxy/api/go2rtc/streams) cat "$FIXTURES_DIR/frigate-api-go2rtc-streams.json" ;;
  http://test-frigate-proxy/api/config)         cat "$FIXTURES_DIR/frigate-api-config-no-streams.json" ;;
  # Frigate with auto-generated Birdseye only
  http://test-frigate-birdseye-only/api/go2rtc/streams) cat "$FIXTURES_DIR/frigate-api-go2rtc-streams-birdseye-only.json" ;;
  http://test-frigate-birdseye-only/api/config)         cat "$FIXTURES_DIR/frigate-api-config-no-streams.json" ;;
  # Frigate hosted via Docker on a non-default external port (:30059)
  http://test-frigate-docker:30059/api/go2rtc/streams) cat "$FIXTURES_DIR/frigate-api-go2rtc-streams-birdseye-only.json" ;;
  http://test-frigate-docker:30059/api/config)         cat "$FIXTURES_DIR/frigate-api-config.json" ;;
  # Frigate 0.18 with camera_groups, disabled camera, idle_heartbeat_fps=0, and /api/version
  http://test-frigate-v18:5000/api/go2rtc/streams) cat "$FIXTURES_DIR/frigate-api-go2rtc-streams.json" ;;
  http://test-frigate-v18:5000/api/version)        printf '0.18.2-cfa08c5\n' ;;
  http://test-frigate-v18:5000/api/config)
    printf '{"version":"0.18.2","go2rtc":{"rtsp":{"listen":":8554"},"streams":{}},"birdseye":{"enabled":true,"restream":true,"idle_heartbeat_fps":0},"camera_groups":{"Birdseye":{},"Entrance":{}},"cameras":{"front_door":{"enabled":true},"back_yard":{"enabled":true},"offline_cam":{"enabled":false}}}' ;;
  # Frigate with masked '*' RTSP password
  http://test-frigate-masked:5000/api/go2rtc/streams) cat "$FIXTURES_DIR/frigate-api-go2rtc-streams-birdseye-only.json" ;;
  http://test-frigate-masked:5000/api/config)
    printf '{"version":"0.18.2","go2rtc":{"rtsp":{"listen":":8554","username":"admin","password":"********"},"streams":{}},"birdseye":{"enabled":true,"restream":true}}' ;;
  # Frigate on HTTPS :443 (default port) and HTTP :80 (default port)
  https://test-frigate-443/api/go2rtc/streams) cat "$FIXTURES_DIR/frigate-api-go2rtc-streams-birdseye-only.json" ;;
  https://test-frigate-443/api/config)         cat "$FIXTURES_DIR/frigate-api-config.json" ;;
  http://test-frigate-80:80/api/go2rtc/streams) cat "$FIXTURES_DIR/frigate-api-go2rtc-streams-birdseye-only.json" ;;
  http://test-frigate-80:80/api/config)         cat "$FIXTURES_DIR/frigate-api-config.json" ;;
  # Authenticated HTTPS :8971 Frigate (requires -k and /api/login JWT cookie)
  https://test-frigate-8971:8971/api/login)
    [ "\$has_k" -eq 1 ] || exit 60
    [ "\$is_post" -eq 1 ] && [ "\$has_csrf" -eq 1 ] || exit 22
    body=\$(cat)
    case "\$body" in
      *'"user": "viewer"'*'"password": "s3cr3t"'*|*'"user":"viewer"'*'"password":"s3cr3t"'*)
        [ -n "\$cookie_jar" ] && printf 'jwt=ok\n' > "\$cookie_jar"
        printf '{"ok":true}'
        exit 0 ;;
      *) exit 22 ;;
    esac ;;
  https://test-frigate-8971:8971/api/go2rtc/streams)
    [ "\$has_k" -eq 1 ] || exit 60
    if [ -n "\$cookie_read" ] && grep -q 'jwt=ok' "\$cookie_read" 2>/dev/null; then
      cat "$FIXTURES_DIR/frigate-api-go2rtc-streams-birdseye-only.json"
      exit 0
    fi
    [ "\$has_w" -eq 1 ] && { printf '401'; exit 0; }
    exit 22 ;;
  https://test-frigate-8971:8971/api/config)
    [ "\$has_k" -eq 1 ] || exit 60
    if [ -n "\$cookie_read" ] && grep -q 'jwt=ok' "\$cookie_read" 2>/dev/null; then
      cat "$FIXTURES_DIR/frigate-api-config.json"
      exit 0
    fi
    [ "\$has_w" -eq 1 ] && { printf '401'; exit 0; }
    exit 22 ;;
  https://test-frigate-8971:8971/api/version)
    [ "\$has_k" -eq 1 ] || exit 60
    if [ -n "\$cookie_read" ] && grep -q 'jwt=ok' "\$cookie_read" 2>/dev/null; then
      printf '0.18.3\n'
      exit 0
    fi
    [ "\$has_w" -eq 1 ] && { printf '401'; exit 0; }
    exit 22 ;;
  https://test-frigate-8971:8971/api/streams)
    [ "\$has_k" -eq 1 ] || exit 60
    [ "\$has_w" -eq 1 ] && { printf '401'; exit 0; }
    exit 22 ;;
  # Old Frigate without the /api/go2rtc proxy
  http://test-frigate-no-proxy/api/go2rtc/streams) exit 22 ;;
  http://test-frigate-no-proxy/api/config)         cat "$FIXTURES_DIR/frigate-api-config.json" ;;
  # Frigate with RTSP auth
  http://test-frigate-auth/api/go2rtc/streams)     cat "$FIXTURES_DIR/frigate-api-go2rtc-streams-birdseye-only.json" ;;
  http://test-frigate-auth/api/config)             cat "$FIXTURES_DIR/frigate-api-config-with-rtsp-auth.json" ;;
  # Frigate with alternate rtsp.listen port form
  http://test-frigate-rtsp-tcp/api/go2rtc/streams) exit 22 ;;
  http://test-frigate-rtsp-tcp/api/config)         cat "$FIXTURES_DIR/frigate-api-config-rtsp-tcp.json" ;;
  # Frigate with empty everything
  http://test-frigate-empty/api/go2rtc/streams) printf '{}\n' ;;
  http://test-frigate-empty/api/config)         cat "$FIXTURES_DIR/frigate-api-config-no-streams.json" ;;
  # Standalone go2rtc
  http://test-go2rtc-direct/api/go2rtc/streams) exit 22 ;;
  http://test-go2rtc-direct/api/config)         exit 22 ;;
  http://test-go2rtc-direct/api/streams)        cat "$FIXTURES_DIR/go2rtc-api-streams.json" ;;
  # Standalone go2rtc with custom rtsp.listen, api.base_path, and Basic Auth via -K -
  http://test-go2rtc-custom:1984/api/streams)
    if [ "\$has_k_stdin" -eq 1 ] && [[ "\$cfg_stdin" == *'user = "g2user:g2s3cr3t"'* ]]; then
      printf '{"front_door":{},"back_yard":{},"garage":{}}\n'
      exit 0
    fi
    [ "\$has_w" -eq 1 ] && { printf '401'; exit 0; }
    exit 22 ;;
  http://test-go2rtc-custom:1984/api/config)
    if [ "\$has_k_stdin" -eq 1 ] && [[ "\$cfg_stdin" == *'user = "g2user:g2s3cr3t"'* ]]; then
      printf 'rtsp:\n  listen: ":8555"\napi:\n  base_path: "/go2rtc"\n'
      exit 0
    fi
    [ "\$has_w" -eq 1 ] && { printf '401'; exit 0; }
    exit 22 ;;
  # Standalone go2rtc with single camera (no multi-camera grid)
  http://test-go2rtc-single:1984/api/streams)   printf '{"only_cam":{}}\n' ;;
  http://test-go2rtc-single:1984/api/config)    printf 'rtsp:\n  listen: "tcp://0.0.0.0:9554"\n' ;;
  # MediaMTX with custom ports & WebRTC/RTSP/HLS
  http://test-mediamtx:9997/v3/paths/list)
    printf '{"items":[{"name":"cam1","ready":true},{"name":"cam2","ready":false}]}\n' ;;
  http://test-mediamtx:9997/v3/config/global/get)
    printf '{"rtspAddress":":8555","webrtcAddress":":8890","hlsAddress":":8880","rtspEncryption":"no","webrtcEncryption":false,"hlsEncryption":false}\n' ;;
  # MediaMTX with Basic Auth via -K - and strict RTSPS/HTTPS encryption
  http://test-mediamtx-auth:9997/v3/paths/list)
    if [ "\$has_k_stdin" -eq 1 ] && [[ "\$cfg_stdin" == *'user = "mtx:mtxs3cr3t"'* ]]; then
      printf '{"items":[{"name":"lobby","ready":true}]}\n'
      exit 0
    fi
    [ "\$has_w" -eq 1 ] && { printf '401'; exit 0; }
    exit 22 ;;
  http://test-mediamtx-auth:9997/v3/config/global/get)
    if [ "\$has_k_stdin" -eq 1 ] && [[ "\$cfg_stdin" == *'user = "mtx:mtxs3cr3t"'* ]]; then
      printf '{"rtspAddress":":8322","webrtcAddress":":8889","hlsAddress":":8888","rtspEncryption":"strict","webrtcEncryption":true,"hlsEncryption":true}\n'
      exit 0
    fi
    exit 22 ;;
  # MediaMTX with empty paths list
  http://test-mediamtx-empty:9997/v3/paths/list) printf '{"items":[]}\n' ;;
  # MediaMTX with API disabled on :9997 (connection refused)
  http://test-mediamtx-off:9997/*) exit 7 ;;
  # Viseron
  http://test-viseron:8888/api/v1/cameras)
    printf '{"front_door":{"name":"Front Door"},"driveway":{"name":"Driveway"}}\n' ;;
  # UniFi Protect Integration API (requires -k and X-API-KEY via -K -)
  https://test-unifi.local/proxy/protect/integration/v1/cameras)
    [ "\$has_k" -eq 1 ] || exit 60
    if [ "\$has_k_stdin" -eq 1 ] && [[ "\$cfg_stdin" == *'header = "X-API-KEY: unifi-s3cr3t-key-99"'* ]]; then
      printf '[{"id":"cam-front-1","name":"Front Porch"},{"id":"cam-yard-2","name":"Back Yard"}]\n'
      exit 0
    fi
    [ "\$has_w" -eq 1 ] && { printf '401'; exit 0; }
    exit 22 ;;
  https://test-unifi.local/proxy/protect/integration/v1/cameras/cam-front-1/rtsps-stream)
    [ "\$has_k" -eq 1 ] || exit 60
    if [ "\$has_k_stdin" -eq 1 ] && [[ "\$cfg_stdin" == *'header = "X-API-KEY: unifi-s3cr3t-key-99"'* ]]; then
      printf '{"high":"rtsps://192.168.1.10:7441/FrontHighTok123?enableSrtp","medium":"rtsps://192.168.1.10:7441/FrontMedTok456?enableSrtp"}\n'
      exit 0
    fi
    exit 22 ;;
  https://test-unifi.local/proxy/protect/integration/v1/cameras/cam-yard-2/rtsps-stream)
    [ "\$has_k" -eq 1 ] || exit 60
    if [ "\$has_k_stdin" -eq 1 ] && [[ "\$cfg_stdin" == *'header = "X-API-KEY: unifi-s3cr3t-key-99"'* ]]; then
      printf '{"high":"rtsps://192.168.1.10:7441/YardHighTok789?enableSrtp"}\n'
      exit 0
    fi
    exit 22 ;;
  https://test-unifi-empty.local/proxy/protect/integration/v1/cameras)
    [ "\$has_k" -eq 1 ] || exit 60
    if [ "\$has_k_stdin" -eq 1 ] && [[ "\$cfg_stdin" == *'header = "X-API-KEY: unifi-s3cr3t-key-99"'* ]]; then
      printf '[{"id":"cam-disabled","name":"Disabled Cam"}]\n'
      exit 0
    fi
    exit 22 ;;
  https://test-unifi-empty.local/proxy/protect/integration/v1/cameras/cam-disabled/rtsps-stream)
    [ "\$has_k" -eq 1 ] || exit 60
    printf '{}\n' ;;
  # Completely down host
  http://test-down/api/go2rtc/streams|http://test-down/api/config|http://test-down/api/streams) exit 7 ;;
  # Frigate with birdseye.restream=false
  http://test-frigate-bs-false/api/go2rtc/streams) cat "$FIXTURES_DIR/frigate-api-go2rtc-streams.json" ;;
  http://test-frigate-bs-false/api/config)         cat "$FIXTURES_DIR/frigate-api-config-birdseye-restream-false.json" ;;
  *) exit 22 ;;
esac
EOF
chmod +x "$TMPDIR/curl"
export PATH="$TMPDIR:$PATH"

# ---- /api/go2rtc/streams is the preferred path ---------------------------

test_case "frigate-proxy path: detected via /api/go2rtc/streams when populated"
run_kiosk --discover-streams http://test-frigate-proxy
assert_match 'Frigate detected.*via /api/go2rtc/streams' "$LAST_STDOUT"
assert_match 'rtsp://test-frigate-proxy:8554/birdseye' "$LAST_STDOUT"
assert_match 'rtsp://test-frigate-proxy:8554/front_door' "$LAST_STDOUT"
assert_match 'rtsp://test-frigate-proxy:8554/back_yard' "$LAST_STDOUT"

test_case "frigate-proxy path: surfaces auto-generated Birdseye"
run_kiosk --discover-streams http://test-frigate-birdseye-only
assert_match 'rtsp://test-frigate-birdseye-only:8554/birdseye' "$LAST_STDOUT"
assert_eq "0" "$LAST_RC"

# ---- WebUI views + /api/version + idle_heartbeat_fps tip -----------------

test_case "WebUI views: lists /#birdseye, /?group=<Name>, /#<cam> and skips disabled cameras"
run_kiosk --discover-streams 'http://test-frigate-v18:5000/#birdseye'
assert_eq "0" "$LAST_RC"
assert_match 'v0\.18\.2-cfa08c5' "$LAST_STDOUT"
assert_match 'Frigate WebUI views' "$LAST_STDOUT"
assert_match 'http://test-frigate-v18:5000/#birdseye' "$LAST_STDOUT"
assert_match 'http://test-frigate-v18:5000/\?group=Birdseye' "$LAST_STDOUT"
assert_match 'http://test-frigate-v18:5000/\?group=Entrance' "$LAST_STDOUT"
assert_match 'http://test-frigate-v18:5000/#front_door' "$LAST_STDOUT"
assert_no_match '#offline_cam' "$LAST_STDOUT"
assert_match 'idle_heartbeat_fps: 1\.0' "$LAST_STDOUT"

# ---- /api/config fallback when /api/go2rtc/streams isn't proxied --------

test_case "frigate fallback: detected via /api/config when go2rtc proxy 404s"
run_kiosk --discover-streams http://test-frigate-no-proxy
assert_match 'Frigate detected.*via /api/config' "$LAST_STDOUT"
assert_match 'rtsp://test-frigate-no-proxy:8554/birdseye' "$LAST_STDOUT"

test_case "frigate fallback: rtsp.listen='tcp://0.0.0.0:9999' parsed correctly"
run_kiosk --discover-streams http://test-frigate-rtsp-tcp
assert_match 'rtsp://test-frigate-rtsp-tcp:9999' "$LAST_STDOUT"

# ---- standalone go2rtc fallback ----------------------------------------

test_case "go2rtc direct: detected when both Frigate endpoints 404"
run_kiosk --discover-streams http://test-go2rtc-direct
assert_match 'go2rtc detected' "$LAST_STDOUT"
assert_match 'rtsp://test-go2rtc-direct:8554/birdseye' "$LAST_STDOUT"

# ---- empty / unreachable / usage paths ---------------------------------

test_case "empty streams: exit 1 + hint about birdseye.restream"
run_kiosk --discover-streams http://test-frigate-empty
assert_eq "1" "$LAST_RC"
assert_match 'no streams configured' "$LAST_STDOUT"
assert_match 'birdseye.restream' "$LAST_STDOUT"

test_case "unreachable host: lists all three probe URLs in error"
run_kiosk --discover-streams http://test-down
assert_eq "1" "$LAST_RC"
assert_match '/api/go2rtc/streams' "$LAST_STDERR"
assert_match '/api/config' "$LAST_STDERR"
assert_match '/api/streams' "$LAST_STDERR"

test_case "no URL argument: usage to stderr, exit 2"
run_kiosk --discover-streams
assert_eq "2" "$LAST_RC"
assert_match 'usage: kiosk-monitor --discover-streams' "$LAST_STDERR"

test_case "trailing slash on URL handled"
run_kiosk --discover-streams http://test-frigate-proxy/
assert_match 'rtsp://test-frigate-proxy:8554/birdseye' "$LAST_STDOUT"

# ---- --rtsp-port override ----------------------------------------------

test_case "--rtsp-port N overrides the discovered port"
run_kiosk --discover-streams http://test-frigate-proxy --rtsp-port 30060
assert_match 'rtsp://test-frigate-proxy:30060/birdseye' "$LAST_STDOUT"
assert_match 'rtsp://test-frigate-proxy:30060/front_door' "$LAST_STDOUT"
assert_match '--rtsp-port override' "$LAST_STDOUT"

test_case "--rtsp-port=N (= form) also supported"
run_kiosk --discover-streams http://test-frigate-proxy --rtsp-port=30060
assert_match 'rtsp://test-frigate-proxy:30060/birdseye' "$LAST_STDOUT"

test_case "--rtsp-port with non-integer rejected"
run_kiosk --discover-streams http://test-frigate-proxy --rtsp-port abc
assert_eq "2" "$LAST_RC"
assert_match '--rtsp-port must be an integer' "$LAST_STDERR"

test_case "--rtsp-port suppresses the Docker port-mapping note"
run_kiosk --discover-streams http://test-frigate-docker:30059 --rtsp-port 30060
assert_no_match 'NOTE.*Docker port-mapping' "$LAST_STDOUT"

test_case "unknown --discover-streams flag rejected"
run_kiosk --discover-streams http://test-frigate-proxy --not-a-flag
assert_eq "2" "$LAST_RC"
assert_match 'unknown --discover-streams option' "$LAST_STDERR"

# ---- Docker port-mapping NOTE & standard ports (:80, :443, :5000, :8971) -

test_case "Frigate on non-default web port :30059 triggers Docker note"
run_kiosk --discover-streams http://test-frigate-docker:30059
assert_match 'NOTE.*Docker port-mapping' "$LAST_STDOUT"
assert_match 'docker compose port frigate 8554' "$LAST_STDOUT"
assert_match '--rtsp-port' "$LAST_STDOUT"

test_case "Frigate on default HTTP :80 does NOT trigger Docker note"
run_kiosk --discover-streams http://test-frigate-80:80
assert_eq "0" "$LAST_RC"
assert_no_match 'NOTE.*Docker port-mapping' "$LAST_STDOUT"

test_case "Frigate on default HTTPS :443 uses wss:// and does NOT trigger Docker note"
run_kiosk --discover-streams https://test-frigate-443
assert_eq "0" "$LAST_RC"
assert_no_match 'NOTE.*Docker port-mapping' "$LAST_STDOUT"
assert_match 'wss://test-frigate-443/live/jsmpeg/birdseye' "$LAST_STDOUT"

test_case "Frigate on default :5000 does NOT trigger Docker note"
run_kiosk --discover-streams http://test-frigate-v18:5000
assert_no_match 'NOTE.*Docker port-mapping' "$LAST_STDOUT"

# ---- Authenticated HTTPS :8971 (--user / --password / --insecure) -------

test_case "HTTPS :8971 without --insecure reports TLS verification failure hint"
run_kiosk --discover-streams https://test-frigate-8971:8971
assert_eq "1" "$LAST_RC"
assert_match 'TLS certificate verification failed' "$LAST_STDERR"
assert_match -- '--insecure' "$LAST_STDERR"

test_case "HTTPS :8971 with --insecure but no credentials reports HTTP 401 hint"
run_kiosk --discover-streams https://test-frigate-8971:8971 --insecure
assert_eq "1" "$LAST_RC"
assert_match 'HTTP 401 Authentication required' "$LAST_STDERR"
assert_match -- '--user' "$LAST_STDERR"

test_case "HTTPS :8971 with --user/--password/--insecure authenticates, omits Docker note, emits wss://"
run_kiosk --discover-streams https://test-frigate-8971:8971 --user viewer --password s3cr3t --insecure
assert_eq "0" "$LAST_RC"
assert_match 'v0\.18\.3' "$LAST_STDOUT"
assert_match 'rtsp://test-frigate-8971:8554/birdseye' "$LAST_STDOUT"
assert_match 'wss://test-frigate-8971:8971/live/jsmpeg/birdseye' "$LAST_STDOUT"
assert_no_match 'NOTE.*Docker port-mapping' "$LAST_STDOUT"

# ---- RTSP credential extraction & masked '*' guard ---------------------

test_case "RTSP credentials in Frigate config are embedded in suggested URLs"
run_kiosk --discover-streams http://test-frigate-auth
assert_match 'rtsp://admin:s3cr%40t%21@test-frigate-auth:8554/birdseye' "$LAST_STDOUT"

test_case "RTSP credentials trigger a NOTE about config sensitivity"
run_kiosk --discover-streams http://test-frigate-auth
assert_match 'NOTE.*RTSP credentials' "$LAST_STDOUT"
assert_match 'go2rtc.rtsp.username' "$LAST_STDOUT"

test_case "masked '*' RTSP password is NOT embedded and emits redaction NOTE"
run_kiosk --discover-streams http://test-frigate-masked:5000
assert_eq "0" "$LAST_RC"
assert_match 'rtsp://test-frigate-masked:8554/birdseye' "$LAST_STDOUT"
assert_no_match '\*\*\*' "$LAST_STDOUT"
assert_match "redacted go2rtc\\.rtsp\\.password as '\\*'" "$LAST_STDOUT"

test_case "no RTSP credentials = no userinfo prefix on URLs"
run_kiosk --discover-streams http://test-frigate-proxy
assert_no_match 'rtsp://[^/]+@test-frigate-proxy' "$LAST_STDOUT"

# ---- TUI integration ----------------------------------------------------

test_case "TUI: _tui_discover_streams function exists"
assert_succeeds "function declared" grep -q '^_tui_discover_streams() {$' "$SCRIPT"

test_case "TUI: main menu lists 'discover' entry"
assert_succeeds "menu entry present" grep -q '"discover"   "Discover Frigate / go2rtc RTSP streams"' "$SCRIPT"

test_case "TUI: main-menu case statement dispatches to _tui_discover_streams"
assert_succeeds "case branch present" grep -q 'discover)  _tui_discover_streams' "$SCRIPT"

test_case "TUI: _tui_discover_streams uses discover_frigate_streams"
assert_succeeds "delegation present" bash -c "sed -n '/^_tui_discover_streams() {\$/,/^}\$/p' \"$SCRIPT\" | grep -q discover_frigate_streams"

# ---- birdseye.restream advisory -----------------------------------------

test_case "birdseye NOTE: restream=true triggers both-recipes advisory"
run_kiosk --discover-streams http://test-frigate-docker:30059
assert_match 'NOTE: birdseye.restream is currently `true`' "$LAST_STDOUT"
assert_match 'CHROME_VIA_JSMPEG' "$LAST_STDOUT"
assert_match 'birdseye.restream: false' "$LAST_STDOUT"
assert_match '/live/jsmpeg/birdseye' "$LAST_STDOUT"

test_case "birdseye NOTE: restream=false steers operator at the freeze-free path"
run_kiosk --discover-streams http://test-frigate-bs-false
assert_match 'NOTE: birdseye.restream is currently `false`' "$LAST_STDOUT"
assert_match 'freeze-free' "$LAST_STDOUT"

test_case "birdseye NOTE: absent when fixture has no birdseye block"
run_kiosk --discover-streams http://test-frigate-proxy
assert_no_match 'birdseye.restream is currently' "$LAST_STDOUT"

# ---- v6.16.0: standalone go2rtc custom config, base_path, Basic Auth ----

test_case "go2rtc standalone: parses custom rtsp.listen, api.base_path, Basic Auth via -K -, single & grid stream.html"
: > "$ARGV_LOG"
: > "$STDIN_LOG"
run_kiosk --discover-streams http://test-go2rtc-custom:1984 --user g2user --password g2s3cr3t
assert_eq "0" "$LAST_RC"
assert_match 'go2rtc detected at test-go2rtc-custom:1984' "$LAST_STDOUT"
assert_match 'RTSP port: 8555  \[rtsp\.listen in go2rtc /api/config\]' "$LAST_STDOUT"
assert_match 'rtsp://test-go2rtc-custom:8555/back_yard' "$LAST_STDOUT"
assert_match 'rtsp://test-go2rtc-custom:8555/front_door' "$LAST_STDOUT"
assert_match 'rtsp://test-go2rtc-custom:8555/garage' "$LAST_STDOUT"
assert_match 'http://test-go2rtc-custom:1984/go2rtc/stream\.html\?src=front_door&mode=webrtc,mse' "$LAST_STDOUT"
assert_match 'go2rtc multi-camera grid' "$LAST_STDOUT"
assert_match 'http://test-go2rtc-custom:1984/go2rtc/stream\.html\?src=back_yard&src=front_door&src=garage&mode=webrtc,mse&width=50%' "$LAST_STDOUT"
# Password must travel via curl -K - stdin and never appear in argv.
assert_no_match 'g2s3cr3t' "$(cat "$ARGV_LOG")"
assert_match 'user = "g2user:g2s3cr3t"' "$(cat "$STDIN_LOG")"

test_case "go2rtc standalone: single camera omits multi-camera grid and parses tcp:// rtsp.listen"
run_kiosk --discover-streams http://test-go2rtc-single:1984
assert_eq "0" "$LAST_RC"
assert_match 'http://test-go2rtc-single:1984/stream\.html\?src=only_cam&mode=webrtc,mse' "$LAST_STDOUT"
assert_no_match 'go2rtc multi-camera grid' "$LAST_STDOUT"
assert_match 'rtsp://test-go2rtc-single:9554/only_cam' "$LAST_STDOUT"

test_case "go2rtc standalone: missing Basic Auth reports HTTP 401 hint"
run_kiosk --discover-streams http://test-go2rtc-custom:1984
assert_eq "1" "$LAST_RC"
assert_match 'HTTP 401 Authentication required' "$LAST_STDERR"

# ---- v6.16.0: MediaMTX backend -----------------------------------------

test_case "MediaMTX: discovers RTSP, WebRTC kiosk URL, and HLS using /v3/config/global/get ports"
run_kiosk --discover-streams http://test-mediamtx:9997
assert_eq "0" "$LAST_RC"
assert_match 'MediaMTX detected at test-mediamtx:9997 \(via /v3/paths/list\)' "$LAST_STDOUT"
assert_match 'http://test-mediamtx:8890/cam1\?controls=false&muted=true&autoplay=true' "$LAST_STDOUT"
assert_match 'http://test-mediamtx:8890/cam2\?controls=false&muted=true&autoplay=true' "$LAST_STDOUT"
assert_match 'rtsp://test-mediamtx:8555/cam1' "$LAST_STDOUT"
assert_match 'rtsp://test-mediamtx:8555/cam2' "$LAST_STDOUT"
assert_match 'http://test-mediamtx:8880/cam1/index\.m3u8' "$LAST_STDOUT"
assert_match 'MODE="chrome"' "$LAST_STDOUT"
assert_match 'MODE="vlc"' "$LAST_STDOUT"

test_case "MediaMTX: supports Basic Auth via -K - and TLS encryption flags"
: > "$ARGV_LOG"
: > "$STDIN_LOG"
run_kiosk --discover-streams http://test-mediamtx-auth:9997 --user mtx --password mtxs3cr3t
assert_eq "0" "$LAST_RC"
assert_match 'https://test-mediamtx-auth:8889/lobby\?controls=false&muted=true&autoplay=true' "$LAST_STDOUT"
assert_match 'rtsps://test-mediamtx-auth:8322/lobby' "$LAST_STDOUT"
assert_match 'https://test-mediamtx-auth:8888/lobby/index\.m3u8' "$LAST_STDOUT"
assert_no_match 'mtxs3cr3t' "$(cat "$ARGV_LOG")"
assert_match 'user = "mtx:mtxs3cr3t"' "$(cat "$STDIN_LOG")"

test_case "MediaMTX: --rtsp-port overrides discovered rtspAddress"
run_kiosk --discover-streams http://test-mediamtx:9997 --rtsp-port 18554
assert_eq "0" "$LAST_RC"
assert_match 'rtsp://test-mediamtx:18554/cam1' "$LAST_STDOUT"

test_case "MediaMTX: empty paths list returns exit 1"
run_kiosk --discover-streams http://test-mediamtx-empty:9997
assert_eq "1" "$LAST_RC"
assert_match 'no paths configured' "$LAST_STDOUT"

test_case "MediaMTX: unreachable :9997 prints api: yes mediamtx.yml hint"
run_kiosk --discover-streams http://test-mediamtx-off:9997
assert_eq "1" "$LAST_RC"
assert_match 'MediaMTX hint' "$LAST_STDERR"
assert_match 'api: yes' "$LAST_STDERR"
assert_match 'mediamtx\.yml' "$LAST_STDERR"

# ---- v6.16.0: Viseron backend ------------------------------------------

test_case "Viseron: discovers /live view and camera list via /api/v1/cameras"
run_kiosk --discover-streams http://test-viseron:8888
assert_eq "0" "$LAST_RC"
assert_match 'Viseron detected at test-viseron:8888 \(via /api/v1/cameras\)' "$LAST_STDOUT"
assert_match 'http://test-viseron:8888/live' "$LAST_STDOUT"
assert_match 'driveway \(Driveway\)' "$LAST_STDOUT"
assert_match 'front_door \(Front Door\)' "$LAST_STDOUT"
assert_match 'URL="http://test-viseron:8888/live"' "$LAST_STDOUT"

# ---- v6.16.0: UniFi Protect Integration API ----------------------------

test_case "UniFi Protect: --api-key passes X-API-KEY via -K - stdin (never argv) and prints rtsps:// + VLC rtsp://:7447"
: > "$ARGV_LOG"
: > "$STDIN_LOG"
run_kiosk --discover-streams https://test-unifi.local --api-key unifi-s3cr3t-key-99 --insecure
assert_eq "0" "$LAST_RC"
assert_match 'UniFi Protect detected at test-unifi\.local \(Integration API\)' "$LAST_STDOUT"
assert_match 'https://test-unifi\.local/protect/liveview' "$LAST_STDOUT"
assert_match 'rtsp://192\.168\.1\.10:7447/FrontHighTok123' "$LAST_STDOUT"
assert_match 'rtsp://192\.168\.1\.10:7447/FrontMedTok456' "$LAST_STDOUT"
assert_match 'rtsp://192\.168\.1\.10:7447/YardHighTok789' "$LAST_STDOUT"
assert_match 'rtsps://192\.168\.1\.10:7441/FrontHighTok123\?enableSrtp' "$LAST_STDOUT"
assert_match 'rtsps://192\.168\.1\.10:7441/YardHighTok789\?enableSrtp' "$LAST_STDOUT"
assert_match 'URL="rtsp://192\.168\.1\.10:7447/FrontHighTok123"' "$LAST_STDOUT"
assert_no_match 'unifi-s3cr3t-key-99' "$(cat "$ARGV_LOG")"
assert_match 'header = "X-API-KEY: unifi-s3cr3t-key-99"' "$(cat "$STDIN_LOG")"

test_case "UniFi Protect: --api-key-file reads key (ignoring comments/blanks) and supports --rtsp-port"
PROTECT_KEY_FILE="$TMPDIR/protect.key"
printf '# UniFi Protect API key\n\n  unifi-s3cr3t-key-99  \n' > "$PROTECT_KEY_FILE"
chmod 0600 "$PROTECT_KEY_FILE"
: > "$ARGV_LOG"
: > "$STDIN_LOG"
run_kiosk --discover-streams https://test-unifi.local --api-key-file "$PROTECT_KEY_FILE" --rtsp-port 17447 --insecure
assert_eq "0" "$LAST_RC"
assert_match 'rtsp://192\.168\.1\.10:17447/FrontHighTok123' "$LAST_STDOUT"
assert_no_match 'unifi-s3cr3t-key-99' "$(cat "$ARGV_LOG")"
assert_match 'header = "X-API-KEY: unifi-s3cr3t-key-99"' "$(cat "$STDIN_LOG")"

test_case "UniFi Protect: UNIFI_PROTECT_API_KEY env var works via auto-probe and stdin -K -"
: > "$ARGV_LOG"
: > "$STDIN_LOG"
UNIFI_PROTECT_API_KEY="unifi-s3cr3t-key-99" run_kiosk --discover-streams https://test-unifi.local --insecure
assert_eq "0" "$LAST_RC"
assert_match 'UniFi Protect detected at test-unifi\.local' "$LAST_STDOUT"
assert_match 'rtsp://192\.168\.1\.10:7447/FrontHighTok123' "$LAST_STDOUT"
assert_no_match 'unifi-s3cr3t-key-99' "$(cat "$ARGV_LOG")"
assert_match 'header = "X-API-KEY: unifi-s3cr3t-key-99"' "$(cat "$STDIN_LOG")"

test_case "UniFi Protect: HTTP 401 without API key prints --api-key / --api-key-file hint"
run_kiosk --discover-streams https://test-unifi.local --insecure
assert_eq "1" "$LAST_RC"
assert_match 'UniFi Protect API returned HTTP 401' "$LAST_STDERR"
assert_match -- '--api-key-file' "$LAST_STDERR"
assert_match 'UNIFI_PROTECT_API_KEY' "$LAST_STDERR"

test_case "UniFi Protect: cameras with no enabled RTSPS aliases print Live View guidance"
run_kiosk --discover-streams https://test-unifi-empty.local --api-key unifi-s3cr3t-key-99 --insecure
assert_eq "0" "$LAST_RC"
assert_match 'no RTSPS stream aliases are currently enabled' "$LAST_STDOUT"

test_case "UniFi Protect: missing or empty --api-key-file exits 2"
run_kiosk --discover-streams https://test-unifi.local --api-key-file "$TMPDIR/no-such-key"
assert_eq "2" "$LAST_RC"
assert_match 'is not readable' "$LAST_STDERR"
printf '# comment only\n\n' > "$TMPDIR/empty.key"
run_kiosk --discover-streams https://test-unifi.local --api-key-file "$TMPDIR/empty.key"
assert_eq "2" "$LAST_RC"
assert_match 'is empty' "$LAST_STDERR"
