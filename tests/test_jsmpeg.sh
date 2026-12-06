#!/usr/bin/env bash
# Tests for the Frigate helper extension, CHROME_VIA_JSMPEG resolution /
# cold-boot re-probe / freeze auto-recovery, dual-Chrome isolation,
# Frigate 0.14-0.18 JSON theme storage, frameless chrome hiding, and
# port-8971 JWT cookie authentication.

# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

load_functions \
  is_frigate_birdseye_url \
  is_frigate_url \
  _frigate_extract_origin \
  _frigate_api_get \
  _frigate_parse_birdseye_restream \
  _load_frigate_credentials \
  derive_match_pattern \
  js_escape \
  ensure_frigate_extension \
  _resolve_chrome_via_jsmpeg_auto \
  _maybe_reprobe_jsmpeg_on_reachable \
  _maybe_auto_flip_chrome_via_jsmpeg_on_freeze

log() { :; }
log_instance() { :; }

TMPDIR_TEST=$(mktemp -d -t kiosk-jsmpeg-tests-XXXXXX)
trap 'rm -rf "$TMPDIR_TEST"; _summary' EXIT

_file_mode() {
  python3 -c 'import os, sys; print(f"{os.stat(sys.argv[1]).st_mode & 0o777:04o}")' "$1"
}

# shellcheck disable=SC2034 # consumed by loaded kiosk-monitor functions
declare -A INSTANCE_PROFILE_DIR=( [1]="$TMPDIR_TEST/profile-1" [2]="$TMPDIR_TEST/profile-2" )
# shellcheck disable=SC2034 # consumed by loaded kiosk-monitor functions
declare -A INSTANCE_OUTPUT=( [1]="HDMI-A-1" [2]="HDMI-A-2" )
# shellcheck disable=SC2034 # consumed by loaded kiosk-monitor functions
declare -A OUTPUT_GEOMETRY=( [HDMI-A-1]="0 0 1920 1080" [HDMI-A-2]="1920 0 1920 1080" )
# shellcheck disable=SC2034 # consumed by loaded kiosk-monitor functions
GUI_USER="${USER:-pi}"
# shellcheck disable=SC2034 # consumed by loaded kiosk-monitor functions
FRIGATE_BIRDSEYE_EXTENSION_DIR=""
# shellcheck disable=SC2034 # consumed by loaded kiosk-monitor functions
FRIGATE_BIRDSEYE_MATCH_PATTERN=""
# shellcheck disable=SC2034 # consumed by loaded kiosk-monitor functions
FRIGATE_BIRDSEYE_WIDTH=""
# shellcheck disable=SC2034 # consumed by loaded kiosk-monitor functions
FRIGATE_BIRDSEYE_HEIGHT=""
# shellcheck disable=SC2034 # consumed by loaded kiosk-monitor functions
FRIGATE_BIRDSEYE_MARGIN=80
# shellcheck disable=SC2034 # consumed by loaded kiosk-monitor functions
FRIGATE_THEME_STORAGE_KEY="frigate-ui-theme"
# shellcheck disable=SC2034 # consumed by loaded kiosk-monitor functions
FRIGATE_HIDE_CHROME="false"
# shellcheck disable=SC2034 # consumed by loaded kiosk-monitor functions
FRIGATE_USER=""
# shellcheck disable=SC2034 # consumed by loaded kiosk-monitor functions
FRIGATE_PASSWORD=""
# shellcheck disable=SC2034 # consumed by loaded kiosk-monitor functions
FRIGATE_CREDENTIALS_FILE=""
# shellcheck disable=SC2034 # consumed by loaded kiosk-monitor functions
IGNORE_TLS_ERRORS="false"

declare -A INSTANCE_URL=()
declare -A INSTANCE_MODE=()
declare -A INSTANCE_IS_FRIGATE=()
declare -A INSTANCE_JSMPEG=()
declare -A INSTANCE_JSMPEG_REASON=()
declare -a INSTANCES=(1)
CHROME_VIA_JSMPEG_CONFIG="auto"
CHROME_VIA_JSMPEG="false"
CHROME_VIA_JSMPEG_RESOLVED_REASON=""

