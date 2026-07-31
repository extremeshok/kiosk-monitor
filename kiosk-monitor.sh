#!/usr/bin/env bash
# ======================================================================
# Coded by Adrian Jon Kriel :: admin@extremeshok.com
# ======================================================================
# kiosk-monitor.sh
# ======================================================================
# Kiosk watchdog for Raspberry Pi OS trixie 64-bit (or newer Debian/RPi).
# Supports Chromium fullscreen kiosk and VLC fullscreen video playback,
# optionally on two displays at once. Monitors each instance for hangs /
# frozen frames and restarts only the affected instance.
#
# Target stack (minimum):
#   - Raspberry Pi OS trixie 64-bit Desktop
#   - Wayland (labwc compositor)
#   - systemd
#   - Chromium, VLC, grim, wlr-randr, curl, python3 (all in the default image)
# ======================================================================
# Usage:
#   sudo kiosk-monitor --install       [options]
#   sudo kiosk-monitor --update        [options]
#   sudo kiosk-monitor --remove        [--purge]
#   sudo kiosk-monitor --reconfig
#        kiosk-monitor --status
#        kiosk-monitor --doctor
#        kiosk-monitor --discover-streams URL
#        kiosk-monitor --help | --version
# ======================================================================

set -Eeuo pipefail

SCRIPT_VERSION="6.14.0"
SCRIPT_NAME="$(basename "${BASH_SOURCE[0]:-$0}")"

# ------------------------------------------------------------------
# CLI pre-pass: --config only (so --config works for every action)
# ------------------------------------------------------------------
CONFIG_FILE_OVERRIDE=""
CONFIG_ARGV=()
while [ "$#" -gt 0 ]; do
  case "$1" in
    --config=*)
      CONFIG_FILE_OVERRIDE="${1#--config=}"
      shift
      ;;
    --config)
      shift
      [ "$#" -gt 0 ] || { echo "Error: --config requires a path" >&2; exit 1; }
      CONFIG_FILE_OVERRIDE="$1"
      shift
      ;;
    --)
      CONFIG_ARGV+=( "$@" )
      break
      ;;
    *)
      CONFIG_ARGV+=( "$1" )
      shift
      ;;
  esac
done
if [ "${#CONFIG_ARGV[@]}" -gt 0 ]; then
  set -- "${CONFIG_ARGV[@]}"
else
  set --
fi

CONFIG_DIR_DEFAULT="/etc/kiosk-monitor"
CONFIG_DIR_ENV="${CONFIG_DIR:-}"
CONFIG_FILE_ENV="${CONFIG_FILE:-}"

if [ -n "$CONFIG_FILE_OVERRIDE" ]; then
  CONFIG_FILE="$CONFIG_FILE_OVERRIDE"
  CONFIG_DIR=$(dirname "$CONFIG_FILE")
elif [ -n "$CONFIG_FILE_ENV" ]; then
  CONFIG_FILE="$CONFIG_FILE_ENV"
  CONFIG_DIR="${CONFIG_DIR_ENV:-$(dirname "$CONFIG_FILE")}"
else
  CONFIG_DIR="${CONFIG_DIR_ENV:-$CONFIG_DIR_DEFAULT}"
  CONFIG_FILE="$CONFIG_DIR/kiosk-monitor.conf"
fi
ENV_FILE="${ENV_FILE:-$CONFIG_FILE}"

if [ -f "$CONFIG_FILE" ]; then
  # shellcheck disable=SC1090
  . "$CONFIG_FILE"
fi

# ------------------------------------------------------------------
# Defaults
# ------------------------------------------------------------------
DEFAULT_URL="http://192.168.3.222:30059/?Birdseye"
# HEAD resolves to the repo's default branch (works for both main and master).
DEFAULT_BASE_URL="https://raw.githubusercontent.com/extremeshok/kiosk-monitor/HEAD"
BASE_URL="${BASE_URL:-$DEFAULT_BASE_URL}"
INSTALL_DIR="${INSTALL_DIR:-/usr/local/bin}"
SERVICE_PATH="${SERVICE_PATH:-/etc/systemd/system/kiosk-monitor.service}"
LOCK_FILE="${LOCK_FILE:-/var/lock/kiosk-monitor.lock}"
# Per-tick watchdog snapshot consumed by --status so it can report what the
# watchdog actually sees (window mapped? source reachable? right output?)
# instead of only config + systemd uptime. tmpfs — gone on reboot by design.
STATE_FILE="${STATE_FILE:-/dev/shm/kiosk-monitor.state}"

# Legacy compatibility: accept BROWSER as a MODE alias.
if [ -z "${MODE:-}" ] && [ -n "${BROWSER:-}" ]; then
  MODE="$BROWSER"
fi
MODE="${MODE:-chrome}"
MODE2="${MODE2:-}"
URL="${URL:-$DEFAULT_URL}"
URL2="${URL2:-}"
OUTPUT="${OUTPUT:-}"
OUTPUT2="${OUTPUT2:-}"

# Per-instance display forcing (applied via wlr-randr before launch).
# FORCE_RESOLUTION: "" | "WxH" | "WxH@RATE" (e.g. "1920x1080@60")
# FORCE_ROTATION:   "" | "normal" | "90" | "180" | "270"
#                   | "flipped" | "flipped-90" | "flipped-180" | "flipped-270"
FORCE_RESOLUTION="${FORCE_RESOLUTION:-}"
FORCE_RESOLUTION_2="${FORCE_RESOLUTION_2:-}"
FORCE_ROTATION="${FORCE_ROTATION:-}"
FORCE_ROTATION_2="${FORCE_ROTATION_2:-}"

# Chromium-specific
CHROMIUM_BIN="${CHROMIUM_BIN:-}"
# Frigate Birdseye helper — left empty triggers smart defaults when the URL
# looks like a Frigate Birdseye view (see apply_frigate_smart_defaults).
# Legacy BIRDSEYE_* names are still honoured.
FRIGATE_BIRDSEYE_AUTO_FILL="${FRIGATE_BIRDSEYE_AUTO_FILL:-${BIRDSEYE_AUTO_FILL:-}}"
FRIGATE_BIRDSEYE_MATCH_PATTERN="${FRIGATE_BIRDSEYE_MATCH_PATTERN:-${BIRDSEYE_MATCH_PATTERN:-}}"
FRIGATE_BIRDSEYE_EXTENSION_DIR="${FRIGATE_BIRDSEYE_EXTENSION_DIR:-${BIRDSEYE_EXTENSION_DIR:-}}"
# Fixed pixel dimensions for the birdseye grid/canvas. Left empty = auto,
# derived from the instance's output resolution minus FRIGATE_BIRDSEYE_MARGIN
# on each axis. Explicit integers override that and pin the size.
FRIGATE_BIRDSEYE_WIDTH="${FRIGATE_BIRDSEYE_WIDTH:-}"
FRIGATE_BIRDSEYE_HEIGHT="${FRIGATE_BIRDSEYE_HEIGHT:-}"
FRIGATE_BIRDSEYE_MARGIN="${FRIGATE_BIRDSEYE_MARGIN:-80}"
# Frigate UI theming — applied via content script on matching pages.
# Values: "" (auto-default for Frigate URLs), "None" (explicit skip),
# "Light"/"Dark" or one of the known theme names.
FRIGATE_DARK_MODE="${FRIGATE_DARK_MODE:-}"
FRIGATE_THEME="${FRIGATE_THEME:-}"
FRIGATE_THEME_STORAGE_KEY="${FRIGATE_THEME_STORAGE_KEY:-frigate-ui-theme}"
FRIGATE_COLOR_STORAGE_KEY="${FRIGATE_COLOR_STORAGE_KEY:-frigate-ui-color-scheme}"
# CHROME_VIA_JSMPEG: tri-state knob controlling the kiosk-monitor
# Chromium extension's MSE-bypass shim.
#   "auto"  (default): probe each Frigate target's /api/config at
#           startup; if birdseye.restream:true on any chrome+birdseye
#           instance, enable. If not, disable. If probe fails, disable
#           (operator can flip explicitly).
#   "true":  always inject the force-jsmpeg.js shim into the kiosk-
#           monitor Chromium extension. The shim runs at document_start
#           in world:MAIN, intercepts the page's /api/config fetch + XHR
#           responses, and rewrites birdseye.restream to false before
#           Frigate's React app reads it. Frigate then picks JSMpeg
#           specifically, bypassing the Chromium 147 ChunkDemuxer
#           freeze on Birdseye (extremeshok/kiosk-monitor#1). Server-
#           side restream is untouched — VLC/HomeKit RTSP keeps working.
#   "false": never inject the shim.
# Auto-resolution happens in prepare_runtime_state (see
# _resolve_chrome_via_jsmpeg_auto). The runtime value the rest of the
# script observes is always either "true" or "false".
CHROME_VIA_JSMPEG="${CHROME_VIA_JSMPEG:-auto}"
DEVTOOLS_AUTO_OPEN="${DEVTOOLS_AUTO_OPEN:-false}"
DEVTOOLS_REMOTE_PORT="${DEVTOOLS_REMOTE_PORT:-}"

# VLC-specific
VLC_BIN="${VLC_BIN:-}"
VLC_LOOP="${VLC_LOOP:-true}"
VLC_NO_AUDIO="${VLC_NO_AUDIO:-false}"
VLC_EXTRA_ARGS="${VLC_EXTRA_ARGS:-}"
VLC_NETWORK_CACHING="${VLC_NETWORK_CACHING:-}"
# Live-stream hardening (Frigate birdseye / IP-camera RTSP). A restreamed
# birdseye delivers frames with an uneven cadence — during idle stretches the
# producer emits few/no frames, VLC's PCR arrives "late", and it grows
# pts_delay (default --clock-jitter window is 5000ms) until it loses the
# reference clock and stops painting → the screen goes grey until frames
# resume. These defaults pin a jitter buffer, force TCP transport, and disable
# the pts_delay runaway. auto = apply for rtsp/rtsps/rtmp/rtmps/udp URLs.
VLC_RTSP_HARDENING="${VLC_RTSP_HARDENING:-auto}"   # auto | true | false
VLC_CLOCK_JITTER="${VLC_CLOCK_JITTER:-0}"          # ms; 0 disables pts_delay growth
# VLC --clock-synchro: -1 = VLC default (lock to the stream's reference clock,
# which periodically RESETS on a go2rtc/RTCP feed and flashes the screen grey),
# 0 = disabled (free-run on VLC's own clock — no reset freeze, slightly higher
# latency), 1 = enabled. 0 is the kiosk default; set -1 to restore VLC default.
VLC_CLOCK_SYNCHRO="${VLC_CLOCK_SYNCHRO:-0}"
VLC_NETWORK_CACHING_DEFAULT="${VLC_NETWORK_CACHING_DEFAULT:-1500}"  # used when VLC_NETWORK_CACHING unset

# Profiles / caching
PROFILE_ROOT="${PROFILE_ROOT:-}"
PROFILE_TMPFS="${PROFILE_TMPFS:-false}"
PROFILE_TMPFS_PATH="${PROFILE_TMPFS_PATH:-/dev/shm/kiosk-monitor}"
PROFILE_SYNC_BACK="${PROFILE_SYNC_BACK:-false}"
PROFILE_TMPFS_PURGE="${PROFILE_TMPFS_PURGE:-false}"
PROFILE_ARCHIVE="${PROFILE_ARCHIVE:-}"
PROFILE_SYNC_INTERVAL="${PROFILE_SYNC_INTERVAL:-0}"

# Prewarm
PREWARM_ENABLED="${PREWARM_ENABLED:-true}"
PREWARM_PATHS="${PREWARM_PATHS:-}"
PREWARM_MAX_FILES="${PREWARM_MAX_FILES:-512}"
PREWARM_SLICE_SIZE="${PREWARM_SLICE_SIZE:-262144}"

# Session / readiness
SESSION_READY_DELAY="${SESSION_READY_DELAY:-0}"
SESSION_READY_CMD="${SESSION_READY_CMD:-}"
SESSION_READY_TIMEOUT="${SESSION_READY_TIMEOUT:-0}"
GUI_SESSION_WAIT_TIMEOUT="${GUI_SESSION_WAIT_TIMEOUT:-300}"
WAYLAND_READY_TIMEOUT="${WAYLAND_READY_TIMEOUT:-300}"
WAIT_FOR_URL="${WAIT_FOR_URL:-true}"
WAIT_FOR_URL_TIMEOUT="${WAIT_FOR_URL_TIMEOUT:-0}"
MIN_UPTIME_BEFORE_START="${MIN_UPTIME_BEFORE_START:-60}"
CHROME_LAUNCH_DELAY="${CHROME_LAUNCH_DELAY:-3}"
CHROME_READY_DELAY="${CHROME_READY_DELAY:-2}"
VLC_LAUNCH_DELAY="${VLC_LAUNCH_DELAY:-3}"

# Freeze / health tuning
SCREEN_DELAY="${SCREEN_DELAY:-120}"
SCREEN_SAMPLE_BYTES="${SCREEN_SAMPLE_BYTES:-524288}"
SCREEN_SAMPLE_MODE="${SCREEN_SAMPLE_MODE:-sample}"
HEALTH_INTERVAL="${HEALTH_INTERVAL:-30}"
HEALTH_CONNECT_TIMEOUT="${HEALTH_CONNECT_TIMEOUT:-3}"
HEALTH_TOTAL_TIMEOUT="${HEALTH_TOTAL_TIMEOUT:-8}"
STALL_RETRIES="${STALL_RETRIES:-3}"
HEALTH_RETRIES="${HEALTH_RETRIES:-6}"
RESTART_WINDOW="${RESTART_WINDOW:-600}"
MAX_RESTARTS="${MAX_RESTARTS:-10}"
CLEAN_RESET="${CLEAN_RESET:-600}"
# A live RTSP camera/mosaic (e.g. Frigate birdseye in motion mode) legitimately
# renders byte-identical frames for long stretches at low motion. At 6 ticks
# (~3 min) the screen-hash watchdog mistook that for a frozen decoder and
# restart-looped VLC, flicking the screen to the desktop. 20 ticks (~10 min of
# truly unchanging output) still catches a genuinely wedged decoder while no
# longer firing on idle cameras. Set lower if you prefer faster freeze recovery.
VLC_STALL_RETRIES="${VLC_STALL_RETRIES:-20}"
# Source-of-truth health for VLC RTSP feeds. VLC with --loop never exits on a
# dead stream — it retries the MRL forever with no window mapped, so process
# liveness reads "healthy" while the output sits on bare desktop, and the
# screen-hash stall detector never arms (no first frame) or is reset by the
# desktop clock. When enabled, every health tick probes the instance's
# rtsp:// URL with ffprobe: a server that accepts TCP but never delivers a
# stream (e.g. Frigate birdseye restream with a dead Frigate backend — the
# go2rtc exec producer times out) counts as a health failure, is logged,
# surfaced in --status, and restarts the instance at HEALTH_RETRIES
# consecutive failures. auto = enable when ffprobe is installed (it is on
# the stock trixie image, via ffmpeg).
HEALTH_RTSP="${HEALTH_RTSP:-auto}"   # auto | true | false
# Startup URL gate cap for VLC rtsp:// sources. WAIT_FOR_URL_TIMEOUT=0 means
# "wait forever" for http targets, but one dead RTSP source must not hold the
# other instance's launch hostage at boot — after this many seconds VLC
# launches anyway and its own retry loop + the per-tick rtsp probe own the
# outage. Consulted when WAIT_FOR_URL_TIMEOUT is 0 or larger than this cap.
WAIT_FOR_RTSP_TIMEOUT="${WAIT_FOR_RTSP_TIMEOUT:-60}"
# Consecutive watchdog ticks an instance's requested output must be reported
# absent before we pause/kill it. A single missed wlr-randr poll (transient IPC
# hiccup, compositor reload from a SIGHUP relayout) used to read as "HDMI
# disconnected" and blank the feed to the desktop for the whole blip. With the
# default HEALTH_INTERVAL=30s, 3 ticks demands a genuine ~90s absence.
OUTPUT_MISS_GRACE="${OUTPUT_MISS_GRACE:-3}"
# Wayland dual-output VLC routing. VLC sets its xdg_toplevel title *after* its
# surface maps, and an HEVC stream maps its surface seconds after launch (it
# waits for the first keyframe carrying VPS/SPS/PPS) — potentially after the
# launch-time labwc relayout-nudge. A surface that maps after the nudge lands
# on the default output, stranding its own display on the desktop. We re-assert
# the labwc window-rule routing right after launch (a short blocking "settle")
# and again every tick for WAYLAND_REROUTE_GRACE seconds after each (re)launch.
# Wayland + multi-output only; 0 disables. No-op on X11 (wmctrl re-routes there
# every tick already).
WAYLAND_REROUTE_GRACE="${WAYLAND_REROUTE_GRACE:-60}"
WAYLAND_REROUTE_SETTLE_TICKS="${WAYLAND_REROUTE_SETTLE_TICKS:-3}"
WAYLAND_REROUTE_SETTLE_INTERVAL="${WAYLAND_REROUTE_SETTLE_INTERVAL:-4}"
# Route fullscreen windows to their output by warping the pointer there before
# launch (labwc placement policy "cursor"). Required because labwc's
# MoveToOutput action is a no-op on fullscreen windows, so the window rule
# alone cannot move a fullscreen VLC to the second HDMI. auto = enable on
# multi-output Wayland when wlrctl is installed. Needs the `wlrctl` package.
WAYLAND_CURSOR_ROUTING="${WAYLAND_CURSOR_ROUTING:-auto}"   # auto | true | false
# Max seconds to wait for an instance's window to map before launching the next
# one (so a slow/late map can't land on the next instance's output). Sized for
# an HEVC stream's first-keyframe wait + software-decode spin-up.
WAYLAND_MAP_TIMEOUT="${WAYLAND_MAP_TIMEOUT:-25}"
# All of the above is open-loop: it nudges placement and hopes. A VLC surface
# that remaps after an RTSP hiccup lands wherever the cursor last parked
# (the primary output) and nothing can move a fullscreen window after the
# fact, so a wrong remap stays wrong forever with no signal to the watchdog.
# WAYLAND_PLACEMENT_VERIFY closes the loop: ground-truth each VLC instance's
# actual output via the compositor's wlr-foreign-toplevel protocol and
# restart an instance that's confirmed stuck on the wrong screen. auto =
# enable on Wayland when python3 is present (always true on the target
# image). Needs no extra package — the probe speaks the Wayland protocol
# directly over the existing socket.
WAYLAND_PLACEMENT_VERIFY="${WAYLAND_PLACEMENT_VERIFY:-auto}"   # auto | true | false
# Consecutive bad ticks (confirmed on the wrong output) before restarting the
# instance. 1 tick attempts a cheap correction (cursor warp + rule nudge)
# first, so the default of 2 gives that correction one full tick to take
# before falling back to a restart.
WAYLAND_PLACEMENT_BAD_TICKS="${WAYLAND_PLACEMENT_BAD_TICKS:-2}"
# The placement probe also answers the opposite question: does this vlc
# instance have a window at all? A VLC whose stream never connects maps no
# surface — the output shows bare desktop while liveness and placement (which
# gives missing readings the benefit of the doubt) both read healthy.
# Consecutive probe-confirmed no-window ticks, past a generous map grace,
# before the instance is restarted. Sized so an HEVC first-keyframe wait or a
# slow RTSP reconnect can't false-positive.
WAYLAND_NO_WINDOW_TICKS="${WAYLAND_NO_WINDOW_TICKS:-4}"

# Log rotation (in-process, copy-truncate so the tee fd stays valid)
LOG_MAX_BYTES="${LOG_MAX_BYTES:-2097152}"     # 2 MiB
LOG_ROTATE_KEEP="${LOG_ROTATE_KEEP:-1}"       # 0 disables the .1 copy

# --- Frigate URL detection + smart defaults ---------------------------
is_frigate_birdseye_url() {
  local url=$1 lc
  [ -n "$url" ] || return 1
  lc=$(printf '%s' "$url" | tr '[:upper:]' '[:lower:]')
  # Matches query-style ("?birdseye", "?birdseye=…", "&birdseye") AND
  # the hash-route URL Frigate's React WebUI uses natively
  # ("…/#birdseye", "…/#birdseye?param", "…/#birdseye/…"). Operators
  # paste either form into kiosk-monitor.conf; both should trigger the
  # Frigate-specific helper logic.
  case "$lc" in
    *\?birdseye|*\?birdseye=*|*\?birdseye\&*|*\&birdseye|*\&birdseye=*|*\&birdseye\&*) return 0 ;;
    *\#birdseye|*\#birdseye/*|*\#birdseye\?*) return 0 ;;
    *) return 1 ;;
  esac
}

apply_frigate_smart_defaults() {
  local is_frigate="no"
  if [ "${MODE:-}" = "chrome" ] || [ "${MODE:-}" = "chromium" ]; then
    is_frigate_birdseye_url "${URL:-}" && is_frigate="yes"
  fi
  if [ "$is_frigate" = "no" ] && { [ "${MODE2:-}" = "chrome" ] || [ "${MODE2:-}" = "chromium" ]; }; then
    is_frigate_birdseye_url "${URL2:-}" && is_frigate="yes"
  fi
  [ "$is_frigate" = "yes" ] || return 0
  # Fill in opinionated defaults only when the user left the value empty.
  [ -z "${FRIGATE_BIRDSEYE_AUTO_FILL:-}" ] && FRIGATE_BIRDSEYE_AUTO_FILL="true"
  [ -z "${FRIGATE_DARK_MODE:-}" ]          && FRIGATE_DARK_MODE="Dark"
  [ -z "${FRIGATE_THEME:-}" ]              && FRIGATE_THEME="High Contrast"
  return 0
}

normalize_config_values() {
  local _var val _theme_lc
  for _var in MODE MODE2 VLC_LOOP VLC_NO_AUDIO PROFILE_TMPFS PROFILE_SYNC_BACK PROFILE_TMPFS_PURGE \
              PREWARM_ENABLED FRIGATE_BIRDSEYE_AUTO_FILL DEVTOOLS_AUTO_OPEN WAIT_FOR_URL; do
    val="${!_var:-}"
    val="$(printf '%s' "$val" | tr '[:upper:]' '[:lower:]')"
    printf -v "$_var" '%s' "$val"
  done

  # CHROME_VIA_JSMPEG is tri-state: "auto" / "true" / "false". Anything
  # else collapses to "auto" so unknown values don't silently disable
  # the auto-detect path.
  case "$(printf '%s' "${CHROME_VIA_JSMPEG:-auto}" | tr '[:upper:]' '[:lower:]')" in
    true)     CHROME_VIA_JSMPEG="true"  ;;
    false|0|no|off) CHROME_VIA_JSMPEG="false" ;;
    *)        CHROME_VIA_JSMPEG="auto"  ;;
  esac

  case "$MODE" in chromium|chrome) MODE="chrome" ;; esac
  case "$MODE2" in chromium|chrome) MODE2="chrome" ;; esac

  case "$(printf '%s' "$FRIGATE_DARK_MODE" | tr '[:upper:]' '[:lower:]')" in
    light) FRIGATE_DARK_MODE="light" ;;
    dark)  FRIGATE_DARK_MODE="dark" ;;
    *)     FRIGATE_DARK_MODE="" ;;
  esac

  _theme_lc=$(printf '%s' "$FRIGATE_THEME" | tr '[:upper:]' '[:lower:]' | tr ' ' '-')
  case "$_theme_lc" in
    blue|green|nord|red|high-contrast) FRIGATE_THEME="$_theme_lc" ;;
    ""|default|none)                   FRIGATE_THEME="" ;;
    *)  echo "Warning: unrecognized FRIGATE_THEME='$FRIGATE_THEME' (passing through as-is)" >&2
        FRIGATE_THEME="$_theme_lc" ;;
  esac

  case "$SCREEN_SAMPLE_MODE" in full|sample) ;; *) SCREEN_SAMPLE_MODE="sample" ;; esac
  if ! [[ "$SCREEN_SAMPLE_BYTES" =~ ^[0-9]+$ ]] || [ "$SCREEN_SAMPLE_BYTES" -le 0 ]; then
    SCREEN_SAMPLE_BYTES=524288
  fi

  # A non-numeric value would abort the watchdog at the first -ge
  # comparison under `set -e`, so sanitize here rather than at use-time.
  if ! [[ "${WAYLAND_PLACEMENT_BAD_TICKS:-2}" =~ ^[0-9]+$ ]] || [ "${WAYLAND_PLACEMENT_BAD_TICKS:-2}" -lt 1 ]; then
    echo "Warning: invalid WAYLAND_PLACEMENT_BAD_TICKS='${WAYLAND_PLACEMENT_BAD_TICKS:-}' (must be an integer >= 1; falling back to 2)" >&2
    WAYLAND_PLACEMENT_BAD_TICKS=2
  fi
  if ! [[ "${WAYLAND_NO_WINDOW_TICKS:-4}" =~ ^[0-9]+$ ]] || [ "${WAYLAND_NO_WINDOW_TICKS:-4}" -lt 1 ]; then
    echo "Warning: invalid WAYLAND_NO_WINDOW_TICKS='${WAYLAND_NO_WINDOW_TICKS:-}' (must be an integer >= 1; falling back to 4)" >&2
    WAYLAND_NO_WINDOW_TICKS=4
  fi
  if ! [[ "${WAIT_FOR_RTSP_TIMEOUT:-60}" =~ ^[0-9]+$ ]]; then
    echo "Warning: invalid WAIT_FOR_RTSP_TIMEOUT='${WAIT_FOR_RTSP_TIMEOUT:-}' (must be an integer >= 0; falling back to 60)" >&2
    WAIT_FOR_RTSP_TIMEOUT=60
  fi
  # probe_rtsp_url does `timeout $((HEALTH_TOTAL_TIMEOUT + 4))` and the
  # status snapshot does `HEALTH_INTERVAL * 3` — an arithmetic-expansion
  # error is fatal in non-interactive bash even inside an if-condition or
  # behind `|| true`, so a non-numeric value here would kill the whole
  # watchdog at the first rtsp probe (previously it only made curl error).
  if ! [[ "${HEALTH_TOTAL_TIMEOUT:-8}" =~ ^[0-9]+$ ]] || [ "${HEALTH_TOTAL_TIMEOUT:-8}" -lt 1 ]; then
    echo "Warning: invalid HEALTH_TOTAL_TIMEOUT='${HEALTH_TOTAL_TIMEOUT:-}' (must be an integer >= 1; falling back to 8)" >&2
    HEALTH_TOTAL_TIMEOUT=8
  fi
  if ! [[ "${HEALTH_INTERVAL:-30}" =~ ^[0-9]+$ ]] || [ "${HEALTH_INTERVAL:-30}" -lt 1 ]; then
    echo "Warning: invalid HEALTH_INTERVAL='${HEALTH_INTERVAL:-}' (must be an integer >= 1; falling back to 30)" >&2
    HEALTH_INTERVAL=30
  fi
  # Tri-state like CHROME_VIA_JSMPEG: unknown values collapse to "auto" so a
  # typo can't silently disable the probe path.
  case "$(printf '%s' "${HEALTH_RTSP:-auto}" | tr '[:upper:]' '[:lower:]')" in
    true|1|yes|on)  HEALTH_RTSP="true"  ;;
    false|0|no|off) HEALTH_RTSP="false" ;;
    *)              HEALTH_RTSP="auto"  ;;
  esac
}

# main_init: orchestrates the post-config-load setup that used to live as
# scattered top-level statements interleaved with the early function defs
# (apply_frigate_smart_defaults invocation, FRIGATE_BIRDSEYE_AUTO_FILL
# fixup, normalize_config_values invocation, MODE/MODE2 sanity checks).
# Defined here for locality; *called* near the bottom of the script,
# after every helper has been declared. That single move buys two
# things:
#   1. Safe forward references — any of these init steps can now
#      consult a helper defined later in the file without hitting the
#      function-ordering trap that bit v6.8.8.
#   2. The early-exit MODE checks no longer fire before --version /
#      --help can run, since main_init is invoked just before the
#      action dispatcher.
main_init() {
  apply_frigate_smart_defaults
  # Ensure autofill has a concrete value once smart defaults have run.
  FRIGATE_BIRDSEYE_AUTO_FILL="${FRIGATE_BIRDSEYE_AUTO_FILL:-false}"
  normalize_config_values
  if [ "$MODE" != "chrome" ] && [ "$MODE" != "vlc" ]; then
    echo "Error: unsupported MODE='$MODE' (expected chrome or vlc)" >&2
    exit 1
  fi
  if [ -n "$MODE2" ] && [ "$MODE2" != "chrome" ] && [ "$MODE2" != "vlc" ]; then
    echo "Error: unsupported MODE2='$MODE2' (expected chrome, vlc, or empty)" >&2
    exit 1
  fi
}

SHUTDOWN_REQUESTED=false
RELOAD_REQUESTED=false
DEFERRED_LAUNCH_DONE=false
PROFILE_SYNC_PID=""
declare -A OUTPUT_GEOMETRY=()
OUTPUTS_NAMES=()

# Per-instance state (associative arrays keyed by instance id 1/2)
declare -A INSTANCE_MODE=()
declare -A INSTANCE_URL=()
declare -A INSTANCE_OUTPUT=()
declare -A INSTANCE_PID=()
declare -A INSTANCE_LAST_HASH=()
declare -A INSTANCE_STALL_COUNT=()
declare -A INSTANCE_FAIL_COUNT=()
declare -A INSTANCE_LAST_GOOD=()
declare -A INSTANCE_RESTART_LOG=()
declare -A INSTANCE_PROFILE_DIR=()
declare -A INSTANCE_MATCH=()
declare -A INSTANCE_STALL_THRESHOLD=()
declare -A INSTANCE_PAUSED=()
declare -A INSTANCE_OUTPUT_MISS=()
declare -A INSTANCE_LAUNCHED_AT=()
# INSTANCE_FIRST_FRAME_SEEN[id]: "yes" once the watchdog has observed a
# capture_output_hash transition (i.e. evidence the player rendered at
# least one different frame). Connect-grace gate for stall detection —
# without this, a VLC instance pointed at an unreachable stream sits on
# a uniform black window forever, the screen-hash watchdog calls it
# frozen, and the kiosk restart-loops. See the watchdog block below.
declare -A INSTANCE_FIRST_FRAME_SEEN=()
declare -A INSTANCE_FORCE_RESOLUTION=()
declare -A INSTANCE_FORCE_ROTATION=()
declare -A INSTANCE_CLASS=()
declare -A INSTANCE_ON_WAITING_PAGE=()
# INSTANCE_ACTUAL_OUTPUT[id]: comma-separated output(s) the wlr-foreign-toplevel
# probe last observed the instance's window on ("-"/empty = unknown — probe
# didn't see this title, or hasn't attached an output yet). Only populated for
# vlc instances; refreshed by refresh_actual_placements.
declare -A INSTANCE_ACTUAL_OUTPUT=()
# INSTANCE_MISPLACED_COUNT[id]: consecutive watchdog ticks instance_placement_ok
# has been false for this instance. Reset on a good tick or a fresh launch.
declare -A INSTANCE_MISPLACED_COUNT=()
# INSTANCE_WINDOW_ABSENT[id]: what the placement probe last said about this
# vlc instance's window existing at all — "yes" (probe ran, no window),
# "no" (probe ran, window found), "" (unknown: probe failed or hasn't run).
# Distinct from INSTANCE_ACTUAL_OUTPUT="" which conflates "probe hiccup"
# with "window genuinely gone"; only a successful probe may claim absence.
declare -A INSTANCE_WINDOW_ABSENT=()
# INSTANCE_NO_WINDOW_COUNT[id]: consecutive probe-confirmed no-window ticks
# (see no_window_watchdog_step). Reset on window sighting or fresh launch.
declare -A INSTANCE_NO_WINDOW_COUNT=()
INSTANCES=()

# ======================================================================
# Basic helpers
# ======================================================================
need_cmd() {
  if ! command -v "$1" >/dev/null 2>&1; then
    printf 'Error: required command %s not found in PATH\n' "$1" >&2
    exit 1
  fi
}

debug() {
  if [ "${DEBUG:-false}" = "true" ]; then
    printf 'DEBUG: %s\n' "$*" >&2
  fi
}

log() { printf '%s %s\n' "$(date '+%F %T')" "$*"; }
log_instance() { local id=$1; shift; log "[$id ${INSTANCE_MODE[$id]:-?}@${INSTANCE_OUTPUT[$id]:-auto}] $*"; }
debug_instance() { local id=$1; shift; debug "[$id ${INSTANCE_MODE[$id]:-?}@${INSTANCE_OUTPUT[$id]:-auto}] $*"; }

require_root() {
  if [ "${EUID:-$(id -u)}" -ne 0 ]; then
    printf 'Error: %s requires root; re-run with sudo\n' "$SCRIPT_NAME" >&2
    exit 1
  fi
}

init_log_file() {
  local target=$1
  local dir
  dir=$(dirname "$target")
  mkdir -p "$dir" 2>/dev/null || return 1
  : > "$target" 2>/dev/null || { rm -f "$target" 2>/dev/null; : > "$target" 2>/dev/null || return 1; }
  return 0
}

rotate_log_if_needed() {
  local max="${LOG_MAX_BYTES:-2097152}"
  [[ "$max" =~ ^[0-9]+$ ]] || return 0
  [ "$max" -gt 0 ] || return 0
  [ -n "${LOG:-}" ] && [ -f "$LOG" ] || return 0
  local size
  size=$(stat -c %s "$LOG" 2>/dev/null || echo 0)
  [ "$size" -gt "$max" ] || return 0
  local keep="${LOG_ROTATE_KEEP:-1}"
  # copy-truncate keeps the fd open on the tee process we spawned at startup
  if [ "$keep" -gt 0 ]; then
    cp -f "$LOG" "${LOG}.1" 2>/dev/null || true
  fi
  : > "$LOG" 2>/dev/null || true
  return 0
}

open_lock_file() {
  local requested=$1
  local uid="${EUID:-$(id -u)}"
  local -a candidates=()
  [ -n "$requested" ] && candidates+=( "$requested" )
  if [ "$uid" -ne 0 ]; then
    [ -n "${XDG_RUNTIME_DIR:-}" ] && candidates+=( "${XDG_RUNTIME_DIR%/}/kiosk-monitor.lock" )
    candidates+=( "/tmp/kiosk-monitor-${uid}.lock" )
  fi
  candidates+=( "/tmp/kiosk-monitor-${uid}.lock" )
  local target dir
  for target in "${candidates[@]}"; do
    [ -n "$target" ] || continue
    dir=$(dirname "$target")
    mkdir -p "$dir" 2>/dev/null || continue
    if { exec 200>"$target"; } 2>/dev/null; then
      if [ -n "$requested" ] && [ "$target" != "$requested" ]; then
        printf 'Warning: unable to use lock file %s; switched to %s\n' "$requested" "$target" >&2
      fi
      LOCK_FILE="$target"
      return 0
    fi
  done
  return 1
}

regex_escape() {
  printf '%s' "$1" | sed -e 's/[][(){}.^$+*?|\\]/\\&/g'
}

# Escape a value for safe interpolation inside a JavaScript double-quoted
# string literal — backslash first, then double-quote. Used when we
# render content scripts and waiting pages from heredocs and need to
# splice user-supplied values into "..." JS strings without breaking
# the parse or smuggling code in. If the helper JS ever moves to
# template literals, also escape the backtick here.
js_escape() {
  printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g'
}

clear_directory() {
  local dir=$1
  if [ -d "$dir" ]; then
    find "$dir" -mindepth 1 -exec rm -rf {} + 2>/dev/null || true
  else
    mkdir -p "$dir"
  fi
}

mirror_tree() {
  local src=$1 dst=$2
  [ "$src" = "$dst" ] && return 0
  [ -d "$src" ] || return 0
  mkdir -p "$dst"
  if command -v rsync >/dev/null 2>&1; then
    rsync -a --delete "$src/" "$dst/" 2>/dev/null || true
  else
    clear_directory "$dst"
    cp -a "$src/." "$dst/" 2>/dev/null || true
  fi
}

extract_archive() {
  local archive=$1 dest=$2
  [ -f "$archive" ] || return 1
  need_cmd tar
  clear_directory "$dest"
  if ! tar -xaf "$archive" -C "$dest"; then
    echo "Failed to extract $archive" >&2
    return 1
  fi
  return 0
}

derive_match_pattern() {
  local raw=$1
  local fallback="http://*/*"
  [ -z "$raw" ] && { printf '%s\n' "$fallback"; return; }
  [[ "$raw" == *"://"* ]] || raw="http://$raw"
  local scheme="${raw%%://*}"
  local remainder="${raw#*://}"
  [ "$scheme" = "$raw" ] && { scheme="http"; remainder="$raw"; }
  local netloc="${remainder%%/*}"
  [ -z "$netloc" ] && netloc="*"
  printf '%s://%s/*\n' "$scheme" "$netloc"
}

ensure_minimum_uptime() {
  local min="${MIN_UPTIME_BEFORE_START:-0}"
  [[ "$min" =~ ^[0-9]+$ ]] && [ "$min" -gt 0 ] || return 0
  local elapsed=0
  [ -r /proc/uptime ] && elapsed=$(awk '{printf "%d\n",$1}' /proc/uptime 2>/dev/null || echo 0)
  [ "$elapsed" -ge "$min" ] && return 0
  local wait=$((min - elapsed))
  [ "$wait" -le 0 ] && wait=60
  log "System uptime ${elapsed}s < ${min}s — sleeping ${wait}s before kiosk start."
  sleep "$wait"
}

# ======================================================================
# Default desktop user detection
# ======================================================================
parse_autologin_conf() {
  local conf="/etc/systemd/system/getty@tty1.service.d/autologin.conf"
  [ -f "$conf" ] || return 1
  local line user=""
  while IFS= read -r line; do
    case "$line" in
      *agetty*--autologin*)
        user=$(printf '%s' "$line" | sed -E 's/.*--autologin[[:space:]]+([^[:space:]]+).*/\1/')
        ;;
    esac
  done < "$conf"
  [ -n "$user" ] && { printf '%s\n' "$user"; return 0; }
  return 1
}

parse_lightdm_autologin() {
  local conf="/etc/lightdm/lightdm.conf"
  [ -f "$conf" ] || return 1
  local user
  user=$(awk -F= '/^[[:space:]]*autologin-user[[:space:]]*=/ {gsub(/[[:space:]]/,"",$2); print $2; exit}' "$conf" 2>/dev/null)
  [ -n "$user" ] && [ "$user" != "root" ] && { printf '%s\n' "$user"; return 0; }
  return 1
}

first_desktop_user_from_passwd() {
  local u uid shell home
  while IFS=: read -r u _ uid _ _ home shell; do
    [ "$uid" -ge 1000 ] 2>/dev/null || continue
    [ "$uid" -lt 60000 ] 2>/dev/null || continue
    case "$shell" in */nologin|*/false|"") continue ;; esac
    [ -d "$home" ] || continue
    printf '%s\n' "$u"
    return 0
  done < /etc/passwd
  return 1
}

active_seat0_user_from_loginctl() {
  command -v loginctl >/dev/null 2>&1 || return 1
  local session user seat active
  while read -r session _ user seat _; do
    [ -n "$session" ] && [ -n "$user" ] || continue
    [ "$user" = "root" ] && continue
    active=$(loginctl show-session "$session" -p Active --value 2>/dev/null | tr '[:upper:]' '[:lower:]') || active=""
    if [ "$active" = "yes" ] && { [ -z "$seat" ] || [ "$seat" = "seat0" ]; }; then
      printf '%s\n' "$user"
      return 0
    fi
  done < <(loginctl list-sessions --no-legend 2>/dev/null || true)
  return 1
}

