#!/usr/bin/env bash
# Tests for --discover-streams:
#   - Probe order: /api/go2rtc/streams -> /api/config -> /api/streams
#   - --rtsp-port override & Docker port-mapping note (exempting 80/443/5000/8971)
#   - WebUI views (/#birdseye, /?group=<Name>, /#<cam>) + /api/version
#   - RTSP credentials, masked '*' password guard, birdseye.restream + idle_heartbeat_fps notes
#   - Authenticated HTTPS :8971 (--user/--password/--insecure), HTTP 401 & TLS error hints

# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMPDIR=$(mktemp -d)
trap 'rm -rf "$TMPDIR"; _summary' EXIT

cat >"$TMPDIR/curl" <<EOF
#!/usr/bin/env bash
url=\${@: -1}
has_w=0; has_k=0; has_csrf=0; is_post=0; cookie_jar=""; cookie_read=""
prev=""
for arg in "\$@"; do
  case "\$prev" in
    -c) cookie_jar="\$arg" ;;
    -b) cookie_read="\$arg" ;;
  esac
  case "\$arg" in
    -w) has_w=1 ;;
    -k) has_k=1 ;;
    POST) is_post=1 ;;
    "X-CSRF-TOKEN: 1") has_csrf=1 ;;
  esac
  prev="\$arg"
done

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