# Helper: reset extension state for a clean single-instance test.
fresh_run() {
  rm -rf "$TMPDIR_TEST/profile-1" "$TMPDIR_TEST/profile-2"
  mkdir -p "$TMPDIR_TEST/profile-1" "$TMPDIR_TEST/profile-2"
  INSTANCES=(1)
  INSTANCE_URL=( [1]="http://frigate.test:30059/#birdseye" )
  INSTANCE_MODE=( [1]="chrome" )
  INSTANCE_IS_FRIGATE=()
  INSTANCE_JSMPEG=()
  INSTANCE_JSMPEG_REASON=()
  FRIGATE_BIRDSEYE_AUTO_FILL="false"
  FRIGATE_HIDE_CHROME="false"
  FRIGATE_BIRDSEYE_WIDTH=""
  FRIGATE_BIRDSEYE_HEIGHT=""
  # shellcheck disable=SC2034 # consumed by ensure_frigate_extension
  FRIGATE_BIRDSEYE_MARGIN=80
  FRIGATE_BIRDSEYE_MATCH_PATTERN=""
  FRIGATE_DARK_MODE=""
  FRIGATE_THEME=""
  FRIGATE_USER=""
  FRIGATE_PASSWORD=""
  FRIGATE_CREDENTIALS_FILE=""
  IGNORE_TLS_ERRORS="false"
  CHROME_VIA_JSMPEG="false"
  CHROME_VIA_JSMPEG_CONFIG="auto"
  CHROME_VIA_JSMPEG_RESOLVED_REASON=""
}

# ---- Early-return guard ------------------------------------------------

test_case "extension: skipped entirely when no Frigate knobs active"
fresh_run
out=$(ensure_frigate_extension 1 2>/dev/null) && rc=0 || rc=$?
assert_eq "1" "$rc"

test_case "extension: emitted when only CHROME_VIA_JSMPEG=true"
fresh_run
CHROME_VIA_JSMPEG="true"
out=$(ensure_frigate_extension 1)
rc=$?
assert_eq "0" "$rc"
assert_eq "$TMPDIR_TEST/profile-1/frigate-helper" "$out"

# ---- force-jsmpeg.js contents & anchored regex -------------------------

test_case "force-jsmpeg.js: written when CHROME_VIA_JSMPEG=true"
fresh_run
CHROME_VIA_JSMPEG="true"
dir=$(ensure_frigate_extension 1)
[ -f "$dir/force-jsmpeg.js" ] && _pass || _fail "force-jsmpeg.js not present in $dir"

test_case "force-jsmpeg.js: overrides window.fetch"
got=$(grep -c 'window.fetch = function' "$dir/force-jsmpeg.js")
[ "$got" -ge 1 ] && _pass || _fail "expected window.fetch override; got count=$got"

test_case "force-jsmpeg.js: overrides XMLHttpRequest"
got=$(grep -c 'window.XMLHttpRequest = PatchedXHR' "$dir/force-jsmpeg.js")
[ "$got" -ge 1 ] && _pass || _fail "expected XMLHttpRequest override; got count=$got"

test_case "force-jsmpeg.js: rewrites birdseye.restream to false"
got=$(grep -c 'cfg.birdseye.restream = false' "$dir/force-jsmpeg.js")
[ "$got" -ge 1 ] && _pass || _fail "expected restream rewrite; got count=$got"

test_case "force-jsmpeg.js: preserves XMLHttpRequest readyState constants including DONE"
assert_match "PatchedXHR\[k\] = OrigXHR\[k\]" "$(cat "$dir/force-jsmpeg.js")"
assert_match "'DONE'" "$(cat "$dir/force-jsmpeg.js")"

test_case "force-jsmpeg.js: anchored /api/config regex matches exact endpoint and ignores subpaths"
regex_ok=$(python3 - "$dir/force-jsmpeg.js" <<'PY'
import re, sys
src = open(sys.argv[1], "r", encoding="utf-8").read()
m = re.search(r"var CONFIG_RE\s*=\s*/(.+)/;", src)
if not m:
    print("missing-regex")
    raise SystemExit(0)
pat = re.compile(m.group(1).replace(r"\/", "/"))
should_match = [
    "/api/config",
    "http://frigate.local:5000/api/config",
    "https://frigate.local:8971/api/config?t=123",
    "api/config",
]
should_skip = [
    "/api/config/save",
    "/api/config/raw",
    "/api/config/raw_paths",
    "/api/config/schema.json",
    "http://frigate.local:5000/api/config/schema.json?v=1",
    "/api/config2",
]
bad = [u for u in should_match if not pat.search(u)] + [u for u in should_skip if pat.search(u)]
print("OK" if not bad else "BAD:" + ",".join(bad))
PY
)
assert_eq "OK" "$regex_ok"