auto_detect_gui_user() {
  if [ -n "${GUI_USER:-}" ] && [ "$GUI_USER" != "root" ]; then
    return 0
  fi
  local candidate=""
  candidate=$(active_seat0_user_from_loginctl 2>/dev/null || true)
  if [ -z "$candidate" ]; then candidate=$(parse_autologin_conf 2>/dev/null || true); fi
  if [ -z "$candidate" ]; then candidate=$(parse_lightdm_autologin 2>/dev/null || true); fi
  if [ -z "$candidate" ] && [ -n "${SUDO_USER:-}" ] && [ "$SUDO_USER" != "root" ]; then
    candidate="$SUDO_USER"
  fi
  if [ -z "$candidate" ] && [ -n "${USER:-}" ] && [ "$USER" != "root" ]; then
    candidate="$USER"
  fi
  if [ -z "$candidate" ]; then candidate=$(first_desktop_user_from_passwd 2>/dev/null || true); fi
  if [ -z "$candidate" ] || [ "$candidate" = "root" ]; then
    echo "Error: could not detect desktop user; set GUI_USER explicitly." >&2
    return 1
  fi
  if ! id -u "$candidate" >/dev/null 2>&1; then
    echo "Error: detected GUI_USER '$candidate' does not exist on system." >&2
    return 1
  fi
  GUI_USER="$candidate"
  export GUI_USER
  return 0
}

# ======================================================================
# Desktop readiness (Wayland/labwc)
# ======================================================================
gui_session_active() {
  command -v loginctl >/dev/null 2>&1 || return 0
  if loginctl show-user "$GUI_USER" -p Sessions --value 2>/dev/null | grep -q '[^[:space:]]'; then
    return 0
  fi
  if loginctl list-sessions --no-legend 2>/dev/null | awk -v user="$GUI_USER" '$3 == user { found=1; exit 0 } END { exit (found?0:1) }'; then
    return 0
  fi
  return 1
}

wait_for_gui_session() {
  local timeout="${GUI_SESSION_WAIT_TIMEOUT:-0}"
  [[ "$timeout" =~ ^[0-9]+$ ]] && [ "$timeout" -gt 0 ] || return 0
  command -v loginctl >/dev/null 2>&1 || return 0
  gui_session_active && return 0
  log "Waiting for GUI login session for $GUI_USER (timeout ${timeout}s)…"
  local waited=0
  while [ "$waited" -lt "$timeout" ]; do
    sleep 1
    waited=$((waited + 1))
    if gui_session_active; then
      log "GUI session detected for $GUI_USER after ${waited}s."
      return 0
    fi
  done
  log "GUI session for $GUI_USER not detected after ${timeout}s; continuing anyway."
  return 0
}

_detect_wayland() {
  # Set WAYLAND_DISPLAY if a live socket + matching compositor exist for $1.
  # Echoes "ok" on success, nothing on failure.
  local uid=$1 rt="/run/user/$1" found="" comp=""
  local -a KNOWN=( labwc labwc-pi wayfire sway hyprland river weston )
  if [ -d "$rt" ]; then
    local sock
    for sock in "$rt"/wayland-*; do
      case "$sock" in *.lock) continue ;; esac
      [ -S "$sock" ] && { found=$(basename "$sock"); break; }
    done
  fi
  if [ -n "$found" ]; then
    local p
    for p in "${KNOWN[@]}"; do
      pgrep -u "$uid" -x "$p" >/dev/null 2>&1 && { comp="$p"; break; }
    done
  fi
  [ -n "$found" ] && [ -n "$comp" ] || return 1
  WAYLAND_DISPLAY="$found"
  export WAYLAND_DISPLAY
  SESSION_TYPE="wayland"
  SESSION_COMPOSITOR="$comp"
  return 0
}

_detect_x11() {
  # Find an active X11 DISPLAY that we can talk to. Sets DISPLAY on success.
  local uid=$1 disp=""
  # Candidate list: $DISPLAY if already set, common :0/:1/:2, plus anything
  # that has an X11 socket in /tmp/.X11-unix/.
  local -a candidates=()
  [ -n "${DISPLAY:-}" ] && candidates+=( "$DISPLAY" )
  local sock
  for sock in /tmp/.X11-unix/X*; do
    [ -S "$sock" ] || continue
    candidates+=( ":${sock#/tmp/.X11-unix/X}" )
  done
  # Try each candidate with xset q (cheap identity-free probe).
  local cand
  command -v xset >/dev/null 2>&1 || return 1
  for cand in "${candidates[@]}"; do
    [ -n "$cand" ] || continue
    if DISPLAY="$cand" XAUTHORITY="/home/$GUI_USER/.Xauthority" \
        sudo -n -u "$GUI_USER" env DISPLAY="$cand" \
        XAUTHORITY="/home/$GUI_USER/.Xauthority" xset q >/dev/null 2>&1; then
      disp="$cand"; break
    fi
  done
  [ -n "$disp" ] || return 1
  DISPLAY="$disp"
  export DISPLAY
  : "${XAUTHORITY:=/home/$GUI_USER/.Xauthority}"
  export XAUTHORITY
  SESSION_TYPE="x11"
  SESSION_COMPOSITOR="$(pgrep -u "$uid" -x Xorg >/dev/null 2>&1 && echo Xorg || echo Xwayland)"
  return 0
}

wait_for_display_ready() {
  # Block until either a Wayland compositor (preferred) or an X11 server
  # is reachable. Sets SESSION_TYPE + WAYLAND_DISPLAY or DISPLAY.
  local uid=${1:-$GUI_UID}
  local timeout="${WAYLAND_READY_TIMEOUT:-0}"
  [[ "$timeout" =~ ^[0-9]+$ ]] && [ "$timeout" -gt 0 ] || timeout=0
  SESSION_TYPE=""
  local waited=0 announced=no
  while true; do
    if _detect_wayland "$uid"; then
      log "Desktop session ready: wayland socket=$WAYLAND_DISPLAY, compositor=$SESSION_COMPOSITOR."
      return 0
    fi
    if _detect_x11 "$uid"; then
      log "Desktop session ready: X11 DISPLAY=$DISPLAY (session=$SESSION_COMPOSITOR)."
      return 0
    fi
    if [ "$timeout" -gt 0 ] && [ "$waited" -ge "$timeout" ]; then
      log "No Wayland or X11 session detected after ${timeout}s."
      log "Check 'loginctl list-sessions' and that a desktop is logged in."
      return 1
    fi
    if [ "$announced" = "no" ]; then
      log "Waiting for a graphical session (timeout ${timeout}s)…"
      announced=yes
    elif [ "$waited" -gt 0 ] && [ $((waited % 60)) -eq 0 ]; then
      log "Still waiting for a graphical session (waited ${waited}s)…"
    fi
    sleep 5
    waited=$((waited + 5))
  done
}

# Backward-compat shim — older code paths still call wait_for_wayland_ready.
wait_for_wayland_ready() {
  wait_for_display_ready "$@"
}

maybe_defer_launch() {
  [ "$DEFERRED_LAUNCH_DONE" = "true" ] && return
  local delay="${SESSION_READY_DELAY:-0}"
  if [[ "$delay" =~ ^[0-9]+$ ]] && [ "$delay" -gt 0 ]; then
    log "Delaying instance launch for ${delay}s (session warm-up)."
    sleep "$delay"
  fi
  if [ -n "${SESSION_READY_CMD:-}" ]; then
    log "Waiting for SESSION_READY_CMD to succeed…"
    local waited=0 timeout="${SESSION_READY_TIMEOUT:-0}"
    while true; do
      if eval "$SESSION_READY_CMD"; then break; fi
      sleep 1; waited=$((waited + 1))
      if [[ "$timeout" =~ ^[0-9]+$ ]] && [ "$timeout" -gt 0 ] && [ "$waited" -ge "$timeout" ]; then
        log "SESSION_READY_CMD timed out after ${waited}s; continuing."
        break
      fi
    done
  fi
  DEFERRED_LAUNCH_DONE=true
}

# ======================================================================
# Output discovery (wlr-randr)
# ======================================================================
as_gui() {
  if [ "${EUID:-$(id -u)}" -eq "${GUI_UID:-999999}" ] 2>/dev/null; then
    "$@"
  else
    sudo -n -u "$GUI_USER" \
      env XDG_RUNTIME_DIR="/run/user/$GUI_UID" \
          WAYLAND_DISPLAY="${WAYLAND_DISPLAY:-}" \
          DISPLAY="${DISPLAY:-}" \
          XAUTHORITY="${XAUTHORITY:-/home/$GUI_USER/.Xauthority}" \
          "$@"
  fi
}

_refresh_outputs_x11() {
  command -v xrandr >/dev/null 2>&1 || return 1
  # Build into locals so a transient xrandr failure can't blank the global
  # output list (see the note in refresh_outputs); commit only on success.
  local -a _names=()
  local -A _geom=()
  local line rest
  while IFS= read -r line; do
    # lines like:  "HDMI-1 connected primary 1920x1080+0+0 ..."
    #        or:  "HDMI-2 connected 1280x720+1920+0 ..."
    [[ "$line" == *" connected "* ]] || continue
    local name geom
    name="${line%% *}"
    geom=$(printf '%s' "$line" | grep -oE '[0-9]+x[0-9]+\+[0-9-]+\+[0-9-]+' | head -1)
    [ -n "$geom" ] || continue
    local w h x y
    w="${geom%%x*}"; rest="${geom#*x}"
    h="${rest%%+*}"; rest="${rest#*+}"
    x="${rest%%+*}"
    y="${rest#*+}"
    _names+=( "$name" )
    _geom["$name"]="$x $y $w $h"
  done < <(as_gui xrandr --query 2>/dev/null)
  [ "${#_names[@]}" -gt 0 ] || return 1
  if [ "${#_names[@]}" -gt 1 ]; then
    mapfile -t _names < <(printf '%s\n' "${_names[@]}" | LC_ALL=C sort)
  fi
  OUTPUTS_NAMES=( "${_names[@]}" )
  OUTPUT_GEOMETRY=()
  local n
  for n in "${_names[@]}"; do
    OUTPUT_GEOMETRY["$n"]="${_geom[$n]}"
  done
  return 0
}

refresh_outputs() {
  if [ "${SESSION_TYPE:-}" = "x11" ]; then
    _refresh_outputs_x11
    return $?
  fi
  # IMPORTANT: do NOT clear OUTPUTS_NAMES/OUTPUT_GEOMETRY up front. A transient
  # wlr-randr or python3 failure must not masquerade as "all outputs gone" —
  # that false-negative used to kill a running instance and blank the feed to
  # the desktop until a later poll happened to succeed. We build into locals
  # and only commit to the globals once we have a trustworthy, non-empty
  # reading; on any failure path we return non-zero leaving the last-known-good
  # output list intact.
  command -v wlr-randr >/dev/null 2>&1 || return 1
  local json
  json=$(as_gui wlr-randr --json 2>/dev/null) || return 1
  [ -n "$json" ] || return 1
  local parsed
  parsed=$(printf '%s' "$json" | python3 -c '
import json, sys
try:
    data = json.load(sys.stdin)
except Exception:
    sys.exit(0)
for o in data:
    if not o.get("enabled"):
        continue
    name = o.get("name", "")
    pos = o.get("position", {}) or {}
    x = int(pos.get("x", 0)); y = int(pos.get("y", 0))
    w = h = 0
    for m in o.get("modes", []):
        if m.get("current"):
            w = int(m.get("width", 0)); h = int(m.get("height", 0))
            break
    if not w or not h:
        for m in o.get("modes", []):
            if m.get("preferred"):
                w = int(m.get("width", 0)); h = int(m.get("height", 0))
                break
    scale = float(o.get("scale", 1.0) or 1.0)
    if scale and scale != 1.0:
        w = int(round(w / scale)); h = int(round(h / scale))
    print(f"{name}\t{x}\t{y}\t{w}\t{h}")
' 2>/dev/null)
  [ -z "$parsed" ] && return 1
  local -a _names=()
  local -A _geom=()
  local name x y w h
  while IFS=$'\t' read -r name x y w h; do
    [ -n "$name" ] || continue
    _names+=( "$name" )
    _geom["$name"]="$x $y $w $h"
  done <<< "$parsed"
  # Empty parse = untrustworthy reading; keep the previous good list.
  [ "${#_names[@]}" -gt 0 ] || return 1
  # Sort alphabetically so HDMI-A-1 precedes HDMI-A-2 regardless of the
  # order wlr-randr happened to enumerate them in. This keeps the auto-pick
  # deterministic and the primary display first.
  if [ "${#_names[@]}" -gt 1 ]; then
    mapfile -t _names < <(printf '%s\n' "${_names[@]}" | LC_ALL=C sort)
  fi
  # Commit the trustworthy reading atomically.
  OUTPUTS_NAMES=( "${_names[@]}" )
  OUTPUT_GEOMETRY=()
  for name in "${_names[@]}"; do
    OUTPUT_GEOMETRY["$name"]="${_geom[$name]}"
  done
  return 0
}

pick_output_for_instance() {
  local id=$1
  local requested="${INSTANCE_OUTPUT[$id]:-}"
  if [ -n "$requested" ] && [ -n "${OUTPUT_GEOMETRY[$requested]:-}" ]; then
    printf '%s\n' "$requested"
    return 0
  fi
  if [ -n "$requested" ]; then
    # stdout is captured by callers — route the notice to stderr.
    log_instance "$id" "requested output '$requested' not connected; leaving slot unfilled" >&2
    # Preserve the user's explicit choice so the main loop can pause until
    # the cable is plugged in again, instead of silently falling back.
    printf '%s\n' "$requested"
    return 1
  fi
  # No explicit request: pick the Nth available output by id order.
  local idx=0 name
  for name in "${OUTPUTS_NAMES[@]}"; do
    idx=$((idx + 1))
    if [ "$idx" = "$id" ]; then
      printf '%s\n' "$name"
      return 0
    fi
  done
  # Only one output — give both instances the same one (with a warning via
  # validate_runtime_config at startup; hotplug loop handles unavailability).
  if [ "${#OUTPUTS_NAMES[@]}" -gt 0 ]; then
    printf '%s\n' "${OUTPUTS_NAMES[0]}"
    return 0
  fi
  return 1
}

resolve_output_geometry() {
  local id=$1
  local name
  name=$(pick_output_for_instance "$id" 2>/dev/null || true)
  if [ -z "$name" ]; then
    # Unknown; default to 0,0 1920x1080
    printf 'HDMI-A-1\t0\t0\t1920\t1080\n'
    return 1
  fi
  INSTANCE_OUTPUT[$id]="$name"
  local geo="${OUTPUT_GEOMETRY[$name]:-}"
  if [ -z "$geo" ]; then
    printf '%s\t0\t0\t1920\t1080\n' "$name"
    return 1
  fi
  # geo is a single space-separated "X Y W H" string written by
  # _refresh_outputs_x11 / refresh_outputs — intentional word-split.
  # shellcheck disable=SC2086
  set -- $geo
  printf '%s\t%s\t%s\t%s\t%s\n' "$name" "$1" "$2" "$3" "$4"
  return 0
}

# ======================================================================
# Chromium: profile + extension + launch
# ======================================================================
# Read --enable-features / --disable-features values from the system
# Chromium wrapper's conf files AND from the wrapper script itself.
# Chromium's command-line parser uses last-wins semantics for repeated
# switches (CommandLine::GetSwitchValueASCII returns only the final value),
# so if we appended a bare --enable-features=OverlayScrollbar,UseOzonePlatform
# of our own it would silently strip whatever the distro chromium wrapper
# put on the line first — most importantly VaapiVideoDecoder and friends
# that turn on iGPU H.264 decode. With those gone Birdseye/H.264 falls back
# to software decode and pegs dual-core boxes within minutes, freezing the
# renderer. So: detect what the wrapper passes, dedup-merge with our
# additions, emit one combined switch each.
#
# Files vary by distro:
#   - Debian/RPi:   /etc/chromium.d/* (Debian's own file is "default-flags",
#                   no extension — DO NOT restrict to *.conf)
#   - Ubuntu/Mint:  the wrapper at /usr/bin/chromium itself often has the
#                   --enable-features=Vaapi… string baked in; the user's
#                   .config/chromium-flags.conf may add more.
#   - Raspberry Pi: /etc/chromium-browser/default historically; some
#                   forks use /etc/chromium/customizations/* or similar.
chromium_distro_features() {
  local kind=$1                          # "enable" or "disable"
  local switch="--${kind}-features="
  local user_home=""
  if [ -n "${GUI_USER:-}" ]; then
    user_home=$(getent passwd "$GUI_USER" 2>/dev/null | cut -d: -f6 || true)
  fi
  # Plain conf files / fragments. No *.conf restriction — Debian's actual
  # filename is /etc/chromium.d/default-flags with no extension. Pull in
  # everything readable; they're shell snippets that set CHROMIUM_FLAGS.
  local -a files=(
    /etc/chromium.d/*
    /etc/chromium/customizations/*
    /etc/chromium-browser/default
    /etc/chromium-browser/customizations/*
    /etc/default/chromium
    /etc/default/chromium-browser
    /etc/default/google-chrome
  )
  [ -n "$user_home" ] && files+=(
    "$user_home/.config/chromium-flags.conf"
    "$user_home/.config/chrome-flags.conf"
    "$user_home/.config/google-chrome-flags.conf"
  )
  # Also grep the wrapper script itself — Linux Mint's /usr/bin/chromium
  # bakes the VAAPI flags directly into its source, no /etc snippet
  # involved. file -b would work but is overkill; just grep paths that
  # exist and are text-ish.
  local wrapper
  wrapper=$(chromium_binary)
  [ -n "$wrapper" ] && [ -r "$wrapper" ] && files+=( "$wrapper" )
  local combined="" path features
  for path in "${files[@]}"; do
    [ -e "$path" ] || continue          # glob may produce literal pattern
    [ -d "$path" ] && continue          # skip dirs that fell out of /*
    [ -r "$path" ] || continue
    while IFS= read -r features; do
      [ -n "$features" ] || continue
      combined+="${combined:+,}$features"
    done < <(
      grep -hoE -- "${switch}[\"']?[A-Za-z0-9_,/\\-]+" "$path" 2>/dev/null \
        | sed -e "s|^${switch}||" -e "s|^[\"']||" -e "s|[\"']\$||"
    )
  done
  printf '%s\n' "$combined"
}

# Merge requested feature names with the distro's --(en|dis)able-features
# values, dedup, and emit one comma-joined string. Caller passes one
# feature per arg. Detection is best-effort, so callers should still
# pass the features they critically need (e.g. VaapiVideoDecoder) as
# explicit arguments — that way hardware decode stays on even when the
# distro stashes its flags somewhere we don't grep.
merge_chromium_features() {
  local kind=$1; shift
  local distro user_added joined
  distro=$(chromium_distro_features "$kind")
  user_added="$*"
  # Split on commas + whitespace, dedup, re-join with commas.
  # The previous tr-based version had unequal source/destination char-class
  # lengths (',[:space:]' → '\n\n'), which is implementation-defined: GNU/
  # BSD tr pads the destination with the last char so all chars map to \n,
  # but BusyBox tr leaves unmapped chars unchanged — which would leave
  # spaces inside feature names on Alpine and similar minimal distros and
  # break the dedup. awk -v RS handles the split unambiguously across all
  # tr variants.
  joined=$(printf '%s,%s\n' "$distro" "$user_added" \
    | awk -v RS='[,[:space:]]+' 'NF && !seen[$0]++' \
    | paste -sd ',' -)
  printf '%s\n' "$joined"
}

chromium_binary() {
  if [ -n "$CHROMIUM_BIN" ] && [ -x "$CHROMIUM_BIN" ]; then
    printf '%s\n' "$CHROMIUM_BIN"; return 0
  fi
  local cand
  for cand in /usr/bin/chromium /usr/bin/chromium-browser; do
    [ -x "$cand" ] && { printf '%s\n' "$cand"; return 0; }
  done
  command -v chromium >/dev/null 2>&1 && { command -v chromium; return 0; }
  command -v chromium-browser >/dev/null 2>&1 && { command -v chromium-browser; return 0; }
  echo /usr/bin/chromium
}

vlc_binary() {
  if [ -n "$VLC_BIN" ] && [ -x "$VLC_BIN" ]; then
    printf '%s\n' "$VLC_BIN"; return 0
  fi
  local cand
  for cand in /usr/bin/vlc /usr/bin/cvlc; do
    [ -x "$cand" ] && { printf '%s\n' "$cand"; return 0; }
  done
  echo /usr/bin/vlc
}

trim_chromium_cache() {
  local base=$1
  rm -rf \
    "$base/Cache" \
    "$base/Code Cache" \
    "$base/GPUCache" \
    "$base/GrShaderCache" \
    "$base/ShaderCache" \
    "$base/DawnCache" \
    "$base/Application Cache" 2>/dev/null || true
}

patch_chromium_prefs() {
  local id=$1
  local profile_root=${INSTANCE_PROFILE_DIR[$id]}
  local profile_dir="$profile_root/Default"
  local url="${INSTANCE_URL[$id]}"
  mkdir -p "$profile_dir"
  local pref="$profile_dir/Preferences"
  local local_state="$profile_root/Local State"
  [ -f "$pref" ] || printf '{}\n' > "$pref"
  PREF_PATH="$pref" STATE_PATH="$local_state" TARGET_URL="$url" python3 <<'PYTHON'
import json, os
def load_json(p):
    try:
        with open(p, 'r', encoding='utf-8') as fh:
            return json.load(fh)
    except (FileNotFoundError, json.JSONDecodeError):
        return {}

pref_path = os.environ['PREF_PATH']
state_path = os.environ['STATE_PATH']
target_url = os.environ.get('TARGET_URL', '')

prefs = load_json(pref_path)
profile = prefs.setdefault('profile', {})
profile['exit_type'] = 'Normal'
profile['exited_cleanly'] = True
session = prefs.setdefault('session', {})
session['restore_on_startup'] = 0
session['startup_urls'] = []
session['urls_to_restore_on_startup'] = []
session['recently_closed_tabs'] = []
browser = prefs.setdefault('browser', {})
browser['last_opened_urls'] = [target_url] if target_url else []
browser['show_home_button'] = False
browser['check_default_browser'] = False
dist = prefs.setdefault('distribution', {})
dist['show_welcome_page'] = False
dist['skip_first_run_ui'] = True
with open(pref_path, 'w', encoding='utf-8') as fh:
    json.dump(prefs, fh, indent=2, sort_keys=True)

state = load_json(state_path)
sp = state.setdefault('profile', {})
sp['exit_type'] = 'Normal'
sp.setdefault('last_used', 'Default')
with open(state_path, 'w', encoding='utf-8') as fh:
    json.dump(state, fh, indent=2, sort_keys=True)
PYTHON

  find "$profile_dir" -maxdepth 1 -type f \
    \( -name 'Current *' -o -name 'Last *' -o -name 'Singleton*' -o -name 'Tabs_*' \) \
    -delete 2>/dev/null || true
  rm -rf "$profile_dir/Sessions" "$profile_dir/Session Storage" 2>/dev/null || true
  rm -f "$profile_dir"/Singleton* "$profile_root"/Singleton* 2>/dev/null || true
  trim_chromium_cache "$profile_root"
  if [ "${EUID:-$(id -u)}" -eq 0 ]; then
    chown -R "$GUI_USER":"$GUI_USER" "$profile_root" 2>/dev/null || true
  fi
}

ensure_frigate_extension() {
  local id=$1
  local autofill="$FRIGATE_BIRDSEYE_AUTO_FILL"
  local dark="$FRIGATE_DARK_MODE" theme="$FRIGATE_THEME"
  local jsmpeg="${CHROME_VIA_JSMPEG:-false}"
  # Skip entirely when nothing is customised
  [ "$autofill" = "true" ] || [ -n "$dark" ] || [ -n "$theme" ] || [ "$jsmpeg" = "true" ] || return 1
  local profile_root=${INSTANCE_PROFILE_DIR[$id]}
  local url="${INSTANCE_URL[$id]}"
  local -a candidates=()
  [ -n "$FRIGATE_BIRDSEYE_EXTENSION_DIR" ] && candidates+=( "${FRIGATE_BIRDSEYE_EXTENSION_DIR%/}/$id" )
  candidates+=( "${profile_root%/}/frigate-helper" "/usr/local/share/kiosk-monitor/frigate-helper-$id" )
  local dir="" candidate
  for candidate in "${candidates[@]}"; do
    [ -n "$candidate" ] || continue
    if mkdir -p "$candidate" 2>/dev/null; then dir="$candidate"; break; fi
  done
  [ -n "$dir" ] || return 1
  local match_pattern="$FRIGATE_BIRDSEYE_MATCH_PATTERN"
  [ -z "$match_pattern" ] && match_pattern=$(derive_match_pattern "$url")

  # --- Compute initial CSS fallback dimensions from wlr-randr -----------
  local bw="${FRIGATE_BIRDSEYE_WIDTH:-}" bh="${FRIGATE_BIRDSEYE_HEIGHT:-}"
  local margin="${FRIGATE_BIRDSEYE_MARGIN:-80}"
  [[ "$margin" =~ ^[0-9]+$ ]] || margin=80
  if [ -z "$bw" ] || [ -z "$bh" ]; then
    local out_name="${INSTANCE_OUTPUT[$id]:-}"
    local geo="${OUTPUT_GEOMETRY[$out_name]:-}"
    local ow=1920 oh=1080
    if [ -n "$geo" ]; then
      # shellcheck disable=SC2086
      set -- $geo   # geo = "X Y W H"
      ow="${3:-1920}"
      oh="${4:-1080}"
    fi
    [ -z "$bw" ] && bw=$(( ow > margin ? ow - margin : ow ))
    [ -z "$bh" ] && bh=$(( oh > margin ? oh - margin : oh ))
  fi
  [[ "$bw" =~ ^[0-9]+$ ]] || bw=1800
  [[ "$bh" =~ ^[0-9]+$ ]] || bh=1000
  [ "$bw" -lt 320 ] && bw=320
  [ "$bh" -lt 240 ] && bh=240
  # Ship to stderr — stdout of this function is captured by the caller.
  log_instance "$id" "Birdseye fallback grid ${bw}x${bh} (output=${INSTANCE_OUTPUT[$id]:-?}, JS refines at runtime)" >&2

  # --- CSS: first-paint fallback so there's no flash before JS runs ----
  if [ "$autofill" = "true" ]; then
    cat > "$dir/fullscreen.css" <<CSS
/* Initial dimensions — frigate-helper.js recomputes these from the actual
   window size once the document loads, so this only matters for first paint. */
#pageRoot > div > div > div > div.react-grid-layout.grid-layout {
  height: ${bh}px !important;
  width: ${bw}px !important;
  max-width: ${bw}px !important;
  margin: 0 auto;
}
#pageRoot > div > div > div > div.react-grid-layout.grid-layout > div {
  display: flex;
  flex-direction: column;
  width: 100% !important;
  max-width: ${bw}px !important;
}
#pageRoot > div > div > div > div.react-grid-layout.grid-layout > div > div > div.size-full > div > div > div > canvas {
  height: ${bh}px !important;
  width: ${bw}px !important;
}
CSS
  else
    rm -f "$dir/fullscreen.css"
  fi

  # --- JS: theme + dark mode + runtime birdseye sizing -----------------
  local has_helper_js=0
  if [ -n "$dark" ] || [ -n "$theme" ] || [ "$autofill" = "true" ]; then
    has_helper_js=1
    local esc_dark esc_theme esc_tkey esc_ckey
    esc_dark=$(js_escape "$dark")
    esc_theme=$(js_escape "$theme")
    esc_tkey=$(js_escape "$FRIGATE_THEME_STORAGE_KEY")
    esc_ckey=$(js_escape "$FRIGATE_COLOR_STORAGE_KEY")
    local js_autofill="false"
    [ "$autofill" = "true" ] && js_autofill="true"
    cat > "$dir/frigate-helper.js" <<JS
(function() {
  var DARK      = "$esc_dark";
  var THEME     = "$esc_theme";
  var TKEY      = "$esc_tkey";
  var CKEY      = "$esc_ckey";
  var AUTOFILL  = $js_autofill;
  var MARGIN    = $margin;
  var GRID_SEL  = "#pageRoot > div > div > div > div.react-grid-layout.grid-layout";

  // Theme storage keys — write the canonical one plus well-known aliases
  // so the Frigate UI picks it up across versions.
  var THEME_ALIASES = [TKEY, "vite-ui-theme", "ui-theme", "theme"];
  var COLOR_ALIASES = [CKEY, "vite-ui-color", "color-scheme", "frigate-color-scheme"];
  function setAll(keys, value) {
    if (!value) return;
    for (var i = 0; i < keys.length; i++) {
      try { localStorage.setItem(keys[i], value); } catch (e) {}
    }
  }
  function applyHtmlClass() {
    var h = document.documentElement;
    if (!h) return;
    if (DARK === "dark")  { h.classList.add("dark");  h.classList.remove("light"); }
    if (DARK === "light") { h.classList.add("light"); h.classList.remove("dark"); }
    if (THEME) {
      var classes = (h.className || "").split(/\s+/).filter(function (c) {
        return c && c.indexOf("theme-") !== 0;
      });
      classes.push("theme-" + THEME);
      h.className = classes.join(" ");
      h.setAttribute("data-theme", THEME);
    }
  }
  function pxImportant(el, prop, px) {
    if (!el || !el.style) return;
    el.style.setProperty(prop, px + "px", "important");
  }
  function resizeBirdseye() {
    if (!AUTOFILL) return;
    var grid = document.querySelector(GRID_SEL);
    if (!grid) return;
    var w = Math.max(320, (window.innerWidth  || document.documentElement.clientWidth  || 1920) - MARGIN);
    var h = Math.max(240, (window.innerHeight || document.documentElement.clientHeight || 1080) - MARGIN);
    pxImportant(grid, "width", w);
    pxImportant(grid, "height", h);
    pxImportant(grid, "max-width", w);
    grid.style.margin = "0 auto";
    var child = grid.firstElementChild;
    if (child) {
      child.style.display = "flex";
      child.style.flexDirection = "column";
      pxImportant(child, "max-width", w);
      child.style.setProperty("width", "100%", "important");
    }
    var canvas = grid.querySelector("canvas");
    if (canvas) {
      pxImportant(canvas, "width",  w);
      pxImportant(canvas, "height", h);
    }
  }
  function applyAll() {
    applyHtmlClass();
    resizeBirdseye();
  }
  setAll(THEME_ALIASES, THEME);
  setAll(COLOR_ALIASES, DARK);
  applyAll();
  document.addEventListener("DOMContentLoaded", applyAll);
  window.addEventListener("resize", resizeBirdseye);
  // Poll while React mounts / remounts the grid; run for ~20s total
  var tries = 0;
  var iv = setInterval(function () {
    applyAll();
    if (++tries > 80) clearInterval(iv);
  }, 250);
})();
JS
  else
    rm -f "$dir/frigate-helper.js" "$dir/frigate-theme.js"
  fi
  # clean up the old file name from previous versions
  [ "$has_helper_js" = "1" ] && rm -f "$dir/frigate-theme.js"

  # --- JS: force-jsmpeg shim (v6.11 CHROME_VIA_JSMPEG path) -------------
  # Frigate 0.17.1's LiveBirdseyeView.tsx picks the player as:
  #     if (!config || !config.birdseye.restream) return "jsmpeg";
  #     if (isSafari || !("MediaSource" in window || ...)) return "webrtc";
  #     return "mse";
  # The ONLY path to JSMpeg is via the first branch — restream:false in
  # the React app's view of /api/config. v6.11's first attempt deleted
  # window.MediaSource to force the second branch, but that lands on
  # WebRTC instead of JSMpeg (WebRTC has its own ICE/STUN/TURN setup
  # requirements that often break on internal-only networks).
  #
  # This script intercepts the fetch() and XMLHttpRequest responses for
  # /api/config and rewrites birdseye.restream → false before Frigate's
  # React app reads them. The actual server config is untouched — VLC's
  # rtsp://host/birdseye, HomeKit, etc. keep working — only the
  # browser-side player-selection input changes. Empirically verified
  # against Frigate 0.17.1-416a9b7: this drops a single 1920x1080
  # <canvas> (JSMpeg) instead of <video> (MSE/WebRTC).
  #
  # Caveat: every /api/config call sees the patched value, so any other
  # part of the WebUI that branches on restream sees restream:false too.
  # For wall-display kiosks (no user interaction) this is invisible.
  local has_mse_shim=0
  if [ "$jsmpeg" = "true" ]; then
    has_mse_shim=1
    cat > "$dir/force-jsmpeg.js" <<'JS'
// Run at document_start in MAIN world. Intercepts /api/config responses
// so Frigate's WebUI sees birdseye.restream=false and picks JSMpeg.
// Server-side restream config is untouched — RTSP stays available.
(function () {
  'use strict';
  var NEEDLE = '/api/config';
  function shouldRewrite(url) {
    return typeof url === 'string'
      && url.indexOf(NEEDLE) !== -1
      && url.indexOf('/api/config/save') === -1
      && url.indexOf('/api/config/raw')  === -1;
  }
  function patchBody(body) {
    try {
      var cfg = JSON.parse(body);
      if (cfg && cfg.birdseye) cfg.birdseye.restream = false;
      return JSON.stringify(cfg);
    } catch (e) { return body; }
  }
  // fetch — primary path used by Frigate's React app
  var origFetch = window.fetch;
  if (typeof origFetch === 'function') {
    window.fetch = function (input, init) {
      var url = (typeof input === 'string') ? input : (input && input.url) || '';
      var p = origFetch.apply(this, arguments);
      if (!shouldRewrite(url)) return p;
      return p.then(function (res) {
        return res.clone().text().then(function (body) {
          return new Response(patchBody(body), {
            status: res.status,
            statusText: res.statusText,
            headers: res.headers
          });
        });
      });
    };
  }
  // XHR — defensive fallback for any legacy path or future change.
  var OrigXHR = window.XMLHttpRequest;
  if (typeof OrigXHR === 'function') {
    function PatchedXHR() {
      var x = new OrigXHR();
      var seenUrl = '';
      var origOpen = x.open;
      x.open = function (m, u) { seenUrl = u; return origOpen.apply(x, arguments); };
      try {
        Object.defineProperty(x, 'responseText', {
          get: function () {
            var d = Object.getOwnPropertyDescriptor(OrigXHR.prototype, 'responseText');
            var orig = d && d.get ? d.get.call(x) : '';
            return shouldRewrite(seenUrl) ? patchBody(orig) : orig;
          }
        });
        Object.defineProperty(x, 'response', {
          get: function () {
            var d = Object.getOwnPropertyDescriptor(OrigXHR.prototype, 'response');
            var orig = d && d.get ? d.get.call(x) : '';
            if (!shouldRewrite(seenUrl) || typeof orig !== 'string') return orig;
            return patchBody(orig);
          }
        });
      } catch (e) { /* property locked — fall through, fetch covers it */ }
      return x;
    }
    PatchedXHR.prototype = OrigXHR.prototype;
    window.XMLHttpRequest = PatchedXHR;
  }
})();
JS
    # Clean up previous v6.11-pre filename if upgrading from an in-flight
    # build.
    rm -f "$dir/mse-disable.js"
  else
    rm -f "$dir/force-jsmpeg.js" "$dir/mse-disable.js"
  fi

  # --- manifest ---
  # Build the content_scripts array conditionally. Up to two entries:
  #   1. Isolated-world helper (CSS for autofill + JS for theme/dark/
  #      autofill-sizing). Emitted when any of those knobs are active.
  #      Lives in the default isolated world so it can touch localStorage
  #      via the page origin without contending with the page's own JS.
  #   2. MAIN-world MSE-disable shim. Emitted when CHROME_VIA_JSMPEG=true.
  #      Must run in MAIN world so its `delete window.MediaSource` is
  #      visible to the page's `"MediaSource" in window` feature check
  #      (Frigate's player-selection useMemo).
  # If only one entry applies, the second isn't emitted — keeps the
  # manifest schema-valid (empty entries are invalid). Build entries as
  # strings in a bash array, then join with `,\n` to get proper JSON.
  local -a entries=()
  if [ "$autofill" = "true" ] || [ "$has_helper_js" = "1" ]; then
    local entry="    {"$'\n'"      \"matches\": [\"$match_pattern\"],"$'\n'
    [ "$autofill" = "true" ]   && entry+="      \"css\": [\"fullscreen.css\"],"$'\n'
    [ "$has_helper_js" = "1" ] && entry+="      \"js\": [\"frigate-helper.js\"],"$'\n'
    entry+="      \"run_at\": \"document_start\""$'\n'"    }"
    entries+=( "$entry" )
  fi
  if [ "$has_mse_shim" = "1" ]; then
    local entry="    {"$'\n'"      \"matches\": [\"$match_pattern\"],"$'\n'
    entry+="      \"js\": [\"force-jsmpeg.js\"],"$'\n'
    entry+="      \"run_at\": \"document_start\","$'\n'
    entry+="      \"world\": \"MAIN\""$'\n'"    }"
    entries+=( "$entry" )
  fi
  local entries_joined
  # Join with ",\n" between entries. printf '%s,\n' "${entries[@]}" gives
  # trailing comma + newline; $() strips the trailing newline; strip the
  # remaining comma to get valid JSON.
  entries_joined=$(printf '%s,\n' "${entries[@]}")
  entries_joined=${entries_joined%,}
  cat > "$dir/manifest.json" <<MANIFEST
{
  "name": "Kiosk-Monitor Frigate Helper",
  "version": "1.0",
  "manifest_version": 3,
  "description": "Inject Frigate kiosk tweaks: birdseye auto-fill, dark-mode, theme, and MSE-bypass for the Birdseye chunk-demuxer freeze.",
  "content_scripts": [
$entries_joined
  ]
}
MANIFEST

  chmod 0755 "$dir"
  find "$dir" -maxdepth 1 -type f -exec chmod 0644 {} +
  if [ "${EUID:-$(id -u)}" -eq 0 ]; then
    chown -R "$GUI_USER":"$GUI_USER" "$dir" 2>/dev/null || true
  fi
  printf '%s\n' "$dir"
}

# ======================================================================
# Process management helpers
# ======================================================================
cleanup_stray_processes() {
  local id=$1 keep_pid=${2:-}
  local pattern="${INSTANCE_MATCH[$id]:-}"
  [ -n "$pattern" ] || return 0
  local tries=0 pid terminated
  while [ $tries -lt 3 ]; do
    terminated=0
    mapfile -t pids < <(pgrep -u "$GUI_USER" -f -- "$pattern" 2>/dev/null || true)
    for pid in "${pids[@]}"; do
      [ -n "$pid" ] || continue
      [ -n "$keep_pid" ] && [ "$pid" = "$keep_pid" ] && continue
      if kill -0 "$pid" 2>/dev/null; then
        debug_instance "$id" "pruning stray PID $pid (pattern=$pattern)"
        kill "$pid" 2>/dev/null || true
        terminated=1
      fi
    done
    [ $terminated -eq 0 ] && break
    sleep 1
    tries=$((tries + 1))
  done
  # final escalation
  mapfile -t pids < <(pgrep -u "$GUI_USER" -f -- "$pattern" 2>/dev/null || true)
  for pid in "${pids[@]}"; do
    [ -n "$pid" ] || continue
    [ -n "$keep_pid" ] && [ "$pid" = "$keep_pid" ] && continue
    kill -9 "$pid" 2>/dev/null || true
  done
}

