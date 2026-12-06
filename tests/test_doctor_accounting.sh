#!/usr/bin/env bash
# Tests for doctor accounting (validator warnings/errors tallied in summary).
# Uses offline PATH shims for curl/ffprobe so --doctor never makes live
# network requests to private IPs or example.com.

# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

MOCKBIN=$(mktemp -d)
trap 'rm -rf "$MOCKBIN"; _summary' EXIT
printf '#!/usr/bin/env bash\nexit 7\n' > "$MOCKBIN/curl"
printf '#!/usr/bin/env bash\nexit 1\n' > "$MOCKBIN/ffprobe"
chmod +x "$MOCKBIN/curl" "$MOCKBIN/ffprobe"
export PATH="$MOCKBIN:$PATH"

# ---- the misconfig the reporter hit ---------------------------------

test_case "vlc+http misconfig: doctor prints two [warn] lines"
run_kiosk --config "$FIXTURES_DIR/vlc-http-misconfig.conf" --doctor
warn_lines=$(printf '%s\n' "$LAST_STDOUT" | grep -c '^\[warn\] .*looks like an HTTP web page' || true)
assert_eq "2" "$warn_lines"

# Helper: pull the warnings / errors count out of the summary line.
# Format is `Doctor summary: N error(s), M warning(s)`. Echoes "N M".
_parse_summary() {
  local s
  s=$(printf '%s\n' "$1" | grep '^Doctor summary:' | tail -1)
  printf '%s\n' "$s" | sed -E 's/^Doctor summary: ([0-9]+) error\(s\), ([0-9]+) warning\(s\).*/\1 \2/'
}

test_case "vlc+http misconfig: doctor summary counts >= 2 warnings"
run_kiosk --config "$FIXTURES_DIR/vlc-http-misconfig.conf" --doctor
counts=$(_parse_summary "$LAST_STDOUT")
warnings=${counts##* }
[ "${warnings:-0}" -ge 2 ] || _fail "expected >=2 warnings, got summary='$(printf '%s' "$LAST_STDOUT" | grep '^Doctor summary:')'"
_pass

test_case "vlc+http misconfig: warning mentions go2rtc RTSP recipe"
run_kiosk --config "$FIXTURES_DIR/vlc-http-misconfig.conf" --doctor
assert_match 'rtsp://<frigate>:8554/birdseye' "$LAST_STDOUT"

test_case "valid config: doctor summary line has parseable counts"
run_kiosk --config "$FIXTURES_DIR/minimal.conf" --doctor
counts=$(_parse_summary "$LAST_STDOUT")
assert_match '^[0-9]+ [0-9]+$' "$counts"

# ---- TUI integration: doctor reachable from the menu ----------------

test_case "TUI: _tui_doctor function exists"
assert_succeeds "function declared" grep -q '^_tui_doctor() {$' "$SCRIPT"

test_case "TUI: main menu lists 'doctor' entry"
assert_succeeds "menu entry present" grep -q '"doctor"     "Run read-only diagnostic checks' "$SCRIPT"

test_case "TUI: main-menu case statement dispatches to _tui_doctor"
assert_succeeds "case branch present" grep -q 'doctor)    _tui_doctor' "$SCRIPT"

test_case "TUI: _tui_doctor forks the script with --doctor (no shared-state clobber)"
assert_succeeds "subprocess invocation present" \
  bash -c "sed -n '/^_tui_doctor() {\$/,/^}\$/p' \"$SCRIPT\" | grep -q -- '--doctor'"