test_case "force-jsmpeg.js: NOT written when CHROME_VIA_JSMPEG=false"
fresh_run
FRIGATE_THEME="high-contrast"
CHROME_VIA_JSMPEG="false"
dir=$(ensure_frigate_extension 1)
[ ! -f "$dir/force-jsmpeg.js" ] && _pass || _fail "force-jsmpeg.js should be absent"

# ---- frigate-helper.js: JSON theme storage + System dark mode ----------

test_case "frigate-helper.js: writes JSON {theme,colorScheme} to frigate-ui-theme (no raw string)"
fresh_run
FRIGATE_DARK_MODE="dark"
FRIGATE_THEME="high-contrast"
dir=$(ensure_frigate_extension 1)
helper_js=$(cat "$dir/frigate-helper.js")
assert_match 'var DARK[[:space:]]*=[[:space:]]*"dark";' "$helper_js"
assert_match 'var THEME[[:space:]]*=[[:space:]]*"high-contrast";' "$helper_js"
assert_match 'var TKEY[[:space:]]*=[[:space:]]*"frigate-ui-theme";' "$helper_js"
assert_match 'JSON\.stringify\(data\)' "$helper_js"
assert_match 'data\.colorScheme' "$helper_js"
assert_match '"theme-" \+ THEME' "$helper_js"
assert_no_match 'frigate-ui-color-scheme' "$helper_js"

test_case "frigate-helper.js: supports System dark mode via prefers-color-scheme"
fresh_run
FRIGATE_DARK_MODE="system"
dir=$(ensure_frigate_extension 1)
helper_js=$(cat "$dir/frigate-helper.js")
assert_match 'var DARK[[:space:]]*=[[:space:]]*"system";' "$helper_js"
assert_match 'activeDark === "system"' "$helper_js"
assert_match 'prefers-color-scheme: dark' "$helper_js"

# ---- FRIGATE_HIDE_CHROME + FRIGATE_BIRDSEYE_AUTO_FILL CSS & JS ---------

test_case "FRIGATE_HIDE_CHROME=true emits frameless CSS and JS flag"
fresh_run
FRIGATE_HIDE_CHROME="true"
dir=$(ensure_frigate_extension 1)
css=$(cat "$dir/fullscreen.css")
helper_js=$(cat "$dir/frigate-helper.js")
assert_match 'aside\[class\*="w-\[52px\]"\]' "$css"
assert_match 'div\.absolute\.bottom-0\.left-0\.right-0\[class\*="h-8"\]' "$css"
assert_match '#pageRoot:has\(#player-container\)' "$css"
assert_match 'var HIDE_CHROME = true;' "$helper_js"

test_case "FRIGATE_BIRDSEYE_AUTO_FILL=true targets both #player-container and .react-grid-layout.grid-layout"
fresh_run
FRIGATE_BIRDSEYE_AUTO_FILL="true"
dir=$(ensure_frigate_extension 1)
css=$(cat "$dir/fullscreen.css")
helper_js=$(cat "$dir/frigate-helper.js")
assert_match '\.react-grid-layout\.grid-layout' "$css"
assert_match '#player-container' "$css"
assert_match 'react-grid-layout\.grid-layout' "$helper_js"
assert_match 'getElementById\("player-container"\)' "$helper_js"

test_case "FRIGATE_BIRDSEYE_WIDTH/HEIGHT explicitly honored in CSS and JS PIN_W/PIN_H"
fresh_run
FRIGATE_BIRDSEYE_AUTO_FILL="true"
# shellcheck disable=SC2034 # consumed by ensure_frigate_extension
FRIGATE_BIRDSEYE_WIDTH="1280"
# shellcheck disable=SC2034 # consumed by ensure_frigate_extension
FRIGATE_BIRDSEYE_HEIGHT="720"
dir=$(ensure_frigate_extension 1)
css=$(cat "$dir/fullscreen.css")
helper_js=$(cat "$dir/frigate-helper.js")
assert_match 'width: 1280px !important;' "$css"
assert_match 'height: 720px !important;' "$css"
assert_match 'var PIN_W[[:space:]]*=[[:space:]]*1280;' "$helper_js"
assert_match 'var PIN_H[[:space:]]*=[[:space:]]*720;' "$helper_js"

# ---- Auto-login extension generation & 0600 permissions ----------------