process_alive() {
  local pid=$1
  [ -n "$pid" ] || return 1
  kill -0 "$pid" 2>/dev/null
}

write_waiting_page() {
  # Render a local HTML file that shows "Waiting for URL" and has inline JS
  # that polls the target URL and auto-navigates to it once it responds.
  # Echoes the file:// URL of the generated page.
  local id=$1
  local url="${INSTANCE_URL[$id]}"
  local path="/tmp/kiosk-monitor-waiting-${id}.html"
  local esc_js esc_html
  esc_js=$(js_escape "$url")
  esc_html=$(printf '%s' "$url" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g')
  cat > "$path" <<HTML
<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="utf-8">
  <title>kiosk-monitor — waiting for target</title>
  <style>
    html, body { height: 100%; margin: 0; }
    body { background: #0b0f19; color: #e4e8f1;
           font-family: system-ui, -apple-system, Segoe UI, Roboto, sans-serif;
           display: flex; justify-content: center; align-items: center;
           text-align: center; }
    .card { max-width: 80%; padding: 2rem 2.5rem; }
    h1 { font-size: clamp(1.5rem, 3vw, 3rem); margin: 0 0 0.75rem; font-weight: 600; }
    .muted { opacity: 0.7; font-size: 1.1rem; }
    .url { color: #7dd3fc; word-break: break-all; font-family: ui-monospace, SFMono-Regular, Menlo, Consolas, monospace;
           display: inline-block; padding: 0.5rem 1rem; background: #111827;
           border-radius: 6px; margin-top: 0.5rem; }
    .spinner { width: 52px; height: 52px; margin: 2rem auto 1rem;
               border: 5px solid #1f2937; border-top-color: #7dd3fc;
               border-radius: 50%; animation: spin 1s linear infinite; }
    .status { color: #fbbf24; margin-top: 1rem; font-size: 0.95rem; }
    @keyframes spin { to { transform: rotate(360deg); } }
  </style>
</head>
<body>
  <main class="card">
    <h1>Waiting for target</h1>
    <div class="muted">kiosk-monitor will load it here as soon as it responds.</div>
    <div class="url">${esc_html}</div>
    <div class="spinner"></div>
    <div class="status">Attempt <span id="attempts">0</span> — retrying every <span id="delay">3</span>s</div>
  </main>
  <script>
    (function () {
      const TARGET = "${esc_js}";
      const RETRY_MS = 3000;
      let attempts = 0;
      const attemptsEl = document.getElementById('attempts');
      async function tick() {
        attempts += 1;
        if (attemptsEl) attemptsEl.textContent = attempts;
        try {
          // no-cors: resolves for any server response, rejects only on
          // actual network failure. Perfect signal for "is the target up?".
          await fetch(TARGET, { mode: 'no-cors', cache: 'no-store' });
          window.location.replace(TARGET);
        } catch (e) {
          setTimeout(tick, RETRY_MS);
        }
      }
      tick();
    })();
  </script>
</body>
</html>
HTML
  chmod 0644 "$path"
  if [ "${EUID:-$(id -u)}" -eq 0 ]; then
    chown "$GUI_USER":"$GUI_USER" "$path" 2>/dev/null || true
  fi
  printf 'file://%s\n' "$path"
}

# ======================================================================
# Per-instance launch / stop
# ======================================================================
# build_chrome_flags: populate a caller-supplied bash array (passed by
# nameref, requires bash 4.3+) with the Chromium command-line flags for
# an instance, including the merged --enable-features / --disable-features
# switches and the kiosk-mode triplet. Does NOT include the trailing URL
# — the caller appends that after deciding between real URL and waiting
# page. Reads INSTANCE_CLASS, SESSION_TYPE, DEVTOOLS_*.
#
# Args: id, nameref-to-output-array, profile_root, x, y, w, h
build_chrome_flags() {
  local id=$1
  local -n _flags_dst=$2
  local profile_root=$3 x=$4 y=$5 w=$6 h=$7

  # Merge our feature toggles with whatever the distro chromium wrapper
  # already sets (in /etc/chromium.d/*, /etc/chromium-browser/default,
  # ~/.config/chromium-flags.conf, or hardcoded inside the wrapper
  # script itself). A bare --enable-features=…/--disable-features=… on
  # the cmdline is last-wins, so passing our own without merging would
  # silently disable hardware video decode — Birdseye then falls back to
  # software H.264 and the renderer freezes within minutes on modest CPUs.
  #
  # We also pass the canonical VAAPI feature names ourselves, regardless
  # of what's detected: detection is best-effort across distros, but
  # Chromium's behaviour is consistent — these features are no-ops on
  # systems without the relevant iGPU/driver, and they keep hardware
  # decode on where it exists. Same logic for GlobalVaapiLock on the
  # disable side — it's the lock-around-decode mutex that the distro
  # wrappers turn off to enable parallel decode threads.
  local merged_disable merged_enable
  local -a feature_disable=(
    TranslateUI ChromeWhatsNewUI
    IntensiveWakeUpThrottling BackForwardCache
    CalculateNativeWinOcclusion
    GlobalVaapiLock
    MediaSessionService HardwareMediaKeyHandling
  )
  # Historical note: v6.8.7 added a conditional
  # `--disable-features=UseChromeOSDirectVideoDecoder` on legacy-i965
  # VAAPI hardware, on the hypothesis that the Frigate Birdseye
  # Chromium freeze was VAAPI-stack-related. v6.11 disproved that via
  # CDP Media-domain re-diagnosis (the freeze is Chromium's ChunkDemuxer
  # cycling on DEMUXER_UNDERFLOW in the MSE-via-go2rtc-fmp4 path);
  # the conditional and the i965 detector were removed in v6.11. The
  # real fix lives at the MSE-vs-JSMpeg level — see CHROME_VIA_JSMPEG.
  merged_disable=$(merge_chromium_features disable "${feature_disable[@]}")
  merged_enable=$(merge_chromium_features enable \
    OverlayScrollbar UseOzonePlatform \
    VaapiVideoDecoder VaapiVideoEncoder \
    VaapiVideoDecodeLinuxGL)

  _flags_dst=(
    --kiosk
    --start-fullscreen
    --no-first-run
    --no-default-browser-check
    --disable-restore-session-state
    --disable-translate
    --disable-infobars
    --disable-session-crashed-bubble
    --disable-component-update
    --disable-sync
    --noerrdialogs
    --disable-logging
    --disable-logging-redirect
    --log-level=3
    # Keep JS timers, video pumps, and the page itself running even when
    # Chromium thinks the kiosk window is occluded or backgrounded — the
    # compositor's occlusion detection on multi-monitor labwc/Mate is
    # flaky, and Frigate's Birdseye player drives its WebSocket pump from
    # JS timers that would otherwise be throttled to ~1 Hz.
    --disable-background-timer-throttling
    --disable-renderer-backgrounding
    --disable-backgrounding-occluded-windows
    # Let MSE / autoplay video elements start (and resume after buffer
    # stalls) without a synthetic user gesture. Without this Chromium 147
    # treats Birdseye's <video> as an autoplay-restricted element and
    # leaves it paused after MediaSource buffer underruns — the page
    # itself stays alive (sidebar GIFs keep animating) but the video
    # grid freezes until a click "activates" the document. Reproducible
    # in #1 of extremeshok/kiosk-monitor on Linux Mint + Frigate Birdseye.
    --autoplay-policy=no-user-gesture-required
    --password-store=basic
    --allow-running-insecure-content
    "--user-data-dir=$profile_root"
    "--window-position=${x},${y}"
    "--window-size=${w},${h}"
    "--class=${INSTANCE_CLASS[$id]}"
    --new-window
  )
  [ -n "$merged_disable" ] && _flags_dst+=( "--disable-features=$merged_disable" )
  [ -n "$merged_enable" ]  && _flags_dst+=( "--enable-features=$merged_enable" )
  if [ "${SESSION_TYPE:-}" = "x11" ]; then
    _flags_dst+=( --ozone-platform=x11 )
  else
    _flags_dst+=( --ozone-platform=wayland )
  fi
  local ext_path
  if ext_path=$(ensure_frigate_extension "$id"); then
    _flags_dst+=( "--load-extension=$ext_path" "--disable-extensions-except=$ext_path" )
  fi
  [ "$DEVTOOLS_AUTO_OPEN" = "true" ] && _flags_dst+=( --auto-open-devtools-for-tabs )
  # --remote-debugging-port + --remote-allow-origins go together: since
  # Chromium 147 the DevTools WebSocket handshake rejects any Origin not
  # explicitly allowed (including the IPv4-loopback the python clients
  # send), and you can't attach via CDP at all without the allow-origins
  # bypass. We pair them so operators can actually use the diagnostic
  # entry-point they configured.
  if [ -n "$DEVTOOLS_REMOTE_PORT" ]; then
    _flags_dst+=( "--remote-debugging-port=$DEVTOOLS_REMOTE_PORT" "--remote-allow-origins=*" )
  fi
}

# resolve_chrome_launch_url: pick what URL to hand Chromium. When the
# real target isn't reachable yet AND WAIT_FOR_URL=true, point Chromium
# at a local "Waiting for target" file:// page whose JS polls the
# target and navigates to it as soon as it responds — so the kiosk
# never shows a bare ERR_CONNECTION_REFUSED page. Updates
# INSTANCE_ON_WAITING_PAGE[id] so the watchdog knows to suppress
# stall + health checks while the placeholder is up. Echoes the URL.
resolve_chrome_launch_url() {
  local id=$1
  local url="${INSTANCE_URL[$id]}"
  INSTANCE_ON_WAITING_PAGE[$id]="no"
  if [ "$WAIT_FOR_URL" = "true" ]; then
    case "$url" in
      http://*|https://*)
        if ! health_check_instance "$id" >/dev/null 2>&1; then
          local waiting_url
          waiting_url=$(write_waiting_page "$id")
          INSTANCE_ON_WAITING_PAGE[$id]="yes"
          log_instance "$id" "Target not reachable yet — launching with waiting page, JS will redirect when $url responds."
          printf '%s\n' "$waiting_url"
          return 0
        fi
        ;;
    esac
  fi
  printf '%s\n' "$url"
}

launch_chrome_instance() {
  local id=$1
  need_cmd curl
  local chrome
  chrome=$(chromium_binary)
  [ -x "$chrome" ] || { log_instance "$id" "Chromium not found at $chrome"; return 1; }
  need_cmd "$chrome" 2>/dev/null || true
  maybe_defer_launch

  local profile_root=${INSTANCE_PROFILE_DIR[$id]}
  mkdir -p "$profile_root"
  if [ "${EUID:-$(id -u)}" -eq 0 ]; then
    chown -R "$GUI_USER":"$GUI_USER" "$profile_root" 2>/dev/null || true
  fi
  patch_chromium_prefs "$id"

  # resolve placement
  local geo name x y w h
  geo=$(resolve_output_geometry "$id" || true)
  IFS=$'\t' read -r name x y w h <<< "$geo"

  cleanup_stray_processes "$id"

  local launch_url
  launch_url=$(resolve_chrome_launch_url "$id")

  local -a flags=()
  build_chrome_flags "$id" flags "$profile_root" "$x" "$y" "$w" "$h"
  flags+=( "$launch_url" )

  log_instance "$id" "Launching Chromium on $name (${w}x${h}+${x}+${y}) → $launch_url"
  as_gui "$chrome" "${flags[@]}" >/dev/null 2>&1 &
  local launcher_pid=$!
  sleep "$CHROME_LAUNCH_DELAY"
  sleep "$CHROME_READY_DELAY"

  # find main browser PID (process with both --type=browser and our user-data-dir)
  local main_pid=""
  main_pid=$(pgrep -u "$GUI_USER" -o -f -- "--user-data-dir=$profile_root .*--type=browser|--type=browser .*--user-data-dir=$profile_root" 2>/dev/null || true)
  if [ -z "$main_pid" ]; then
    main_pid=$(pgrep -u "$GUI_USER" -o -f -- "--user-data-dir=$profile_root" 2>/dev/null | head -1 || true)
  fi
  if [ -z "$main_pid" ] && process_alive "$launcher_pid"; then
    main_pid=$(pgrep -P "$launcher_pid" -n 2>/dev/null || true)
  fi
  [ -z "$main_pid" ] && main_pid="$launcher_pid"
  INSTANCE_PID[$id]="$main_pid"
  log_instance "$id" "Chromium main PID=$main_pid (launcher=$launcher_pid)"
  route_window_to_output_x11 "$id"
  return 0
}

# Print VLC live-stream hardening flags (one per line) for $1=url, honoring
# VLC_RTSP_HARDENING / VLC_CLOCK_JITTER / VLC_NETWORK_CACHING /
# VLC_NETWORK_CACHING_DEFAULT. Prints nothing when hardening is off or N/A.
#
# A restreamed Frigate birdseye (go2rtc re-encode) delivers frames with an
# uneven cadence; during idle stretches VLC's PCR arrives "late", it inflates
# pts_delay (default --clock-jitter is 5000ms) until it loses the reference
# clock and stops painting → grey screen until frames resume. These flags pin
# a jitter buffer, force RTSP-over-TCP (go2rtc serves rtsp+tcp), and disable
# the pts_delay runaway. Emitted before VLC_NETWORK_CACHING / VLC_EXTRA_ARGS in
# the launcher so an explicit value or an override flag appears later and wins.
vlc_hardening_flags() {
  local url=$1 harden="no"
  case "${VLC_RTSP_HARDENING:-auto}" in
    true|yes|1) harden="yes" ;;
    auto)
      case "$url" in
        rtsp://*|rtsps://*|rtmp://*|rtmps://*|udp://*) harden="yes" ;;
      esac
      ;;
  esac
  [ "$harden" = "yes" ] || return 0
  printf '%s\n' "--clock-jitter=${VLC_CLOCK_JITTER:-0}"
  # --clock-synchro=0 stops VLC resetting to the stream's (RTCP) reference
  # clock, the reset that flashes the screen grey on a go2rtc birdseye feed.
  # VLC_CLOCK_SYNCHRO=-1 restores VLC's default (re-enables the reset).
  [ "${VLC_CLOCK_SYNCHRO:-0}" != "-1" ] && printf '%s\n' "--clock-synchro=${VLC_CLOCK_SYNCHRO:-0}"
  case "$url" in
    rtsp://*|rtsps://*) printf '%s\n' "--rtsp-tcp" ;;
  esac
  [ -z "${VLC_NETWORK_CACHING:-}" ] && printf '%s\n' "--network-caching=${VLC_NETWORK_CACHING_DEFAULT:-1500}"
  return 0
}

launch_vlc_instance() {
  local id=$1
  local vlc
  vlc=$(vlc_binary)
  [ -x "$vlc" ] || { log_instance "$id" "VLC not found at $vlc"; return 1; }
  maybe_defer_launch

  local geo name x y w h
  geo=$(resolve_output_geometry "$id" || true)
  IFS=$'\t' read -r name x y w h <<< "$geo"

  cleanup_stray_processes "$id"

  local url="${INSTANCE_URL[$id]}"
  local logfile="/tmp/kiosk-monitor-vlc-${id}.log"
  # ensure we can write the logfile as the GUI user
  : > "$logfile" 2>/dev/null || true
  if [ "${EUID:-$(id -u)}" -eq 0 ]; then
    chown "$GUI_USER":"$GUI_USER" "$logfile" 2>/dev/null || true
  fi

  # Window placement on the right output is handled post-launch by labwc
  # window rules (Wayland) and route_window_to_output_x11/wmctrl (X11), so
  # don't pass --video-x/--video-y/--width/--height. Those flags don't size
  # the window — they enforce the video output buffer dimensions, which
  # defeats VLC's autoscale and causes a 1080p source to render in the
  # top-left quadrant of a 4K display when the TV comes up at its native
  # mode. Letting them default (-1) lets autoscale + --fullscreen fill the
  # display regardless of source vs display resolution.
  local -a flags=(
    --intf=dummy
    --no-qt-privacy-ask
    --no-video-title-show
    "--video-title=${INSTANCE_CLASS[$id]}"
    --quiet
    --file-logging
    "--logfile=$logfile"
    --fullscreen
    --video-on-top
  )
  [ "$VLC_LOOP" = "true" ] && flags+=( --loop )
  [ "$VLC_NO_AUDIO" = "true" ] && flags+=( --no-audio )

  # Live-stream hardening (see vlc_hardening_flags / VLC_RTSP_HARDENING).
  # Emitted BEFORE VLC_NETWORK_CACHING / VLC_EXTRA_ARGS so an explicit value or
  # a flag in VLC_EXTRA_ARGS (e.g. --no-rtsp-tcp) appears later and wins.
  local -a _hflags=()
  mapfile -t _hflags < <(vlc_hardening_flags "$url")
  [ "${#_hflags[@]}" -gt 0 ] && flags+=( "${_hflags[@]}" )

  if [ -n "$VLC_NETWORK_CACHING" ]; then
    flags+=( "--network-caching=$VLC_NETWORK_CACHING" )
  fi
  if [ -n "$VLC_EXTRA_ARGS" ]; then
    # shellcheck disable=SC2206
    local -a extra=( $VLC_EXTRA_ARGS )
    flags+=( "${extra[@]}" )
  fi
  flags+=( "$url" )

  log_instance "$id" "Launching VLC on $name (${w}x${h}+${x}+${y}) → $url"
  # exec -a sets argv[0] so the process (and its X11 WM_CLASS res_name in
  # most toolkits) matches ${INSTANCE_CLASS[$id]}, which lines up with the
  # labwc window rule below.
  local esc_cmd
  printf -v esc_cmd 'exec -a %q %q' "${INSTANCE_CLASS[$id]}" "$vlc"
  local f
  for f in "${flags[@]}"; do
    printf -v esc_cmd '%s %q' "$esc_cmd" "$f"
  done
  as_gui bash -c "$esc_cmd" >/dev/null 2>&1 &
  local launcher_pid=$!
  sleep "$VLC_LAUNCH_DELAY"

  # under sudo, $! is the sudo PID — find the actual vlc
  local pid=""
  pid=$(pgrep -u "$GUI_USER" -o -f -- "--logfile=$logfile" 2>/dev/null || true)
  [ -z "$pid" ] && pid="$launcher_pid"
  INSTANCE_PID[$id]="$pid"
  log_instance "$id" "VLC PID=$pid (launcher=$launcher_pid)"
  route_window_to_output_x11 "$id"
  # Race-mitigation for labwc title-rule timing (Wayland only).
  # VLC's xdg_toplevel sometimes maps before xdg_toplevel.set_title
  # arrives — labwc evaluates the title rule at map time and the
  # title="kiosk-monitor-vlc-N" rule misses, leaving VLC on the default
  # output. Now that we've waited VLC_LAUNCH_DELAY seconds (default 3s)
  # the title has definitely been set, so SIGHUP labwc to force a
  # rule re-evaluation. SIGHUP is a no-op for X11 sessions and harmless
  # when the rule already matched on the first map.
  reload_labwc_window_rules "$id"
  return 0
}

# reload_labwc_window_rules: trigger labwc to re-evaluate its rc.xml
# window rules against currently-mapped surfaces. Wayland-only; no-op on
# X11 sessions or when labwc isn't running.
#
# IMPORTANT: a bare SIGHUP without rc.xml content change is a no-op for
# rule re-application in labwc 0.9.x — labwc only walks existing windows
# and re-applies rules when it detects the file changed. So we bump a
# timestamp-comment line in rc.xml first, then SIGHUP. This rewrite is
# safe (idempotent — the rule body is unchanged) and is the trigger that
# moves VLC windows whose title arrived after their xdg_toplevel was
# mapped (the labwc-title race documented in ensure_labwc_window_rules).
# Empirically: without the rewrite, SIGHUP alone left both VLCs stacked
# on HDMI-A-1; with the rewrite, labwc moved each window to its
# rule-target output.
reload_labwc_window_rules() {
  local id=${1:-}
  [ "${SESSION_TYPE:-}" = "wayland" ] || return 0
  # KIOSK_LABWC_RC_XML overrides the rc.xml path; only set by tests.
  local rc="${KIOSK_LABWC_RC_XML:-/home/${GUI_USER}/.config/labwc/rc.xml}"
  local marker="kiosk-monitor: managed rc.xml"
  if [ -f "$rc" ] && grep -qF "$marker" "$rc" 2>/dev/null; then
    # Drop any previous relayout-nudge line and insert a fresh one at the
    # top, then write back. Single grep|prepend pipeline; portable across
    # BSD and GNU sed (the script targets Linux, but tests run on macOS).
    # The write goes through as_gui so file ownership matches the initial
    # write in ensure_labwc_window_rules.
    local ts new_rc
    ts=$(date '+%Y-%m-%dT%H:%M:%S.%N')
    new_rc=$(
      printf '<!-- kiosk-monitor: relayout-nudge: %s -->\n' "$ts"
      grep -v '<!-- kiosk-monitor: relayout-nudge:' "$rc" 2>/dev/null
    )
    printf '%s\n' "$new_rc" | as_gui tee "$rc" >/dev/null 2>&1 || true
  fi
  if pkill -SIGHUP -u "$GUI_USER" -x labwc 2>/dev/null; then
    if [ -n "$id" ]; then
      debug_instance "$id" "labwc rc.xml nudged + SIGHUP (re-evaluate window rules)"
    fi
  fi
}

launch_instance() {
  local id=$1
  # Stamp the (re)launch time so the Wayland re-route grace window
  # (see wayland_settle_reroute / the watchdog loop) knows this instance's
  # surface may still be mapping.
  INSTANCE_LAUNCHED_AT[$id]=$(date +%s)
  # A fresh launch gets a clean slate for placement verification — any prior
  # misplaced-tick count or window sighting belonged to the surface we just
  # replaced.
  INSTANCE_MISPLACED_COUNT[$id]=0
  INSTANCE_NO_WINDOW_COUNT[$id]=0
  INSTANCE_WINDOW_ABSENT[$id]=""
  # Wayland multi-output: warp the cursor onto this instance's output so its
  # (fullscreen) window maps there (placement policy "cursor"). The cursor
  # stays put until the next launch / park, so a late-mapping HEVC surface
  # still lands on the right output.
  if [ "${#INSTANCES[@]}" -ge 2 ] && [ -n "${INSTANCE_OUTPUT[$id]:-}" ]; then
    warp_cursor_to_output "${INSTANCE_OUTPUT[$id]}"
  fi
  local rc=0
  case "${INSTANCE_MODE[$id]}" in
    chrome) launch_chrome_instance "$id"; rc=$? ;;
    vlc)    launch_vlc_instance "$id"; rc=$? ;;
    *)      log_instance "$id" "Unknown mode: ${INSTANCE_MODE[$id]}"; return 1 ;;
  esac
  # Block until this window has actually mapped (under the cursor we just set)
  # before the caller warps the cursor for the NEXT instance. Without this, a
  # slow-mapping window (HEVC keyframe wait, slow RTSP connect, software-decode
  # spin-up) maps only after the cursor has already moved on — and lands on the
  # next instance's output, piling both feeds onto one screen and leaving the
  # other on the desktop. Best-effort; bounded by WAYLAND_MAP_TIMEOUT.
  if [ "${#INSTANCES[@]}" -ge 2 ] && [ -n "${INSTANCE_OUTPUT[$id]:-}" ]; then
    wait_for_window_mapped "$id"
  fi
  return "$rc"
}

# wayland_settle_reroute: re-assert labwc window-rule routing a few times over
# a short window right after launching instances. A VLC surface can map late
# (HEVC waiting for its first keyframe) — after the launch-time nudge — and a
# surface that maps post-nudge lands on the default output, stranding its
# display on the desktop. Re-nudging a handful of times catches the late map.
# Wayland + multi-output only; calls reload_labwc_window_rules (itself a no-op
# off Wayland / when labwc isn't running). Tunable via WAYLAND_REROUTE_SETTLE_*.
#
# When the placement probe is available, each settle tick checks actual
# placement instead of nudging blind: stop as soon as every vlc instance is
# confirmed on its target output (saves the remaining ticks), and only warp
# the cursor for instances still confirmed wrong. Without the probe this
# degrades to the original behavior — nudge and hope.
wayland_settle_reroute() {
  [ "${SESSION_TYPE:-}" = "wayland" ] || return 0
  reload_labwc_window_rules                      # immediate (covers fast H.264 maps)
  [ "${#INSTANCES[@]}" -ge 2 ] || return 0
  local use_probe=false
  wayland_placement_verify_enabled && use_probe=true
  local n="${WAYLAND_REROUTE_SETTLE_TICKS:-3}" i=0 id all_ok
  while [ "$i" -lt "$n" ]; do
    sleep "${WAYLAND_REROUTE_SETTLE_INTERVAL:-4}"
    if [ "$use_probe" = true ] && refresh_actual_placements; then
      all_ok=true
      for id in "${INSTANCES[@]}"; do
        [ "${INSTANCE_MODE[$id]:-}" = "vlc" ] && [ -n "${INSTANCE_OUTPUT[$id]:-}" ] || continue
        instance_placement_ok "$id" || all_ok=false
      done
      if [ "$all_ok" = true ]; then
        debug "wayland settle: placement confirmed on target outputs after $((i + 1)) tick(s)"
        break
      fi
      for id in "${INSTANCES[@]}"; do
        [ "${INSTANCE_MODE[$id]:-}" = "vlc" ] && [ -n "${INSTANCE_OUTPUT[$id]:-}" ] || continue
        instance_placement_ok "$id" || warp_cursor_to_output "${INSTANCE_OUTPUT[$id]}"
      done
    fi
    reload_labwc_window_rules
    i=$((i + 1))
  done
}

# cursor_routing_enabled: true when we should place windows by warping the
# pointer (Wayland, not disabled, wlrctl available).
cursor_routing_enabled() {
  [ "${SESSION_TYPE:-}" = "wayland" ] || return 1
  [ "${WAYLAND_CURSOR_ROUTING:-auto}" != "false" ] || return 1
  command -v wlrctl >/dev/null 2>&1 || return 1
  return 0
}

# warp_cursor_to_output: move the pointer onto OUTPUT so the next window opens
# there (labwc placement policy "cursor"). This is how a fullscreen VLC is
# routed to its HDMI — labwc's MoveToOutput action is a no-op on fullscreen
# windows. Best-effort: never fails hard. wlrctl pointer move is relative, so
# we reset toward the global origin first, then step to just inside the
# output's top-left corner (enough to land the pointer on the output while
# leaving the resting cursor in a corner rather than mid-feed).
warp_cursor_to_output() {
  local out=$1
  cursor_routing_enabled || return 0
  local geo="${OUTPUT_GEOMETRY[$out]:-}"; [ -n "$geo" ] || return 0
  local x y w h; read -r x y w h <<< "$geo"
  [ -n "${w:-}" ] && [ "$w" -gt 0 ] 2>/dev/null || return 0
  local tx=$(( x + 8 )) ty=$(( y + 8 ))
  as_gui wlrctl pointer move -20000 -20000 >/dev/null 2>&1 || true
  as_gui wlrctl pointer move "$tx" "$ty" >/dev/null 2>&1 || true
  return 0
}

# park_cursor: stash the pointer in the global top-left corner (primary output)
# so it isn't resting in the middle of a feed once placement has settled.
park_cursor() {
  cursor_routing_enabled || return 0
  as_gui wlrctl pointer move -20000 -20000 >/dev/null 2>&1 || true
  return 0
}

# wait_for_window_mapped: block until the instance's toplevel exists, so the
# caller can warp the cursor for the next instance without this (possibly
# late-mapping) surface landing on the wrong output. wlrctl 'waitfor' returns
# immediately if a match already exists; bounded by WAYLAND_MAP_TIMEOUT so a
# window that never appears can't wedge startup. Wayland + cursor-routing only.
wait_for_window_mapped() {
  local id=$1
  cursor_routing_enabled || return 0
  local cls="${INSTANCE_CLASS[$id]:-}"; [ -n "$cls" ] || return 0
  local match
  if [ "${INSTANCE_MODE[$id]}" = "vlc" ]; then match="title:$cls"; else match="app_id:$cls"; fi
  as_gui timeout "${WAYLAND_MAP_TIMEOUT:-25}" wlrctl toplevel waitfor "$match" >/dev/null 2>&1 || true
  return 0
}

# wayland_probe_toplevel_outputs: ground-truth window placement, bypassing
# the cursor-placement/window-rule guesswork above entirely. Speaks the
# Wayland wire protocol directly against zwlr_foreign_toplevel_manager_v1 —
# there's no CLI (wlrctl included) that exposes toplevel<->output membership,
# only this protocol does. Pure stdlib so it needs nothing beyond python3.
# Prints one line per toplevel: "title<TAB>outputs" (outputs comma-separated,
# "-" if the compositor hasn't attached one yet). Read-only. Non-zero exit
# means the probe couldn't complete (protocol unsupported, socket
# unreachable, timeout) — callers must treat that as "unknown", not
# "misplaced".
wayland_probe_toplevel_outputs() {
  as_gui timeout 10 python3 - <<'PYEOF'
import os, socket, struct, sys, time

TIMEOUT = float(os.environ.get("WL_PROBE_TIMEOUT", "5"))

def die(msg, code=1):
    print("wl-probe: " + msg, file=sys.stderr)
    sys.exit(code)

rt = os.environ.get("XDG_RUNTIME_DIR")
disp = os.environ.get("WAYLAND_DISPLAY", "wayland-0")
if not rt:
    die("XDG_RUNTIME_DIR not set")
path = disp if disp.startswith("/") else os.path.join(rt, disp)

sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
sock.settimeout(TIMEOUT)
try:
    sock.connect(path)
except OSError as e:
    die("connect %s: %s" % (path, e))

next_id = 2
def new_id():
    global next_id
    i = next_id
    next_id += 1
    return i

def msg(obj, opcode, args=b""):
    size = 8 + len(args)
    return struct.pack("<II", obj, (size << 16) | opcode) + args

def warg(s):
    b = s.encode() + b"\0"
    pad = (-len(b)) % 4
    return struct.pack("<I", len(b)) + b + b"\0" * pad

buf = b""
def read_more():
    global buf
    try:
        chunk = sock.recv(65536)
    except socket.timeout:
        die("timeout waiting for compositor")
    if not chunk:
        die("compositor closed connection")
    buf += chunk

def next_event():
    global buf
    while len(buf) < 8:
        read_more()
    obj, so = struct.unpack_from("<II", buf, 0)
    size, opcode = so >> 16, so & 0xFFFF
    while len(buf) < size:
        read_more()
    payload = buf[8:size]
    buf = buf[size:]
    return obj, opcode, payload

def p_uint(p, off):  return struct.unpack_from("<I", p, off)[0], off + 4
def p_str(p, off):
    n, off = p_uint(p, off)
    s = p[off:off + n - 1].decode("utf-8", "replace") if n else ""
    off += n + ((-n) % 4)
    return s, off

DISPLAY = 1
registry = new_id()
sock.sendall(msg(DISPLAY, 1, struct.pack("<I", registry)))

iface_of = {registry: "wl_registry"}
globals_seen = []
outputs = {}
toplevels = {}
mgr_id = None

def roundtrip(handler):
    cb = new_id()
    iface_of[cb] = "wl_callback"
    sock.sendall(msg(DISPLAY, 0, struct.pack("<I", cb)))
    deadline = time.time() + TIMEOUT
    while True:
        if time.time() > deadline:
            die("roundtrip timeout")
        obj, opcode, p = next_event()
        iface = iface_of.get(obj)
        if obj == DISPLAY and opcode == 0:
            oid, off = p_uint(p, 0)
            code, off = p_uint(p, off)
            emsg, off = p_str(p, off)
            die("protocol error obj=%d code=%d: %s" % (oid, code, emsg))
        if obj == DISPLAY and opcode == 1:
            continue
        if iface == "wl_callback" and opcode == 0 and obj == cb:
            return
        handler(obj, opcode, p, iface)

def on_event(obj, opcode, p, iface):
    global mgr_id
    if iface == "wl_registry" and opcode == 0:
        name, off = p_uint(p, 0)
        intf, off = p_str(p, off)
        ver, off = p_uint(p, off)
        globals_seen.append((name, intf, ver))
    elif iface == "wl_output":
        if opcode == 4:
            nm, _ = p_str(p, 0)
            outputs[obj] = nm
    elif iface == "zwlr_foreign_toplevel_manager_v1":
        if opcode == 0:
            hid, _ = p_uint(p, 0)
            iface_of[hid] = "zwlr_foreign_toplevel_handle_v1"
            toplevels[hid] = {"title": "", "outputs": set()}
    elif iface == "zwlr_foreign_toplevel_handle_v1":
        t = toplevels.get(obj)
        if t is None:
            return
        if opcode == 0:
            t["title"], _ = p_str(p, 0)
        elif opcode == 2:
            oid, _ = p_uint(p, 0)
            t["outputs"].add(oid)
        elif opcode == 3:
            oid, _ = p_uint(p, 0)
            t["outputs"].discard(oid)
        elif opcode == 6:
            toplevels.pop(obj, None)

roundtrip(on_event)

binds = b""
for name, intf, ver in globals_seen:
    if intf == "wl_output":
        oid = new_id()
        iface_of[oid] = "wl_output"
        outputs[oid] = ""
        binds += msg(registry, 0, struct.pack("<I", name) + warg(intf)
                     + struct.pack("<II", min(4, ver), oid))
    elif intf == "zwlr_foreign_toplevel_manager_v1":
        mgr_id = new_id()
        iface_of[mgr_id] = intf
        binds += msg(registry, 0, struct.pack("<I", name) + warg(intf)
                     + struct.pack("<II", min(3, ver), mgr_id))
if mgr_id is None:
    die("compositor lacks zwlr_foreign_toplevel_manager_v1", 2)
sock.sendall(binds)

roundtrip(on_event)
roundtrip(on_event)

for t in toplevels.values():
    outs = ",".join(sorted(outputs.get(o, "?") for o in t["outputs"])) or "-"
    print("%s\t%s" % (t["title"] or "-", outs))
PYEOF
}

# wayland_placement_verify_enabled: true when we should ground-truth window
# placement via wayland_probe_toplevel_outputs (Wayland, not disabled,
# python3 available).
wayland_placement_verify_enabled() {
  [ "${SESSION_TYPE:-}" = "wayland" ] || return 1
  [ "${WAYLAND_PLACEMENT_VERIFY:-auto}" != "false" ] || return 1
  command -v python3 >/dev/null 2>&1 || return 1
  return 0
}

# refresh_actual_placements: run the probe once and record each vlc
# instance's actual output(s) in INSTANCE_ACTUAL_OUTPUT, keyed by matching
# the probe's window title against INSTANCE_CLASS. Chrome windows aren't
# checked — Chromium's kiosk window doesn't reliably expose a title we could
# match back to an instance id the way VLC's does. Clears every entry and
# returns non-zero when the probe itself fails, so a transient probe hiccup
# reads as "unknown" (instance_placement_ok gives the benefit of the doubt)
# rather than stale data being mistaken for a fresh confirmation.
refresh_actual_placements() {
  local probe_out id title outs ok=0
  probe_out=$(wayland_probe_toplevel_outputs 2>/dev/null) && ok=1
  for id in "${INSTANCES[@]}"; do INSTANCE_ACTUAL_OUTPUT[$id]=""; done
  if [ "$ok" -ne 1 ]; then
    # Probe failure is "unknown", never evidence of absence.
    for id in "${INSTANCES[@]}"; do INSTANCE_WINDOW_ABSENT[$id]=""; done
    return 1
  fi
  # The probe succeeded, so it enumerated every toplevel the compositor
  # has — a vlc instance whose title doesn't appear below has no window
  # at all (its output is showing bare desktop), which is a stronger
  # failure signal than a wrong-output reading. Presume absent, clear on
  # sighting. A toplevel listed with outputs "-" (exists, not yet on any
  # output) counts as present — that's a mapping-in-progress state the
  # placement logic already tolerates.
  for id in "${INSTANCES[@]}"; do
    if [ "${INSTANCE_MODE[$id]:-}" = "vlc" ]; then
      INSTANCE_WINDOW_ABSENT[$id]="yes"
    else
      INSTANCE_WINDOW_ABSENT[$id]=""
    fi
  done
  while IFS=$'\t' read -r title outs; do
    [ -n "$title" ] || continue
    for id in "${INSTANCES[@]}"; do
      [ "${INSTANCE_MODE[$id]:-}" = "vlc" ] || continue
      if [ "${INSTANCE_CLASS[$id]:-}" = "$title" ]; then
        INSTANCE_ACTUAL_OUTPUT[$id]="$outs"
        INSTANCE_WINDOW_ABSENT[$id]="no"
      fi
    done
  done <<< "$probe_out"
  return 0
}

# instance_placement_ok: true when the probe hasn't given us a usable reading
# for this instance yet (benefit of the doubt — a false "misplaced" would
# restart a perfectly healthy feed) or the instance's target output is among
# the output(s) the probe actually observed its window on.
instance_placement_ok() {
  local id=$1
  local actual="${INSTANCE_ACTUAL_OUTPUT[$id]:-}"
  [ -n "$actual" ] && [ "$actual" != "-" ] || return 0
  local target="${INSTANCE_OUTPUT[$id]:-}"
  [ -n "$target" ] || return 0
  case ",$actual," in
    *",$target,"*) return 0 ;;
  esac
  return 1
}

# placement_watchdog_step: one watchdog tick's placement verdict + reaction
# for a single instance. A fullscreen VLC surface can remap after an RTSP
# hiccup and land wherever the cursor last parked (the primary output) —
# labwc can't MoveToOutput a fullscreen window afterwards, so a bad remap
# never self-corrects and the open-loop launch/settle nudges have no way to
# notice. On a confirmed-wrong tick: count it, try a cheap correction
# (cursor warp + rule nudge) on the first, and restart the instance once
# WAYLAND_PLACEMENT_BAD_TICKS consecutive bad ticks accumulate.
#
# Returns 0 when the caller should carry on with the tick's remaining
# checks (verification off, not a dual-output vlc instance, still inside
# its launch/map window, placement ok or unknown) and 1 when the instance
# was handled as misplaced this tick, so the caller must skip the rest of
# its checks (the stall/health logic would double-count a wrong-output
# window as unhealthy).
placement_watchdog_step() {
  local id=$1 now=$2
  wayland_placement_verify_enabled || return 0
  [ "${#INSTANCES[@]}" -ge 2 ] || return 0
  [ "${INSTANCE_MODE[$id]:-}" = "vlc" ] || return 0
  [ -n "${INSTANCE_OUTPUT[$id]:-}" ] || return 0
  # Skip instances still inside their own launch/map window so a surface
  # that hasn't mapped yet isn't judged.
  [ "$((now - ${INSTANCE_LAUNCHED_AT[$id]:-0}))" -ge 10 ] || return 0
  if instance_placement_ok "$id"; then
    INSTANCE_MISPLACED_COUNT[$id]=0
    return 0
  fi
  INSTANCE_MISPLACED_COUNT[$id]=$(( ${INSTANCE_MISPLACED_COUNT[$id]:-0} + 1 ))
  log_instance "$id" "window on ${INSTANCE_ACTUAL_OUTPUT[$id]} — expected ${INSTANCE_OUTPUT[$id]} (${INSTANCE_MISPLACED_COUNT[$id]}/${WAYLAND_PLACEMENT_BAD_TICKS:-2})"
  if [ "${INSTANCE_MISPLACED_COUNT[$id]}" -eq 1 ]; then
    warp_cursor_to_output "${INSTANCE_OUTPUT[$id]}"
    reload_labwc_window_rules "$id"
  fi
  if [ "${INSTANCE_MISPLACED_COUNT[$id]}" -ge "${WAYLAND_PLACEMENT_BAD_TICKS:-2}" ]; then
    log_instance "$id" "window stuck on wrong output — restarting"
    INSTANCE_MISPLACED_COUNT[$id]=0
    record_restart_instance "$id"
  fi
  return 1
}

