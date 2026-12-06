#!/usr/bin/env bash
# Tests for reload_labwc_window_rules:
#  - X11 short-circuit (returns 0 without touching the file or SIGHUP'ing)
#  - rc.xml missing (still SIGHUPs; no crash)
#  - rc.xml present but unmanaged (no marker) → file untouched, still SIGHUP
#  - rc.xml managed (has marker) → valid XML, <?xml ...?> stays on line 1,
#    relayout-nudge comment appended at EOF after </labwc_config>
#  - Idempotency: N consecutive calls leave exactly ONE relayout-nudge line
#  - Fresh timestamps: two calls produce different nudge timestamps
#  - Regression: an already-broken v6.14.0 line-1-nudge rc.xml is auto-healed
#    to valid XML and stale labnag error banners are dismissed
#
# Portable across both macOS and Linux (uses python3 for hashing, XML parsing,
# and sub-second timestamps if the host `date` lacks %N).

# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
load_functions reload_labwc_window_rules

# Portable SHA-256 file hash (works identically on macOS and Linux).
_file_hash() {
  python3 -c 'import hashlib, sys; print(hashlib.sha256(open(sys.argv[1], "rb").read()).hexdigest())' "$1"
}

# Validate XML strictly with ElementTree (same check labwc's XML parser demands).
_xml_valid() {
  python3 -c 'import sys, xml.etree.ElementTree as ET; ET.parse(sys.argv[1])' "$1" 2>/dev/null
}

# Portable date shim only if host `date +%N` does not emit numeric nanoseconds
# (older macOS/BSD date prints literal "N").
if ! [[ "$(command date '+%N' 2>/dev/null || true)" =~ ^[0-9]+$ ]]; then
  date() {
    if [ "${1:-}" = "+%Y-%m-%dT%H:%M:%S.%N" ]; then
      python3 -c 'import datetime; print(datetime.datetime.now().strftime("%Y-%m-%dT%H:%M:%S.%f") + "000")'
    else
      command date "$@"
    fi
  }
fi

# Stub as_gui so file ops run as the test user (no sudo needed in CI).
as_gui() { "$@"; }

# Stub pkill so we record every invocation without signaling real processes.
PKILL_CALLS=0
PKILL_LAST_ARGS=""
PKILL_HISTORY=()
pkill() {
  PKILL_CALLS=$((PKILL_CALLS + 1))
  PKILL_LAST_ARGS="$*"
  PKILL_HISTORY+=("$*")
  return 0
}

debug_instance() { :; }

# Helper: write a managed rc.xml fixture to the given path.
_write_managed_rc() {
  cat > "$1" <<'XML'
<?xml version="1.0" encoding="UTF-8"?>
<!-- kiosk-monitor: managed rc.xml — remove this comment to opt out of auto-management -->
<labwc_config>
  <windowRules>
    <windowRule title="kiosk-monitor-vlc-1"><action name="MoveToOutput" output="HDMI-A-1"/></windowRule>
  </windowRules>
</labwc_config>
XML
}

_write_unmanaged_rc() {
  cat > "$1" <<'XML'
<?xml version="1.0" encoding="UTF-8"?>
<labwc_config>
  <theme><name>default</name></theme>
</labwc_config>
XML
}

# Pre-6.15 broken rc.xml where the relayout-nudge comment preceded <?xml ...?>
# (invalid XML 1.0: XML declaration must be at byte 0).
_write_broken_v614_rc() {
  cat > "$1" <<'XML'
<!-- kiosk-monitor: relayout-nudge: 2026-05-12T10:00:00.000000000 -->
<?xml version="1.0" encoding="UTF-8"?>
<!-- kiosk-monitor: managed rc.xml — remove this comment to opt out of auto-management -->
<labwc_config>
  <windowRules>
    <windowRule title="kiosk-monitor-vlc-1"><action name="MoveToOutput" output="HDMI-A-1"/></windowRule>
  </windowRules>
</labwc_config>
XML
}

# Required globals.
export GUI_USER="testuser"

# ---- X11 short-circuit ------------------------------------------------