test_case "Frigate auth: generates auto-login script with X-CSRF-TOKEN and 0700/0600 perms"
fresh_run
INSTANCE_URL[1]="https://frigate-auth.test:8971/#birdseye"
FRIGATE_USER="viewer"
FRIGATE_PASSWORD='p@ss"word'
dir=$(ensure_frigate_extension 1)
helper_js=$(cat "$dir/frigate-helper.js")
assert_match 'var AUTH_USER[[:space:]]*=[[:space:]]*"viewer";' "$helper_js"
assert_match 'X-CSRF-TOKEN' "$helper_js"
assert_match 'api/login' "$helper_js"
assert_eq "0700" "$(_file_mode "$dir")"
assert_eq "0600" "$(_file_mode "$dir/frigate-helper.js")"
assert_eq "0644" "$(_file_mode "$dir/manifest.json")"

test_case "Frigate credentials file: _load_frigate_credentials parses quoted/unquoted keys without overriding set vars"
fresh_run
cred_file="$TMPDIR_TEST/frigate.creds"
cat > "$cred_file" <<'CREDS'
# comment line
FRIGATE_USER="file_user"
FRIGATE_PASSWORD='file_pass_!@#'
CREDS
# shellcheck disable=SC2034 # consumed by _load_frigate_credentials
FRIGATE_CREDENTIALS_FILE="$cred_file"
_load_frigate_credentials
assert_eq "file_user" "$FRIGATE_USER"
assert_eq "file_pass_!@#" "$FRIGATE_PASSWORD"
FRIGATE_USER="explicit_user"
FRIGATE_PASSWORD=""
_load_frigate_credentials
assert_eq "explicit_user" "$FRIGATE_USER"
assert_eq "file_pass_!@#" "$FRIGATE_PASSWORD"

# ---- manifest.json structure ------------------------------------------

test_case "manifest: contains world:MAIN entry for force-jsmpeg.js when CHROME_VIA_JSMPEG=true"
fresh_run
CHROME_VIA_JSMPEG="true"
dir=$(ensure_frigate_extension 1)
got=$(python3 -c "
import json
m = json.load(open('$dir/manifest.json'))
worlds = [e.get('world') for e in m.get('content_scripts', [])]
jss = [s for e in m.get('content_scripts', []) for s in e.get('js', [])]
print('worlds=' + ','.join(str(w) for w in worlds))
print('js=' + ','.join(jss))
" 2>&1)
assert_match 'worlds=.*MAIN' "$got"
assert_match 'js=.*force-jsmpeg\.js' "$got"

test_case "manifest: NO world:MAIN entry when CHROME_VIA_JSMPEG=false"
fresh_run
FRIGATE_BIRDSEYE_AUTO_FILL="true"
FRIGATE_DARK_MODE="dark"
CHROME_VIA_JSMPEG="false"
dir=$(ensure_frigate_extension 1)
got=$(python3 -c "
import json
m = json.load(open('$dir/manifest.json'))
worlds = [e.get('world') for e in m.get('content_scripts', [])]
print(','.join(str(w) for w in worlds))
")
assert_eq "None" "$got"

test_case "manifest: TWO entries when CHROME_VIA_JSMPEG=true + autofill=true"
fresh_run
FRIGATE_BIRDSEYE_AUTO_FILL="true"
FRIGATE_DARK_MODE="dark"
CHROME_VIA_JSMPEG="true"
dir=$(ensure_frigate_extension 1)
count=$(python3 -c "
import json
m = json.load(open('$dir/manifest.json'))
print(len(m.get('content_scripts', [])))
")
assert_eq "2" "$count"

test_case "manifest: parses as valid JSON and shares single match pattern"
fresh_run
FRIGATE_BIRDSEYE_AUTO_FILL="true"
CHROME_VIA_JSMPEG="true"
INSTANCE_URL[1]="http://frigate.example.com:30059/#birdseye"
dir=$(ensure_frigate_extension 1)
distinct=$(python3 -c "
import json
m = json.load(open('$dir/manifest.json'))
matches = set()
for e in m.get('content_scripts', []):
    matches.update(e.get('matches', []))
print(len(matches), next(iter(matches)))
")
assert_eq "1 http://frigate.example.com:30059/*" "$distinct"

test_case "manifest: force-jsmpeg.js run_at is document_start"
runat=$(python3 -c "
import json
m = json.load(open('$dir/manifest.json'))
for e in m.get('content_scripts', []):
    if 'force-jsmpeg.js' in e.get('js', []):
        print(e.get('run_at')); break
")
assert_eq "document_start" "$runat"

# ---- Mock curl for API / resolver / auth / re-probe tests -------------

mkdir -p "$TMPDIR_TEST/bin"
CURL_LOG="$TMPDIR_TEST/curl.log"
export CURL_LOG
cat > "$TMPDIR_TEST/bin/curl" <<'CURL'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${CURL_LOG}"
url=${!#}
has_w=0; has_k=0; has_csrf=0; is_post=0; cookie_jar=""; cookie_read=""
prev=""
for arg in "$@"; do
  case "$prev" in
    -c) cookie_jar="$arg" ;;
    -b) cookie_read="$arg" ;;
  esac
  case "$arg" in
    -w) has_w=1 ;;
    -k) has_k=1 ;;
    POST) is_post=1 ;;
    "X-CSRF-TOKEN: 1") has_csrf=1 ;;
  esac
  prev="$arg"