# no_window_watchdog_step: the placement probe's second verdict. Placement
# verification asks "is the window on the right output?"; this asks "is
# there a window at all?". A VLC whose stream is dead at the source stays
# alive in --loop retry forever without mapping a surface, so process
# liveness, placement (benefit of the doubt on a missing reading) and the
# stall hash (never armed without a first frame — and the desktop clock
# keeps changing the hash anyway) all read healthy while the output shows
# wallpaper. Restart once the probe has confirmed "no window" for
# WAYLAND_NO_WINDOW_TICKS consecutive ticks past a generous map grace —
# the relaunch re-runs the full launch-time routing, and if the source is
# down the rtsp health probe documents that in the log meanwhile.
#
# Returns 0 when the caller should continue this tick's remaining checks
# and 1 when the instance was restarted (skip the rest).
no_window_watchdog_step() {
  local id=$1 now=$2
  wayland_placement_verify_enabled || return 0
  [ "${INSTANCE_MODE[$id]:-}" = "vlc" ] || return 0
  if [ "${INSTANCE_WINDOW_ABSENT[$id]:-}" != "yes" ]; then
    # Present or unknown both reset the streak — only an unbroken run of
    # probe-confirmed absences may restart a feed.
    INSTANCE_NO_WINDOW_COUNT[$id]=0
    return 0
  fi
  # Map grace: WAYLAND_MAP_TIMEOUT covers the launch-time wait, plus one
  # tick's slack for a late HEVC keyframe / slow RTSP connect.
  [ "$((now - ${INSTANCE_LAUNCHED_AT[$id]:-0}))" -ge "$(( ${WAYLAND_MAP_TIMEOUT:-25} + 35 ))" ] || return 0
  INSTANCE_NO_WINDOW_COUNT[$id]=$(( ${INSTANCE_NO_WINDOW_COUNT[$id]:-0} + 1 ))
  log_instance "$id" "no window mapped on any output (${INSTANCE_NO_WINDOW_COUNT[$id]}/${WAYLAND_NO_WINDOW_TICKS:-4}) — output '${INSTANCE_OUTPUT[$id]:-?}' is showing the desktop"
  if [ "${INSTANCE_NO_WINDOW_COUNT[$id]}" -ge "${WAYLAND_NO_WINDOW_TICKS:-4}" ]; then
    log_instance "$id" "still no window — stream dead or player wedged; restarting"
    INSTANCE_NO_WINDOW_COUNT[$id]=0
    record_restart_instance "$id"
    return 1
  fi
  return 0
}

# instance_runtime_verdict: one word for what the watchdog currently
# believes about an instance, most-visible symptom first — the word
# --status prints so an operator sees "no-window" or "source-unreachable",
# not "active (running)", while a screen is actually showing wallpaper.
# Counter-based verdicts only flip once a counter reaches half its restart
# threshold: a single-tick blip (one flaky probe, one static frame on an
# idle camera that legitimately stalls for minutes) must not flag a
# healthy feed — the raw counters are printed alongside either way.
instance_runtime_verdict() {
  local id=$1
  if [ "${INSTANCE_PAUSED[$id]:-no}" = "yes" ]; then printf 'output-disconnected'; return; fi
  if ! process_alive "${INSTANCE_PID[$id]:-}"; then printf 'process-down'; return; fi
  if [ "${INSTANCE_WINDOW_ABSENT[$id]:-}" = "yes" ]; then printf 'no-window'; return; fi
  if [ "$(( ${INSTANCE_FAIL_COUNT[$id]:-0} * 2 ))" -ge "${HEALTH_RETRIES:-6}" ]; then printf 'source-unreachable'; return; fi
  if ! instance_placement_ok "$id"; then printf 'wrong-output'; return; fi
  local sth="${INSTANCE_STALL_THRESHOLD[$id]:-${STALL_RETRIES:-3}}"
  if [ "$(( ${INSTANCE_STALL_COUNT[$id]:-0} * 2 ))" -ge "$sth" ]; then printf 'stalling'; return; fi
  if [ "${INSTANCE_ON_WAITING_PAGE[$id]:-no}" = "yes" ]; then printf 'waiting-for-target'; return; fi
  printf 'healthy'
}

# write_runtime_state: one shell-parseable snapshot per watchdog tick so
# --status can report what the watchdog actually sees instead of only
# config + systemd uptime (which read "all fine" straight through a
# 13-hour dead-source outage with the desktop on screen). Atomic
# tmp+rename; consumed read-only by status_self.
write_runtime_state() {
  local tmp id window
  tmp="${STATE_FILE}.tmp.$$"
  {
    printf 'STATE_TIME=%s\n' "$(date +%s)"
    printf 'STATE_VERSION=%s\n' "$SCRIPT_VERSION"
    printf 'STATE_IDS=%s\n' "${INSTANCES[*]}"
    for id in "${INSTANCES[@]}"; do
      case "${INSTANCE_WINDOW_ABSENT[$id]:-}" in
        yes) window="absent" ;;
        no)  window="mapped" ;;
        *)   window="unknown" ;;
      esac
      printf 'STATE_%s_MODE=%s\n' "$id" "${INSTANCE_MODE[$id]:-}"
      printf 'STATE_%s_TARGET=%s\n' "$id" "${INSTANCE_OUTPUT[$id]:-}"
      printf 'STATE_%s_ACTUAL=%s\n' "$id" "${INSTANCE_ACTUAL_OUTPUT[$id]:-unknown}"
      printf 'STATE_%s_WINDOW=%s\n' "$id" "$window"
      printf 'STATE_%s_HEALTH_FAILS=%s\n' "$id" "${INSTANCE_FAIL_COUNT[$id]:-0}"
      printf 'STATE_%s_STALL=%s\n' "$id" "${INSTANCE_STALL_COUNT[$id]:-0}"
      printf 'STATE_%s_VERDICT=%s\n' "$id" "$(instance_runtime_verdict "$id")"
    done
  } >"$tmp" 2>/dev/null || { rm -f "$tmp"; _warn_runtime_state_once; return 1; }
  mv -f "$tmp" "$STATE_FILE" 2>/dev/null || { rm -f "$tmp"; _warn_runtime_state_once; return 1; }
  STATE_WRITE_WARNED=""
}

# One log line per failure streak, not per tick — but never fully silent:
# a snapshot that stops updating means --status shows STALE (or stale
# verdicts) with no clue why. Typical cause: a leftover root-owned state
# file from a manual `sudo kiosk-monitor --run` that the service user
# cannot replace in sticky /dev/shm — the operator must remove it.
STATE_WRITE_WARNED=""
_warn_runtime_state_once() {
  [ -n "$STATE_WRITE_WARNED" ] && return 0
  STATE_WRITE_WARNED=1
  log "Warning: cannot write runtime snapshot $STATE_FILE — --status will show stale/missing runtime health. If a stale copy owned by another user exists (e.g. from a manual root --run), delete it."
}

stop_instance() {
  local id=$1
  local pid="${INSTANCE_PID[$id]:-}"
  if process_alive "$pid"; then
    log_instance "$id" "Stopping PID $pid"
    kill "$pid" 2>/dev/null || true
    local waited=0
    while process_alive "$pid"; do
      sleep 1
      waited=$((waited + 1))
      [ "$waited" -ge 8 ] && { kill -9 "$pid" 2>/dev/null || true; break; }
    done
  fi
  cleanup_stray_processes "$id"
  INSTANCE_PID[$id]=""
}

# ======================================================================
# Health & freeze detection
# ======================================================================

# vlc_rtsp_health_enabled: should vlc rtsp:// URLs get a real probe?
# HEALTH_RTSP=false opts out; true/auto need ffprobe on PATH (true without
# ffprobe degrades to disabled rather than failing every check).
vlc_rtsp_health_enabled() {
  [ "${HEALTH_RTSP:-auto}" != "false" ] || return 1
  command -v ffprobe >/dev/null 2>&1 || return 1
  return 0
}

# probe_rtsp_url: one real RTSP round-trip via ffprobe. Success requires the
# server to accept the session AND deliver stream metadata — a server that
# accepts TCP but never produces a stream (Frigate birdseye restream whose
# backend died: the go2rtc exec producer starts, starves, times out) fails
# this while a port-knock "check" would call it healthy. No ffmpeg-side
# socket-timeout flag — the option's name/units changed across ffmpeg
# releases and a wrong flag reads as probe failure; the outer `timeout`
# bounds the whole attempt instead.
probe_rtsp_url() {
  local url=$1
  local total="${HEALTH_TOTAL_TIMEOUT:-8}"
  command -v ffprobe >/dev/null 2>&1 || return 0
  timeout "$((total + 4))" ffprobe -v quiet -rtsp_transport tcp \
    -select_streams v:0 -show_entries stream=codec_type -of csv=p=0 \
    "$url" >/dev/null 2>&1
}

health_check_instance() {
  local id=$1
  local url="${INSTANCE_URL[$id]}"
  if [ "${INSTANCE_MODE[$id]}" = "vlc" ]; then
    # http(s) sources for vlc keep the historic no-probe behaviour (GCS
    # returns 403 to HEAD, playlists 404 mid-rotation) — process liveness
    # and frame-freeze cover those. rtsp:// gets a real probe: VLC --loop
    # never exits on a dead stream and maps no window, so nothing else in
    # the watchdog can see the outage.
    case "$url" in
      rtsp://*|rtsps://*)
        vlc_rtsp_health_enabled || return 0
        probe_rtsp_url "$url" && return 0
        log_instance "$id" "RTSP probe failed for $url"
        return 1
        ;;
      *) return 0 ;;
    esac
  fi
  case "$url" in
    http://*|https://*) ;;
    *) return 0 ;;
  esac
  local connect="${HEALTH_CONNECT_TIMEOUT:-3}"
  local total="${HEALTH_TOTAL_TIMEOUT:-8}"
  local code cmd
  for mode in head get; do
    if [ "$mode" = head ]; then
      cmd=( curl -sS -I --connect-timeout "$connect" --max-time "$total" -o /dev/null -w "%{http_code}" "$url" )
    else
      cmd=( curl -sS --connect-timeout "$connect" --max-time "$total" -o /dev/null -w "%{http_code}" "$url" )
    fi
    code=$("${cmd[@]}" 2>/dev/null || echo 000)
    debug_instance "$id" "health ${mode^^} -> $code"
    [ "$code" -ge 200 ] 2>/dev/null && [ "$code" -lt 400 ] 2>/dev/null && return 0
  done
  log_instance "$id" "Health check failed for $url (last HTTP $code)"
  return 1
}

wait_for_url_ready_instance() {
  local id=$1
  local url="${INSTANCE_URL[$id]}"
  local timeout="${WAIT_FOR_URL_TIMEOUT:-0}"
  if [ "${INSTANCE_MODE[$id]}" = "vlc" ]; then
    # Only rtsp:// gets a startup gate for vlc — http(s) has no reliable
    # probe here (see health_check_instance) and would block forever on a
    # 403-to-HEAD source with the timeout=0 default.
    case "$url" in
      rtsp://*|rtsps://*) vlc_rtsp_health_enabled || return 0 ;;
      *) return 0 ;;
    esac
    # WAIT_FOR_RTSP_TIMEOUT=0 disables the gate outright — it must never
    # mean "wait forever": an unbounded wait would hold every later
    # instance's launch hostage to one dead stream (dual-VLC: the working
    # camera stays on the desktop because the other source's server is
    # down). Otherwise cap the rtsp gate; from launch on, VLC's own retry
    # loop + the per-tick probe own the outage.
    [ "${WAIT_FOR_RTSP_TIMEOUT:-60}" -gt 0 ] || return 0
    if [ "$timeout" -le 0 ] || [ "$timeout" -gt "${WAIT_FOR_RTSP_TIMEOUT:-60}" ]; then
      timeout="${WAIT_FOR_RTSP_TIMEOUT:-60}"
    fi
  else
    case "$url" in http://*|https://*) ;; *) return 0 ;; esac
  fi
  # Wall-clock deadline, not iteration count — one rtsp probe can eat ~12s,
  # so counting sleeps would stretch a "60s" cap toward 13 minutes.
  local start now
  start=$(date +%s)
  while true; do
    if health_check_instance "$id"; then
      log_instance "$id" "Target $url reachable — continuing."
      return 0
    fi
    log_instance "$id" "target $url still down…"
    sleep 1
    now=$(date +%s)
    if [ "$timeout" -gt 0 ] && [ "$((now - start))" -ge "$timeout" ]; then
      log_instance "$id" "Health check still failing after ${timeout}s — continuing anyway."
      return 1
    fi
  done
}

capture_output_hash() {
  local id=$1
  local name="${INSTANCE_OUTPUT[$id]:-}"
  local tmp
  tmp=$(mktemp 2>/dev/null) || return 1
  if [ "${SESSION_TYPE:-}" = "x11" ]; then
    # On dual-display X11 we want a per-output crop — hashing the whole
    # root means motion on either display resets the freeze counter, so a
    # freeze on one display is only detected when the other is also
    # static. Prefer ImageMagick's `import` (or `maim`) to crop directly
    # to the instance's output rectangle. Fall back to `xwd -root` if
    # neither crop tool is installed; with a single output that fallback
    # is fine, with two it's the original blind-spot behaviour.
    local geo="" gx gy gw gh
    [ -n "$name" ] && geo="${OUTPUT_GEOMETRY[$name]:-}"
    if [ -n "$geo" ]; then
      # geo is "X Y W H"
      # shellcheck disable=SC2086
      set -- $geo
      gx=$1; gy=$2; gw=$3; gh=$4
    fi
    local captured="no"
    if [ -n "$geo" ] && command -v import >/dev/null 2>&1; then
      if as_gui import -silent -window root -crop "${gw}x${gh}+${gx}+${gy}" \
            -display "$DISPLAY" ppm:- >"$tmp" 2>/dev/null \
         && [ -s "$tmp" ]; then
        captured="yes"
      fi
    fi
    if [ "$captured" = "no" ] && [ -n "$geo" ] && command -v maim >/dev/null 2>&1; then
      if as_gui maim -g "${gw}x${gh}+${gx}+${gy}" -f ppm "$tmp" >/dev/null 2>&1 \
         && [ -s "$tmp" ]; then
        captured="yes"
      fi
    fi
    if [ "$captured" = "no" ]; then
      if ! as_gui xwd -silent -root -display "$DISPLAY" >"$tmp" 2>/dev/null; then
        debug_instance "$id" "xwd capture failed (DISPLAY=$DISPLAY)"
        rm -f "$tmp"; return 1
      fi
      if [ -n "$geo" ] && [ "${#OUTPUTS_NAMES[@]}" -gt 1 ]; then
        debug_instance "$id" "X11 multi-monitor: install imagemagick or maim for per-output stall detection"
      fi
    fi
  else
    local -a cmd=( as_gui grim )
    [ -n "$name" ] && cmd+=( -o "$name" )
    cmd+=( -t ppm - )
    if ! "${cmd[@]}" >"$tmp" 2>/dev/null; then
      debug_instance "$id" "grim capture failed (output=$name)"
      rm -f "$tmp"; return 1
    fi
  fi
  local hash
  hash=$(HASH_MODE="$SCREEN_SAMPLE_MODE" python3 - "$tmp" <<'PY' 2>/dev/null
import hashlib, os, sys
MODE = os.environ.get("HASH_MODE","sample").strip().lower()
if MODE not in ("sample","full"):
    MODE = "sample"
def half_or_full(v): return v if MODE=="full" else (v//2 if v>1 else v)
def hash_ppm(path):
    with open(path,"rb") as fh:
        magic = fh.read(2)
        if magic != b"P6":
            return None
        def read_token():
            tok = bytearray()
            while True:
                ch = fh.read(1)
                if not ch: return None
                if ch == b"#":
                    fh.readline(); continue
                if ch in b" \t\r\n":
                    if tok: return tok.decode("ascii")
                    continue
                tok.append(ch[0])
        def skip_ws():
            while True:
                ch = fh.read(1)
                if not ch: return
                if ch not in b" \t\r\n":
                    fh.seek(-1,1); return
        wt = read_token(); ht = read_token(); mt = read_token()
        if not wt or not ht or not mt: return None
        w = int(wt); h = int(ht); mv = int(mt)
        if w<=0 or h<=0: return None
        bpc = 2 if mv>255 else 1
        skip_ws()
        rw = half_or_full(w); rh = half_or_full(h)
        row_bytes = w*3*bpc; region = rw*3*bpc
        hasher = hashlib.sha256()
        for r in range(h):
            row = fh.read(row_bytes)
            if len(row) != row_bytes: return None
            if r < rh:
                hasher.update(row[:region])
        return hasher.hexdigest()
digest = hash_ppm(sys.argv[1])
if digest is None:
    raise SystemExit(1)
print(digest)
PY
)
  hash=$(printf '%s' "$hash" | tr -d '[:space:]')
  if [ -z "$hash" ]; then
    if [ "$SCREEN_SAMPLE_MODE" = "full" ]; then
      hash=$(sha256sum "$tmp" 2>/dev/null | awk '{print $1}')
    else
      hash=$(head -c "$SCREEN_SAMPLE_BYTES" "$tmp" 2>/dev/null | sha256sum | awk '{print $1}')
    fi
  fi
  rm -f "$tmp"
  [ -n "$hash" ] || return 1
  printf '%s\n' "$hash"
}

# ======================================================================
# Restart bookkeeping
# ======================================================================
record_restart_instance() {
  local id=$1
  stop_instance "$id"
  local now; now=$(date +%s)
  local log="${INSTANCE_RESTART_LOG[$id]:-}"
  local entry new=""
  for entry in $log; do
    if [ $((now - entry)) -le "$RESTART_WINDOW" ]; then
      new+=" $entry"
    fi
  done
  new+=" $now"
  INSTANCE_RESTART_LOG[$id]="${new# }"
  local count; count=$(printf '%s\n' "${INSTANCE_RESTART_LOG[$id]}" | wc -w)
  if [ "$count" -gt "$MAX_RESTARTS" ]; then
    log_instance "$id" "Too many restarts ($count in ${RESTART_WINDOW}s) — backing off 5 minutes"
    sleep 300
    INSTANCE_RESTART_LOG[$id]=""
  fi
  refresh_outputs || true
  launch_instance "$id" || log_instance "$id" "relaunch failed; will retry"
  INSTANCE_LAST_HASH[$id]=""
  INSTANCE_STALL_COUNT[$id]=0
  INSTANCE_FAIL_COUNT[$id]=0
  # Re-arm the connect-grace gate so the freshly-relaunched instance
  # gets the same "wait for first rendered frame" treatment as a
  # cold-boot launch.
  INSTANCE_FIRST_FRAME_SEEN[$id]="no"
  INSTANCE_LAST_GOOD[$id]=$(date +%s)
  if health_check_instance "$id"; then
    INSTANCE_FAIL_COUNT[$id]=0
  fi
}

# ======================================================================
# Instance configuration
# ======================================================================
setup_instances() {
  INSTANCES=( 1 )
  INSTANCE_MODE[1]="$MODE"
  INSTANCE_URL[1]="$URL"
  INSTANCE_OUTPUT[1]="$OUTPUT"
  INSTANCE_FORCE_RESOLUTION[1]="$FORCE_RESOLUTION"
  INSTANCE_FORCE_ROTATION[1]="$FORCE_ROTATION"
  if [ -n "$MODE2" ]; then
    INSTANCES+=( 2 )
    INSTANCE_MODE[2]="$MODE2"
    INSTANCE_URL[2]="${URL2:-$URL}"
    INSTANCE_OUTPUT[2]="$OUTPUT2"
    INSTANCE_FORCE_RESOLUTION[2]="$FORCE_RESOLUTION_2"
    INSTANCE_FORCE_ROTATION[2]="$FORCE_ROTATION_2"
  fi
  local id
  for id in "${INSTANCES[@]}"; do
    INSTANCE_PID[$id]=""
    INSTANCE_LAST_HASH[$id]=""
    INSTANCE_STALL_COUNT[$id]=0
    INSTANCE_FAIL_COUNT[$id]=0
    INSTANCE_FIRST_FRAME_SEEN[$id]="no"
    INSTANCE_LAST_GOOD[$id]=$(date +%s)
    INSTANCE_RESTART_LOG[$id]=""
    INSTANCE_PAUSED[$id]="no"
    INSTANCE_OUTPUT_MISS[$id]=0
    INSTANCE_ON_WAITING_PAGE[$id]="no"
    INSTANCE_WINDOW_ABSENT[$id]=""
    INSTANCE_NO_WINDOW_COUNT[$id]=0
    # Window identifier used by launch flags and labwc window rules
    INSTANCE_CLASS[$id]="kiosk-monitor-${INSTANCE_MODE[$id]}-$id"
    case "${INSTANCE_MODE[$id]}" in
      chrome)
        INSTANCE_PROFILE_DIR[$id]="${PROFILE_RUNTIME_ROOT%/}/chromium-$id"
        INSTANCE_MATCH[$id]="--user-data-dir=$(regex_escape "${INSTANCE_PROFILE_DIR[$id]}")"
        INSTANCE_STALL_THRESHOLD[$id]=$STALL_RETRIES
        ;;
      vlc)
        INSTANCE_PROFILE_DIR[$id]="${PROFILE_RUNTIME_ROOT%/}/vlc-$id"
        INSTANCE_MATCH[$id]="--logfile=/tmp/kiosk-monitor-vlc-${id}\.log"
        INSTANCE_STALL_THRESHOLD[$id]=$VLC_STALL_RETRIES
        ;;
    esac
  done
}