test_case "X11 session: returns 0 and does NOT touch file or call pkill"
export SESSION_TYPE="x11"
tmp_rc=$(mktemp); _write_managed_rc "$tmp_rc"
before_hash=$(_file_hash "$tmp_rc")
before_calls=$PKILL_CALLS
KIOSK_LABWC_RC_XML="$tmp_rc" reload_labwc_window_rules
after_hash=$(_file_hash "$tmp_rc")
[ "$before_hash" = "$after_hash" ] || _fail "rc.xml was modified during X11 short-circuit"
[ "$PKILL_CALLS" -eq "$before_calls" ] || _fail "pkill was called during X11 short-circuit ($PKILL_CALLS vs $before_calls)"
rm -f "$tmp_rc"
_pass

# ---- Wayland: rc.xml missing -----------------------------------------

test_case "Wayland, missing rc.xml: SIGHUP still fires, no crash"
export SESSION_TYPE="wayland"
missing_rc="/tmp/test-labwc-missing-$$.xml"
rm -f "$missing_rc"
before_calls=$PKILL_CALLS
set +e
KIOSK_LABWC_RC_XML="$missing_rc" reload_labwc_window_rules
rc=$?
set -e
[ "$rc" -eq 0 ] || _fail "expected exit 0, got $rc"
[ "$PKILL_CALLS" -eq $((before_calls + 1)) ] || _fail "expected one pkill call, got $((PKILL_CALLS - before_calls))"
_pass

# ---- Wayland: unmanaged rc.xml ---------------------------------------

test_case "Wayland, unmanaged rc.xml (no marker): file untouched, pkill still called"
tmp_rc=$(mktemp); _write_unmanaged_rc "$tmp_rc"
before_hash=$(_file_hash "$tmp_rc")
before_calls=$PKILL_CALLS
KIOSK_LABWC_RC_XML="$tmp_rc" reload_labwc_window_rules
after_hash=$(_file_hash "$tmp_rc")
[ "$before_hash" = "$after_hash" ] || _fail "unmanaged rc.xml was modified (should be left alone)"
[ "$PKILL_CALLS" -eq $((before_calls + 1)) ] || _fail "expected one pkill call"
rm -f "$tmp_rc"
_pass

# ---- Wayland: managed rc.xml appends valid EOF nudge -----------------

test_case "Wayland, managed rc.xml: relayout-nudge comment appended at EOF, <?xml?> stays line 1, valid XML"
tmp_rc=$(mktemp); _write_managed_rc "$tmp_rc"
PKILL_HISTORY=()
before_calls=$PKILL_CALLS
KIOSK_LABWC_RC_XML="$tmp_rc" reload_labwc_window_rules
assert_succeeds "ElementTree parses nudged rc.xml" _xml_valid "$tmp_rc"
test_case "Wayland, managed rc.xml: line 1 remains <?xml ...?>"
first_line=$(head -n 1 "$tmp_rc")
assert_match '^<\?xml version="1\.0"' "$first_line"
test_case "Wayland, managed rc.xml: last line is the relayout-nudge comment"
last_line=$(tail -n 1 "$tmp_rc")
assert_match '^<!-- kiosk-monitor: relayout-nudge: [0-9]+-[0-9]+-[0-9]+T[0-9]+:[0-9]+:[0-9]+\.[0-9]+ -->$' "$last_line"
test_case "Wayland, managed rc.xml: normal valid rc.xml does NOT call pkill labnag"
[ "$PKILL_CALLS" -eq $((before_calls + 1)) ] || _fail "expected 1 pkill call, got $((PKILL_CALLS - before_calls)) (${PKILL_HISTORY[*]})"
assert_no_match 'labnag' "${PKILL_HISTORY[*]}"
rm -f "$tmp_rc"

# ---- Regression: auto-heal broken v6.14.0 line-1-nudge rc.xml --------

test_case "Regression v6.14.0: broken line-1-nudge fixture fails XML parse before heal"
tmp_rc=$(mktemp); _write_broken_v614_rc "$tmp_rc"
assert_fails "broken v6.14.0 rc.xml invalid" _xml_valid "$tmp_rc"