done

case "$url" in
  *frigate-restream-true*/api/config)
    printf '{"birdseye":{"enabled":true,"restream":true}}' ;;
  *frigate-restream-false*/api/config)
    printf '{"birdseye":{"enabled":true,"restream":false}}' ;;
  *frigate-down*/api/config)
    exit 7 ;;
  https://frigate-auth.test:8971/api/login)
    [ "$has_k" -eq 1 ] || exit 60
    [ "$is_post" -eq 1 ] && [ "$has_csrf" -eq 1 ] || exit 22
    body=$(cat)
    case "$body" in
      *'"user": "viewer"'*'"password": "secret"'*|*'"user":"viewer"'*'"password":"secret"'*)
        [ -n "$cookie_jar" ] && printf 'frigate_token=valid_jwt\n' > "$cookie_jar"
        printf '{"message":"ok"}'
        exit 0 ;;
      *) exit 22 ;;
    esac ;;
  https://frigate-auth.test:8971/api/config)
    [ "$has_k" -eq 1 ] || exit 60
    if [ -n "$cookie_read" ] && grep -q 'frigate_token=valid_jwt' "$cookie_read" 2>/dev/null; then
      printf '{"birdseye":{"enabled":true,"restream":true}}'
      exit 0
    fi
    if [ "$has_w" -eq 1 ]; then
      printf '401'
      exit 0
    fi
    exit 22 ;;
  *grafana.local*/api/auth/first_time_login)
    exit 22 ;;
  *)
    exit 22 ;;
esac
CURL
chmod +x "$TMPDIR_TEST/bin/curl"
export PATH="$TMPDIR_TEST/bin:$PATH"

# ---- Frigate :8971 401 -> /api/login auth flow ------------------------

test_case "Frigate :8971 auth: 401 triggers /api/login with X-CSRF-TOKEN: 1 and -k, then authenticated GET"
: > "$CURL_LOG"
IGNORE_TLS_ERRORS="true"
FRIGATE_USER="viewer"
FRIGATE_PASSWORD="secret"
assert_succeeds "401 login retry succeeds" _frigate_api_get "https://frigate-auth.test:8971" "/api/config" 5
assert_eq "yes" "$_FRIGATE_API_AUTH_USED"
assert_eq "200" "$_FRIGATE_API_HTTP_CODE"
assert_match '"restream":true' "$_FRIGATE_API_BODY"
assert_match 'X-CSRF-TOKEN: 1' "$(cat "$CURL_LOG")"
assert_match '/api/login' "$(cat "$CURL_LOG")"

test_case "Frigate :8971 auth: without IGNORE_TLS_ERRORS fails with curl rc 60"
IGNORE_TLS_ERRORS="false"
assert_fails "strict TLS fails" _frigate_api_get "https://frigate-auth.test:8971" "/api/config" 5
assert_eq "60" "$_FRIGATE_API_CURL_RC"

# ---- _resolve_chrome_via_jsmpeg_auto -----------------------------------

reset_resolver_state() {
  CHROME_VIA_JSMPEG="auto"
  CHROME_VIA_JSMPEG_CONFIG="auto"
  CHROME_VIA_JSMPEG_RESOLVED_REASON=""
  # shellcheck disable=SC2034 # consumed by loaded kiosk-monitor functions
  FRIGATE_BIRDSEYE_MATCH_PATTERN=""
  # shellcheck disable=SC2034 # consumed by loaded kiosk-monitor functions
  FRIGATE_HIDE_CHROME="false"
  FRIGATE_DARK_MODE=""
  # shellcheck disable=SC2034 # consumed by loaded kiosk-monitor functions
  FRIGATE_THEME=""
  FRIGATE_USER=""
  FRIGATE_PASSWORD=""
  # shellcheck disable=SC2034 # consumed by loaded kiosk-monitor functions
  IGNORE_TLS_ERRORS="false"
  declare -g -A INSTANCE_MODE=()
  declare -g -A INSTANCE_URL=()
  declare -g -A INSTANCE_IS_FRIGATE=()
  declare -g -A INSTANCE_JSMPEG=()
  declare -g -A INSTANCE_JSMPEG_REASON=()
  declare -g -a INSTANCES=()
}