# Heuristic for "this http(s) URL probably points at an HTML page rather
# than a media stream". VLC happily opens an HTTP URL but if the body is
# HTML it has no decodable container, sits with an empty/black window,
# and the kiosk-monitor screen-hash watchdog declares it frozen and
# restart-loops it. Issue #1's reporter hit this when they swapped
# MODE=vlc but left URL pointed at the Frigate web UI. Recognise the
# common media file extensions and stream-y query/path tokens; everything
# else triggers a warning (not an error — VLC users with a bare host:port
# RTMP-over-HTTP server are still allowed, they just see a heads-up).
_url_looks_like_media_for_vlc() {
  local u=$1 lc
  lc=$(printf '%s' "$u" | tr '[:upper:]' '[:lower:]')
  case "$lc" in
    *.mp4|*.mp4\?*|*.m4v|*.m4v\?*|*.mkv|*.mkv\?*|*.webm|*.webm\?*) return 0 ;;
    *.mov|*.mov\?*|*.avi|*.avi\?*|*.ts|*.ts\?*|*.mts|*.mts\?*) return 0 ;;
    *.mp3|*.mp3\?*|*.aac|*.aac\?*|*.flac|*.flac\?*|*.opus|*.opus\?*|*.ogg|*.ogg\?*|*.wav|*.wav\?*) return 0 ;;
    *.m3u|*.m3u\?*|*.m3u8|*.m3u8\?*|*.mpd|*.mpd\?*) return 0 ;;
    *\?*format=mp4*|*\&format=mp4*|*\?live=*|*\&live=*) return 0 ;;
    *\?stream=*|*\&stream=*|*/stream|*/stream/*|*/live|*/live/*) return 0 ;;
  esac
  return 1
}

_validate_instance_url() {
  local label=$1 mode=$2 url=$3
  case "$url" in
    http://*|https://*|rtsp://*|rtsps://*|rtmp://*|rtmps://*|udp://*|file://*|/*) ;;
    *) echo "Config warning: $label='$url' has no recognised scheme." >&2; return 0 ;;
  esac
  if [ "$mode" = "vlc" ]; then
    case "$url" in
      http://*|https://*)
        if ! _url_looks_like_media_for_vlc "$url"; then
          echo "Config warning: $label='$url' looks like an HTTP web page rather than a media stream — VLC needs a media container (mp4/m3u8/etc) or RTSP/RTMP/UDP. Issue #1 reporter hit this exact mis-config: VLC stayed running but never decoded a frame, the screen-hash watchdog called it frozen, and the kiosk restart-looped. If you're trying to display Frigate Birdseye via VLC, point this at the go2rtc RTSP stream — e.g. rtsp://<frigate>:8554/birdseye." >&2
        fi
        ;;
    esac
  fi
}

validate_runtime_config() {
  local errors=0
  # instance 1
  case "$MODE" in
    chrome|vlc) ;;
    *) echo "Config error: MODE must be 'chrome' or 'vlc' (got '$MODE')" >&2; errors=$((errors+1)) ;;
  esac
  if [ -z "${URL:-}" ]; then
    echo "Config error: URL is required for instance 1." >&2
    errors=$((errors+1))
  else
    _validate_instance_url URL "$MODE" "$URL"
  fi
  # instance 2
  if [ -n "${MODE2:-}" ]; then
    case "$MODE2" in
      chrome|vlc) ;;
      *) echo "Config error: MODE2 must be 'chrome', 'vlc', or empty (got '$MODE2')" >&2; errors=$((errors+1)) ;;
    esac
    if [ -z "${URL2:-}" ]; then
      echo "Config error: URL2 is required when MODE2 is set." >&2
      errors=$((errors+1))
    else
      _validate_instance_url URL2 "$MODE2" "$URL2"
    fi
    if [ -n "${OUTPUT:-}" ] && [ -n "${OUTPUT2:-}" ] && [ "$OUTPUT" = "$OUTPUT2" ]; then
      echo "Config warning: OUTPUT and OUTPUT2 are both '$OUTPUT'; the two instances will overlap on the same display." >&2
    fi
  fi
  if [ "$errors" -gt 0 ]; then
    echo "Refusing to start — please fix $errors config error(s) in $CONFIG_FILE." >&2
    return 1
  fi
  return 0
}

instance_output_present() {
  # returns 0 if the instance's requested output name is currently in OUTPUTS_NAMES
  local id=$1
  local req="${INSTANCE_OUTPUT[$id]:-}"
  [ -n "$req" ] || return 0          # auto-pick: caller handles fallback
  local name
  for name in "${OUTPUTS_NAMES[@]}"; do
    [ "$name" = "$req" ] && return 0
  done
  # wlr-randr/xrandr didn't list it. Before declaring the output gone — which
  # kills the feed and shows the desktop — consult the kernel's DRM connector
  # status. That's ground truth a compositor or wlr-randr stall can't fool: on
  # vc4-kms the connector name matches the Wayland output (e.g. HDMI-A-2 ->
  # /sys/class/drm/card1-HDMI-A-2/status). If it still reads "connected", treat
  # the output as present. (No-op when names don't match, e.g. xrandr's HDMI-1
  # vs DRM's HDMI-A-1, so this never makes a real disconnect look present.)
  # KIOSK_DRM_DIR is a test-only override for the /sys base.
  local drm_dir="${KIOSK_DRM_DIR:-/sys/class/drm}" f
  for f in "$drm_dir"/card*-"$req"/status; do
    [ -r "$f" ] || continue
    [ "$(cat "$f" 2>/dev/null)" = "connected" ] && return 0
  done
  return 1
}

valid_rotation() {
  case "$1" in
    normal|90|180|270|flipped|flipped-90|flipped-180|flipped-270) return 0 ;;
    *) return 1 ;;
  esac
}

current_output_mode() {
  # Prints "WxH@FREQ" for a connected output, or empty if unknown.
  local out=$1 json
  command -v wlr-randr >/dev/null 2>&1 || return 1
  json=$(as_gui wlr-randr --json 2>/dev/null) || return 1
  printf '%s' "$json" | NAME="$out" python3 -c '
import json, os, sys
try:
    data = json.load(sys.stdin)
except Exception:
    sys.exit(0)
target = os.environ.get("NAME", "")
for o in data:
    if o.get("name") != target:
        continue
    for m in o.get("modes", []):
        if m.get("current"):
            w = int(m.get("width", 0))
            h = int(m.get("height", 0))
            r = float(m.get("refresh", 0))
            print("%dx%d@%.3f" % (w, h, r))
            sys.exit(0)
' 2>/dev/null
}

current_output_transform() {
  local out=$1 json
  command -v wlr-randr >/dev/null 2>&1 || return 1
  json=$(as_gui wlr-randr --json 2>/dev/null) || return 1
  printf '%s' "$json" | NAME="$out" python3 -c '
import json, os, sys
try:
    data = json.load(sys.stdin)
except Exception:
    sys.exit(0)
target = os.environ.get("NAME", "")
for o in data:
    if o.get("name") == target:
        print(o.get("transform", "normal") or "normal")
        sys.exit(0)
' 2>/dev/null
}

ensure_labwc_window_rules() {
  # Generate ~/.config/labwc/rc.xml with window rules that route each kiosk
  # window to its configured output. Under Wayland the client can't choose
  # its output — the compositor decides — so we have to tell labwc.
  #
  # Only writes the file when it doesn't exist yet or when a previous
  # kiosk-monitor run placed the managed marker. Anything else is left
  # alone so we don't clobber a user's hand-rolled compositor config.
  #
  [ "${SESSION_TYPE:-}" = "wayland" ] || return 0
  local rc="/home/${GUI_USER}/.config/labwc/rc.xml"
  local rc_dir
  rc_dir=$(dirname "$rc")
  local marker="kiosk-monitor: managed rc.xml"
  local needs_rules="no" id requested

  if [ "${#INSTANCES[@]}" -gt 1 ]; then
    needs_rules="yes"
  else
    for id in "${INSTANCES[@]}"; do
      case "$id" in
        1) requested="${OUTPUT:-}" ;;
        2) requested="${OUTPUT2:-}" ;;
        *) requested="" ;;
      esac
      [ -n "$requested" ] && { needs_rules="yes"; break; }
    done
  fi

  if [ "$needs_rules" != "yes" ]; then
    if [ -f "$rc" ] && grep -qF "$marker" "$rc" 2>/dev/null; then
      as_gui rm -f "$rc" 2>/dev/null || true
      pkill -SIGHUP -u "$GUI_USER" -x labwc 2>/dev/null || true
      log "Removed kiosk-monitor-managed labwc window rules; no explicit routing is needed."
    fi
    return 0
  fi

  if ! as_gui mkdir -p "$rc_dir" 2>/dev/null; then
    log "Warning: could not create $rc_dir — skipping labwc window rules."
    return 0
  fi

  if [ -f "$rc" ] && ! grep -qF "$marker" "$rc" 2>/dev/null; then
    log "Warning: $rc exists and isn't kiosk-monitor-managed; leaving it."
    log "Dual-display window routing needs labwc window rules in that file."
    return 0
  fi

  local tmp
  tmp=$(mktemp)
  {
    printf '<?xml version="1.0" encoding="UTF-8"?>\n'
    printf '<!-- %s — remove this comment to opt out of auto-management -->\n' "$marker"
    printf '<labwc_config>\n'
    # Window placement policy "cursor" opens new windows on the output under
    # the pointer. This is how we route a *fullscreen* VLC to its HDMI: labwc's
    # MoveToOutput action (below) is a no-op on fullscreen windows, so before
    # launching each instance we warp the cursor onto its target output
    # (warp_cursor_to_output) and the surface maps fullscreen there. The
    # MoveToOutput rules are kept as a backup for non-fullscreen windows.
    printf '  <placement><policy>cursor</policy></placement>\n'
    printf '  <windowRules>\n'
    for id in "${INSTANCES[@]}"; do
      local out="${INSTANCE_OUTPUT[$id]:-}"
      local cls="${INSTANCE_CLASS[$id]:-}"
      local mode="${INSTANCE_MODE[$id]}"
      [ -n "$out" ] && [ -n "$cls" ] || continue
      # Chromium is a Wayland-native client and respects --class=NAME,
      # which labwc matches via 'identifier'. VLC's wayland surface
      # doesn't expose a per-launch app_id we can pin (Qt sets the
      # app_id to a fixed 'vlc' regardless of argv[0]), so we route VLC
      # by its window title (set via --video-title). Cross-output routing
      # of fullscreen windows is done by cursor placement (see above), not
      # this rule — MoveToOutput cannot move a fullscreen window in labwc.
      if [ "$mode" = "vlc" ]; then
        printf '    <windowRule title="%s" serverDecoration="no" skipTaskbar="yes" skipWindowSwitcher="yes">\n' "$cls"
      else
        printf '    <windowRule identifier="%s" serverDecoration="no" skipTaskbar="yes" skipWindowSwitcher="yes">\n' "$cls"
      fi
      printf '      <action name="MoveToOutput" output="%s"/>\n' "$out"
      printf '    </windowRule>\n'
    done
    printf '  </windowRules>\n'
    printf '</labwc_config>\n'
  } > "$tmp"
  as_gui install -m 0644 "$tmp" "$rc"
  rm -f "$tmp"
  if pkill -SIGHUP -u "$GUI_USER" -x labwc 2>/dev/null; then
    log "labwc window rules written to $rc and compositor reloaded."
  else
    log "labwc window rules written to $rc (could not SIGHUP labwc)."
  fi
}

route_window_to_output_x11() {
  # Nudge an instance's window onto its configured X11 output. Called twice:
  #  - once at launch (long wait, window may not exist yet)
  #  - periodically from the main loop (short wait; handles the VLC --loop
  #    case where an RTSP failure makes VLC destroy and recreate its video
  #    window, which re-lands on the primary monitor at (0,0))
  #
  # Needed because VLC's --video-x / --video-y (and, to a lesser extent,
  # Chromium's --window-position) are honoured for window creation but
  # overridden by the _NET_WM_STATE_FULLSCREEN request the client sends
  # at startup: EWMH window managers (openbox, metacity, mutter, kwin)
  # fullscreen to the monitor the window is *currently* on at request time,
  # which on a multi-head X root is almost always the primary output. The
  # result: set OUTPUT=HDMI-1 / OUTPUT2=HDMI-2 and both kiosk windows pile
  # up on HDMI-1 while HDMI-2 shows the bare desktop.
  #
  # Fix: drop the fullscreen state, move+resize the window into the target
  # output's rectangle, then re-add fullscreen. The WM fullscreens on the
  # monitor containing the new window origin. Verified on openbox 3.6
  # (Raspberry Pi OS trixie rpd-x session); this is also how wmctrl's own
  # README recommends multi-head placement.
  #
  # Idempotent: if the window's current X is already inside the target
  # output's horizontal range, returns 0 silently without touching the WM.
  # Cheap to call every health-check tick.
  local id=$1
  local wait_secs="${2:-20}"
  [ "${SESSION_TYPE:-}" = "x11" ] || return 0
  [ -n "${INSTANCE_OUTPUT[$id]:-}" ] || return 0
  if ! command -v wmctrl >/dev/null 2>&1; then
    debug_instance "$id" "wmctrl not installed; skipping X11 window routing"
    return 0
  fi
  local geo out x y w h
  geo=$(resolve_output_geometry "$id" || true)
  IFS=$'\t' read -r out x y w h <<< "$geo"
  [ -n "${x:-}" ] && [ -n "${w:-}" ] || return 0
  local cls="${INSTANCE_CLASS[$id]}"
  local mode="${INSTANCE_MODE[$id]}"

  # Wait for the window to appear. VLC sets _NET_WM_NAME via --video-title
  # (WM_CLASS stays "vlc"/"Vlc"); Chromium sets WM_CLASS instance/class via
  # --class=NAME. `wmctrl -l` matches by title, `wmctrl -lx` matches by
  # WM_CLASS in instance.class form.
  local deadline=$(( $(date +%s) + wait_secs ))
  local match=""
  while [ "$(date +%s)" -le "$deadline" ]; do
    if [ "$mode" = "vlc" ]; then
      if as_gui wmctrl -l 2>/dev/null | awk -v t="$cls" 'index($0,t){found=1} END{exit !found}'; then
        match="title"; break
      fi
    else
      if as_gui wmctrl -lx 2>/dev/null | awk -v t="$cls" 'index($3,t) || index($0,t){found=1} END{exit !found}'; then
        match="class"; break
      fi
    fi
    [ "$(date +%s)" -ge "$deadline" ] && break
    sleep 0.5
  done
  if [ -z "$match" ]; then
    [ "$wait_secs" -ge 10 ] && debug_instance "$id" "wmctrl: window for '$cls' did not appear within ${wait_secs}s"
    return 0
  fi

  # Idempotency check: if the window is already anchored inside the target
  # output's horizontal range (and at a reasonable y), don't disturb it.
  # Saves 400 ms of wmctrl chatter per health tick when placement is stable.
  local cur_line cur_x cur_y
  if [ "$match" = "class" ]; then
    cur_line=$(as_gui wmctrl -lxG 2>/dev/null | awk -v t="$cls" '($3 ~ t) || index($0,t){print; exit}')
  else
    cur_line=$(as_gui wmctrl -lG 2>/dev/null | awk -v t="$cls" 'index($0,t){print; exit}')
  fi
  if [ -n "$cur_line" ]; then
    cur_x=$(awk '{print $3}' <<< "$cur_line")
    cur_y=$(awk '{print $4}' <<< "$cur_line")
    if [[ "$cur_x" =~ ^-?[0-9]+$ ]] && [[ "$cur_y" =~ ^-?[0-9]+$ ]]; then
      if [ "$cur_x" -ge "$x" ] && [ "$cur_x" -lt "$((x + w))" ] \
         && [ "$cur_y" -ge "$((y - 8))" ] && [ "$cur_y" -lt "$((y + h))" ]; then
        return 0
      fi
    fi
  fi

  local -a wargs=( -r "$cls" )
  [ "$match" = "class" ] && wargs=( -r "$cls" -x )

  # The move/resize is no-op while the window is fullscreen, so drop that
  # state first. 200 ms between steps lets openbox process each EWMH
  # ClientMessage before the next arrives.
  as_gui wmctrl "${wargs[@]}" -b remove,fullscreen 2>/dev/null || true
  sleep 0.2
  as_gui wmctrl "${wargs[@]}" -e "0,${x},${y},${w},${h}" 2>/dev/null || true
  sleep 0.2
  as_gui wmctrl "${wargs[@]}" -b add,fullscreen 2>/dev/null || true
  log_instance "$id" "Routed window to $out (${w}x${h}+${x}+${y}) via wmctrl (match=$match)"
  return 0
}

apply_display_overrides() {
  # Force the requested output's mode and/or transform via wlr-randr.
  # Skips the call entirely when the output is already in the requested
  # state — important because wlr-randr mode changes can trigger kanshi
  # to auto-save a persistent config.init that hijacks the desktop layout.
  local id=$1
  local out="${INSTANCE_OUTPUT[$id]:-}"
  local mode="${INSTANCE_FORCE_RESOLUTION[$id]:-}"
  local rot="${INSTANCE_FORCE_ROTATION[$id]:-}"
  [ -n "$out" ] || return 0
  [ -n "$mode" ] || [ -n "$rot" ] || return 0
  if [ "${SESSION_TYPE:-}" = "x11" ]; then
    command -v xrandr >/dev/null 2>&1 || return 0
    local -a args=( --output "$out" )
    [ -n "$mode" ] && args+=( --mode "${mode%@*}" )
    case "$rot" in
      ""|normal) ;;
      90)  args+=( --rotate left ) ;;
      180) args+=( --rotate inverted ) ;;
      270) args+=( --rotate right ) ;;
      *)   log_instance "$id" "X11: rotation '$rot' not directly supported; skipping" ;;
    esac
    if [ "${#args[@]}" -gt 2 ]; then
      log_instance "$id" "applying display override: xrandr ${args[*]}"
      as_gui xrandr "${args[@]}" >/dev/null 2>&1 \
        || log_instance "$id" "xrandr override failed"
      refresh_outputs || true
    fi
    return 0
  fi
  command -v wlr-randr >/dev/null 2>&1 || return 0

  local mode_valid="no" rot_valid="no"
  if [ -n "$mode" ]; then
    if [[ "$mode" =~ ^[0-9]+x[0-9]+(@[0-9]+(\.[0-9]+)?)?$ ]]; then
      mode_valid="yes"
    else
      log_instance "$id" "ignoring invalid FORCE_RESOLUTION='$mode' (expected WxH or WxH@RATE)"
    fi
  fi
  if [ -n "$rot" ]; then
    if valid_rotation "$rot"; then
      rot_valid="yes"
    else
      log_instance "$id" "ignoring invalid FORCE_ROTATION='$rot' (expected normal|90|180|270|flipped*)"
    fi
  fi
  [ "$mode_valid" = "yes" ] || [ "$rot_valid" = "yes" ] || return 0

  # Idempotency check: compare current vs desired before invoking wlr-randr.
  local need_mode="no" need_rot="no"
  if [ "$mode_valid" = "yes" ]; then
    local cur_mode
    cur_mode=$(current_output_mode "$out" || true)
    local want_dim="${mode%@*}"
    local cur_dim="${cur_mode%@*}"
    if [ "$cur_dim" != "$want_dim" ]; then
      need_mode="yes"
    elif [[ "$mode" == *@* ]]; then
      # compare requested rate (optional) with current rate
      local want_rate="${mode#*@}" cur_rate="${cur_mode#*@}"
      # normalize to integers of Hz*1000 for loose equality
      local w_ms c_ms
      w_ms=$(awk -v v="$want_rate" 'BEGIN{printf "%d", v*1000}')
      c_ms=$(awk -v v="$cur_rate"  'BEGIN{printf "%d", v*1000}')
      [ "$w_ms" != "$c_ms" ] && need_mode="yes"
    fi
  fi
  if [ "$rot_valid" = "yes" ]; then
    local cur_rot
    cur_rot=$(current_output_transform "$out" || true)
    [ "$cur_rot" != "$rot" ] && need_rot="yes"
  fi
  if [ "$need_mode" != "yes" ] && [ "$need_rot" != "yes" ]; then
    debug_instance "$id" "display override already in effect (mode=$mode rot=$rot) — skipping wlr-randr"
    return 0
  fi

  local -a args=( --output "$out" )
  [ "$need_mode" = "yes" ] && args+=( --mode "$mode" )
  [ "$need_rot"  = "yes" ] && args+=( --transform "$rot" )
  log_instance "$id" "applying display override: wlr-randr ${args[*]}"
  if ! as_gui wlr-randr "${args[@]}" >/dev/null 2>&1; then
    log_instance "$id" "wlr-randr override failed (output may not support requested mode/transform)"
  fi
  refresh_outputs || true
}

# ======================================================================
# Profile runtime (Chromium tmpfs staging)
# ======================================================================
prepare_profile_runtime() {
  local runtime="$PROFILE_PERSIST_ROOT"
  if [ "$PROFILE_TMPFS" = "true" ]; then
    runtime="${PROFILE_TMPFS_PATH:-/dev/shm/kiosk-monitor}"
    mkdir -p "$runtime"
    if [ "${EUID:-$(id -u)}" -eq 0 ]; then
      chown "$GUI_USER":"$GUI_USER" "$runtime" 2>/dev/null || true
    fi
    if [ -n "$PROFILE_ARCHIVE" ] && extract_archive "$PROFILE_ARCHIVE" "$runtime"; then
      :
    else
      mirror_tree "$PROFILE_PERSIST_ROOT" "$runtime"
    fi
  else
    mkdir -p "$runtime"
  fi
  PROFILE_RUNTIME_ROOT="$runtime"
  if [ "${EUID:-$(id -u)}" -eq 0 ]; then
    chown -R "$GUI_USER":"$GUI_USER" "$PROFILE_RUNTIME_ROOT" 2>/dev/null || true
  fi
}

sync_profile_persist() {
  local final=${1:-false}
  if [ "$PROFILE_TMPFS" = "true" ] && [ "$PROFILE_SYNC_BACK" = "true" ]; then
    mirror_tree "$PROFILE_RUNTIME_ROOT" "$PROFILE_PERSIST_ROOT"
  fi
  if [ "$final" = "true" ] && [ "$PROFILE_TMPFS" = "true" ] && [ "$PROFILE_TMPFS_PURGE" = "true" ]; then
    rm -rf "$PROFILE_RUNTIME_ROOT"
  fi
}

start_profile_sync_timer() {
  [ "$PROFILE_TMPFS" = "true" ] && [ "$PROFILE_SYNC_BACK" = "true" ] || return 0
  [[ "$PROFILE_SYNC_INTERVAL" =~ ^[0-9]+$ ]] && [ "$PROFILE_SYNC_INTERVAL" -gt 0 ] || return 0
  (
    while true; do
      sleep "$PROFILE_SYNC_INTERVAL" || break
      sync_profile_persist
    done
  ) &
  PROFILE_SYNC_PID=$!
}

# ======================================================================
# Install / update / remove / reconfig
# ======================================================================
write_service_unit() {
  local gui_user=$1 runtime_dir=$2 wayland_display=$3 target_path=${4:-$SERVICE_PATH} dependency=${5:-}
  # NOTE: do NOT put graphical.target here. WantedBy=multi-user.target (in
  # [Install]) implicitly sets Before=multi-user.target, and graphical.target
  # is itself After=multi-user.target — the two together form a cycle
  # (kiosk-monitor.service Before multi-user.target AND After graphical.target
  # which is After multi-user.target). systemd breaks the cycle at boot by
  # deleting our start job, so the service never auto-starts on reboot.
  # The script's own wait_for_display_ready handles "desktop not ready yet"
  # at runtime, so we don't need the ordering dependency.
  local after_targets="network-online.target"
  [ -n "$dependency" ] && after_targets="$after_targets $dependency"
  local tmp
  tmp=$(mktemp)
  {
    cat <<EOF
[Unit]
Description=Kiosk Monitor Watchdog (Chromium + VLC, dual-display)
Documentation=https://github.com/extremeshok/kiosk-monitor
After=$after_targets
Wants=network-online.target
EOF
    [ -n "$dependency" ] && printf 'Requires=%s\n' "$dependency"
    cat <<'EOF'
StartLimitIntervalSec=0
StartLimitBurst=0

[Service]
Type=simple
EOF
    cat <<EOF
User=$gui_user
Environment=GUI_USER=$gui_user
Environment=XDG_RUNTIME_DIR=$runtime_dir
EOF
    [ -n "$wayland_display" ] && printf 'Environment=WAYLAND_DISPLAY=%s\n' "$wayland_display"
    cat <<EOF
EnvironmentFile=-$CONFIG_FILE
ExecStart=$INSTALL_DIR/kiosk-monitor --run
ExecStop=/bin/kill -s TERM \$MAINPID
ExecReload=/bin/kill -s HUP \$MAINPID
# On cold boot we may spend minutes waiting for the desktop/URL — don't
# let systemd kill us mid-wait. And every non-zero exit (including our
# own 1s when the desktop never appears) must retry forever.
TimeoutStartSec=infinity
TimeoutStopSec=30
Restart=always
RestartSec=5
SyslogIdentifier=kiosk-monitor
StandardOutput=journal
StandardError=journal
SuccessExitStatus=0 130 143

[Install]
WantedBy=multi-user.target
WantedBy=graphical.target
EOF
  } > "$tmp"
  install -m 0644 "$tmp" "$target_path"
  rm -f "$tmp"
}

tailscaled_dependency_unit() {
  command -v systemctl >/dev/null 2>&1 || return 1
  systemctl is-enabled --quiet tailscaled.service >/dev/null 2>&1 && { printf 'tailscaled.service\n'; return 0; }
  return 1
}

install_bash_completion() {
  # Install bash completion file. Prefers a local copy alongside the script
  # (checkout / --update --local), falls back to downloading from BASE_URL
  # (one-liner curl-pipe install).
  local script_dir=$1
  local target="/etc/bash_completion.d/kiosk-monitor"
  [ -d /etc/bash_completion.d ] || return 0
  local src="$script_dir/kiosk-monitor.bash-completion"
  if [ -f "$src" ]; then
    install -m 0644 "$src" "$target"
    return 0
  fi
  download_component kiosk-monitor.bash-completion "$target" 0644 2>/dev/null || true
  return 0
}

ensure_script_installed() {
  # Installed name is `kiosk-monitor` (no `.sh`). Any leftover
  # `kiosk-monitor.sh` from older installs is removed — no compat alias is
  # maintained going forward.
  local source=$1 target=$2 dir
  dir=$(dirname "$target"); mkdir -p "$dir"
  [ -L "$target" ] && rm -f "$target"
  local source_real target_real=""
  source_real=$(readlink -f "$source" 2>/dev/null || printf '%s' "$source")
  target_real=$(readlink -f "$target" 2>/dev/null || printf '')
  if [ -n "$target_real" ] && [ "$source_real" = "$target_real" ]; then
    chmod 0755 "$target"
  else
    install -m 0755 "$source" "$target"
  fi
  rm -f "${target}.sh"
}

quote_config_value() {
  local value=$1
  printf "'%s'" "${value//\'/\'\\\'\'}"
}

emit_config_line() {
  printf '%s=%s\n' "$1" "$(quote_config_value "$2")"
}

write_effective_config_file() {
  local target=$1
  need_cmd install
  mkdir -p "$(dirname "$target")"
  local tmp
  tmp=$(mktemp)
  {
    cat <<'EOF'
# kiosk-monitor configuration (generated by --reconfig)
# Edit values as needed and restart the kiosk-monitor service.
EOF
    emit_config_line GUI_USER     "${GUI_USER:-}"
    emit_config_line MODE         "${MODE:-chrome}"
    emit_config_line URL          "${URL:-$DEFAULT_URL}"
    emit_config_line OUTPUT       "${OUTPUT:-}"
    emit_config_line FORCE_RESOLUTION "${FORCE_RESOLUTION:-}"
    emit_config_line FORCE_ROTATION   "${FORCE_ROTATION:-}"
    emit_config_line MODE2        "${MODE2:-}"
    emit_config_line URL2         "${URL2:-}"
    emit_config_line OUTPUT2      "${OUTPUT2:-}"
    emit_config_line FORCE_RESOLUTION_2 "${FORCE_RESOLUTION_2:-}"
    emit_config_line FORCE_ROTATION_2   "${FORCE_ROTATION_2:-}"
    emit_config_line DEBUG        "${DEBUG:-false}"
    emit_config_line CHROMIUM_BIN "${CHROMIUM_BIN:-}"
    emit_config_line VLC_BIN      "${VLC_BIN:-}"
    emit_config_line VLC_LOOP     "${VLC_LOOP:-true}"
    emit_config_line VLC_NO_AUDIO "${VLC_NO_AUDIO:-false}"
    emit_config_line VLC_NETWORK_CACHING "${VLC_NETWORK_CACHING:-}"
    emit_config_line VLC_RTSP_HARDENING "${VLC_RTSP_HARDENING:-auto}"
    emit_config_line VLC_CLOCK_JITTER "${VLC_CLOCK_JITTER:-0}"
    emit_config_line VLC_CLOCK_SYNCHRO "${VLC_CLOCK_SYNCHRO:-0}"
    emit_config_line VLC_NETWORK_CACHING_DEFAULT "${VLC_NETWORK_CACHING_DEFAULT:-1500}"
    emit_config_line VLC_EXTRA_ARGS "${VLC_EXTRA_ARGS:-}"
    emit_config_line PROFILE_ROOT "${PROFILE_ROOT:-}"
    emit_config_line PROFILE_TMPFS "${PROFILE_TMPFS:-false}"
    emit_config_line PROFILE_TMPFS_PATH "${PROFILE_TMPFS_PATH:-/dev/shm/kiosk-monitor}"
    emit_config_line PROFILE_SYNC_BACK "${PROFILE_SYNC_BACK:-false}"
    emit_config_line PROFILE_TMPFS_PURGE "${PROFILE_TMPFS_PURGE:-false}"
    emit_config_line PROFILE_ARCHIVE "${PROFILE_ARCHIVE:-}"
    emit_config_line PROFILE_SYNC_INTERVAL "${PROFILE_SYNC_INTERVAL:-0}"
    emit_config_line PREWARM_ENABLED "${PREWARM_ENABLED:-true}"
    emit_config_line PREWARM_PATHS "${PREWARM_PATHS:-}"
    emit_config_line PREWARM_MAX_FILES "${PREWARM_MAX_FILES:-512}"
    emit_config_line PREWARM_SLICE_SIZE "${PREWARM_SLICE_SIZE:-262144}"
    emit_config_line SESSION_READY_DELAY "${SESSION_READY_DELAY:-0}"
    emit_config_line SESSION_READY_CMD "${SESSION_READY_CMD:-}"
    emit_config_line SESSION_READY_TIMEOUT "${SESSION_READY_TIMEOUT:-0}"
    emit_config_line GUI_SESSION_WAIT_TIMEOUT "${GUI_SESSION_WAIT_TIMEOUT:-300}"
    emit_config_line WAYLAND_READY_TIMEOUT "${WAYLAND_READY_TIMEOUT:-300}"
    emit_config_line WAIT_FOR_URL "${WAIT_FOR_URL:-true}"
    emit_config_line WAIT_FOR_URL_TIMEOUT "${WAIT_FOR_URL_TIMEOUT:-0}"
    emit_config_line MIN_UPTIME_BEFORE_START "${MIN_UPTIME_BEFORE_START:-60}"
    emit_config_line CHROME_LAUNCH_DELAY "${CHROME_LAUNCH_DELAY:-3}"
    emit_config_line CHROME_READY_DELAY "${CHROME_READY_DELAY:-2}"
    emit_config_line VLC_LAUNCH_DELAY "${VLC_LAUNCH_DELAY:-3}"
    emit_config_line SCREEN_DELAY "${SCREEN_DELAY:-120}"
    emit_config_line SCREEN_SAMPLE_MODE "${SCREEN_SAMPLE_MODE:-sample}"
    emit_config_line SCREEN_SAMPLE_BYTES "${SCREEN_SAMPLE_BYTES:-524288}"
    emit_config_line HEALTH_INTERVAL "${HEALTH_INTERVAL:-30}"
    emit_config_line HEALTH_CONNECT_TIMEOUT "${HEALTH_CONNECT_TIMEOUT:-3}"
    emit_config_line HEALTH_TOTAL_TIMEOUT "${HEALTH_TOTAL_TIMEOUT:-8}"
    emit_config_line STALL_RETRIES "${STALL_RETRIES:-3}"
    emit_config_line VLC_STALL_RETRIES "${VLC_STALL_RETRIES:-6}"
    emit_config_line HEALTH_RETRIES "${HEALTH_RETRIES:-6}"
    emit_config_line HEALTH_RTSP "${HEALTH_RTSP:-auto}"
    emit_config_line WAIT_FOR_RTSP_TIMEOUT "${WAIT_FOR_RTSP_TIMEOUT:-60}"
    emit_config_line RESTART_WINDOW "${RESTART_WINDOW:-600}"
    emit_config_line MAX_RESTARTS "${MAX_RESTARTS:-10}"
    emit_config_line CLEAN_RESET "${CLEAN_RESET:-600}"
    emit_config_line OUTPUT_MISS_GRACE "${OUTPUT_MISS_GRACE:-3}"
    emit_config_line WAYLAND_REROUTE_GRACE "${WAYLAND_REROUTE_GRACE:-60}"
    emit_config_line WAYLAND_REROUTE_SETTLE_TICKS "${WAYLAND_REROUTE_SETTLE_TICKS:-3}"
    emit_config_line WAYLAND_REROUTE_SETTLE_INTERVAL "${WAYLAND_REROUTE_SETTLE_INTERVAL:-4}"
    emit_config_line WAYLAND_CURSOR_ROUTING "${WAYLAND_CURSOR_ROUTING:-auto}"
    emit_config_line WAYLAND_MAP_TIMEOUT "${WAYLAND_MAP_TIMEOUT:-25}"
    emit_config_line WAYLAND_PLACEMENT_VERIFY "${WAYLAND_PLACEMENT_VERIFY:-auto}"
    emit_config_line WAYLAND_PLACEMENT_BAD_TICKS "${WAYLAND_PLACEMENT_BAD_TICKS:-2}"
    emit_config_line WAYLAND_NO_WINDOW_TICKS "${WAYLAND_NO_WINDOW_TICKS:-4}"
    emit_config_line FRIGATE_BIRDSEYE_AUTO_FILL "${FRIGATE_BIRDSEYE_AUTO_FILL:-false}"
    emit_config_line FRIGATE_BIRDSEYE_WIDTH  "${FRIGATE_BIRDSEYE_WIDTH:-}"
    emit_config_line FRIGATE_BIRDSEYE_HEIGHT "${FRIGATE_BIRDSEYE_HEIGHT:-}"
    emit_config_line FRIGATE_BIRDSEYE_MARGIN "${FRIGATE_BIRDSEYE_MARGIN:-80}"
    emit_config_line FRIGATE_BIRDSEYE_MATCH_PATTERN "${FRIGATE_BIRDSEYE_MATCH_PATTERN:-}"
    emit_config_line FRIGATE_BIRDSEYE_EXTENSION_DIR "${FRIGATE_BIRDSEYE_EXTENSION_DIR:-}"
    emit_config_line FRIGATE_DARK_MODE "${FRIGATE_DARK_MODE:-}"
    emit_config_line FRIGATE_THEME "${FRIGATE_THEME:-}"
    emit_config_line FRIGATE_THEME_STORAGE_KEY "${FRIGATE_THEME_STORAGE_KEY:-frigate-ui-theme}"
    emit_config_line FRIGATE_COLOR_STORAGE_KEY "${FRIGATE_COLOR_STORAGE_KEY:-frigate-ui-color-scheme}"
    emit_config_line CHROME_VIA_JSMPEG "${CHROME_VIA_JSMPEG:-auto}"
    emit_config_line DEVTOOLS_AUTO_OPEN "${DEVTOOLS_AUTO_OPEN:-false}"
    emit_config_line DEVTOOLS_REMOTE_PORT "${DEVTOOLS_REMOTE_PORT:-}"
    emit_config_line LOCK_FILE "${LOCK_FILE:-/var/lock/kiosk-monitor.lock}"
    emit_config_line INSTALL_DIR "${INSTALL_DIR:-/usr/local/bin}"
    emit_config_line SERVICE_PATH "${SERVICE_PATH:-/etc/systemd/system/kiosk-monitor.service}"
    emit_config_line BASE_URL "${BASE_URL:-$DEFAULT_BASE_URL}"
    emit_config_line LOG_MAX_BYTES "${LOG_MAX_BYTES:-2097152}"
    emit_config_line LOG_ROTATE_KEEP "${LOG_ROTATE_KEEP:-1}"
  } > "$tmp"
  install -m 0644 "$tmp" "$target"
  rm -f "$tmp"
}

render_config_file() {
  # Initial seed: write a concise sample; user can flesh out later
  local target="$CONFIG_FILE"
  local tmp
  mkdir -p "$CONFIG_DIR"
  tmp=$(mktemp)
  {
    cat <<'EOF'
# kiosk-monitor configuration
# Minimum: set MODE and URL. For dual-display, set MODE2/URL2/OUTPUT2.
EOF
    emit_config_line GUI_USER "${GUI_USER:-}"
    emit_config_line MODE     "${MODE:-chrome}"
    emit_config_line URL      "${URL:-$DEFAULT_URL}"
    emit_config_line OUTPUT   "${OUTPUT:-}"
    emit_config_line MODE2    "${MODE2:-}"
    emit_config_line URL2     "${URL2:-}"
    emit_config_line OUTPUT2  "${OUTPUT2:-}"
    cat <<'EOF'
# Optional tuning: run `kiosk-monitor --reconfig` to persist the full list of options.
# Docs: https://github.com/extremeshok/kiosk-monitor#readme
EOF
  } > "$tmp"
  install -m 0644 "$tmp" "$target"
  rm -f "$tmp"
}

set_or_append_conf_value() {
  local key=$1 value=$2 target=$3
  local quoted replacement
  quoted=$(quote_config_value "$value")
  replacement=$(printf '%s=%s' "$key" "$quoted" | sed -e 's/[&|\\]/\\&/g')
  if grep -q "^${key}=" "$target" 2>/dev/null; then
    sed -i "s|^${key}=.*|${replacement}|" "$target"
  else
    printf '%s=%s\n' "$key" "$quoted" >> "$target"
  fi
}

ensure_config_file() {
  local url_override=$1 gui_override=$2 mode_override=$3
  local output_override=$4 mode2_override=$5 url2_override=$6 output2_override=$7
  local target="$CONFIG_FILE"
  mkdir -p "$CONFIG_DIR"
  [ -f "$target" ] || render_config_file
  [ -n "$url_override" ]     && set_or_append_conf_value URL      "$url_override"     "$target"
  [ -n "$gui_override" ]     && set_or_append_conf_value GUI_USER "$gui_override"     "$target"
  [ -n "$mode_override" ]    && set_or_append_conf_value MODE     "$mode_override"    "$target"
  [ -n "$output_override" ]  && set_or_append_conf_value OUTPUT   "$output_override"  "$target"
  [ -n "$mode2_override" ]   && set_or_append_conf_value MODE2    "$mode2_override"   "$target"
  [ -n "$url2_override" ]    && set_or_append_conf_value URL2     "$url2_override"    "$target"
  [ -n "$output2_override" ] && set_or_append_conf_value OUTPUT2  "$output2_override" "$target"
  return 0
}

ensure_apt_dependencies() {
  # Installs any missing runtime prerequisites via apt-get. Safe to call more
  # than once; skips work when everything is present. Invoked from install/
  # update paths and can be disabled with --skip-apt.
  require_root
  command -v apt-get >/dev/null 2>&1 || {
    echo "apt-get not found; skipping dependency install." >&2
    return 0
  }

  # cmd → package (apt package that provides the command)
  declare -A pkg_for=(
    [curl]=curl
    [grim]=grim
    [wlr-randr]=wlr-randr
    [wlrctl]=wlrctl
    [python3]=python3
    [whiptail]=whiptail
    [flock]=util-linux
    [sha256sum]=coreutils
    [xwd]=x11-apps
    [xset]=x11-xserver-utils
    [xrandr]=x11-xserver-utils
    [wmctrl]=wmctrl
  )

  # chromium / vlc: any of several commands satisfies the dep; install
  # package only if none of them are present.
  local bin has_chromium="no" has_vlc="no"
  for bin in chromium chromium-browser google-chrome; do
    command -v "$bin" >/dev/null 2>&1 && { has_chromium="yes"; break; }
  done
  [ "$has_chromium" = "no" ] && pkg_for[chromium]=chromium

  for bin in vlc cvlc; do
    command -v "$bin" >/dev/null 2>&1 && { has_vlc="yes"; break; }
  done
  [ "$has_vlc" = "no" ] && pkg_for[vlc]=vlc

  local -a to_install=()
  local cmd pkg
  for cmd in "${!pkg_for[@]}"; do
    command -v "$cmd" >/dev/null 2>&1 && continue
    pkg="${pkg_for[$cmd]}"
    case " ${to_install[*]:-} " in *" $pkg "*) ;; *) to_install+=( "$pkg" ) ;; esac
  done

  if [ "${#to_install[@]}" -eq 0 ]; then
    echo "All required packages are already installed."
    return 0
  fi

  echo "Installing missing dependencies via apt: ${to_install[*]}"
  # refresh apt index if it's older than 24 hours
  local cache_age=99999
  if [ -f /var/cache/apt/pkgcache.bin ]; then
    cache_age=$(( $(date +%s) - $(stat -c %Y /var/cache/apt/pkgcache.bin 2>/dev/null || echo 0) ))
  fi
  if [ "$cache_age" -gt 86400 ]; then
    echo "Refreshing apt index…"
    apt-get update -qq || echo "Warning: apt-get update failed; continuing with cached index." >&2
  fi
  if ! DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends "${to_install[@]}"; then
    echo "Error: apt-get install failed for: ${to_install[*]}" >&2
    echo "Install them manually and re-run." >&2
    return 1
  fi
  echo "Dependency install complete."
  return 0
}

install_self() {
  require_root
  need_cmd systemctl; need_cmd install

  local url_override="" gui_override="" mode_override=""
  local output_override="" mode2_override="" url2_override="" output2_override=""
  local autostart="yes" skip_apt="no" jsmpeg_override=""
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --url)        shift; url_override="${1:-}";      [ -n "$url_override" ]     || { echo 'Error: --url requires a value' >&2; exit 1; } ;;
      --url2)       shift; url2_override="${1:-}";     [ -n "$url2_override" ]    || { echo 'Error: --url2 requires a value' >&2; exit 1; } ;;
      --mode)       shift; mode_override="${1:-}";     [ -n "$mode_override" ]    || { echo 'Error: --mode requires a value' >&2; exit 1; }
                    mode_override=$(printf '%s' "$mode_override" | tr '[:upper:]' '[:lower:]')
                    case "$mode_override" in chromium|chrome) mode_override="chrome" ;; esac ;;
      --mode2)      shift; mode2_override="${1:-}";    [ -n "$mode2_override" ]   || { echo 'Error: --mode2 requires a value' >&2; exit 1; }
                    mode2_override=$(printf '%s' "$mode2_override" | tr '[:upper:]' '[:lower:]')
                    case "$mode2_override" in chromium|chrome) mode2_override="chrome" ;; esac ;;
      --output)     shift; output_override="${1:-}";   [ -n "$output_override" ]  || { echo 'Error: --output requires a value' >&2; exit 1; } ;;
      --output2)    shift; output2_override="${1:-}";  [ -n "$output2_override" ] || { echo 'Error: --output2 requires a value' >&2; exit 1; } ;;
      --browser)    shift; mode_override="${1:-}";     # legacy alias
                    case "$mode_override" in chromium|chrome) mode_override="chrome" ;; vlc|VLC) mode_override="vlc" ;; esac ;;
      --gui-user|--user) shift; gui_override="${1:-}"; [ -n "$gui_override" ]     || { echo 'Error: --gui-user requires a value' >&2; exit 1; } ;;
      --no-start)   autostart="no" ;;
      --skip-apt)   skip_apt="yes" ;;
      --chrome-via-jsmpeg)      jsmpeg_override="true"  ;;
      --no-chrome-via-jsmpeg)   jsmpeg_override="false" ;;
      --auto-chrome-via-jsmpeg) jsmpeg_override="auto"  ;;
      --base-url)   shift; BASE_URL="${1:-}";          [ -n "$BASE_URL" ]         || { echo 'Error: --base-url requires a value' >&2; exit 1; } ;;
      *) printf 'Error: unknown install option %s\n' "$1" >&2; usage; exit 1 ;;
    esac
    shift
  done
  # Surface the override before ensure_config_file writes the conf so the
  # value lands in the on-disk config (the function also reads CHROME_VIA_JSMPEG
  # from env if present and re-emits it).
  if [ -n "$jsmpeg_override" ]; then
    CHROME_VIA_JSMPEG="$jsmpeg_override"
  fi

  if [ "$skip_apt" = "no" ]; then
    ensure_apt_dependencies || exit 1
  fi

  local effective_gui
  if [ -n "$gui_override" ]; then
    GUI_USER="$gui_override"; effective_gui="$gui_override"
  else
    auto_detect_gui_user || { echo 'Unable to detect desktop user; pass --gui-user' >&2; exit 1; }
    effective_gui="$GUI_USER"
  fi
  local gui_uid; gui_uid=$(id -u "$effective_gui")
  local runtime_dir="/run/user/$gui_uid"
  local wayland_display=""
  if [ -d "$runtime_dir" ]; then
    local socket
    for socket in "$runtime_dir"/wayland-*; do
      [ -S "$socket" ] || continue
      case "$socket" in *.lock) continue ;; esac
      wayland_display=$(basename "$socket"); break
    done
  fi
  [ -z "$wayland_display" ] && wayland_display="wayland-0"

  local resolved_script script_dir
  resolved_script=$(readlink -f "${BASH_SOURCE[0]:-$0}" 2>/dev/null || printf '%s' "${BASH_SOURCE[0]:-$0}")
  script_dir=$(dirname "$resolved_script")

  mkdir -p "$INSTALL_DIR"
  ensure_script_installed "$resolved_script" "$INSTALL_DIR/kiosk-monitor"
  install_bash_completion "$script_dir"

  mkdir -p "$CONFIG_DIR"
  if [ ! -f "$CONFIG_DIR/kiosk-monitor.conf.sample" ] && [ -f "$script_dir/kiosk-monitor.conf.sample" ]; then
    install -m 0644 "$script_dir/kiosk-monitor.conf.sample" "$CONFIG_DIR/kiosk-monitor.conf.sample"
  fi
  ensure_config_file "$url_override" "$gui_override" "$mode_override" \
                     "$output_override" "$mode2_override" "$url2_override" "$output2_override"

  local service_dependency=""
  local dep
  if dep=$(tailscaled_dependency_unit); then service_dependency="$dep"; fi
  write_service_unit "$effective_gui" "$runtime_dir" "$wayland_display" "$SERVICE_PATH" "$service_dependency"
  systemctl daemon-reload
  if [ "$autostart" = "yes" ]; then
    systemctl enable --now kiosk-monitor.service
    echo 'kiosk-monitor installed and started.'
  else
    systemctl enable kiosk-monitor.service
    echo 'kiosk-monitor installed (service enabled but not started).'
  fi
}

download_component() {
  local source=$1 destination=$2 mode=${3:-0644} tmp
  need_cmd curl; need_cmd install
  tmp=$(mktemp)
  if ! curl -fsSL --connect-timeout 10 --max-time 60 "${BASE_URL%/}/$source" -o "$tmp"; then
    printf 'Error: failed to download %s from %s\n' "$source" "$BASE_URL" >&2
    rm -f "$tmp"; return 1
  fi
  case "$source" in
    *.sh)
      if ! head -1 "$tmp" | grep -q '^#!'; then
        echo "Error: downloaded $source is not a shell script (bad shebang)" >&2
        rm -f "$tmp"; return 1
      fi
      ;;
  esac
  if [ ! -s "$tmp" ]; then
    echo "Error: downloaded $source is empty" >&2
    rm -f "$tmp"; return 1
  fi
  install -m "$mode" "$tmp" "$destination"
  rm -f "$tmp"
  return 0
}

fetch_remote_version() {
  need_cmd curl
  local tmp ver=""
  tmp=$(mktemp)
  if curl -fsSL --connect-timeout 10 --max-time 30 "${BASE_URL%/}/kiosk-monitor.sh" -o "$tmp" 2>/dev/null; then
    ver=$(grep -m1 '^SCRIPT_VERSION=' "$tmp" | sed -E 's/^SCRIPT_VERSION="?([^"]+)"?.*$/\1/')
  fi
  rm -f "$tmp"
  printf '%s\n' "$ver"
}

update_self() {
  require_root
  need_cmd systemctl; need_cmd install
  local gui_override="" mode_override="" suppress_restart="no"
  local source_mode="remote" check_only="no" force_install="no" skip_apt="no"
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --gui-user|--user) shift; gui_override="${1:-}"; [ -n "$gui_override" ] || { echo 'Error: --gui-user requires a value' >&2; exit 1; } ;;
      --mode)       shift; mode_override="${1:-}"; mode_override=$(printf '%s' "$mode_override" | tr '[:upper:]' '[:lower:]')
                    case "$mode_override" in chromium|chrome) mode_override="chrome" ;; esac ;;
      --browser)    shift; mode_override="${1:-}"; case "$mode_override" in chromium|chrome) mode_override="chrome" ;; vlc|VLC) mode_override="vlc" ;; esac ;;
      --no-restart) suppress_restart="yes" ;;
      --local)      source_mode="local" ;;
      --check)      check_only="yes" ;;
      --force)      force_install="yes" ;;
      --skip-apt)   skip_apt="yes" ;;
      --base-url)   shift; BASE_URL="${1:-}"; [ -n "$BASE_URL" ] || { echo 'Error: --base-url requires a value' >&2; exit 1; } ;;
      *) printf 'Error: unknown update option %s\n' "$1" >&2; usage; exit 1 ;;
    esac
    shift
  done

  # --- remote version check ---
  local remote_ver=""
  if [ "$source_mode" = "remote" ] || [ "$check_only" = "yes" ]; then
    echo "Checking $BASE_URL for newer kiosk-monitor…"
    remote_ver=$(fetch_remote_version 2>/dev/null) || true
    if [ -n "$remote_ver" ]; then
      printf 'Installed : %s\n' "$SCRIPT_VERSION"
      printf 'Remote    : %s\n' "$remote_ver"
    else
      printf 'Installed : %s\n' "$SCRIPT_VERSION"
      printf 'Remote    : (unknown — fetch failed)\n'
      if [ "$check_only" = "yes" ]; then exit 1; fi
      if [ "$source_mode" = "remote" ] && [ "$force_install" != "yes" ]; then
        echo 'Use --force to attempt install anyway, or --local to install from this file.' >&2
        exit 1
      fi
    fi
    if [ "$check_only" = "yes" ]; then
      if [ -z "$remote_ver" ] || [ "$remote_ver" = "$SCRIPT_VERSION" ]; then
        echo 'Up to date.'
      else
        echo 'Update available.'
      fi
      exit 0
    fi
    if [ "$source_mode" = "remote" ] && [ -n "$remote_ver" ] \
       && [ "$remote_ver" = "$SCRIPT_VERSION" ] && [ "$force_install" != "yes" ]; then
      echo 'Already at the latest version. Use --force to reinstall.'
      exit 0
    fi
  fi

  if [ "$skip_apt" = "no" ]; then
    ensure_apt_dependencies || exit 1
  fi

  local was_active="no"
  systemctl is-active --quiet kiosk-monitor.service && was_active="yes"

  local effective_gui
  if [ -n "$gui_override" ]; then
    GUI_USER="$gui_override"; effective_gui="$gui_override"
  else
    auto_detect_gui_user || { echo 'Unable to detect desktop user; pass --gui-user' >&2; exit 1; }
    effective_gui="$GUI_USER"
  fi
  local gui_uid; gui_uid=$(id -u "$effective_gui")
  local runtime_dir="/run/user/$gui_uid"
  local wayland_display=""
  if [ -d "$runtime_dir" ]; then
    local socket
    for socket in "$runtime_dir"/wayland-*; do
      [ -S "$socket" ] || continue
      case "$socket" in *.lock) continue ;; esac
      wayland_display=$(basename "$socket"); break
    done
  fi
  [ -z "$wayland_display" ] && wayland_display="wayland-0"

  mkdir -p "$INSTALL_DIR" "$CONFIG_DIR"

  if [ "$source_mode" = "remote" ]; then
    echo "Downloading kiosk-monitor.sh from $BASE_URL…"
    download_component kiosk-monitor.sh         "$INSTALL_DIR/kiosk-monitor"            0755 || exit 1
    rm -f "$INSTALL_DIR/kiosk-monitor.sh"
    echo "Downloading kiosk-monitor.conf.sample…"
    download_component kiosk-monitor.conf.sample "$CONFIG_DIR/kiosk-monitor.conf.sample" 0644 || true
    # Use an empty script_dir so install_bash_completion falls through to
    # the remote download path.
    install_bash_completion /nonexistent
  else
    local resolved_script script_dir
    resolved_script=$(readlink -f "${BASH_SOURCE[0]:-$0}" 2>/dev/null || printf '%s' "${BASH_SOURCE[0]:-$0}")
    script_dir=$(dirname "$resolved_script")
    ensure_script_installed "$resolved_script" "$INSTALL_DIR/kiosk-monitor"
    install_bash_completion "$script_dir"
    if [ -f "$script_dir/kiosk-monitor.conf.sample" ]; then
      install -m 0644 "$script_dir/kiosk-monitor.conf.sample" "$CONFIG_DIR/kiosk-monitor.conf.sample"
    fi
  fi

  [ -n "$mode_override" ] && ensure_config_file "" "" "$mode_override" "" "" "" ""

  local service_dependency=""
  local dep
  if dep=$(tailscaled_dependency_unit); then service_dependency="$dep"; fi
  write_service_unit "$effective_gui" "$runtime_dir" "$wayland_display" "$SERVICE_PATH" "$service_dependency"
  systemctl daemon-reload

  local new_ver
  new_ver=$("$INSTALL_DIR/kiosk-monitor" --version 2>/dev/null || echo "$SCRIPT_VERSION")
  if [ "$was_active" = "yes" ] && [ "$suppress_restart" = "no" ]; then
    systemctl restart kiosk-monitor.service
    echo "kiosk-monitor updated to $new_ver and restarted."
  else
    echo "kiosk-monitor updated to $new_ver."
  fi
}

remove_self() {
  require_root; need_cmd systemctl
  local purge="no"
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --purge) purge="yes" ;;
      *) printf 'Error: unknown remove option %s\n' "$1" >&2; usage; exit 1 ;;
    esac
    shift
  done
  if systemctl list-unit-files --no-legend | awk '{print $1}' | grep -qx 'kiosk-monitor.service'; then
    systemctl stop kiosk-monitor.service 2>/dev/null || true
    systemctl disable kiosk-monitor.service 2>/dev/null || true
  fi
  rm -f "$SERVICE_PATH"
  rm -f "$INSTALL_DIR/kiosk-monitor.sh" "$INSTALL_DIR/kiosk-monitor"
  rm -f /etc/bash_completion.d/kiosk-monitor
  if [ "$purge" = "yes" ]; then
    rm -f "$CONFIG_FILE"
    [ -d "$CONFIG_DIR" ] && rmdir "$CONFIG_DIR" 2>/dev/null || true
  fi
  systemctl daemon-reload
  echo 'kiosk-monitor removed.'
}

reconfigure_self() {
  require_root
  if [ -f "$CONFIG_FILE" ]; then
    # shellcheck disable=SC1090
    . "$CONFIG_FILE"
  fi
  write_effective_config_file "$CONFIG_FILE"
  echo "kiosk-monitor configuration written to $CONFIG_FILE."
}

# ----------------------------------------------------------------------
# Interactive TUI (whiptail)
# ----------------------------------------------------------------------
_wt_run() {
  # Runs whiptail, isolating its stdout (menu results) from stderr (UI).
  # Returns whiptail's exit code; caller inspects $? to detect Cancel/ESC.
  local rc
  set +e
  "$@" 3>&1 1>&2 2>&3
  rc=$?
  set -e
  return $rc
}

_wt_term_cols() {
  # Terminal columns with sensible fallback; `stty` is the most reliable
  # source inside whiptail contexts where `tput cols` can return 0.
  local c=""
  c=$(stty size 2>/dev/null | awk '{print $2}')
  [ -z "$c" ] && c=$(tput cols 2>/dev/null || true)
  [ -z "$c" ] && c="${COLUMNS:-80}"
  [ "$c" -lt 40 ] 2>/dev/null && c=80
  printf '%d\n' "$c"
}

_wt_fit_menu_width() {
  # args: requested_width tag1 desc1 [tag2 desc2 ...]
  # Returns the caller's hint widened to fit the longest tag+description,
  # clamped to the terminal. Prevents truncation when a label (e.g. a URL)
  # exceeds the caller's chosen width.
  local requested=$1; shift
  local max_term; max_term=$(( $(_wt_term_cols) - 4 ))
  local max_tag=0 max_desc=0 tag desc
  while [ "$#" -gt 1 ]; do
    tag=$1 desc=$2; shift 2
    [ "${#tag}"  -gt "$max_tag"  ] && max_tag=${#tag}
    [ "${#desc}" -gt "$max_desc" ] && max_desc=${#desc}
  done
  # whiptail menu layout: tag column (max_tag + 2) + description + borders/padding (~10)
  local needed=$(( max_tag + max_desc + 12 ))
  local width=$requested
  [ "$needed" -gt "$width"   ] && width=$needed
  [ "$width"  -gt "$max_term" ] && width=$max_term
  [ "$width"  -lt 60          ] && width=60
  printf '%d\n' "$width"
}

_wt_menu() {
  # title, prompt, height, width, list-height, then tag/description pairs
  local title=$1 prompt=$2 h=$3 w=$4 lh=$5
  shift 5
  w=$(_wt_fit_menu_width "$w" "$@")
  _wt_run whiptail --title "$title" --menu "$prompt" "$h" "$w" "$lh" "$@"
}

_wt_input() {
  local title=$1 prompt=$2 default=$3
  local w=78
  local max_term; max_term=$(( $(_wt_term_cols) - 4 ))
  local needed=$(( ${#default} + 8 ))
  [ "$needed" -gt "$w"        ] && w=$needed
  [ "$w"      -gt "$max_term" ] && w=$max_term
  [ "$w"      -lt 60          ] && w=60
  _wt_run whiptail --title "$title" --inputbox "$prompt" 10 "$w" "$default"
}

_wt_yesno() {
  local title=$1 prompt=$2 default=${3:-yes}
  local flag=""
  [ "$default" = "no" ] && flag="--defaultno"
  set +e
  whiptail --title "$title" --yesno $flag "$prompt" 10 70
  local rc=$?
  set -e
  return $rc
}

# ======================================================================
# TUI state (script-scope so submenus can mutate without juggling globals).
# ======================================================================
TUI_MODE=""; TUI_URL=""; TUI_OUTPUT=""; TUI_RES=""; TUI_ROT=""
TUI_MODE2=""; TUI_URL2=""; TUI_OUTPUT2=""; TUI_RES2=""; TUI_ROT2=""
TUI_FRIGATE_DARK=""; TUI_FRIGATE_THEME=""; TUI_FRIGATE_AUTOFILL=""
TUI_FRIGATE_WIDTH=""; TUI_FRIGATE_HEIGHT=""; TUI_FRIGATE_MARGIN=""
TUI_CHROME_VIA_JSMPEG=""
TUI_GUI_USER=""
TUI_HEALTH_INTERVAL=""; TUI_SCREEN_DELAY=""; TUI_STALL_RETRIES=""
TUI_VLC_STALL_RETRIES=""; TUI_HEALTH_RETRIES=""
TUI_MIN_UPTIME=""; TUI_SESSION_WAIT=""; TUI_WAYLAND_WAIT=""
TUI_LOG_MAX_BYTES=""; TUI_LOG_ROTATE_KEEP=""
TUI_PROFILE_TMPFS=""; TUI_PROFILE_SYNC_BACK=""; TUI_PREWARM=""
TUI_VLC_LOOP=""; TUI_VLC_NO_AUDIO=""; TUI_VLC_NETWORK_CACHING=""
TUI_DIRTY="no"
declare -a TUI_OUTPUT_TAGS=()

_tui_load_config() {
  if [ -f "$CONFIG_FILE" ]; then
    # shellcheck disable=SC1090
    . "$CONFIG_FILE"
  fi
  TUI_MODE="${MODE:-chrome}";        TUI_URL="${URL:-}";        TUI_OUTPUT="${OUTPUT:-}"
  TUI_RES="${FORCE_RESOLUTION:-}";   TUI_ROT="${FORCE_ROTATION:-}"
  TUI_MODE2="${MODE2:-}";            TUI_URL2="${URL2:-}";      TUI_OUTPUT2="${OUTPUT2:-}"
  TUI_RES2="${FORCE_RESOLUTION_2:-}"; TUI_ROT2="${FORCE_ROTATION_2:-}"
  TUI_FRIGATE_DARK="${FRIGATE_DARK_MODE:-}"
  TUI_FRIGATE_THEME="${FRIGATE_THEME:-}"
  TUI_FRIGATE_AUTOFILL="${FRIGATE_BIRDSEYE_AUTO_FILL:-false}"
  TUI_FRIGATE_WIDTH="${FRIGATE_BIRDSEYE_WIDTH:-}"
  TUI_FRIGATE_HEIGHT="${FRIGATE_BIRDSEYE_HEIGHT:-}"
  TUI_FRIGATE_MARGIN="${FRIGATE_BIRDSEYE_MARGIN:-80}"
  TUI_CHROME_VIA_JSMPEG="${CHROME_VIA_JSMPEG:-auto}"
  TUI_GUI_USER="${GUI_USER:-}"
  TUI_HEALTH_INTERVAL="${HEALTH_INTERVAL:-30}"
  TUI_SCREEN_DELAY="${SCREEN_DELAY:-120}"
  TUI_STALL_RETRIES="${STALL_RETRIES:-3}"
  TUI_VLC_STALL_RETRIES="${VLC_STALL_RETRIES:-6}"
  TUI_HEALTH_RETRIES="${HEALTH_RETRIES:-6}"
  TUI_MIN_UPTIME="${MIN_UPTIME_BEFORE_START:-60}"
  TUI_SESSION_WAIT="${GUI_SESSION_WAIT_TIMEOUT:-300}"
  TUI_WAYLAND_WAIT="${WAYLAND_READY_TIMEOUT:-300}"
  TUI_LOG_MAX_BYTES="${LOG_MAX_BYTES:-2097152}"
  TUI_LOG_ROTATE_KEEP="${LOG_ROTATE_KEEP:-1}"
  TUI_PROFILE_TMPFS="${PROFILE_TMPFS:-false}"
  TUI_PROFILE_SYNC_BACK="${PROFILE_SYNC_BACK:-false}"
  TUI_PREWARM="${PREWARM_ENABLED:-true}"
  TUI_VLC_LOOP="${VLC_LOOP:-true}"
  TUI_VLC_NO_AUDIO="${VLC_NO_AUDIO:-false}"
  TUI_VLC_NETWORK_CACHING="${VLC_NETWORK_CACHING:-}"
  TUI_DIRTY="no"
}

_tui_probe_outputs() {
  if [ -z "${GUI_USER:-}" ] || [ "$GUI_USER" = "root" ]; then
    auto_detect_gui_user 2>/dev/null || true
  fi
  if [ -n "${GUI_USER:-}" ] && [ "$GUI_USER" != "root" ]; then
    GUI_UID=$(id -u "$GUI_USER" 2>/dev/null || echo 0)
    : "${XDG_RUNTIME_DIR:=/run/user/$GUI_UID}"
    export XDG_RUNTIME_DIR
    if [ -z "${WAYLAND_DISPLAY:-}" ] && [ -d "$XDG_RUNTIME_DIR" ]; then
      local sock
      for sock in "$XDG_RUNTIME_DIR"/wayland-*; do
        case "$sock" in *.lock) continue ;; esac
        [ -S "$sock" ] && { WAYLAND_DISPLAY=$(basename "$sock"); export WAYLAND_DISPLAY; break; }
      done
    fi
    refresh_outputs 2>/dev/null || true
  fi
  TUI_OUTPUT_TAGS=( "" "(auto — kiosk-monitor picks)" )
  local name
  for name in "${OUTPUTS_NAMES[@]}"; do
    TUI_OUTPUT_TAGS+=( "$name" "${OUTPUT_GEOMETRY[$name]:-?}" )
  done
}

_tui_bool_toggle() {
  # $1 current value, echoes the flipped value
  case "$1" in true) echo false ;; *) echo true ;; esac
}

_tui_preview_value() {
  # Render a value with "(none)" / "(auto)" substitutes for empty.
  local v="$1" empty="${2:-(none)}"
  if [ -z "$v" ]; then echo "$empty"; else echo "$v"; fi
}

_tui_mode_picker() {
  # args: title, current-value. echoes chosen value, or exit on cancel.
  _wt_menu "$1" "Choose launch mode" 11 60 2 \
    "chrome" "Fullscreen Chromium kiosk" \
    "vlc"    "Fullscreen VLC video player"
}

_tui_rotation_picker() {
  # args: title, current. echoes chosen.
  _wt_menu "$1" "Force the output orientation." 17 60 9 \
    ""            "Do not override" \
    "normal"      "0° (no rotation)" \
    "90"          "90° clockwise" \
    "180"         "180°" \
    "270"         "270° clockwise" \
    "flipped"     "mirrored" \
    "flipped-90"  "mirrored + 90°" \
    "flipped-180" "mirrored + 180°" \
    "flipped-270" "mirrored + 270°"
}

_tui_output_picker() {
  if [ "${#TUI_OUTPUT_TAGS[@]}" -lt 2 ]; then
    _wt_input "$1" "Output name (e.g. HDMI-A-1), blank = auto:" "$2"
  else
    _wt_menu "$1" "Which display?" 16 70 8 "${TUI_OUTPUT_TAGS[@]}"
  fi
}

_tui_edit_instance() {
  # args: id (1 or 2), vref_mode, vref_url, vref_output, vref_res, vref_rot
  local id=$1
  # shellcheck disable=SC2034  # referenced via nameref
  local -n m=$2 u=$3 o=$4 r=$5 rot=$6
  while true; do
    local m_disp; m_disp=$(_tui_preview_value "$m" "(not set)")
    local u_disp; u_disp=$(_tui_preview_value "$u" "(not set)")
    local o_disp; o_disp=$(_tui_preview_value "$o" "(auto)")
    local r_disp; r_disp=$(_tui_preview_value "$r" "(compositor default)")
    local rot_disp; rot_disp=$(_tui_preview_value "$rot" "(compositor default)")
    local choice
    choice=$(_wt_menu "Instance $id" "Edit instance-$id settings. Pick a field to change, or Back to return." 17 72 7 \
      "mode"       "$m_disp" \
      "url"        "$u_disp" \
      "output"     "$o_disp" \
      "resolution" "$r_disp" \
      "rotation"   "$rot_disp" \
      "back"       "Return to the main menu") || return 0
    case "$choice" in
      mode)
        local v; v=$(_tui_mode_picker "Instance $id — mode") || continue
        m="$v"; TUI_DIRTY="yes" ;;
      url)
        local v; v=$(_wt_input "Instance $id — URL" "URL for chrome, or stream path for VLC:" "$u") || continue
        u="$v"; TUI_DIRTY="yes" ;;
      output)
        local v; v=$(_tui_output_picker "Instance $id — output" "$o") || continue
        o="$v"; TUI_DIRTY="yes" ;;
      resolution)
        local v; v=$(_wt_input "Instance $id — force resolution" \
          "WxH or WxH@Hz (blank = leave alone):" "$r") || continue
        r="$v"; TUI_DIRTY="yes" ;;
      rotation)
        local v; v=$(_tui_rotation_picker "Instance $id — force rotation") || continue
        rot="$v"; TUI_DIRTY="yes" ;;
      back) return 0 ;;
    esac
  done
}

_tui_edit_instance2() {
  while true; do
    local enabled_label
    if [ -n "$TUI_MODE2" ]; then
      enabled_label="enabled ($TUI_MODE2 → $(_tui_preview_value "$TUI_URL2" "not set"))"
    else
      enabled_label="disabled"
    fi
    local choice
    choice=$(_wt_menu "Instance 2" "Second display configuration." 13 68 4 \
      "toggle" "Enable / disable instance 2 — $enabled_label" \
      "edit"   "Edit mode / URL / output / resolution / rotation" \
      "back"   "Return to the main menu" \
      "help"   "About dual-display") || return 0
    case "$choice" in
      toggle)
        if [ -n "$TUI_MODE2" ]; then
          TUI_MODE2=""; TUI_URL2=""; TUI_OUTPUT2=""; TUI_RES2=""; TUI_ROT2=""
        else
          TUI_MODE2="chrome"
          [ -z "$TUI_URL2" ] && TUI_URL2="$TUI_URL"
        fi
        TUI_DIRTY="yes" ;;
      edit)
        if [ -z "$TUI_MODE2" ]; then
          whiptail --title "Instance 2" --msgbox "Enable instance 2 first." 10 50
          continue
        fi
        _tui_edit_instance 2 TUI_MODE2 TUI_URL2 TUI_OUTPUT2 TUI_RES2 TUI_ROT2 ;;
      help)
        whiptail --title "Instance 2" --scrolltext --msgbox \
"Dual-display is tested end-to-end on both Wayland (labwc) and X11
(Chromium on one HDMI and VLC RTSP on the other, both
kiosk-fullscreen, both supervised independently).

On Wayland fullscreen windows are placed on the requested output by
moving the pointer there before each launch (wlrctl + labwc placement
policy cursor). Labwc window rules are still written for decoration /
taskbar behavior and as a backup for non-fullscreen windows.

On X11 each instance is routed after launch, and re-verified on
every health-check tick, using wmctrl: the fullscreen state is
dropped, the window is moved into the target output rectangle,
then fullscreen is re-added. This works around EWMH window
managers (openbox, mutter, kwin) that fullscreen to the monitor
the window is currently on at request time, which on a cold boot
is always the primary output, and catches VLC's --loop behaviour
of recreating the video window on every RTSP reconnect.

Single-instance setups with automatic output selection leave the
compositor config untouched; setting an explicit OUTPUT still writes a
labwc rule so the window lands on that monitor." 24 72 ;;
      back) return 0 ;;
    esac
  done
}

_tui_edit_frigate() {
  while true; do
    local size_disp
    if [ -n "$TUI_FRIGATE_WIDTH" ] || [ -n "$TUI_FRIGATE_HEIGHT" ]; then
      size_disp="$(_tui_preview_value "$TUI_FRIGATE_WIDTH" auto)x$(_tui_preview_value "$TUI_FRIGATE_HEIGHT" auto) (fixed)"
    else
      size_disp="auto (viewport minus ${TUI_FRIGATE_MARGIN}px margin)"
    fi
    local choice
    choice=$(_wt_menu "Frigate helper" \
"Tweaks applied by the injected Chrome extension when the URL points at Frigate." 20 72 8 \
      "dark"     "Dark mode: $(_tui_preview_value "$TUI_FRIGATE_DARK" smart-default)" \
      "theme"    "Colour theme: $(_tui_preview_value "$TUI_FRIGATE_THEME" smart-default)" \
      "autofill" "Birdseye auto-fill: $TUI_FRIGATE_AUTOFILL" \
      "jsmpeg"   "Chrome → JSMpeg (bypass MSE): $(_tui_preview_value "$TUI_CHROME_VIA_JSMPEG" auto)" \
      "size"     "Birdseye grid size: $size_disp" \
      "margin"   "Auto-size margin: ${TUI_FRIGATE_MARGIN}px" \
      "back"     "Return to the main menu") || return 0
    case "$choice" in
      dark)
        local v; v=$(_wt_menu "Dark mode" "Force Frigate's theme." 12 60 4 \
          ""      "Smart default (based on URL)" \
          "None"  "Explicitly leave unchanged" \
          "Light" "Force light theme" \
          "Dark"  "Force dark theme") || continue
        TUI_FRIGATE_DARK="$v"; TUI_DIRTY="yes" ;;
      theme)
        local v; v=$(_wt_menu "Colour theme" "Force Frigate's colour theme." 17 60 8 \
          ""              "Smart default (based on URL)" \
          "None"          "Explicitly leave unchanged" \
          "Default"       "Frigate default" \
          "Blue"          "Blue accent" \
          "Green"         "Green accent" \
          "Nord"          "Nord palette" \
          "Red"           "Red accent" \
          "High Contrast" "High-contrast theme") || continue
        TUI_FRIGATE_THEME="$v"; TUI_DIRTY="yes" ;;
      autofill)
        TUI_FRIGATE_AUTOFILL=$(_tui_bool_toggle "$TUI_FRIGATE_AUTOFILL")
        TUI_DIRTY="yes" ;;
      jsmpeg)
        # Tri-state picker. "auto" probes Frigate at startup for
        # birdseye.restream:true; "true"/"false" force the shim on/off.
        local v
        v=$(_wt_menu "Chrome → JSMpeg" \
"Inject the kiosk-monitor extension's MAIN-world shim that makes Frigate's React WebUI pick JSMpeg instead of MSE — bypasses the Chromium 147 chunk-demuxer freeze on Birdseye (issue #1). Leaves Frigate's birdseye.restream config untouched, so VLC/HomeKit RTSP keeps working." 16 72 4 \
          "auto"  "Auto: probe Frigate; enable if birdseye.restream=true (default)" \
          "true"  "Force on:  always inject the shim" \
          "false" "Force off: never inject the shim") || continue
        TUI_CHROME_VIA_JSMPEG="$v"; TUI_DIRTY="yes" ;;
      size)
        local w h
        w=$(_wt_input "Birdseye width" "Grid width in pixels (blank = auto from viewport):" "$TUI_FRIGATE_WIDTH") || continue
        h=$(_wt_input "Birdseye height" "Grid height in pixels (blank = auto from viewport):" "$TUI_FRIGATE_HEIGHT") || continue
        TUI_FRIGATE_WIDTH="$w"; TUI_FRIGATE_HEIGHT="$h"; TUI_DIRTY="yes" ;;
      margin)
        local v; v=$(_wt_input "Birdseye margin" "Pixels trimmed from each axis when auto-sizing:" "$TUI_FRIGATE_MARGIN") || continue
        TUI_FRIGATE_MARGIN="$v"; TUI_DIRTY="yes" ;;
      back) return 0 ;;
    esac
  done
}

_tui_edit_timing() {
  while true; do
    local choice
    choice=$(_wt_menu "Timing & restart" "Watchdog cadence and restart thresholds." 20 72 11 \
      "health"      "Health-check interval: ${TUI_HEALTH_INTERVAL}s" \
      "screen"      "Screen-freeze check delay: ${TUI_SCREEN_DELAY}s" \
      "stall"       "Screen-stall retries (chrome): ${TUI_STALL_RETRIES}" \
      "vlcstall"    "Screen-stall retries (vlc):    ${TUI_VLC_STALL_RETRIES}" \
      "fail"        "HTTP health-fail retries: ${TUI_HEALTH_RETRIES}" \
      "uptime"      "Minimum system uptime before start: ${TUI_MIN_UPTIME}s" \
      "session"     "GUI session wait timeout: ${TUI_SESSION_WAIT}s" \
      "wayland"     "Wayland/labwc ready timeout: ${TUI_WAYLAND_WAIT}s" \
      "back"        "Return to the main menu") || return 0
    case "$choice" in
      health)   TUI_HEALTH_INTERVAL=$(_wt_input "Health interval (seconds)" "Seconds between watchdog ticks:" "$TUI_HEALTH_INTERVAL") || continue; TUI_DIRTY="yes" ;;
      screen)   TUI_SCREEN_DELAY=$(_wt_input "Screen delay (seconds)" "Grace period before freeze detection kicks in:" "$TUI_SCREEN_DELAY") || continue; TUI_DIRTY="yes" ;;
      stall)    TUI_STALL_RETRIES=$(_wt_input "Chrome stall retries" "Identical-frame hashes before restarting chrome:" "$TUI_STALL_RETRIES") || continue; TUI_DIRTY="yes" ;;
      vlcstall) TUI_VLC_STALL_RETRIES=$(_wt_input "VLC stall retries" "Identical-frame hashes before restarting VLC:" "$TUI_VLC_STALL_RETRIES") || continue; TUI_DIRTY="yes" ;;
      fail)     TUI_HEALTH_RETRIES=$(_wt_input "Health retries" "Failed HTTP probes before restarting:" "$TUI_HEALTH_RETRIES") || continue; TUI_DIRTY="yes" ;;
      uptime)   TUI_MIN_UPTIME=$(_wt_input "Min uptime (seconds)" "Wait until system uptime \u2265 N seconds:" "$TUI_MIN_UPTIME") || continue; TUI_DIRTY="yes" ;;
      session)  TUI_SESSION_WAIT=$(_wt_input "Session wait timeout" "Seconds to wait for a loginctl session:" "$TUI_SESSION_WAIT") || continue; TUI_DIRTY="yes" ;;
      wayland)  TUI_WAYLAND_WAIT=$(_wt_input "Wayland wait timeout" "Seconds to wait for labwc + wayland socket:" "$TUI_WAYLAND_WAIT") || continue; TUI_DIRTY="yes" ;;
      back) return 0 ;;
    esac
  done
}

_tui_edit_profile_logs() {
  while true; do
    local choice
    choice=$(_wt_menu "Profile & logging" "Log rotation, Chromium profile, VLC options, prewarm." 18 72 9 \
      "logmax"    "Log max bytes: $TUI_LOG_MAX_BYTES" \
      "logkeep"   "Rotate keep (.1 file): $TUI_LOG_ROTATE_KEEP" \
      "tmpfs"     "Profile in tmpfs: $TUI_PROFILE_TMPFS" \
      "syncback"  "Profile sync back on exit: $TUI_PROFILE_SYNC_BACK" \
      "prewarm"   "Prewarm binaries/profile: $TUI_PREWARM" \
      "vlcloop"   "VLC --loop: $TUI_VLC_LOOP" \
      "vlcmute"   "VLC --no-audio: $TUI_VLC_NO_AUDIO" \
      "vlccache"  "VLC network-caching (ms): $(_tui_preview_value "$TUI_VLC_NETWORK_CACHING" default)" \
      "back"      "Return to the main menu") || return 0
    case "$choice" in
      logmax)   TUI_LOG_MAX_BYTES=$(_wt_input "Log max bytes" "Truncate /dev/shm/kiosk.log once it exceeds N bytes:" "$TUI_LOG_MAX_BYTES") || continue; TUI_DIRTY="yes" ;;
      logkeep)  TUI_LOG_ROTATE_KEEP=$(_wt_input "Log rotate keep" "Keep N previous copies (.1):" "$TUI_LOG_ROTATE_KEEP") || continue; TUI_DIRTY="yes" ;;
      tmpfs)    TUI_PROFILE_TMPFS=$(_tui_bool_toggle "$TUI_PROFILE_TMPFS"); TUI_DIRTY="yes" ;;
      syncback) TUI_PROFILE_SYNC_BACK=$(_tui_bool_toggle "$TUI_PROFILE_SYNC_BACK"); TUI_DIRTY="yes" ;;
      prewarm)  TUI_PREWARM=$(_tui_bool_toggle "$TUI_PREWARM"); TUI_DIRTY="yes" ;;
      vlcloop)  TUI_VLC_LOOP=$(_tui_bool_toggle "$TUI_VLC_LOOP"); TUI_DIRTY="yes" ;;
      vlcmute)  TUI_VLC_NO_AUDIO=$(_tui_bool_toggle "$TUI_VLC_NO_AUDIO"); TUI_DIRTY="yes" ;;
      vlccache) TUI_VLC_NETWORK_CACHING=$(_wt_input "VLC network caching" "Milliseconds (blank = VLC default; raise for flaky RTSP):" "$TUI_VLC_NETWORK_CACHING") || continue; TUI_DIRTY="yes" ;;
      back) return 0 ;;
    esac
  done
}

_tui_edit_in_editor() {
  local editor=${EDITOR:-nano}
  command -v "$editor" >/dev/null 2>&1 || editor="nano"
  command -v "$editor" >/dev/null 2>&1 || editor="vi"
  whiptail --title "Edit config" --msgbox \
"About to open $CONFIG_FILE in $editor.
Save and exit to return here — values will be re-read." 11 70
  clear
  "$editor" "$CONFIG_FILE"
  _tui_load_config
}

_tui_write_all() {
  mkdir -p "$CONFIG_DIR"
  [ -f "$CONFIG_FILE" ] || render_config_file
  local cf=$CONFIG_FILE
  set_or_append_conf_value MODE                        "$TUI_MODE"                 "$cf"
  set_or_append_conf_value URL                         "$TUI_URL"                  "$cf"
  set_or_append_conf_value OUTPUT                      "$TUI_OUTPUT"               "$cf"
  set_or_append_conf_value FORCE_RESOLUTION            "$TUI_RES"                  "$cf"
  set_or_append_conf_value FORCE_ROTATION              "$TUI_ROT"                  "$cf"
  set_or_append_conf_value MODE2                       "$TUI_MODE2"                "$cf"
  set_or_append_conf_value URL2                        "$TUI_URL2"                 "$cf"
  set_or_append_conf_value OUTPUT2                     "$TUI_OUTPUT2"              "$cf"
  set_or_append_conf_value FORCE_RESOLUTION_2          "$TUI_RES2"                 "$cf"
  set_or_append_conf_value FORCE_ROTATION_2            "$TUI_ROT2"                 "$cf"
  set_or_append_conf_value FRIGATE_DARK_MODE           "$TUI_FRIGATE_DARK"         "$cf"
  set_or_append_conf_value FRIGATE_THEME               "$TUI_FRIGATE_THEME"        "$cf"
  set_or_append_conf_value FRIGATE_BIRDSEYE_AUTO_FILL  "$TUI_FRIGATE_AUTOFILL"     "$cf"
  set_or_append_conf_value FRIGATE_BIRDSEYE_WIDTH      "$TUI_FRIGATE_WIDTH"        "$cf"
  set_or_append_conf_value FRIGATE_BIRDSEYE_HEIGHT     "$TUI_FRIGATE_HEIGHT"       "$cf"
  set_or_append_conf_value FRIGATE_BIRDSEYE_MARGIN     "$TUI_FRIGATE_MARGIN"       "$cf"
  set_or_append_conf_value CHROME_VIA_JSMPEG           "$TUI_CHROME_VIA_JSMPEG"    "$cf"
  set_or_append_conf_value GUI_USER                    "$TUI_GUI_USER"             "$cf"
  set_or_append_conf_value HEALTH_INTERVAL             "$TUI_HEALTH_INTERVAL"      "$cf"
  set_or_append_conf_value SCREEN_DELAY                "$TUI_SCREEN_DELAY"         "$cf"
  set_or_append_conf_value STALL_RETRIES               "$TUI_STALL_RETRIES"        "$cf"
  set_or_append_conf_value VLC_STALL_RETRIES           "$TUI_VLC_STALL_RETRIES"    "$cf"
  set_or_append_conf_value HEALTH_RETRIES              "$TUI_HEALTH_RETRIES"       "$cf"
  set_or_append_conf_value MIN_UPTIME_BEFORE_START     "$TUI_MIN_UPTIME"           "$cf"
  set_or_append_conf_value GUI_SESSION_WAIT_TIMEOUT    "$TUI_SESSION_WAIT"         "$cf"
  set_or_append_conf_value WAYLAND_READY_TIMEOUT       "$TUI_WAYLAND_WAIT"         "$cf"
  set_or_append_conf_value LOG_MAX_BYTES               "$TUI_LOG_MAX_BYTES"        "$cf"
  set_or_append_conf_value LOG_ROTATE_KEEP             "$TUI_LOG_ROTATE_KEEP"      "$cf"
  set_or_append_conf_value PROFILE_TMPFS               "$TUI_PROFILE_TMPFS"        "$cf"
  set_or_append_conf_value PROFILE_SYNC_BACK           "$TUI_PROFILE_SYNC_BACK"    "$cf"
  set_or_append_conf_value PREWARM_ENABLED             "$TUI_PREWARM"              "$cf"
  set_or_append_conf_value VLC_LOOP                    "$TUI_VLC_LOOP"             "$cf"
  set_or_append_conf_value VLC_NO_AUDIO                "$TUI_VLC_NO_AUDIO"         "$cf"
  set_or_append_conf_value VLC_NETWORK_CACHING         "$TUI_VLC_NETWORK_CACHING"  "$cf"
  TUI_DIRTY="no"
}

_tui_service_installed() {
  command -v systemctl >/dev/null 2>&1 || return 1
  [ -f "$SERVICE_PATH" ] || return 1
  systemctl list-unit-files --no-legend 2>/dev/null \
    | awk '{print $1}' | grep -qx 'kiosk-monitor.service'
}

_tui_service_state_label() {
  # Short label like "installed, enabled, running" for menu display.
  if ! _tui_service_installed; then
    printf 'not installed\n'; return 0
  fi
  local parts="installed"
  if systemctl is-enabled --quiet kiosk-monitor.service 2>/dev/null; then
    parts="$parts, enabled at boot"
  else
    parts="$parts, disabled at boot"
  fi
  if systemctl is-active --quiet kiosk-monitor.service 2>/dev/null; then
    parts="$parts, running"
  else
    parts="$parts, stopped"
  fi
  printf '%s\n' "$parts"
}

_tui_service_install_unit() {
  # Write + daemon-reload the unit file. Uses the TUI's GUI_USER for User=.
  local gui="${TUI_GUI_USER:-${GUI_USER:-}}"
  if [ -z "$gui" ] || [ "$gui" = "root" ]; then
    auto_detect_gui_user 2>/dev/null || true
    gui="${GUI_USER:-}"
  fi
  if [ -z "$gui" ] || [ "$gui" = "root" ]; then
    whiptail --title "Install service" --msgbox \
"Could not detect a desktop user.
Set GUI_USER under 'timing' / config first (or run
'sudo kiosk-monitor --install --gui-user NAME' from a terminal)." 12 70
    return 1
  fi
  local uid; uid=$(id -u "$gui" 2>/dev/null || echo "")
  if [ -z "$uid" ]; then
    whiptail --title "Install service" --msgbox \
"User '$gui' does not exist on this system." 10 60
    return 1
  fi
  local runtime_dir="/run/user/$uid" wayland_display="" sock
  for sock in "$runtime_dir"/wayland-*; do
    [ -S "$sock" ] || continue
    case "$sock" in *.lock) continue ;; esac
    wayland_display=$(basename "$sock"); break
  done
  [ -z "$wayland_display" ] && wayland_display="wayland-0"
  local dep=""; dep=$(tailscaled_dependency_unit 2>/dev/null || true)
  write_service_unit "$gui" "$runtime_dir" "$wayland_display" "$SERVICE_PATH" "$dep"
  systemctl daemon-reload
  return 0
}

_tui_service_menu() {
  while true; do
    local label; label=$(_tui_service_state_label)
    local choice
    choice=$(_wt_menu "Service" "kiosk-monitor systemd service — $label" 17 78 9 \
      "status"   "Show detailed service status" \
      "install"  "Install + enable at boot + start now" \
      "enable"   "Enable at boot (no start)" \
      "disable"  "Disable at boot (leaves it running if started)" \
      "start"    "Start the service now" \
      "stop"     "Stop the service now" \
      "restart"  "Restart now (apply current config)" \
      "logs"     "Show last 40 log lines" \
      "back"     "Return to the main menu") || return 0
    case "$choice" in
      status)
        local out
        if _tui_service_installed; then
          out=$(systemctl status kiosk-monitor.service --no-pager --lines=0 2>&1 | head -12)
        else
          out="kiosk-monitor.service is not installed.
Use 'install' above to create the systemd unit and enable auto-start on boot."
        fi
        whiptail --title "Service status" --scrolltext --msgbox "$out" 20 78 ;;
      install)
        _wt_yesno "Install service" \
"Write /etc/systemd/system/kiosk-monitor.service, enable it on boot,
and start it now. This is the same as running --install from the CLI.
Proceed?" || continue
        if _tui_service_install_unit; then
          systemctl enable --now kiosk-monitor.service 2>&1
          whiptail --title "Installed" --msgbox \
"Service installed, enabled at boot, and started." 10 70
        fi ;;
      enable)
        _tui_service_installed || { _tui_service_install_unit || continue; }
        systemctl enable kiosk-monitor.service >/dev/null 2>&1
        whiptail --title "Enabled" --msgbox "Service will start automatically on boot." 10 70 ;;
      disable)
        _tui_service_installed || { whiptail --title "Not installed" --msgbox "Nothing to disable." 10 50; continue; }
        systemctl disable kiosk-monitor.service >/dev/null 2>&1
        whiptail --title "Disabled" --msgbox "Service will no longer auto-start on boot." 10 70 ;;
      start)
        _tui_service_installed || { _tui_service_install_unit || continue; }
        systemctl start kiosk-monitor.service 2>&1
        whiptail --title "Started" --msgbox "Service started." 10 50 ;;
      stop)
        _tui_service_installed || { whiptail --title "Not installed" --msgbox "Nothing to stop." 10 50; continue; }
        systemctl stop kiosk-monitor.service 2>&1
        whiptail --title "Stopped" --msgbox "Service stopped." 10 50 ;;
      restart)
        _tui_service_installed || { _tui_service_install_unit || continue; }
        systemctl restart kiosk-monitor.service 2>&1
        whiptail --title "Restarted" --msgbox "Service restarted (current config applied)." 10 60 ;;
      logs)
        local logs
        logs=$(journalctl -u kiosk-monitor.service --no-pager -n 40 2>&1 || echo "journalctl unavailable")
        whiptail --title "Last 40 log lines" --scrolltext --msgbox "$logs" 24 100 ;;
      back) return 0 ;;
    esac
  done
}

_tui_apply_now() {
  # Save (if dirty) + restart the service. Stay in the TUI.
  if [ "$TUI_DIRTY" = "yes" ]; then
    _tui_write_all
  fi
  if ! _tui_service_installed; then
    if _wt_yesno "Install service" \
"kiosk-monitor is not yet installed as a systemd service.
Install it now (enable at boot + start)?"; then
      _tui_service_install_unit || return 0
      systemctl enable --now kiosk-monitor.service 2>&1
      whiptail --title "Installed" --msgbox \
"Service installed, enabled at boot, and running with the new config." 10 70
      return 0
    fi
    whiptail --title "Saved" --msgbox \
"Configuration saved to $CONFIG_FILE.
The service is not installed, so nothing was (re)started." 11 70
    return 0
  fi
  if systemctl is-active --quiet kiosk-monitor.service; then
    systemctl restart kiosk-monitor.service 2>&1
    whiptail --title "Applied" --msgbox \
"Saved and restarted — new config is live." 10 60
  else
    systemctl start kiosk-monitor.service 2>&1
    whiptail --title "Applied" --msgbox \
"Saved and started — new config is live." 10 60
  fi
}

_tui_save_and_exit() {
  if [ "$TUI_DIRTY" = "no" ]; then
    whiptail --title "Save" --msgbox "No pending changes to save." 10 50
    return 0
  fi
  _tui_write_all
  whiptail --title "Saved" --msgbox "Configuration written to $CONFIG_FILE." 10 70
  _tui_offer_restart
  return 1   # tell the caller the main loop should exit
}

_tui_offer_restart() {
  command -v systemctl >/dev/null 2>&1 || return 0
  if ! _tui_service_installed; then
    if _wt_yesno "Install service" \
"kiosk-monitor is not yet installed as a systemd service.
Install it now (enable at boot + start)?"; then
      _tui_service_install_unit || return 0
      systemctl enable --now kiosk-monitor.service 2>&1
    fi
    return 0
  fi
  local was_active="no"
  systemctl is-active --quiet kiosk-monitor.service && was_active="yes"
  local prompt
  if [ "$was_active" = "yes" ]; then
    prompt="Service is running. Restart it to apply the new config?"
  else
    prompt="Service is not running. Start it now?"
  fi
  if _wt_yesno "Apply" "$prompt"; then
    if [ "$was_active" = "yes" ]; then
      systemctl restart kiosk-monitor.service
    else
      systemctl start kiosk-monitor.service
    fi
  fi
}

# Interactive wrapper around discover_frigate_streams. Walks the
# operator through: pick a Frigate / go2rtc URL → optional RTSP port
# override → run the discovery → show the full output in a msgbox →
# if streams were found, offer a radiolist to pick one → assign it to
# instance 1 or 2 with MODE=vlc. Single-step flows for everything that
# doesn't need a sub-prompt; nothing irreversible without
# confirmation. Surfaced from the main menu entry "discover".
_tui_discover_streams() {
  # Default URL: peel http(s)://host:port off whatever the operator has
  # already typed for either instance — that's usually a Frigate web
  # URL waiting to be replaced with an RTSP URL.
  local default_url=""
  case "${TUI_URL:-}" in
    http://*|https://*) default_url=$TUI_URL ;;
    *) case "${TUI_URL2:-}" in
         http://*|https://*) default_url=$TUI_URL2 ;;
       esac ;;
  esac
  default_url=$(printf '%s' "$default_url" | sed -E 's|^(https?://[^/]+).*|\1|')

  local frigate_url rtsp_port
  frigate_url=$(_wt_input "Discover streams — server URL" \
    "Frigate web URL or standalone go2rtc URL (probes /api/go2rtc/streams → /api/config → /api/streams in that order):" \
    "$default_url") || return 0
  if [ -z "$frigate_url" ]; then
    whiptail --title "Discover streams" --msgbox "URL required — cancelled." 8 60
    return 0
  fi

  rtsp_port=$(_wt_input "Discover streams — RTSP port override (optional)" \
    "External RTSP port. Leave blank to use whatever Frigate reports in its config — but for Dockerised Frigate the external port is often mapped (e.g. :30060 → internal :8554), so you may need to override here." \
    "") || return 0

  # Probe. Capture stdout + stderr together so the user sees the full
  # context (banner, port source, NOTEs, stream list) in one msgbox.
  local out rc
  set +e
  if [ -n "$rtsp_port" ]; then
    out=$(discover_frigate_streams "$frigate_url" --rtsp-port "$rtsp_port" 2>&1)
  else
    out=$(discover_frigate_streams "$frigate_url" 2>&1)
  fi
  rc=$?
  set -e

  # Always show the full output. Lets the operator see the diagnostic
  # context (Docker port-mapping NOTE, credentials NOTE, source of the
  # RTSP port) — and on failure, the multi-probe error explanation.
  local box_title="Discovery result"
  [ "$rc" -ne 0 ] && box_title="Discovery failed (exit $rc)"
  whiptail --title "$box_title" --msgbox "$out" 24 100 || true

  [ "$rc" -eq 0 ] || return 0

  # Pull rtsp:// URLs out of the captured output so we can offer them in
  # a radiolist. Lines we want look like `  rtsp://host:port/streamname`
  # (two-space indent matches what the python emitter prints).
  local -a stream_urls=()
  local line
  while IFS= read -r line; do
    case "$line" in
      "  rtsp://"*) stream_urls+=("${line#  }") ;;
    esac
  done <<<"$out"
  # Discovery succeeded but no streams parsed (e.g. an empty-streams
  # path that exited 0 — defensive): nothing to assign, just bail.
  if [ "${#stream_urls[@]}" -eq 0 ]; then
    return 0
  fi
  # The python emitter prints each stream once in the "Available streams"
  # block AND once in the "Suggested kiosk-monitor.conf snippet" block.
  # Dedup so the radiolist isn't doubled.
  local -A seen=()
  local -a unique_urls=()
  for line in "${stream_urls[@]}"; do
    [ -n "${seen[$line]:-}" ] && continue
    seen[$line]=1
    unique_urls+=("$line")
  done
  if [ "${#unique_urls[@]}" -eq 0 ]; then
    return 0
  fi

  # Build the radiolist; pre-select the first stream.
  local -a radio_items=()
  local i=1 select_state
  for line in "${unique_urls[@]}"; do
    if [ "$i" -eq 1 ]; then select_state="on"; else select_state="off"; fi
    radio_items+=("url-$i" "$line" "$select_state")
    i=$((i + 1))
  done

  local picked
  picked=$(_wt_run whiptail --title "Pick a stream" --radiolist \
    "Select an RTSP URL to assign to an instance (or Cancel to leave config unchanged):" \
    20 110 "${#unique_urls[@]}" "${radio_items[@]}") || return 0
  [ -n "$picked" ] || return 0
  local picked_idx="${picked#url-}"
  local picked_url="${unique_urls[$((picked_idx - 1))]}"

  # Which instance? Show the current URL in each option so the operator
  # can see what they're overwriting.
  local target
  target=$(_wt_menu "Apply to which instance?" \
    "Set MODE=vlc + URL on the chosen instance. The URL above will be embedded into kiosk-monitor.conf when you Save or Apply." \
    14 80 3 \
    "1"      "Instance 1 — current: $(_tui_preview_value "$TUI_URL" "(unset)")" \
    "2"      "Instance 2 — current: $(_tui_preview_value "$TUI_URL2" "(unset)")" \
    "cancel" "Don't apply — just close") || return 0
  case "$target" in
    1)
      TUI_MODE="vlc"
      TUI_URL="$picked_url"
      TUI_DIRTY="yes"
      whiptail --title "Applied" --msgbox \
        "Instance 1 set to:\n  MODE=vlc\n  URL=$picked_url\n\nUse 'Apply' or 'Save' from the main menu to write it to $CONFIG_FILE." 14 80 || true
      ;;
    2)
      TUI_MODE2="vlc"
      TUI_URL2="$picked_url"
      TUI_DIRTY="yes"
      whiptail --title "Applied" --msgbox \
        "Instance 2 set to:\n  MODE2=vlc\n  URL2=$picked_url\n\nUse 'Apply' or 'Save' from the main menu to write it to $CONFIG_FILE." 14 80 || true
      ;;
    cancel|*) ;;
  esac
}

# _tui_doctor: run the same read-only diagnostic the `kiosk-monitor
# --doctor` CLI runs, capture its output, and show it in a whiptail
# msgbox. Forked as a subprocess so the doctor's setup_instances /
# refresh_outputs / _resolve_chrome_via_jsmpeg_auto calls don't
# clobber any TUI in-memory state. Doctor reads the on-disk config —
# if the operator has unsaved edits, we offer to Save first so the
# probe reflects what would actually run.
_tui_doctor() {
  if [ "$TUI_DIRTY" = "yes" ]; then
    if _wt_yesno "Unsaved changes" \
      "Doctor reads the on-disk config — your in-memory TUI edits won't be probed. Save them now and continue?" \
      yes; then
      _tui_write_all
      TUI_DIRTY="no"
    fi
  fi
  local self out rc
  self=$(readlink -f "${BASH_SOURCE[0]:-$0}" 2>/dev/null || printf '%s' "${BASH_SOURCE[0]:-$0}")
  whiptail --title "Doctor" --infobox "Running diagnostic checks…" 7 60
  set +e
  out=$("$self" --config "$CONFIG_FILE" --doctor 2>&1)
  rc=$?
  set -e
  local box_title="Doctor"
  [ "$rc" -ne 0 ] && box_title="Doctor (exit $rc — issues found)"
  # Pad to a roomy box so the operator can scan the summary line and
  # the per-check breadcrumbs side-by-side; msgbox auto-scrolls long
  # output via PageUp/PageDown.
  whiptail --title "$box_title" --msgbox "$out" 28 110 || true
}

_tui_main_menu() {
  local inst1_label inst2_label frig_label adv_label svc_label
  while true; do
    inst1_label="$TUI_MODE @ $(_tui_preview_value "$TUI_OUTPUT" auto) → $(_tui_preview_value "$TUI_URL" not-set)"
    if [ -n "$TUI_MODE2" ]; then
      inst2_label="$TUI_MODE2 @ $(_tui_preview_value "$TUI_OUTPUT2" auto) → $(_tui_preview_value "$TUI_URL2" not-set)"
    else
      inst2_label="disabled"
    fi
    frig_label="dark=$(_tui_preview_value "$TUI_FRIGATE_DARK" auto), theme=$(_tui_preview_value "$TUI_FRIGATE_THEME" auto), autofill=$TUI_FRIGATE_AUTOFILL, jsmpeg=$TUI_CHROME_VIA_JSMPEG"
    adv_label="interval=${TUI_HEALTH_INTERVAL}s, stall=${TUI_STALL_RETRIES}/${TUI_VLC_STALL_RETRIES}"
    svc_label=$(_tui_service_state_label)

    local dirty_marker=""
    [ "$TUI_DIRTY" = "yes" ] && dirty_marker=" *"
    local choice
    choice=$(_wt_menu "kiosk-monitor ${SCRIPT_VERSION}${dirty_marker}" \
      "Main menu — pick an area to edit, or save and apply." 24 78 14 \
      "instance1"  "Instance 1:  $inst1_label" \
      "instance2"  "Instance 2:  $inst2_label" \
      "frigate"    "Frigate helper:  $frig_label" \
      "timing"     "Timing & restart thresholds:  $adv_label" \
      "profile"    "Profile / logging / VLC options" \
      "service"    "Service:  $svc_label" \
      "discover"   "Discover Frigate / go2rtc RTSP streams" \
      "doctor"     "Run read-only diagnostic checks (--doctor)" \
      "editor"     "Open $CONFIG_FILE in \$EDITOR" \
      "reload"     "Reload config file (discard in-memory edits)" \
      "apply"      "Save and restart the service (stay in menu)" \
      "save"       "Save changes and exit" \
      "quit"       "Discard changes and exit") || return 0
    case "$choice" in
      instance1) _tui_edit_instance 1 TUI_MODE TUI_URL TUI_OUTPUT TUI_RES TUI_ROT ;;
      instance2) _tui_edit_instance2 ;;
      frigate)   _tui_edit_frigate ;;
      timing)    _tui_edit_timing ;;
      profile)   _tui_edit_profile_logs ;;
      service)   _tui_service_menu ;;
      discover)  _tui_discover_streams ;;
      doctor)    _tui_doctor ;;
      editor)    _tui_edit_in_editor ;;
      reload)
        _tui_load_config
        whiptail --title "Reloaded" --msgbox "Re-read $CONFIG_FILE into memory." 10 60 ;;
      apply)
        _tui_apply_now ;;
      save)
        _tui_save_and_exit && continue
        return 0 ;;
      quit)
        if [ "$TUI_DIRTY" = "yes" ]; then
          if _wt_yesno "Discard changes?" "You have unsaved changes. Discard them and exit?" no; then
            return 0
          else
            continue
          fi
        fi
        return 0 ;;
    esac
  done
}

configure_self() {
  require_root
  if ! command -v whiptail >/dev/null 2>&1; then
    echo "Error: whiptail not installed. Run: sudo apt install whiptail" >&2
    exit 1
  fi
  _tui_load_config
  _tui_probe_outputs
  _tui_main_menu
}

logs_self() {
  need_cmd journalctl
  local follow="yes" lines=200
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --no-follow|-n)  follow="no" ;;
      --follow|-f)     follow="yes" ;;
      --lines)         shift; lines="${1:-200}" ;;
      --lines=*)       lines="${1#--lines=}" ;;
      --all)           lines="all" ;;
      *) printf 'Error: unknown logs option %s\n' "$1" >&2; usage; exit 1 ;;
    esac
    shift
  done
  local -a cmd=( journalctl -u kiosk-monitor.service --no-pager )
  case "$lines" in all|0) ;; *) cmd+=( -n "$lines" ) ;; esac
  [ "$follow" = "yes" ] && cmd+=( -f )
  exec "${cmd[@]}"
}

status_self() {
  printf 'kiosk-monitor version: %s\n' "$SCRIPT_VERSION"
  printf 'Config file:           %s\n' "$CONFIG_FILE"
  printf 'Desktop user (config): %s\n' "${GUI_USER:-auto-detect}"
  printf '\nInstance 1:\n'
  printf '  mode        : %s\n' "${MODE:-unset}"
  printf '  url         : %s\n' "${URL:-unset}"
  printf '  output      : %s\n' "${OUTPUT:-(auto)}"
  printf '  resolution  : %s\n' "${FORCE_RESOLUTION:-(compositor)}"
  printf '  rotation    : %s\n' "${FORCE_ROTATION:-(compositor)}"
  if [ -n "${MODE2:-}" ]; then
    printf '\nInstance 2:\n'
    printf '  mode        : %s\n' "$MODE2"
    printf '  url         : %s\n' "${URL2:-unset}"
    printf '  output      : %s\n' "${OUTPUT2:-(auto)}"
    printf '  resolution  : %s\n' "${FORCE_RESOLUTION_2:-(compositor)}"
    printf '  rotation    : %s\n' "${FORCE_ROTATION_2:-(compositor)}"
  else
    printf '\nInstance 2: disabled\n'
  fi
  if [ "$MODE" = "chrome" ] || { [ -n "${MODE2:-}" ] && [ "${MODE2:-}" = "chrome" ]; }; then
    printf '\nFrigate helper:\n'
    printf '  dark-mode         : %s\n' "${FRIGATE_DARK_MODE:-(none)}"
    printf '  theme             : %s\n' "${FRIGATE_THEME:-(none)}"
    printf '  birdseye autofill : %s\n' "${FRIGATE_BIRDSEYE_AUTO_FILL:-false}"
    printf '  chrome-via-jsmpeg : %s\n' "${CHROME_VIA_JSMPEG:-auto}"
    if [ -n "${FRIGATE_BIRDSEYE_WIDTH:-}" ] || [ -n "${FRIGATE_BIRDSEYE_HEIGHT:-}" ]; then
      printf '  birdseye size     : %sx%s (fixed)\n' "${FRIGATE_BIRDSEYE_WIDTH:-auto}" "${FRIGATE_BIRDSEYE_HEIGHT:-auto}"
    else
      printf '  birdseye size     : auto (viewport minus %spx margin)\n' "${FRIGATE_BIRDSEYE_MARGIN:-80}"
    fi
  fi
  if [ -n "${LOG:-}" ] && [ -f "$LOG" ]; then
    local lsize
    lsize=$(stat -c %s "$LOG" 2>/dev/null || echo 0)
    printf '\nLog file:   %s (%s bytes; cap %s)\n' "$LOG" "$lsize" "${LOG_MAX_BYTES:-2097152}"
  fi
  status_runtime_health
  echo
  if command -v systemctl >/dev/null 2>&1; then
    systemctl status kiosk-monitor.service --no-pager 2>/dev/null || true
  fi
}

# _state_get: one key from the runtime snapshot. Parsed with awk rather
# than sourced — status may run as root and the snapshot lives in a
# world-writable tmpfs directory; treating it as data, not shell, keeps
# that boundary clean. Never fails: the snapshot can be deleted between
# the caller's -f check and this read (watchdog exiting), and under
# set -e a non-zero awk would abort --status mid-output.
_state_get() {
  awk -F= -v k="$1" '$1==k{print $2; exit}' "$2" 2>/dev/null || true
}

# status_runtime_health: the watchdog's own per-tick snapshot (see
# write_runtime_state), so --status reflects what is actually on the
# screens.
status_runtime_health() {
  local sf="${STATE_FILE:-/dev/shm/kiosk-monitor.state}"
  printf '\nRuntime health:\n'
  if [ ! -f "$sf" ]; then
    printf '  (no watchdog snapshot at %s — service not running, or pre-6.14 version)\n' "$sf"
    return 0
  fi
  local st_time st_ids now age id verdict window target actual fails stall mode marker
  st_time=$(_state_get "STATE_TIME" "$sf")
  st_ids=$(_state_get "STATE_IDS" "$sf")
  [[ "$st_time" =~ ^[0-9]+$ ]] || st_time=0
  now=$(date +%s)
  age=$((now - st_time))
  if [ "$age" -gt "$(( ${HEALTH_INTERVAL:-30} * 3 ))" ] || [ "$age" -lt 0 ]; then
    printf '  snapshot is STALE (%ss old — watchdog stopped updating it)\n' "$age"
  else
    printf '  snapshot age: %ss\n' "$age"
  fi
  for id in $st_ids; do
    mode=$(_state_get "STATE_${id}_MODE" "$sf")
    verdict=$(_state_get "STATE_${id}_VERDICT" "$sf")
    window=$(_state_get "STATE_${id}_WINDOW" "$sf")
    target=$(_state_get "STATE_${id}_TARGET" "$sf")
    actual=$(_state_get "STATE_${id}_ACTUAL" "$sf")
    fails=$(_state_get "STATE_${id}_HEALTH_FAILS" "$sf")
    stall=$(_state_get "STATE_${id}_STALL" "$sf")
    marker='ok'
    [ "${verdict:-healthy}" != "healthy" ] && marker='!!'
    printf '  [%s] Instance %s (%s @ %s): %s — window %s on %s, health-fails %s, stall %s\n' \
      "$marker" "$id" "${mode:-?}" "${target:-auto}" "${verdict:-unknown}" \
      "${window:-unknown}" "${actual:-unknown}" "${fails:-0}" "${stall:-0}"
  done
  return 0
}

_doctor_check_config_file() {
  if [ -f "$CONFIG_FILE" ]; then
    doctor_ok "config file exists"
  else
    doctor_warn "config file does not exist yet"
  fi
}

# discover_frigate_streams: take a Frigate web URL or a go2rtc HTTP API
# URL and print the RTSP stream URLs the operator can paste into
# kiosk-monitor.conf. Probes the URL in two ways:
#
#   1. <url>/api/config — Frigate's config endpoint. Yields the
#      `go2rtc.streams` block (stream names) and `go2rtc.rtsp.listen`
#      (RTSP port). This is the preferred probe because every Frigate
#      install exposes its config at the same URL as the web UI.
#   2. <url>/api/streams — go2rtc's own streams endpoint. Tried as a
#      fallback when Frigate's config didn't respond — for users
#      pointing the discoverer at a standalone go2rtc instance rather
#      than at Frigate.
#
# Exit codes:
#   0 = at least one stream discovered + printed
#   1 = endpoint unreachable, no streams configured, or parse error
#   2 = usage error (no URL provided)
#
# Surfaced by issue #1 reporter on v6.10.3: the doctor's VLC+HTTP guard
# was telling them to "point at the go2rtc RTSP stream — e.g.
# rtsp://<frigate>:8554/birdseye", but discovering the actual stream
# names and port required curl+jq archaeology. This function turns
# the doctor warning into a copy-pasteable answer.
discover_frigate_streams() {
  # Args:
  #   $1                URL (Frigate web URL OR standalone go2rtc URL)
  #   --rtsp-port N     override the RTSP port advertised in the output;
  #                     useful for Dockerised Frigate where the externally-
  #                     reachable RTSP port is Docker-mapped and differs
  #                     from go2rtc.rtsp.listen reported by Frigate's
  #                     /api/config (e.g. internal :8554 → external :30060).
  local url="" rtsp_port_override=""
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --rtsp-port)
        shift
        [ "$#" -gt 0 ] || { printf 'Error: --rtsp-port requires an integer\n' >&2; return 2; }
        rtsp_port_override=$1
        shift
        ;;
      --rtsp-port=*)
        rtsp_port_override=${1#--rtsp-port=}
        shift
        ;;
      -*)
        printf 'Error: unknown --discover-streams option: %s\n' "$1" >&2
        return 2
        ;;
      *)
        [ -z "$url" ] || { printf 'Error: only one URL allowed\n' >&2; return 2; }
        url=$1
        shift
        ;;
    esac
  done
  if [ -z "$url" ]; then
    printf 'usage: kiosk-monitor --discover-streams <url> [--rtsp-port N]\n' >&2
    printf 'examples:\n' >&2
    printf '  kiosk-monitor --discover-streams http://192.168.1.194:30059\n' >&2
    printf '  kiosk-monitor --discover-streams http://192.168.1.194:5000 --rtsp-port 8554\n' >&2
    return 2
  fi
  if [ -n "$rtsp_port_override" ] && ! [[ "$rtsp_port_override" =~ ^[0-9]+$ ]]; then
    printf 'Error: --rtsp-port must be an integer, got %q\n' "$rtsp_port_override" >&2
    return 2
  fi
  need_cmd curl
  need_cmd python3
  url=${url%/}

  # Probe order matters. Each `|| body=""` swallows curl's non-zero exit
  # (status 22 = HTTP 4xx/5xx, 7 = DNS / connect refused, etc.) so
  # `set -e` doesn't abort before the next fallback runs.
  #
  #   1. <url>/api/go2rtc/streams — Frigate proxies go2rtc's runtime
  #      streams endpoint here. This is the MOST RELIABLE probe
  #      because it shows auto-generated streams (e.g. Birdseye when
  #      `birdseye.restream: true` triggers an internal ffmpeg) that
  #      DON'T appear in `go2rtc.streams` of Frigate's static config.
  #      Discovered the hard way against a live Frigate where /api/config
  #      reported `go2rtc.streams: {}` even though `rtsp://host/birdseye`
  #      was a working stream — kiosk-monitor#1 thread.
  #   2. <url>/api/config — Frigate's main config. Falls back to this
  #      for the RTSP-port hint (`go2rtc.rtsp.listen`) and as a stream
  #      source when /api/go2rtc/streams isn't proxied for some reason
  #      (very old Frigate, non-default reverse-proxy).
  #   3. <url>/api/streams — go2rtc's own endpoint. Used when the user
  #      points the discoverer at a standalone go2rtc instance rather
  #      than at Frigate.
  # Declared together so `cfg_body` is always bound under `set -u`,
  # even when the frigate-proxy branch below doesn't assign to it.
  local body kind
  local cfg_body=""
  body=$(curl -fsSL -m 5 "$url/api/go2rtc/streams" 2>/dev/null) || body=""
  if [ -n "$body" ] && printf '%s' "$body" | python3 -c 'import json,sys; json.loads(sys.stdin.read())' >/dev/null 2>&1; then
    kind=frigate-proxy
  else
    body=$(curl -fsSL -m 5 "$url/api/config" 2>/dev/null) || body=""
    if [ -n "$body" ] && printf '%s' "$body" | python3 -c 'import json,sys; json.loads(sys.stdin.read())' >/dev/null 2>&1; then
      kind=frigate
    else
      body=$(curl -fsSL -m 5 "$url/api/streams" 2>/dev/null) || body=""
      if [ -n "$body" ] && printf '%s' "$body" | python3 -c 'import json,sys; json.loads(sys.stdin.read())' >/dev/null 2>&1; then
        kind=go2rtc
      else
        printf 'Error: none of these probes returned JSON at %s:\n' "$url" >&2
        printf '  - %s/api/go2rtc/streams  (Frigate-proxied go2rtc — usually richest)\n' "$url" >&2
        printf '  - %s/api/config          (Frigate config)\n' "$url" >&2
        printf '  - %s/api/streams         (standalone go2rtc)\n' "$url" >&2
        printf '       Check the host, port, and that Frigate / go2rtc is running.\n' >&2
        return 1
      fi
    fi
  fi

  # When we landed on /api/go2rtc/streams (kind=frigate-proxy) the body
  # is just the streams dict — no rtsp-port hint. Try /api/config in
  # the background to harvest the port, but don't fail if it's missing.
  if [ "$kind" = "frigate-proxy" ]; then
    cfg_body=$(curl -fsSL -m 5 "$url/api/config" 2>/dev/null) || cfg_body=""
  fi

  KM_DISCOVER_URL=$url KM_DISCOVER_KIND=$kind \
  KM_DISCOVER_RTSP_OVERRIDE=$rtsp_port_override \
  KM_DISCOVER_CFG_BODY=$cfg_body \
  python3 -c "$(cat <<'PY'
import json, os, sys
from urllib.parse import urlparse

url       = os.environ["KM_DISCOVER_URL"]
kind      = os.environ["KM_DISCOVER_KIND"]
override  = os.environ.get("KM_DISCOVER_RTSP_OVERRIDE", "") or ""
cfg_body  = os.environ.get("KM_DISCOVER_CFG_BODY", "")
body      = sys.stdin.read()
parsed    = urlparse(url)
host      = parsed.hostname or url

streams   = []
rtsp_port = "8554"   # go2rtc default
rtsp_port_source = "default (go2rtc)"
rtsp_user = ""
rtsp_pass = ""

def parse_listen(listen_str):
    if ":" in listen_str:
        cand = listen_str.rsplit(":", 1)[1].split("/")[0]
        if cand.isdigit():
            return cand
    return None

def harvest_rtsp_meta(cfg):
    """Pull rtsp.listen / username / password + birdseye state out of a
    parsed Frigate /api/config response. Each may be absent."""
    g2 = cfg.get("go2rtc") or {}
    rtsp = g2.get("rtsp") or {}
    bs = cfg.get("birdseye") or {}
    return (
        rtsp.get("listen", "") or "",
        rtsp.get("username", "") or "",
        rtsp.get("password", "") or "",
        sorted((g2.get("streams") or {}).keys()),
        bool(bs.get("enabled")),
        bool(bs.get("restream")),
    )

birdseye_enabled = False
birdseye_restream = False

if kind == "frigate-proxy":
    data    = json.loads(body)
    streams = sorted(data.keys())
    if cfg_body:
        try:
            cfg = json.loads(cfg_body)
            listen, rtsp_user, rtsp_pass, _, birdseye_enabled, birdseye_restream = harvest_rtsp_meta(cfg)
            p = parse_listen(listen)
            if p:
                rtsp_port = p
                rtsp_port_source = "go2rtc.rtsp.listen in Frigate config (internal)"
        except Exception:
            pass
    print("Frigate detected at " + host + ":" + str(parsed.port or 5000) + " (via /api/go2rtc/streams)")
elif kind == "frigate":
    cfg = json.loads(body)
    listen, rtsp_user, rtsp_pass, streams, birdseye_enabled, birdseye_restream = harvest_rtsp_meta(cfg)
    p = parse_listen(listen)
    if p:
        rtsp_port = p
        rtsp_port_source = "go2rtc.rtsp.listen in Frigate config (internal)"
    print("Frigate detected at " + host + ":" + str(parsed.port or 5000) + " (via /api/config; /api/go2rtc/streams unavailable)")
else:  # go2rtc
    data    = json.loads(body)
    streams = sorted(data.keys())
    print("go2rtc detected at " + host + ":" + str(parsed.port or 1984))

if override:
    rtsp_port = override
    rtsp_port_source = "--rtsp-port override"

if not streams:
    print("  no streams configured.")
    if kind in ("frigate", "frigate-proxy"):
        print("  Add streams under go2rtc.streams in Frigate config.yml, or")
        print("  enable birdseye.restream: true if you want Birdseye exposed.")
    sys.exit(1)

print("RTSP port: " + rtsp_port + "  [" + rtsp_port_source + "]")

# Docker port-mapping note: if Frigate's web URL is on a high non-default
# port (anything but 5000) AND the RTSP port we'll suggest is go2rtc's
# default internal :8554, the user is almost certainly running a
# Dockerised Frigate where the external RTSP port is mapped to something
# else. Tell them so they don't try an unreachable rtsp://host:8554 URL.
web_port = parsed.port or 5000
if (kind in ("frigate", "frigate-proxy")
        and not override
        and rtsp_port == "8554"
        and web_port not in (5000,)):
    print()
    print("NOTE: Frigate web is on " + host + ":" + str(web_port) + " (non-default), which usually")
    print("      means Docker port-mapping. The RTSP port reported above (" + rtsp_port + ") is")
    print("      go2rtc's INTERNAL listen port — your externally-reachable RTSP")
    print("      port is whatever you mapped it to. Find it with e.g.")
    print("        docker compose port frigate 8554")
    print("      and re-run with --rtsp-port N to confirm:")
    print("        kiosk-monitor --discover-streams " + url + " --rtsp-port N")

# Credentials embedded in the RTSP URL. Frigate's go2rtc.rtsp.username
# / .password are what VLC needs to authenticate when Frigate has set
# them. URL-encoded conservatively in case the password contains
# reserved characters.
from urllib.parse import quote
def _userinfo():
    if not (rtsp_user and rtsp_pass):
        return ""
    return quote(rtsp_user, safe="") + ":" + quote(rtsp_pass, safe="") + "@"
ui = _userinfo()

if rtsp_user or rtsp_pass:
    print()
    print("NOTE: Frigate config reports RTSP credentials (go2rtc.rtsp.username /")
    print("      .password). The suggested URLs below embed them so kiosk-monitor")
    print("      can connect without modification. Treat the kiosk-monitor.conf")
    print("      copy as sensitive (it's root-owned, but still — credentials live")
    print("      in it).")

print()
print("Available streams:")
for name in streams:
    print("  rtsp://" + ui + host + ":" + rtsp_port + "/" + name)
print()
print("Suggested kiosk-monitor.conf snippet:")
print('  MODE="vlc"')
print('  URL="rtsp://' + ui + host + ":" + rtsp_port + "/" + streams[0] + '"')

# Birdseye + chrome strategy advisory. The MSE chunk-demuxer freeze
# documented in extremeshok/kiosk-monitor#1 is purely a function of
# birdseye.restream:true + chromium-MSE on every hardware combo so far
# tested. Surface the two viable paths so the operator picks based on
# whether RTSP-for-VLC is needed alongside the chrome kiosk.
if kind in ("frigate", "frigate-proxy") and birdseye_enabled:
    print()
    if birdseye_restream:
        print("NOTE: birdseye.restream is currently `true` on this Frigate.")
        print("      Chromium kiosks pointed at " + parsed.scheme + "://" + host + ":" + str(web_port) + "/#birdseye")
        print("      will hit the MSE chunk-demuxer freeze after a few minutes.")
        print("      Two viable fixes (pick one):")
        print("        (a) set `birdseye.restream: false` on Frigate — Chromium then")
        print("            uses Frigate's JSMpeg path (freeze-free); trade-off is")
        print("            rtsp://" + host + ":" + rtsp_port + "/birdseye disappears (per-camera RTSP unaffected).")
        print("        (b) keep restream: true and run kiosk-monitor with")
        print("            CHROME_VIA_JSMPEG=true (or --chrome-via-jsmpeg at install)")
        print("            — kiosk-monitor opens a local jsmpeg.js viewer of")
        print("            ws://" + host + ":" + str(web_port) + "/live/jsmpeg/birdseye directly. VLC's")
        print("            rtsp://" + host + ":" + rtsp_port + "/birdseye keeps working in parallel.")
    else:
        print("NOTE: birdseye.restream is currently `false` on this Frigate. Chromium")
        print("      kiosks pointed at " + parsed.scheme + "://" + host + ":" + str(web_port) + "/#birdseye get the freeze-free")
        print("      JSMpeg path automatically — no kiosk-monitor flag required. If you")
        print("      also want rtsp://" + host + ":" + rtsp_port + "/birdseye for VLC, flip restream to true")
        print("      and enable CHROME_VIA_JSMPEG=true for any Chromium instances.")
PY
)" <<<"$body"
}

# When the VLC+HTTP-URL guard fires for an instance, run the live
# discovery against that URL so the operator sees the actual RTSP
# candidates inline with the warning. Each unique HTTP-shaped VLC URL
# is probed at most once per --doctor invocation. Only used in the
# doctor flow; validate_runtime_config itself stays synchronous so
# startup doesn't hang on a slow Frigate.
_doctor_discover_for_vlc_urls() {
  local id mode url
  local -A seen=()
  for id in 1 2; do
    case "$id" in
      1) mode=$MODE;       url=$URL          ;;
      2) mode=${MODE2:-};  url=${URL2:-}     ;;
    esac
    [ "$mode" = "vlc" ] || continue
    case "$url" in http://*|https://*) ;; *) continue ;; esac
    _url_looks_like_media_for_vlc "$url" && continue
    [ -n "${seen[$url]:-}" ] && continue
    seen[$url]=1
    printf '\nDiscovering go2rtc streams at %s …\n' "$url"
    if ! discover_frigate_streams "$url"; then
      printf '  (could not auto-discover — open %s in a browser to confirm Frigate / go2rtc is reachable)\n' "$url"
    fi
  done
}

# Probe each vlc instance's rtsp:// source for real (same probe the
# watchdog runs). An unreachable stream here is exactly the state that
# used to sit undetected with the desktop on screen, so the doctor calls
# it an error, not a warning.
_doctor_check_vlc_rtsp_streams() {
  local id url
  for id in "${INSTANCES[@]}"; do
    [ "${INSTANCE_MODE[$id]:-}" = "vlc" ] || continue
    url="${INSTANCE_URL[$id]:-}"
    case "$url" in rtsp://*|rtsps://*) ;; *) continue ;; esac
    if ! vlc_rtsp_health_enabled; then
      if [ "${HEALTH_RTSP:-auto}" = "false" ]; then
        doctor_warn "instance $id: rtsp health probing disabled (HEALTH_RTSP=false)"
      else
        doctor_warn "instance $id: rtsp health probing unavailable (ffprobe not installed)"
      fi
      continue
    fi
    if probe_rtsp_url "$url"; then
      doctor_ok "instance $id: rtsp stream answers ($url)"
    else
      doctor_error "instance $id: rtsp stream unreachable or delivers no video ($url) — the watchdog will report source-unreachable"
    fi
  done
}

_doctor_check_runtime_config() {
  # validate_runtime_config emits "Config warning:" and "Config error:"
  # lines straight to stderr — they need to flow through doctor_warn /
  # doctor_error so the summary line counts them. Without this hook the
  # warnings still print (because we re-emit them), but the doctor's
  # final `Doctor summary: N error(s), M warning(s)` reports 0/0 even
  # when validate found real issues. Surfaced by issue #1 reporter on
  # v6.10.3 when v6.9.0's MODE=vlc + HTTP-URL guard fired correctly but
  # didn't get counted.
  local val_stderr val_rc
  val_stderr=$(validate_runtime_config 2>&1 >/dev/null)
  val_rc=$?
  local saw_vlc_http_misconfig="no"
  if [ -n "$val_stderr" ]; then
    local line
    while IFS= read -r line; do
      [ -z "$line" ] && continue
      case "$line" in
        "Config error: "*)   doctor_error  "${line#Config error: }" ;;
        "Config warning: "*)
          doctor_warn "${line#Config warning: }"
          case "$line" in *"looks like an HTTP web page"*) saw_vlc_http_misconfig="yes" ;; esac
          ;;
        *)                   printf '%s\n' "$line" ;;
      esac
    done <<<"$val_stderr"
  fi
  if [ "$val_rc" -eq 0 ]; then
    doctor_ok "runtime config validates"
  else
    doctor_error "runtime config has errors"
  fi
  # When the VLC+HTTP guard fired, follow up with live discovery so the
  # operator sees actual RTSP candidates instead of the generic
  # "<frigate>:8554/birdseye" placeholder in the warning text.
  if [ "$saw_vlc_http_misconfig" = "yes" ]; then
    _doctor_discover_for_vlc_urls
  fi
}

_doctor_check_required_commands() {
  local cmd
  for cmd in curl flock sha256sum python3; do
    if command -v "$cmd" >/dev/null 2>&1; then
      doctor_ok "found command: $cmd"
    else
      doctor_error "missing command: $cmd"
    fi
  done
}

_doctor_check_session_commands() {
  local cmd
  case "${SESSION_TYPE:-}" in
    wayland)
      for cmd in grim wlr-randr; do
        if command -v "$cmd" >/dev/null 2>&1; then
          doctor_ok "found command: $cmd"
        else
          doctor_error "missing command: $cmd"
        fi
      done
      if [ "${#INSTANCES[@]}" -ge 2 ] && [ "${WAYLAND_CURSOR_ROUTING:-auto}" != "false" ]; then
        if command -v wlrctl >/dev/null 2>&1; then
          doctor_ok "found command: wlrctl (Wayland cursor routing)"
        elif [ "${WAYLAND_CURSOR_ROUTING:-auto}" = "true" ]; then
          doctor_error "missing command: wlrctl (required by WAYLAND_CURSOR_ROUTING=true)"
        else
          doctor_warn "missing command: wlrctl (Wayland dual-output cursor routing disabled; install wlrctl or set WAYLAND_CURSOR_ROUTING=false)"
        fi
      fi
      ;;
    x11)
      for cmd in xset xrandr xwd; do
        if command -v "$cmd" >/dev/null 2>&1; then
          doctor_ok "found command: $cmd"
        else
          doctor_error "missing command: $cmd"
        fi
      done
      ;;
  esac
}

_doctor_check_chromium_binary() {
  if [ "$MODE" = "chrome" ] || { [ -n "${MODE2:-}" ] && [ "${MODE2:-}" = "chrome" ]; }; then
    local chrome
    chrome=$(chromium_binary)
    if [ -x "$chrome" ]; then
      doctor_ok "Chromium binary is executable: $chrome"
    else
      doctor_error "Chromium binary is not executable: $chrome"
    fi
  fi
}

_doctor_check_vlc_binary() {
  if [ "$MODE" = "vlc" ] || { [ -n "${MODE2:-}" ] && [ "${MODE2:-}" = "vlc" ]; }; then
    local vlc
    vlc=$(vlc_binary)
    if [ -x "$vlc" ]; then
      doctor_ok "VLC binary is executable: $vlc"
    else
      doctor_error "VLC binary is not executable: $vlc"
    fi
  fi
}

_doctor_check_desktop_user() {
  if [ -z "${GUI_USER:-}" ] || [ "$GUI_USER" = "root" ]; then
    auto_detect_gui_user >/dev/null 2>&1 || true
  fi
  if [ -n "${GUI_USER:-}" ] && [ "$GUI_USER" != "root" ] && id -u "$GUI_USER" >/dev/null 2>&1; then
    GUI_UID=$(id -u "$GUI_USER")
    export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/${GUI_UID}}"
    doctor_ok "desktop user: $GUI_USER (uid=$GUI_UID)"
  else
    doctor_error "desktop user could not be detected; set GUI_USER"
  fi
}

_doctor_check_graphical_session() {
  [ -n "${GUI_UID:-}" ] || return 0
  if _detect_wayland "$GUI_UID"; then
    doctor_ok "Wayland session reachable: $WAYLAND_DISPLAY ($SESSION_COMPOSITOR)"
    case "$SESSION_COMPOSITOR" in
      labwc|labwc-pi) ;;
      *) doctor_warn "Wayland compositor is $SESSION_COMPOSITOR; labwc window rules may not apply" ;;
    esac
  elif _detect_x11 "$GUI_UID"; then
    doctor_ok "X11 fallback session reachable: DISPLAY=$DISPLAY ($SESSION_COMPOSITOR)"
  else
    doctor_warn "no reachable Wayland or X11 graphical session detected"
  fi
}

# Caller must have run setup_instances + refresh_outputs first, since
# this consults INSTANCES + OUTPUTS_NAMES + INSTANCE_OUTPUT[].
_doctor_check_outputs_and_mapping() {
  if [ "${#OUTPUTS_NAMES[@]}" -gt 0 ]; then
    doctor_ok "outputs detected: ${OUTPUTS_NAMES[*]}"
  else
    doctor_warn "could not query outputs"
    return 0
  fi
  local id req found name
  for id in "${INSTANCES[@]}"; do
    req=""
    case "$id" in
      1) req="${OUTPUT:-}" ;;
      2) req="${OUTPUT2:-}" ;;
    esac
    [ -n "$req" ] || continue
    found="no"
    for name in "${OUTPUTS_NAMES[@]}"; do
      [ "$name" = "$req" ] && { found="yes"; break; }
    done
    if [ "$found" = "yes" ]; then
      doctor_ok "instance $id output is connected: $req"
    else
      doctor_warn "instance $id output is not currently connected: $req"
    fi
  done
  # Ground-truth actual window placement where the probe is available —
  # connected-but-empty (or swapped) outputs are exactly the failure mode
  # placement verification exists to catch, so surface it here too.
  if wayland_placement_verify_enabled && refresh_actual_placements; then
    local actual
    for id in "${INSTANCES[@]}"; do
      [ "${INSTANCE_MODE[$id]:-}" = "vlc" ] && [ -n "${INSTANCE_OUTPUT[$id]:-}" ] || continue
      actual="${INSTANCE_ACTUAL_OUTPUT[$id]:-}"
      [ -n "$actual" ] && [ "$actual" != "-" ] || continue
      if instance_placement_ok "$id"; then
        doctor_ok "instance $id window confirmed on ${INSTANCE_OUTPUT[$id]}"
      else
        doctor_warn "instance $id window is actually on $actual, not the configured ${INSTANCE_OUTPUT[$id]}"
      fi
    done
  fi
}

# CHROME_VIA_JSMPEG_RESOLVED_REASON: set by _resolve_chrome_via_jsmpeg_auto
# (startup) and _maybe_auto_flip_chrome_via_jsmpeg_on_freeze (runtime)
# so the doctor + status panels can show "why" — not just the resolved
# boolean. One of: operator-set-true | operator-set-false |
# invalid-collapsed-to-false | frigate-restream-true |
# frigate-restream-false | frigate-probe-failed |
# no-chrome-birdseye-instance | freeze-auto-recover
CHROME_VIA_JSMPEG_RESOLVED_REASON=""

# _resolve_chrome_via_jsmpeg_auto: when CHROME_VIA_JSMPEG="auto" (the
# default), inspect each chrome+birdseye instance's Frigate target and
# probe `<host>/api/config` for `birdseye.restream`. If any matching
# instance's Frigate reports `restream:true`, the kiosk would otherwise
# render via Chromium MSE and hit the chunk-demuxer freeze
# (extremeshok/kiosk-monitor#1), so we flip CHROME_VIA_JSMPEG to "true"
# and the extension's force-jsmpeg.js shim is injected when the
# extension is built.
#
# Failure modes (Frigate unreachable, missing birdseye key, etc.)
# resolve to "false" and emit a log line — the doctor warning still
# fires if the operator should investigate. Always best-effort with a
# 3-second per-probe timeout so kiosk startup never hangs on a slow
# Frigate.
_resolve_chrome_via_jsmpeg_auto() {
  case "${CHROME_VIA_JSMPEG:-auto}" in
    true)
      CHROME_VIA_JSMPEG_RESOLVED_REASON="operator-set-true"
      log "CHROME_VIA_JSMPEG=true (operator-set) — extension will inject force-jsmpeg.js"
      return 0 ;;
    false)
      CHROME_VIA_JSMPEG_RESOLVED_REASON="operator-set-false"
      log "CHROME_VIA_JSMPEG=false (operator-set) — extension MSE-bypass shim disabled"
      return 0 ;;
    auto) ;;  # fall through
    *)
      CHROME_VIA_JSMPEG="false"
      CHROME_VIA_JSMPEG_RESOLVED_REASON="invalid-collapsed-to-false"
      return 0 ;;
  esac
  local id mode url host_url body restream="" target_count=0 restream_true_count=0 restream_false_count=0 probe_fail_count=0
  for id in "${INSTANCES[@]}"; do
    mode="${INSTANCE_MODE[$id]:-}"
    url="${INSTANCE_URL[$id]:-}"
    [ "$mode" = "chrome" ] || continue
    is_frigate_birdseye_url "$url" || continue
    target_count=$((target_count + 1))
    host_url=$(printf '%s' "$url" | python3 -c '
import sys
from urllib.parse import urlparse
u = urlparse(sys.stdin.read().strip())
print(f"{u.scheme}://{u.netloc}" if u.scheme and u.netloc else "")
' 2>/dev/null)
    if [ -z "$host_url" ]; then
      log_instance "$id" "CHROME_VIA_JSMPEG=auto: could not parse Frigate host from URL"
      probe_fail_count=$((probe_fail_count + 1))
      continue
    fi
    body=$(curl -fsSL --connect-timeout 3 --max-time 5 "$host_url/api/config" 2>/dev/null) || body=""
    if [ -z "$body" ]; then
      log_instance "$id" "CHROME_VIA_JSMPEG=auto: /api/config probe failed for $host_url (network or HTTP error)"
      probe_fail_count=$((probe_fail_count + 1))
      continue
    fi
    restream=$(printf '%s' "$body" | python3 -c '
import json, sys
try:
    c = json.loads(sys.stdin.read())
    bs = c.get("birdseye") or {}
    print("true" if bs.get("restream") else "false")
except Exception:
    print("error")
' 2>/dev/null) || restream="error"
    case "$restream" in
      true)
        restream_true_count=$((restream_true_count + 1))
        log_instance "$id" "CHROME_VIA_JSMPEG=auto: Frigate at $host_url has birdseye.restream:true — enabling JSMpeg shim"
        ;;
      false)
        restream_false_count=$((restream_false_count + 1))
        log_instance "$id" "CHROME_VIA_JSMPEG=auto: Frigate at $host_url has birdseye.restream:false (no freeze risk; shim not needed)"
        ;;
      *)
        probe_fail_count=$((probe_fail_count + 1))
        log_instance "$id" "CHROME_VIA_JSMPEG=auto: could not read birdseye.restream from $host_url/api/config"
        ;;
    esac
  done
  if [ "$target_count" -eq 0 ]; then
    CHROME_VIA_JSMPEG="false"
    CHROME_VIA_JSMPEG_RESOLVED_REASON="no-chrome-birdseye-instance"
    log "CHROME_VIA_JSMPEG=auto: no chrome+birdseye instance configured; shim not needed"
    return 0
  fi
  if [ "$restream_true_count" -gt 0 ]; then
    CHROME_VIA_JSMPEG="true"
    CHROME_VIA_JSMPEG_RESOLVED_REASON="frigate-restream-true"
    log "CHROME_VIA_JSMPEG=auto → true ($restream_true_count Frigate target(s) at restream:true)"
  elif [ "$restream_false_count" -gt 0 ]; then
    CHROME_VIA_JSMPEG="false"
    CHROME_VIA_JSMPEG_RESOLVED_REASON="frigate-restream-false"
    log "CHROME_VIA_JSMPEG=auto → false (Frigate at restream:false; WebUI already picks JSMpeg natively, no freeze risk)"
  else
    CHROME_VIA_JSMPEG="false"
    CHROME_VIA_JSMPEG_RESOLVED_REASON="frigate-probe-failed"
    log "CHROME_VIA_JSMPEG=auto → false ($probe_fail_count Frigate probe(s) failed; operator should investigate)"
  fi
}

# _maybe_auto_flip_chrome_via_jsmpeg_on_freeze: the reactive companion
# to _resolve_chrome_via_jsmpeg_auto. Called by the watchdog when a
# chrome+birdseye instance has been on the same screen-hash for
# STALL_RETRIES ticks (i.e. visibly frozen). Catches the cases where
# the proactive auto-resolver couldn't see what's happening NOW:
#   - Operator flipped Frigate to birdseye.restream:true *after*
#     kiosk-monitor started; the startup probe saw restream:false and
#     left the shim off.
#   - Startup probe failed (network blip, Frigate cold-boot) and we
#     defaulted to off, but Frigate is genuinely at restream:true.
# Re-probes Frigate /api/config; if restream:true, flips
# CHROME_VIA_JSMPEG="true" so record_restart_instance regenerates the
# extension with the force-jsmpeg.js shim active on relaunch.
# Respects operator-set-false (no auto-flip when operator opted out).
_maybe_auto_flip_chrome_via_jsmpeg_on_freeze() {
  local id=$1
  local mode="${INSTANCE_MODE[$id]:-}"
  local url="${INSTANCE_URL[$id]:-}"
  [ "$mode" = "chrome" ] || return 0
  is_frigate_birdseye_url "$url" || return 0
  # Shim already active? Nothing to do; the freeze is something else,
  # let the normal restart path handle it.
  [ "${CHROME_VIA_JSMPEG:-}" = "true" ] && return 0
  # Operator explicitly opted out (CHROME_VIA_JSMPEG=false in config)?
  # Respect that — they may have a reason (intermittent probe failures
  # on a slow Frigate, deliberate use of restream-false anyway, etc.).
  if [ "${CHROME_VIA_JSMPEG_RESOLVED_REASON:-}" = "operator-set-false" ]; then
    log_instance "$id" "screen freeze on chrome+birdseye, but operator set CHROME_VIA_JSMPEG=false — skipping auto-recover"
    return 0
  fi
  local host_url
  host_url=$(printf '%s' "$url" | python3 -c '
import sys
from urllib.parse import urlparse
u = urlparse(sys.stdin.read().strip())
print(f"{u.scheme}://{u.netloc}" if u.scheme and u.netloc else "")
' 2>/dev/null)
  [ -n "$host_url" ] || return 0
  local body restream
  body=$(curl -fsSL --connect-timeout 3 --max-time 5 "$host_url/api/config" 2>/dev/null) || body=""
  if [ -z "$body" ]; then
    log_instance "$id" "screen freeze on chrome+birdseye; re-probe of $host_url failed — can't auto-recover"
    return 0
  fi
  restream=$(printf '%s' "$body" | python3 -c '
import json, sys
try:
    c = json.loads(sys.stdin.read())
    bs = c.get("birdseye") or {}
    print("true" if bs.get("restream") else "false")
except Exception:
    print("error")
' 2>/dev/null) || restream="error"
  if [ "$restream" = "true" ]; then
    log_instance "$id" "screen freeze on chrome+birdseye + Frigate now reports restream:true → enabling CHROME_VIA_JSMPEG; the relaunch will pick up the JSMpeg shim"
    CHROME_VIA_JSMPEG="true"
    CHROME_VIA_JSMPEG_RESOLVED_REASON="freeze-auto-recover"
  else
    log_instance "$id" "screen freeze on chrome+birdseye, but Frigate reports restream:$restream — the MSE shim wouldn't help here"
  fi
}

# Chromium + Frigate Birdseye combination is a known freeze trap
# (extremeshok/kiosk-monitor#1). v6.11 root-cause analysis confirmed the
# culprit is Chromium 147's ChunkDemuxer cycling on DEMUXER_UNDERFLOW
# inside the MSE-via-go2rtc-fmp4 path Frigate uses when
# `birdseye.restream: true`. Reproduced on hardware as different as Pi 5
# V3D and Haswell i965, so the bug isn't VAAPI- or platform-specific —
# it's the MSE pipeline itself. Doctor the box and offer both viable
# recipes so the operator can pick based on whether they need
# RTSP-for-VLC alongside.
_doctor_check_chrome_birdseye_strategy() {
  local id mode url is_birdseye_chrome="no"
  for id in "${INSTANCES[@]}"; do
    mode="${INSTANCE_MODE[$id]:-}"
    url="${INSTANCE_URL[$id]:-}"
    if [ "$mode" = "chrome" ] && is_frigate_birdseye_url "$url"; then
      is_birdseye_chrome="yes"
      break
    fi
  done
  [ "$is_birdseye_chrome" = "yes" ] || return 0
  case "${CHROME_VIA_JSMPEG_RESOLVED_REASON:-}" in
    operator-set-true|frigate-restream-true)
      doctor_ok "Chromium + Frigate Birdseye: extension JSMpeg shim active (CHROME_VIA_JSMPEG=true) — MSE chunk-demuxer freeze bypassed"
      return 0 ;;
    freeze-auto-recover)
      doctor_ok "Chromium + Frigate Birdseye: extension JSMpeg shim enabled by freeze-detection auto-recovery (kiosk-monitor observed a stall, re-probed Frigate, and found restream:true). Next chrome relaunch picked up the shim."
      return 0 ;;
    frigate-restream-false)
      doctor_ok "Chromium + Frigate Birdseye: Frigate reports birdseye.restream:false → WebUI picks JSMpeg natively (no freeze risk; shim not needed)"
      return 0 ;;
    frigate-probe-failed)
      doctor_warn "Chromium + Frigate Birdseye + CHROME_VIA_JSMPEG=auto, but the /api/config probe failed for one or more Frigate hosts. If Frigate has birdseye.restream:true, Chromium 147's MSE chunk-demuxer will freeze the Birdseye stream after a few minutes (extremeshok/kiosk-monitor#1). Either fix the Frigate connectivity so auto-detect can run, or set CHROME_VIA_JSMPEG=true explicitly to force the shim on."
      return 0 ;;
    operator-set-false)
      doctor_warn "Chromium + Frigate Birdseye with CHROME_VIA_JSMPEG=false (operator-set). If Frigate has birdseye.restream:true, Chromium 147's MSE chunk-demuxer will freeze the Birdseye stream after a few minutes (extremeshok/kiosk-monitor#1). Set CHROME_VIA_JSMPEG=auto (probe Frigate) or true (force shim on) to bypass it."
      return 0 ;;
  esac
  doctor_warn "Chromium + Frigate Birdseye detected (extremeshok/kiosk-monitor#1). Chromium 147's MSE pipeline freezes a Birdseye stream after a few minutes whenever Frigate's birdseye.restream is true, on every hardware combo so far tested. Two viable fixes — pick the one that fits your workflow: (a) on Frigate, set 'birdseye.restream: false' — Frigate's WebUI then auto-selects its JSMpeg path which is freeze-free; trade-off is rtsp://<frigate>/birdseye disappears (per-camera RTSP unaffected); (b) on kiosk-monitor, set CHROME_VIA_JSMPEG=true (or pass --chrome-via-jsmpeg at install time) — Chromium's extension drops a MAIN-world shim that intercepts /api/config and forces Frigate to pick its native JSMpeg player; you can keep birdseye.restream: true so VLC/HomeKit can still pull rtsp://<frigate>/birdseye in parallel."
}

# doctor_self orchestrates the read-only checks in the order they need
# to run (each later check may depend on state set up by earlier ones —
# e.g. desktop-user → session → outputs → instance/output mapping).
# Every check uses doctor_ok/doctor_warn/doctor_error which are defined
# locally below; bash dynamic scoping lets the global _doctor_check_*
# functions call them and have $errors/$warnings resolve to this
# function's locals.
doctor_self() {
  local errors=0 warnings=0
  doctor_ok()    { printf '[ok] %s\n' "$*"; }
  doctor_warn()  { warnings=$((warnings + 1)); printf '[warn] %s\n' "$*"; }
  doctor_error() { errors=$((errors + 1));    printf '[error] %s\n' "$*"; }

  printf 'kiosk-monitor doctor\n'
  printf 'Version: %s\n' "$SCRIPT_VERSION"
  printf 'Config : %s\n\n' "$CONFIG_FILE"

  _doctor_check_config_file
  _doctor_check_runtime_config
  _doctor_check_required_commands
  _doctor_check_chromium_binary
  _doctor_check_vlc_binary
  _doctor_check_desktop_user
  _doctor_check_graphical_session

  # outputs + chrome+birdseye-strategy checks both consult
  # INSTANCES/INSTANCE_*, so populate the instance metadata + output
  # discovery once here.
  PROFILE_RUNTIME_ROOT="${PROFILE_ROOT:-/home/${GUI_USER:-${USER:-pi}}/.local/share/kiosk-monitor}"
  setup_instances
  _doctor_check_session_commands
  # If CHROME_VIA_JSMPEG=auto, resolve it now so the doctor check sees
  # the resolved boolean rather than the literal "auto" string. The
  # function emits info log lines about probes inline — useful for the
  # operator running --doctor to see the auto-detect reasoning.
  _resolve_chrome_via_jsmpeg_auto
  refresh_outputs >/dev/null 2>&1 || true
  _doctor_check_outputs_and_mapping
  _doctor_check_chrome_birdseye_strategy
  _doctor_check_vlc_rtsp_streams

  printf '\nDoctor summary: %s error(s), %s warning(s)\n' "$errors" "$warnings"
  [ "$errors" -eq 0 ]
}

usage() {
  cat <<'EOF'
kiosk-monitor — Browser/VLC kiosk watchdog (v6, Wayland/labwc + X11 fallback)

Usage:
  kiosk-monitor                           Open the interactive TUI (terminal-only default)
  kiosk-monitor --run                     Run the watchdog (used by systemd ExecStart)
  kiosk-monitor --configure               Same TUI, explicit
  kiosk-monitor --install [--url URL] [--mode chrome|vlc] [--output NAME]
                          [--url2 URL] [--mode2 chrome|vlc] [--output2 NAME]
                          [--gui-user USER] [--no-start] [--skip-apt]
                          [--chrome-via-jsmpeg | --no-chrome-via-jsmpeg | --auto-chrome-via-jsmpeg]
  kiosk-monitor --update  [--check] [--local] [--force] [--base-url URL]
                          [--gui-user USER] [--mode chrome|vlc] [--no-restart] [--skip-apt]
  kiosk-monitor --remove  [--purge]
  kiosk-monitor --reconfig | --reconfigure [--config PATH]
  kiosk-monitor --status
  kiosk-monitor --doctor
  kiosk-monitor --discover-streams URL    Probe Frigate or go2rtc and print
                                          RTSP stream URLs ready for
                                          kiosk-monitor.conf
  kiosk-monitor --logs [--no-follow] [--lines N|all]
  kiosk-monitor --help | --version

Config (/etc/kiosk-monitor/kiosk-monitor.conf):
  MODE       chrome or vlc                     (instance 1, required)
  URL        target URL/stream                 (instance 1, required)
  OUTPUT     output name e.g. HDMI-A-1         (optional; auto-detect)
  MODE2      chrome, vlc, or empty             (instance 2, optional)
  URL2       target URL/stream                 (instance 2)
  OUTPUT2    output name e.g. HDMI-A-2         (instance 2)

Run as root for install/update/remove/reconfig. Runtime service runs as
the detected desktop user. Primary-target prereqs on Raspberry Pi OS
trixie Desktop are preinstalled (chromium, vlc, grim, wlr-randr, curl,
python3); X11 fallback helpers are installed when needed.
EOF
}

# ======================================================================
# Action dispatch
# ======================================================================
ACTION=""
case "${1:-}" in
  --install|--remove|--update|--configure) ACTION="${1#--}"; shift ;;
  --reconfig|--reconfigure)                ACTION="reconfig"; shift ;;
  --run)     ACTION="run";     shift ;;
  --status)  ACTION="status";  shift ;;
  --doctor)  ACTION="doctor";  shift ;;
  --discover-streams) ACTION="discover-streams"; shift ;;
  --logs)    ACTION="logs";    shift ;;
  --help|-h) ACTION="help";    shift ;;
  --version) ACTION="version"; shift ;;
esac

# No action given: if stdin + stdout are a terminal, open the configuration
# TUI (most useful default for an operator). Non-interactive callers (cron,
# systemd, subprocess) must pass --run explicitly — refusing silent starts
# prevents the watchdog from firing off unintentionally.
if [ -z "$ACTION" ]; then
  if [ "$#" -eq 0 ] && [ -t 0 ] && [ -t 1 ]; then
    ACTION="configure"
  else
    cat >&2 <<EOF
$SCRIPT_NAME: no action specified.

Run the TUI from a terminal:       $SCRIPT_NAME         (interactive)
Or pass a subcommand, for example: $SCRIPT_NAME --run   (watchdog)
See: $SCRIPT_NAME --help
EOF
    exit 1
  fi
fi
ACTION_ARGS=("$@")

# Kick off the deferred startup setup (smart defaults, normalize, MODE
# sanity checks). Now that every helper has been defined this can call
# anything it needs without function-ordering surprises.
main_init

case "$ACTION" in
  install)   install_self "${ACTION_ARGS[@]}"; exit 0 ;;
  update)    update_self  "${ACTION_ARGS[@]}"; exit 0 ;;
  remove)    remove_self  "${ACTION_ARGS[@]}"; exit 0 ;;
  configure) configure_self;                    exit 0 ;;
  reconfig)  reconfigure_self;                  exit 0 ;;
  status)    status_self;                       exit 0 ;;
  doctor)    doctor_self;                       exit $? ;;
  discover-streams) discover_frigate_streams "${ACTION_ARGS[@]}"; exit $? ;;
  logs)      logs_self    "${ACTION_ARGS[@]}"; exit 0 ;;
  help)      usage;                             exit 0 ;;
  version)   printf '%s\n' "$SCRIPT_VERSION";   exit 0 ;;
esac

# ======================================================================
# RUNTIME (ACTION=run)
# ======================================================================
set -- "${ACTION_ARGS[@]}"

DEBUG=${DEBUG:-false}
for arg in "$@"; do
  if [ "$arg" = "--debug" ]; then DEBUG=true; set -- "${@/--debug/}"; break; fi
done
DEBUG=$(printf '%s' "$DEBUG" | tr '[:upper:]' '[:lower:]')

# --- logging ---
LOG_DEFAULT="/dev/shm/kiosk.log"
LOG="${LOG:-$LOG_DEFAULT}"
requested_log="$LOG"
if ! init_log_file "$LOG"; then
  fallback_log="/tmp/kiosk-monitor-${UID}.log"
  if init_log_file "$fallback_log"; then
    [ "$requested_log" != "$fallback_log" ] && printf 'Warning: unable to write to %s; logging to %s instead\n' "$requested_log" "$fallback_log" >&2
    LOG="$fallback_log"
  else
    printf 'Error: could not initialise log file at %s or %s\n' "$requested_log" "$fallback_log" >&2
    exit 1
  fi
fi
exec > >(tee -a "$LOG") 2>&1

need_cmd curl; need_cmd flock; need_cmd sha256sum; need_cmd python3

# --- lock ---
requested_lock="$LOCK_FILE"
if ! open_lock_file "$requested_lock"; then
  fallback_base="${XDG_RUNTIME_DIR:-}"
  [ -n "$fallback_base" ] && ! mkdir -p "$fallback_base" 2>/dev/null && fallback_base=""
  [ -z "$fallback_base" ] && fallback_base="/tmp"
  lock_fallback="${fallback_base%/}/kiosk-monitor-${UID}.lock"
  if open_lock_file "$lock_fallback"; then
    [ "$requested_lock" != "$lock_fallback" ] && printf 'Warning: unable to acquire lock at %s; using %s\n' "$requested_lock" "$lock_fallback" >&2
  else
    printf 'Error: could not create lock file at %s or %s\n' "$requested_lock" "$lock_fallback" >&2
    exit 1
  fi
fi
if ! flock -n 200; then
  echo "Another kiosk-monitor instance is already running (lock $LOCK_FILE)." >&2
  exit 0
fi

[ "$DEBUG" = "true" ] && set -x

ensure_minimum_uptime

# --- identify desktop user ---
if [ -z "${GUI_USER:-}" ] || [ "$GUI_USER" = "root" ]; then
  if ! auto_detect_gui_user; then
    echo "Error: could not detect a desktop user and GUI_USER is unset." >&2
    exit 1
  fi
fi
GUI_UID=$(id -u "$GUI_USER")
[ "${EUID:-$(id -u)}" -eq 0 ] && chown "$GUI_USER":"$GUI_USER" "$LOG" 2>/dev/null || true
export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/${GUI_UID}}"
if [ ! -d "$XDG_RUNTIME_DIR" ] && [ "${EUID:-$(id -u)}" -eq 0 ]; then
  mkdir -p "$XDG_RUNTIME_DIR"
  chown "$GUI_USER":"$GUI_USER" "$XDG_RUNTIME_DIR"
  chmod 0700 "$XDG_RUNTIME_DIR"
fi

# --- install signal traps BEFORE any blocking wait. SIGHUP arriving while
#     we're waiting for the compositor used to kill bash outright. ---
handle_reload_signal() {
  RELOAD_REQUESTED=true
}
handle_shutdown_signal() {
  [ "$SHUTDOWN_REQUESTED" = "true" ] && return
  SHUTDOWN_REQUESTED=true
  log "Termination signal received — shutting down kiosk-monitor."
  local id
  for id in "${INSTANCES[@]:-}"; do stop_instance "$id" 2>/dev/null || true; done
  exit 0
}
trap handle_shutdown_signal INT TERM
trap handle_reload_signal HUP

# --- wait for labwc + wayland socket (desktop open) ---
wait_for_gui_session
if ! wait_for_wayland_ready "$GUI_UID"; then
  log "Exiting — no supported compositor. systemd will restart us; fix the"
  log "desktop session first (see the previous log lines for guidance)."
  exit 1
fi

case "${SESSION_TYPE:-}" in
  wayland) need_cmd grim; need_cmd wlr-randr ;;
  x11)     need_cmd xrandr; need_cmd xwd ;;
  *)       log "Error: no supported graphical session type detected."; exit 1 ;;
esac

# --- profile runtime (shared among chrome instances) ---
PROFILE_PERSIST_ROOT="${PROFILE_ROOT:-/home/${GUI_USER}/.local/share/kiosk-monitor}"
PROFILE_RUNTIME_ROOT="$PROFILE_PERSIST_ROOT"
prepare_profile_runtime
start_profile_sync_timer

# --- deprecation notice (legacy BIRDSEYE_* names) ---
if [ -n "${BIRDSEYE_AUTO_FILL:-}${BIRDSEYE_MATCH_PATTERN:-}${BIRDSEYE_EXTENSION_DIR:-}" ]; then
  log "Notice: BIRDSEYE_* config names are deprecated — rename to FRIGATE_BIRDSEYE_*."
fi

# --- runtime helpers used by both initial startup and SIGHUP reload ---
# Defined here (rather than further down with the watchdog loop) so the
# inline startup block below can call them — bash function-ordering
# rules require definition before use, even within a single script,
# and shellcheck SC2218 catches forward references.

# prepare_runtime_state: the post-config-load setup that both initial
# startup and SIGHUP reload need. Applies smart defaults, normalizes,
# validates, builds per-instance metadata, refreshes output geometry,
# pushes per-instance display overrides, and writes labwc window rules.
# Returns 0 on success, 1 if validate_runtime_config rejects the config
# (caller decides whether to exit or just refuse to relaunch).
#
# Idempotent — re-running smart-defaults and normalize against an
# already-normalised env is a no-op, so this is safe to call from
# multiple lifecycle phases without double-counting.
prepare_runtime_state() {
  apply_frigate_smart_defaults
  FRIGATE_BIRDSEYE_AUTO_FILL="${FRIGATE_BIRDSEYE_AUTO_FILL:-false}"
  normalize_config_values
  validate_runtime_config || return 1
  setup_instances
  # CHROME_VIA_JSMPEG="auto" is resolved here, AFTER setup_instances
  # has populated INSTANCE_MODE/INSTANCE_URL, so the probe iterates
  # over the right targets. Resolves the runtime value to "true" or
  # "false" — every later consumer (ensure_frigate_extension, doctor,
  # status) reads it as a boolean.
  _resolve_chrome_via_jsmpeg_auto
  if ! refresh_outputs; then
    log "Warning: output discovery failed; window placement will use defaults"
    OUTPUTS_NAMES=( "HDMI-A-1" )
    OUTPUT_GEOMETRY["HDMI-A-1"]="0 0 1920 1080"
  fi
  local id
  for id in "${INSTANCES[@]}"; do
    # rc=1 means the requested output isn't connected yet — we still
    # store the name so the main loop can pause until it returns.
    resolve_output_geometry "$id" >/dev/null || true
    log_instance "$id" "resolved output=${INSTANCE_OUTPUT[$id]:-(auto)}"
    apply_display_overrides "$id"
  done
  ensure_labwc_window_rules
}


# relaunch_all_instances: spawn every configured instance and seed its
# watchdog state arrays. Used by the initial launch and by SIGHUP reload.
relaunch_all_instances() {
  local id
  for id in "${INSTANCES[@]}"; do
    launch_instance "$id" || log_instance "$id" "launch failed; watchdog will retry"
    INSTANCE_LAST_GOOD[$id]=$(date +%s)
    INSTANCE_LAST_HASH[$id]=$(capture_output_hash "$id" || true)
  done
  # After all instances are mapped, nudge labwc to re-apply window rules
  # against the now-fully-titled surfaces. The per-instance call in
  # launch_vlc_instance handles single-VLC scenarios; this catches the
  # dual-VLC case where the first VLC's late-arriving title can land its
  # window on the second VLC's target output (because both rules match an
  # empty title and labwc picks the first matching rule). The settle wrapper
  # re-nudges a few times so a VLC surface that maps late (HEVC keyframe wait)
  # still gets routed. Wayland-only; no-op on X11.
  wayland_settle_reroute
  # Placement done — park the cursor in the primary output's corner so it
  # isn't resting in the middle of a feed. Safe now: every surface has had the
  # settle window to map under its launch-time cursor position.
  park_cursor
}

reload_instances() {
  log "SIGHUP received — reloading configuration from $CONFIG_FILE."
  local id
  for id in "${INSTANCES[@]}"; do stop_instance "$id"; done
  if [ -f "$CONFIG_FILE" ]; then
    # shellcheck disable=SC1090
    . "$CONFIG_FILE"
  fi
  prepare_runtime_state || { log "Reload aborted: config invalid."; return 1; }
  relaunch_all_instances
  log "Configuration reloaded."
}

# --- config validation + instance setup + output discovery + labwc rules ---
# Same sequence the SIGHUP reload runs; see prepare_runtime_state.
prepare_runtime_state || exit 1

# --- exit cleanup (INT/TERM/HUP traps were installed earlier so they're
#     active during the Wayland / GUI wait) ---
cleanup() {
  local status=$?
  trap - EXIT
  local id
  for id in "${INSTANCES[@]:-}"; do stop_instance "$id" 2>/dev/null || true; done
  if [ -n "$PROFILE_SYNC_PID" ] && kill -0 "$PROFILE_SYNC_PID" 2>/dev/null; then
    kill "$PROFILE_SYNC_PID" 2>/dev/null || true
    wait "$PROFILE_SYNC_PID" 2>/dev/null || true
  fi
  sync_profile_persist true
  # A stale snapshot outliving the watchdog would let --status report
  # last-known health as current; remove it so status says "not running".
  rm -f "$STATE_FILE" 2>/dev/null || true
  flock -u 200 2>/dev/null || true
  exec 200>&- 2>/dev/null || true
  log "==== STOP kiosk-monitor ===="
  exit "$status"
}
trap cleanup EXIT

log "==== START kiosk-monitor v$SCRIPT_VERSION at $(date -Is) ===="
log "Desktop user: $GUI_USER (uid=$GUI_UID), WAYLAND_DISPLAY=${WAYLAND_DISPLAY:-?}"
log "Outputs: ${OUTPUTS_NAMES[*]:-none}"
log "Instances: ${INSTANCES[*]}"

# --- health-gate for VLC instances (chrome shows a waiting page instead) ---
# Chromium launches immediately with a local "Waiting for target" page
# (launch_chrome_instance → write_waiting_page) that redirects itself when
# the real URL responds. VLC has no such fallback so we still block here.
if [ "$WAIT_FOR_URL" = "true" ]; then
  for id in "${INSTANCES[@]}"; do
    if [ "${INSTANCE_MODE[$id]}" = "vlc" ]; then
      log_instance "$id" "waiting for ${INSTANCE_URL[$id]} …"
      wait_for_url_ready_instance "$id" || true
    fi
  done
fi

# --- initial launch ---
relaunch_all_instances
write_runtime_state || true

# --- main watchdog loop ---

while true; do
  if [ "$RELOAD_REQUESTED" = "true" ]; then
    RELOAD_REQUESTED=false
    reload_instances || true
    continue
  fi
  rotate_log_if_needed
  refresh_outputs || true
  now=$(date +%s)
  # Wayland multi-output: re-assert labwc window-rule routing for a grace
  # window after each (re)launch. A VLC surface can map seconds after launch
  # (HEVC waiting for its first keyframe) — after the launch-time/settle nudge
  # — and a surface that maps post-nudge lands on the default output,
  # stranding its display on the desktop. Re-nudge (once per tick, globally)
  # until the grace window expires. No-op on X11 (wmctrl re-routes per tick).
  if [ "${SESSION_TYPE:-}" = "wayland" ] && [ "${#INSTANCES[@]}" -ge 2 ] && [ "${WAYLAND_REROUTE_GRACE:-0}" -gt 0 ]; then
    for _rid in "${INSTANCES[@]}"; do
      if [ "$((now - ${INSTANCE_LAUNCHED_AT[$_rid]:-0}))" -le "$WAYLAND_REROUTE_GRACE" ]; then
        reload_labwc_window_rules
        break
      fi
    done
  fi
  # Ground-truth placement once per tick (shared by every instance below)
  # rather than re-probing per instance — one compositor round-trip covers
  # every window. Runs for single-instance setups too (misplacement needs
  # two instances to matter, but "no window at all" doesn't) — yet only
  # when a vlc instance exists: the probe tracks nothing for chrome.
  _any_vlc=false
  for _vid in "${INSTANCES[@]}"; do
    [ "${INSTANCE_MODE[$_vid]:-}" = "vlc" ] && { _any_vlc=true; break; }
  done
  if [ "$_any_vlc" = true ] && wayland_placement_verify_enabled; then
    refresh_actual_placements || true
  fi
  for id in "${INSTANCES[@]}"; do
    pid="${INSTANCE_PID[$id]:-}"

    # 0. HDMI hotplug: pause when the instance's requested output is gone;
    #    resume when it returns. Instances with no explicit OUTPUT skip this.
    #    Debounced: a single missing poll is NOT enough. A transient
    #    wlr-randr/compositor hiccup used to read as "disconnected" and kill
    #    the feed to the desktop for the whole blip, then self-resume on the
    #    next good poll. Require OUTPUT_MISS_GRACE consecutive misses
    #    (≈ grace × HEALTH_INTERVAL seconds) before pausing; reset on presence.
    if [ -n "${INSTANCE_OUTPUT[$id]:-}" ] && ! instance_output_present "$id"; then
      if [ "${INSTANCE_PAUSED[$id]:-no}" = "yes" ]; then
        # Already paused and still gone — nothing to do but keep waiting.
        continue
      fi
      INSTANCE_OUTPUT_MISS[$id]=$(( ${INSTANCE_OUTPUT_MISS[$id]:-0} + 1 ))
      if [ "${INSTANCE_OUTPUT_MISS[$id]}" -ge "$OUTPUT_MISS_GRACE" ]; then
        log_instance "$id" "output '${INSTANCE_OUTPUT[$id]}' not connected (${INSTANCE_OUTPUT_MISS[$id]} consecutive checks) — pausing"
        stop_instance "$id"
        INSTANCE_PAUSED[$id]="yes"
        continue
      fi
      # Under the grace threshold: leave the (still-running) instance alone and
      # fall through to the normal liveness/health/freeze checks this tick.
      debug_instance "$id" "output '${INSTANCE_OUTPUT[$id]}' missing ${INSTANCE_OUTPUT_MISS[$id]}/${OUTPUT_MISS_GRACE} — not pausing yet"
    else
      INSTANCE_OUTPUT_MISS[$id]=0
    fi
    if [ "${INSTANCE_PAUSED[$id]:-no}" = "yes" ]; then
      log_instance "$id" "output '${INSTANCE_OUTPUT[$id]}' reconnected — resuming"
      INSTANCE_PAUSED[$id]="no"
      INSTANCE_RESTART_LOG[$id]=""
      apply_display_overrides "$id"
      launch_instance "$id" || log_instance "$id" "relaunch after hotplug failed; will retry"
      INSTANCE_LAST_GOOD[$id]=$now
      INSTANCE_LAST_HASH[$id]=$(capture_output_hash "$id" || true)
      continue
    fi

    # 1. process liveness
    if ! process_alive "$pid"; then
      log_instance "$id" "PID $pid vanished — restarting"
      record_restart_instance "$id"
      continue
    fi

    # 1.5. Wayland placement verification — restart a fullscreen VLC that
    #      the probe confirms is stuck on the wrong output (see
    #      placement_watchdog_step for the full rationale). Non-zero means
    #      the instance was handled as misplaced this tick and the
    #      remaining checks must be skipped.
    if ! placement_watchdog_step "$id" "$now"; then
      continue
    fi

    # 1.6. No window at all (probe-confirmed) — the "desktop showing
    #      through" state that placement verification's benefit-of-the-
    #      doubt can't call out. Non-zero means the instance was
    #      restarted this tick; skip its remaining checks.
    if ! no_window_watchdog_step "$id" "$now"; then
      continue
    fi

    # 2. for chrome, prune stray browsers and resolve main PID if needed
    if [ "${INSTANCE_MODE[$id]}" = "chrome" ]; then
      mapfile -t actives < <(pgrep -u "$GUI_USER" -f -- "${INSTANCE_MATCH[$id]}" 2>/dev/null || true)
      if [ "${#actives[@]}" -eq 0 ]; then
        log_instance "$id" "no matching processes — restarting"
        record_restart_instance "$id"
        continue
      fi
      # (we don't force-prune here; --user-data-dir ensures uniqueness per instance)
    fi

    # 2.5. X11: reassert window placement. VLC --loop recreates its video
    #      window on every RTSP reconnect and drops it back at (0,0) on the
    #      primary output; Chromium occasionally does the same after a
    #      renderer crash. The route helper is idempotent — it no-ops when
    #      the window is already inside the target output's rectangle, so
    #      calling it every tick is cheap when placement is stable.
    route_window_to_output_x11 "$id" 1 || true

    # 3. health check (http only)
    if health_check_instance "$id"; then
      if [ "${INSTANCE_ON_WAITING_PAGE[$id]:-no}" = "yes" ]; then
        log_instance "$id" "target ${INSTANCE_URL[$id]} now reachable — waiting page will redirect"
        INSTANCE_ON_WAITING_PAGE[$id]="no"
      fi
      INSTANCE_FAIL_COUNT[$id]=0
      INSTANCE_LAST_GOOD[$id]=$now
    else
      # If Chromium is currently showing the waiting page, the browser
      # handles the retry loop — don't pile up health failures that would
      # just restart Chromium into the same waiting state.
      if [ "${INSTANCE_ON_WAITING_PAGE[$id]:-no}" = "yes" ]; then
        debug_instance "$id" "URL still unreachable; waiting page is in charge"
      else
        case "${INSTANCE_URL[$id]}" in
          rtsp://*|rtsps://*)
            # Corroborate before counting: the probe opens its own RTSP
            # session with tcp transport, so a session-capped camera or a
            # deliberately-UDP source can fail the probe forever while VLC
            # plays fine. A window confirmed mapped means frames are (or
            # were) rendering — don't let probe failures alone restart a
            # visibly working feed. A truly dead source has no window, so
            # this costs the real-outage path nothing. (On X11 / without
            # the placement probe there is no window reading and failures
            # count unconditionally.)
            if [ "${INSTANCE_WINDOW_ABSENT[$id]:-}" = "no" ]; then
              debug_instance "$id" "rtsp probe failed but window is mapped — not counting (probe/source transport mismatch?)"
            else
              INSTANCE_FAIL_COUNT[$id]=$((INSTANCE_FAIL_COUNT[$id] + 1))
              log_instance "$id" "health failed ${INSTANCE_FAIL_COUNT[$id]}/${HEALTH_RETRIES}"
            fi
            ;;
          http://*|https://*)
            INSTANCE_FAIL_COUNT[$id]=$((INSTANCE_FAIL_COUNT[$id] + 1))
            log_instance "$id" "health failed ${INSTANCE_FAIL_COUNT[$id]}/${HEALTH_RETRIES}"
            ;;
        esac
      fi
    fi

    # 4. freeze / stall detection via per-output hash
    # Skip while on the waiting page — it's intentionally static (mostly
    # dark with a tiny centred spinner), so any frame-hash that misses the
    # spinner looks "stuck" and would restart Chromium forever.
    proc_age=$(ps -p "$pid" -o etimes= --no-headers 2>/dev/null | tr -d ' ' || echo 0)
    [[ "$proc_age" =~ ^[0-9]+$ ]] || proc_age=0
    if [ "${INSTANCE_ON_WAITING_PAGE[$id]:-no}" = "yes" ]; then
      INSTANCE_STALL_COUNT[$id]=0
      INSTANCE_LAST_HASH[$id]=""
    elif [ "$proc_age" -ge "$SCREEN_DELAY" ]; then
      curr_hash=$(capture_output_hash "$id" || true)
      if [ -n "$curr_hash" ]; then
        if [ -n "${INSTANCE_LAST_HASH[$id]}" ] && [ "$curr_hash" = "${INSTANCE_LAST_HASH[$id]}" ]; then
          # Same hash as last tick. Only count toward the stall threshold
          # if the watchdog has previously observed this instance render
          # something (i.e. seen a hash *change*). Without that gate, an
          # instance whose stream never connects sits on a uniform black
          # window forever — the hash is constant from the start, the
          # stall counter ticks up to threshold, and we restart-loop.
          # See log signature `screen unchanged 1/3` flirting with the
          # threshold on the Pi 5 viewport at idle.
          if [ "${INSTANCE_FIRST_FRAME_SEEN[$id]:-no}" = "yes" ]; then
            INSTANCE_STALL_COUNT[$id]=$((INSTANCE_STALL_COUNT[$id] + 1))
            threshold="${INSTANCE_STALL_THRESHOLD[$id]:-$STALL_RETRIES}"
            log_instance "$id" "screen unchanged ${INSTANCE_STALL_COUNT[$id]}/${threshold}"
          else
            debug_instance "$id" "screen unchanged but no first frame yet — stall counter held at 0"
          fi
        else
          # Hash differs from last tick. If we had a previous hash, that's
          # the first observed transition — flip the connect-grace gate
          # and from now on stall ticks count. The first capture after
          # launch sets LAST_HASH but doesn't flip the gate, since one
          # capture isn't evidence of rendering progress.
          if [ -n "${INSTANCE_LAST_HASH[$id]}" ] && [ "${INSTANCE_FIRST_FRAME_SEEN[$id]:-no}" != "yes" ]; then
            INSTANCE_FIRST_FRAME_SEEN[$id]="yes"
            debug_instance "$id" "first rendered frame observed — stall detection engaged"
          fi
          INSTANCE_STALL_COUNT[$id]=0
          INSTANCE_LAST_HASH[$id]=$curr_hash
        fi
      else
        debug_instance "$id" "hash capture returned empty; skipping"
      fi
    fi

    # 5. cleanup restart history after healthy stretch
    if [ $((now - INSTANCE_LAST_GOOD[$id])) -gt "$CLEAN_RESET" ]; then
      INSTANCE_RESTART_LOG[$id]=""
    fi

    # 6. decide whether to restart
    threshold="${INSTANCE_STALL_THRESHOLD[$id]:-$STALL_RETRIES}"
    if [ "${INSTANCE_STALL_COUNT[$id]}" -ge "$threshold" ]; then
      log_instance "$id" "screen appears frozen — restarting"
      # Reactive safety net for the chrome+Frigate-Birdseye MSE freeze:
      # if we're on that instance shape and the shim isn't already
      # active, re-probe Frigate and flip CHROME_VIA_JSMPEG=true when
      # restream:true is observed. The relaunch a few lines below picks
      # up the new extension config automatically. Cheap (one probe per
      # actual freeze event); skipped entirely when operator opted out.
      _maybe_auto_flip_chrome_via_jsmpeg_on_freeze "$id"
      INSTANCE_STALL_COUNT[$id]=0
      record_restart_instance "$id"
      continue
    fi
    if [ "${INSTANCE_FAIL_COUNT[$id]}" -ge "$HEALTH_RETRIES" ]; then
      log_instance "$id" "health-failure threshold reached — restarting"
      INSTANCE_FAIL_COUNT[$id]=0
      record_restart_instance "$id"
      continue
    fi
  done
  write_runtime_state || true
  # SIGHUP delivered during sleep makes sleep exit non-zero; swallow it so
  # `set -e` doesn't treat the interrupted wait as a hard error.
  sleep "$HEALTH_INTERVAL" || true
done