test_case "Regression v6.14.0: reload_labwc_window_rules heals broken rc.xml to valid XML"
PKILL_HISTORY=()
KIOSK_LABWC_RC_XML="$tmp_rc" reload_labwc_window_rules
assert_succeeds "healed rc.xml parses cleanly" _xml_valid "$tmp_rc"

test_case "Regression v6.14.0: healed rc.xml has <?xml ...?> on line 1 and nudge at EOF"
assert_match '^<\?xml version="1\.0"' "$(head -n 1 "$tmp_rc")"
assert_match '^<!-- kiosk-monitor: relayout-nudge: ' "$(tail -n 1 "$tmp_rc")"
assert_eq "1" "$(grep -c '<!-- kiosk-monitor: relayout-nudge:' "$tmp_rc" || true)"

test_case "Regression v6.14.0: healing dismisses stale labnag error banner"
assert_match 'SIGHUP -u testuser -x labwc' "${PKILL_HISTORY[*]}"
assert_match '-x labnag' "${PKILL_HISTORY[*]}"
rm -f "$tmp_rc"

# ---- Idempotency: no marker accumulation -----------------------------

test_case "Idempotency: 5 consecutive calls leave valid XML with ONE relayout-nudge line"
tmp_rc=$(mktemp); _write_managed_rc "$tmp_rc"
for _ in 1 2 3 4 5; do
  KIOSK_LABWC_RC_XML="$tmp_rc" reload_labwc_window_rules
  sleep 0.05
done
assert_succeeds "still valid XML after 5 nudges" _xml_valid "$tmp_rc"
marker_count=$(grep -c '<!-- kiosk-monitor: relayout-nudge:' "$tmp_rc" || true)
assert_eq "1" "$marker_count"
rm -f "$tmp_rc"

test_case "Idempotency: file size stays bounded (no append-only growth)"
tmp_rc=$(mktemp); _write_managed_rc "$tmp_rc"
KIOSK_LABWC_RC_XML="$tmp_rc" reload_labwc_window_rules
size_after_1=$(stat -c%s "$tmp_rc" 2>/dev/null || stat -f%z "$tmp_rc")
for _ in 1 2 3 4 5 6 7 8 9 10; do
  KIOSK_LABWC_RC_XML="$tmp_rc" reload_labwc_window_rules
done
size_after_11=$(stat -c%s "$tmp_rc" 2>/dev/null || stat -f%z "$tmp_rc")
diff=$(( size_after_11 - size_after_1 ))
[ "${diff#-}" -lt 50 ] || _fail "file grew $diff bytes across 10 extra calls — marker dedupe broken"
rm -f "$tmp_rc"
_pass

# ---- Fresh timestamps -------------------------------------------------

test_case "Two calls produce different nudge timestamps"
tmp_rc=$(mktemp); _write_managed_rc "$tmp_rc"
KIOSK_LABWC_RC_XML="$tmp_rc" reload_labwc_window_rules
ts1=$(grep '<!-- kiosk-monitor: relayout-nudge:' "$tmp_rc")
sleep 0.05
KIOSK_LABWC_RC_XML="$tmp_rc" reload_labwc_window_rules
ts2=$(grep '<!-- kiosk-monitor: relayout-nudge:' "$tmp_rc")
assert_ne "$ts1" "$ts2"
rm -f "$tmp_rc"

# ---- pkill invocation shape ------------------------------------------

test_case "pkill is invoked with SIGHUP, -u GUI_USER, -x labwc"
tmp_rc=$(mktemp); _write_managed_rc "$tmp_rc"
KIOSK_LABWC_RC_XML="$tmp_rc" reload_labwc_window_rules
assert_match 'SIGHUP' "$PKILL_LAST_ARGS"
assert_match '-u testuser' "$PKILL_LAST_ARGS"
assert_match '-x labwc' "$PKILL_LAST_ARGS"
rm -f "$tmp_rc"

trap _summary EXIT