test_case "auto-resolve: operator-set true is passed through"
reset_resolver_state
CHROME_VIA_JSMPEG="true"
_resolve_chrome_via_jsmpeg_auto
assert_eq "true" "$CHROME_VIA_JSMPEG"
test_case "auto-resolve: operator-set-true reason recorded"
assert_eq "operator-set-true" "$CHROME_VIA_JSMPEG_RESOLVED_REASON"

test_case "auto-resolve: operator-set false is passed through"
reset_resolver_state
CHROME_VIA_JSMPEG="false"
_resolve_chrome_via_jsmpeg_auto
assert_eq "false" "$CHROME_VIA_JSMPEG"

test_case "auto-resolve: no chrome+birdseye instance → false + reason"
reset_resolver_state
_resolve_chrome_via_jsmpeg_auto
assert_eq "false" "$CHROME_VIA_JSMPEG"
test_case "auto-resolve: no-chrome-birdseye-instance reason"
assert_eq "no-chrome-birdseye-instance" "$CHROME_VIA_JSMPEG_RESOLVED_REASON"

test_case "auto-resolve: Frigate restream:true → true + frigate-restream-true reason"
reset_resolver_state
INSTANCES=(1)
INSTANCE_MODE[1]="chrome"
INSTANCE_URL[1]="http://frigate-restream-true.test:30059/#birdseye"
_resolve_chrome_via_jsmpeg_auto
assert_eq "true" "$CHROME_VIA_JSMPEG"
assert_eq "true" "${INSTANCE_JSMPEG[1]}"
test_case "auto-resolve: frigate-restream-true reason recorded"
assert_eq "frigate-restream-true" "$CHROME_VIA_JSMPEG_RESOLVED_REASON"

test_case "auto-resolve: Frigate restream:false → false + frigate-restream-false reason"
reset_resolver_state
INSTANCES=(1)
INSTANCE_MODE[1]="chrome"
INSTANCE_URL[1]="http://frigate-restream-false.test:30059/?birdseye"
_resolve_chrome_via_jsmpeg_auto
assert_eq "false" "$CHROME_VIA_JSMPEG"
test_case "auto-resolve: frigate-restream-false reason recorded"
assert_eq "frigate-restream-false" "$CHROME_VIA_JSMPEG_RESOLVED_REASON"

test_case "auto-resolve: Frigate unreachable → false + frigate-probe-failed reason"
reset_resolver_state
INSTANCES=(1)
INSTANCE_MODE[1]="chrome"
INSTANCE_URL[1]="http://frigate-down.test:30059/?birdseye"
_resolve_chrome_via_jsmpeg_auto
assert_eq "false" "$CHROME_VIA_JSMPEG"
test_case "auto-resolve: frigate-probe-failed reason recorded"
assert_eq "frigate-probe-failed" "$CHROME_VIA_JSMPEG_RESOLVED_REASON"

test_case "auto-resolve: non-chrome instance ignored"
reset_resolver_state
INSTANCES=(1)
INSTANCE_MODE[1]="vlc"
INSTANCE_URL[1]="http://frigate-restream-true.test:30059/?birdseye"
_resolve_chrome_via_jsmpeg_auto
assert_eq "false" "$CHROME_VIA_JSMPEG"

test_case "auto-resolve: mixed (restream:true + restream:false) → true (any-true wins)"
reset_resolver_state
INSTANCES=(1 2)
INSTANCE_MODE[1]="chrome"
INSTANCE_URL[1]="http://frigate-restream-false.test:30059/?birdseye"
INSTANCE_MODE[2]="chrome"
INSTANCE_URL[2]="http://frigate-restream-true.test:30059/?birdseye"
_resolve_chrome_via_jsmpeg_auto
assert_eq "true" "$CHROME_VIA_JSMPEG"
assert_eq "false" "${INSTANCE_JSMPEG[1]}"
assert_eq "true" "${INSTANCE_JSMPEG[2]}"

# ---- Dual-Chrome isolation --------------------------------------------

test_case "dual-Chrome isolation: Frigate instance gets extension, non-Frigate dashboard does NOT"
reset_resolver_state
rm -rf "$TMPDIR_TEST/profile-1" "$TMPDIR_TEST/profile-2"
mkdir -p "$TMPDIR_TEST/profile-1" "$TMPDIR_TEST/profile-2"
INSTANCES=(1 2)
INSTANCE_MODE=( [1]="chrome" [2]="chrome" )
INSTANCE_URL=( [1]="http://frigate-restream-true.test:30059/#birdseye" [2]="http://grafana.local:3000/dashboard" )
# shellcheck disable=SC2034 # consumed by ensure_frigate_extension
FRIGATE_BIRDSEYE_AUTO_FILL="true"
# shellcheck disable=SC2034 # consumed by ensure_frigate_extension
FRIGATE_DARK_MODE="dark"
_resolve_chrome_via_jsmpeg_auto
assert_eq "yes" "${INSTANCE_IS_FRIGATE[1]}"
assert_eq "no" "${INSTANCE_IS_FRIGATE[2]}"
assert_eq "true" "${INSTANCE_JSMPEG[1]}"
assert_eq "false" "${INSTANCE_JSMPEG[2]}"
ext1=$(ensure_frigate_extension 1) && rc1=0 || rc1=$?
ext2=$(ensure_frigate_extension 2 2>/dev/null) && rc2=0 || rc2=$?
assert_eq "0" "$rc1"
assert_eq "1" "$rc2"
[ -f "$ext1/force-jsmpeg.js" ] && _pass || _fail "instance 1 missing force-jsmpeg.js"
assert_eq "" "$ext2"

# ---- Cold-boot re-probe (_maybe_reprobe_jsmpeg_on_reachable) ----------

test_case "cold-boot re-probe: frigate-probe-failed flips to true and returns 1 when restream:true"
reset_resolver_state
INSTANCES=(1)
INSTANCE_MODE[1]="chrome"
INSTANCE_URL[1]="http://frigate-restream-true.test:30059/#birdseye"
INSTANCE_JSMPEG[1]="false"
INSTANCE_JSMPEG_REASON[1]="frigate-probe-failed"
CHROME_VIA_JSMPEG="false"
CHROME_VIA_JSMPEG_CONFIG="auto"
CHROME_VIA_JSMPEG_RESOLVED_REASON="frigate-probe-failed"
assert_fails "relaunch signaled (rc 1)" _maybe_reprobe_jsmpeg_on_reachable 1
assert_eq "true" "${INSTANCE_JSMPEG[1]}"
assert_eq "frigate-restream-true" "${INSTANCE_JSMPEG_REASON[1]}"
assert_eq "true" "$CHROME_VIA_JSMPEG"
assert_eq "frigate-restream-true" "$CHROME_VIA_JSMPEG_RESOLVED_REASON"

test_case "cold-boot re-probe: restream:false clears probe-failed reason without relaunch (rc 0)"
reset_resolver_state
INSTANCES=(1)
INSTANCE_MODE[1]="chrome"
INSTANCE_URL[1]="http://frigate-restream-false.test:30059/#birdseye"
INSTANCE_JSMPEG[1]="false"
INSTANCE_JSMPEG_REASON[1]="frigate-probe-failed"
CHROME_VIA_JSMPEG="false"
CHROME_VIA_JSMPEG_CONFIG="auto"
CHROME_VIA_JSMPEG_RESOLVED_REASON="frigate-probe-failed"
assert_succeeds "no relaunch needed (rc 0)" _maybe_reprobe_jsmpeg_on_reachable 1
assert_eq "false" "${INSTANCE_JSMPEG[1]}"
assert_eq "frigate-restream-false" "${INSTANCE_JSMPEG_REASON[1]}"

test_case "cold-boot re-probe: respects CHROME_VIA_JSMPEG_CONFIG=false (no flip)"
reset_resolver_state
# shellcheck disable=SC2034 # consumed by loaded kiosk-monitor functions
INSTANCES=(1)
INSTANCE_MODE[1]="chrome"
INSTANCE_URL[1]="http://frigate-restream-true.test:30059/#birdseye"
INSTANCE_JSMPEG[1]="false"
INSTANCE_JSMPEG_REASON[1]="frigate-probe-failed"
CHROME_VIA_JSMPEG="false"
CHROME_VIA_JSMPEG_CONFIG="false"
assert_succeeds "operator opt-out honored" _maybe_reprobe_jsmpeg_on_reachable 1
assert_eq "false" "${INSTANCE_JSMPEG[1]}"

# ---- _maybe_auto_flip_chrome_via_jsmpeg_on_freeze ----------------------

reset_recover_state() {
  CHROME_VIA_JSMPEG="false"
  # shellcheck disable=SC2034 # consumed by loaded kiosk-monitor functions
  CHROME_VIA_JSMPEG_CONFIG="auto"
  CHROME_VIA_JSMPEG_RESOLVED_REASON=""
  declare -g -A INSTANCE_MODE=( [1]="chrome" )
  declare -g -A INSTANCE_URL=()
  declare -g -A INSTANCE_IS_FRIGATE=()
  declare -g -A INSTANCE_JSMPEG=()
  declare -g -A INSTANCE_JSMPEG_REASON=()
}

test_case "freeze-recover: non-chrome instance → no-op"
reset_recover_state
# shellcheck disable=SC2034 # consumed by _maybe_auto_flip_chrome_via_jsmpeg_on_freeze
INSTANCE_MODE[1]="vlc"
INSTANCE_URL[1]="http://frigate-restream-true.test:30059/?birdseye"
_maybe_auto_flip_chrome_via_jsmpeg_on_freeze 1
assert_eq "false" "$CHROME_VIA_JSMPEG"

test_case "freeze-recover: non-birdseye URL → no-op"
reset_recover_state
INSTANCE_URL[1]="http://example.com/dashboard"
_maybe_auto_flip_chrome_via_jsmpeg_on_freeze 1
assert_eq "false" "$CHROME_VIA_JSMPEG"

test_case "freeze-recover: CHROME_VIA_JSMPEG already true → no-op"
reset_recover_state
CHROME_VIA_JSMPEG="true"
INSTANCE_URL[1]="http://frigate-restream-true.test:30059/?birdseye"
_maybe_auto_flip_chrome_via_jsmpeg_on_freeze 1
assert_eq "true" "$CHROME_VIA_JSMPEG"

test_case "freeze-recover: operator explicitly set false → respect, no flip"
reset_recover_state
CHROME_VIA_JSMPEG_RESOLVED_REASON="operator-set-false"
INSTANCE_URL[1]="http://frigate-restream-true.test:30059/?birdseye"
_maybe_auto_flip_chrome_via_jsmpeg_on_freeze 1
assert_eq "false" "$CHROME_VIA_JSMPEG"

test_case "freeze-recover: chrome+birdseye + Frigate now restream:true → flip"
reset_recover_state
CHROME_VIA_JSMPEG_RESOLVED_REASON="frigate-restream-false"
INSTANCE_URL[1]="http://frigate-restream-true.test:30059/?birdseye"
_maybe_auto_flip_chrome_via_jsmpeg_on_freeze 1
assert_eq "true" "$CHROME_VIA_JSMPEG"
test_case "freeze-recover: flip records freeze-auto-recover reason"
assert_eq "freeze-auto-recover" "$CHROME_VIA_JSMPEG_RESOLVED_REASON"

test_case "freeze-recover: chrome+birdseye but Frigate still restream:false → no flip"
reset_recover_state
CHROME_VIA_JSMPEG_RESOLVED_REASON="frigate-restream-false"
INSTANCE_URL[1]="http://frigate-restream-false.test:30059/?birdseye"
_maybe_auto_flip_chrome_via_jsmpeg_on_freeze 1
assert_eq "false" "$CHROME_VIA_JSMPEG"

test_case "freeze-recover: chrome+birdseye + Frigate unreachable → no flip"
reset_recover_state
CHROME_VIA_JSMPEG_RESOLVED_REASON="frigate-probe-failed"
INSTANCE_URL[1]="http://frigate-down.test:30059/?birdseye"
_maybe_auto_flip_chrome_via_jsmpeg_on_freeze 1
assert_eq "false" "$CHROME_VIA_JSMPEG"

test_case "freeze-recover: startup-failed-probe + Frigate now reachable @ restream:true → flip"
reset_recover_state
CHROME_VIA_JSMPEG_RESOLVED_REASON="frigate-probe-failed"
# shellcheck disable=SC2034 # consumed by _maybe_auto_flip_chrome_via_jsmpeg_on_freeze
INSTANCE_URL[1]="http://frigate-restream-true.test:30059/?birdseye"
_maybe_auto_flip_chrome_via_jsmpeg_on_freeze 1
assert_eq "true" "$CHROME_VIA_JSMPEG"
