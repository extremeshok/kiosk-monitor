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
#   sudo kiosk-monitor                 (interactive TUI on a terminal)
#   sudo kiosk-monitor --configure
#   sudo kiosk-monitor --install       [options]
#   sudo kiosk-monitor --update        [options]
#   sudo kiosk-monitor --remove        [--purge]
#   sudo kiosk-monitor --reconfig
#        kiosk-monitor --run           [--debug]
#        kiosk-monitor --logs          [options]
#        kiosk-monitor --status        [--json]
#        kiosk-monitor --doctor
#        kiosk-monitor --display       on|off
#        kiosk-monitor --next          [1|2|all]
#        kiosk-monitor --navigate      [1|2] URL [--duration SEC]
#        kiosk-monitor --screenshot    [1|2] [-o PATH]
#        kiosk-monitor --discover-streams URL [--rtsp-port N] [--user U] [--password P] [--api-key K] [--api-key-file F] [--insecure]
#        kiosk-monitor --help | --version
#   Global option: --config PATH (valid with any subcommand)
# ======================================================================

set -Eeuo pipefail

SCRIPT_VERSION="6.19.0"
SCRIPT_NAME="$(basename "${BASH_SOURCE[0]:-$0}")"

# ------------------------------------------------------------------
# CLI pre-pass: global options (--config, --debug) so they work before
# or after any subcommand.
# ------------------------------------------------------------------
CONFIG_FILE_OVERRIDE=""
CLI_DEBUG_OVERRIDE=""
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
    --debug)
      CLI_DEBUG_OVERRIDE="true"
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

if [ -f "$CONFIG_FILE" ]; then
  # shellcheck disable=SC1090
  . "$CONFIG_FILE"
fi

# ------------------------------------------------------------------
# Defaults
# ------------------------------------------------------------------
DEFAULT_URL="http://frigate.local:5000/#birdseye"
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
URL_LIST="${URL_LIST:-}"
URL_ROTATE_INTERVAL="${URL_ROTATE_INTERVAL:-0}"
URL_LIST_2="${URL_LIST_2:-}"
URL_ROTATE_INTERVAL_2="${URL_ROTATE_INTERVAL_2:-0}"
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
CHROME_EXTRA_ARGS="${CHROME_EXTRA_ARGS:-}"
CHROME_SCALE="${CHROME_SCALE:-}"
IGNORE_TLS_ERRORS="${IGNORE_TLS_ERRORS:-false}"
# Frigate helper — left empty triggers smart defaults when the URL looks
# like a Frigate Birdseye view (see apply_frigate_smart_defaults).
# Legacy BIRDSEYE_* names are still honoured.
FRIGATE_BIRDSEYE_AUTO_FILL="${FRIGATE_BIRDSEYE_AUTO_FILL:-${BIRDSEYE_AUTO_FILL:-}}"
FRIGATE_BIRDSEYE_MATCH_PATTERN="${FRIGATE_BIRDSEYE_MATCH_PATTERN:-${BIRDSEYE_MATCH_PATTERN:-}}"
FRIGATE_BIRDSEYE_EXTENSION_DIR="${FRIGATE_BIRDSEYE_EXTENSION_DIR:-${BIRDSEYE_EXTENSION_DIR:-}}"
FRIGATE_HIDE_CHROME="${FRIGATE_HIDE_CHROME:-false}"
# Fixed pixel dimensions for the birdseye grid/canvas. Left empty = auto,
# derived from the instance's output resolution minus FRIGATE_BIRDSEYE_MARGIN
# on each axis. Explicit integers override that and pin the size.
FRIGATE_BIRDSEYE_WIDTH="${FRIGATE_BIRDSEYE_WIDTH:-}"
FRIGATE_BIRDSEYE_HEIGHT="${FRIGATE_BIRDSEYE_HEIGHT:-}"
FRIGATE_BIRDSEYE_MARGIN="${FRIGATE_BIRDSEYE_MARGIN:-80}"
# Frigate UI theming — applied via content script on matching pages.
# Values: "" (auto-default for Frigate URLs), "None" (explicit skip),
# "Light"/"Dark"/"System" or one of the known theme names.
FRIGATE_DARK_MODE="${FRIGATE_DARK_MODE:-}"
FRIGATE_THEME="${FRIGATE_THEME:-}"
FRIGATE_THEME_STORAGE_KEY="${FRIGATE_THEME_STORAGE_KEY:-frigate-ui-theme}"
FRIGATE_COLOR_STORAGE_KEY="${FRIGATE_COLOR_STORAGE_KEY:-frigate-ui-color-scheme}"
# Optional Frigate authentication (for authenticated port 8971 HTTPS).
FRIGATE_USER="${FRIGATE_USER:-}"
FRIGATE_PASSWORD="${FRIGATE_PASSWORD:-}"
FRIGATE_CREDENTIALS_FILE="${FRIGATE_CREDENTIALS_FILE:-}"
# CHROME_VIA_JSMPEG: tri-state knob controlling the kiosk-monitor
# Chromium extension's MSE-bypass shim.
#   "auto"  (default): probe each Frigate target's /api/config at
#           startup; if birdseye.restream:true on any chrome+birdseye
#           instance, enable. If not, disable. If probe fails, re-probe
#           when the target first becomes reachable.
#   "true":  always inject the force-jsmpeg.js shim into the kiosk-
#           monitor Chromium extension. The shim runs at document_start
#           in world:MAIN, intercepts the page's /api/config XHR + fetch
#           responses, and rewrites birdseye.restream to false before
#           Frigate's React app reads it. Frigate then picks JSMpeg
#           specifically, bypassing the Chromium ChunkDemuxer freeze on
#           Birdseye (extremeshok/kiosk-monitor#1). Server-side restream
#           is untouched — VLC/HomeKit RTSP keeps working.
#   "false": never inject the shim.
CHROME_VIA_JSMPEG="${CHROME_VIA_JSMPEG:-auto}"
CHROME_VIA_JSMPEG_CONFIG=""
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
HEALTH_ACCEPT_AUTH_REQUIRED="${HEALTH_ACCEPT_AUTH_REQUIRED:-true}"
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
# YUV/chroma corruption detection (e.g. rawvideo FIFO byte-offset desync or
# BT.601/BT.709 zero-buffer green screens). Reuses the per-tick PPM capture.
CORRUPT_DETECT="${CORRUPT_DETECT:-auto}"   # auto | true | false
CORRUPT_RETRIES="${CORRUPT_RETRIES:-3}"    # consecutive corrupt frames before recovery (0 disables)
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

# Log file & rotation (in-process, copy-truncate so open fds stay valid)
LOG_DEFAULT="/dev/shm/kiosk.log"
LOG="${LOG:-$LOG_DEFAULT}"
LOG_MAX_BYTES="${LOG_MAX_BYTES:-2097152}"     # 2 MiB
LOG_ROTATE_KEEP="${LOG_ROTATE_KEEP:-1}"       # 0 disables the .1 copy

# Memory / schedule / systemd protection (all disabled by default)
INSTANCE_MAX_MEM_MB="${INSTANCE_MAX_MEM_MB:-0}"
RESTART_SCHEDULE="${RESTART_SCHEDULE:-}"
DISPLAY_OFF_AT="${DISPLAY_OFF_AT:-}"
DISPLAY_ON_AT="${DISPLAY_ON_AT:-}"
SERVICE_MEMORY_MAX="${SERVICE_MEMORY_MAX:-}"

# Pull-based remote config sync (local-only control plane; disabled by default)
REMOTE_CONFIG_URL="${REMOTE_CONFIG_URL:-}"
REMOTE_CONFIG_INTERVAL="${REMOTE_CONFIG_INTERVAL:-300}"
REMOTE_CONFIG_AUTH_FILE="${REMOTE_CONFIG_AUTH_FILE:-}"
REMOTE_CONFIG_SHA256="${REMOTE_CONFIG_SHA256:-}"
REMOTE_CONFIG_ALLOW_INSECURE_HTTP="${REMOTE_CONFIG_ALLOW_INSECURE_HTTP:-false}"

# Home Assistant MQTT Auto-Discovery & remote control (local-only; disabled by default)
MQTT_HOST="${MQTT_HOST:-}"
MQTT_PORT="${MQTT_PORT:-1883}"
MQTT_TLS="${MQTT_TLS:-false}"
MQTT_TLS_INSECURE="${MQTT_TLS_INSECURE:-false}"
MQTT_USER="${MQTT_USER:-}"
MQTT_PASSWORD="${MQTT_PASSWORD:-}"
MQTT_PASSWORD_FILE="${MQTT_PASSWORD_FILE:-}"
MQTT_TOPIC_PREFIX="${MQTT_TOPIC_PREFIX:-kiosk-monitor}"
MQTT_DISCOVERY_PREFIX="${MQTT_DISCOVERY_PREFIX-homeassistant}"
MQTT_NODE_ID="${MQTT_NODE_ID:-}"
MQTT_ALLOW_COMMANDS="${MQTT_ALLOW_COMMANDS:-true}"
MQTT_ALLOW_NAVIGATE="${MQTT_ALLOW_NAVIGATE:-true}"
MQTT_NAVIGATE_ALLOWED_HOSTS="${MQTT_NAVIGATE_ALLOWED_HOSTS:-}"

# Alert webhooks (local-only; disabled by default)
ALERT_WEBHOOK_URL="${ALERT_WEBHOOK_URL:-}"
ALERT_WEBHOOK_FORMAT="${ALERT_WEBHOOK_FORMAT:-auto}"
ALERT_WEBHOOK_AUTH_FILE="${ALERT_WEBHOOK_AUTH_FILE:-}"
ALERT_COOLDOWN="${ALERT_COOLDOWN:-900}"
ALERT_WEBHOOK_ALLOW_INSECURE_HTTP="${ALERT_WEBHOOK_ALLOW_INSECURE_HTTP:-false}"

# Tracks explicit "None"/"Default" opt-outs across repeated smart-default passes
# so prepare_runtime_state stays idempotent without clobbering user opt-outs.
_FRIGATE_DARK_EXPLICIT_NONE="no"
_FRIGATE_THEME_EXPLICIT_NONE="no"

reset_config_defaults() {
  unset BROWSER BIRDSEYE_AUTO_FILL BIRDSEYE_MATCH_PATTERN BIRDSEYE_EXTENSION_DIR URL_LIST2 URL_ROTATE_INTERVAL2
  BASE_URL="$DEFAULT_BASE_URL"
  INSTALL_DIR="/usr/local/bin"
  SERVICE_PATH="/etc/systemd/system/kiosk-monitor.service"
  LOCK_FILE="/var/lock/kiosk-monitor.lock"
  STATE_FILE="/dev/shm/kiosk-monitor.state"
  GUI_USER=""
  MODE="chrome"
  MODE2=""
  URL="$DEFAULT_URL"
  URL2=""
  URL_LIST=""
  URL_ROTATE_INTERVAL=0
  URL_LIST_2=""
  URL_ROTATE_INTERVAL_2=0
  OUTPUT=""
  OUTPUT2=""
  FORCE_RESOLUTION=""
  FORCE_RESOLUTION_2=""
  FORCE_ROTATION=""
  FORCE_ROTATION_2=""
  DEBUG="false"
  CHROMIUM_BIN=""
  CHROME_EXTRA_ARGS=""
  CHROME_SCALE=""
  IGNORE_TLS_ERRORS="false"
  FRIGATE_BIRDSEYE_AUTO_FILL=""
  FRIGATE_BIRDSEYE_MATCH_PATTERN=""
  FRIGATE_BIRDSEYE_EXTENSION_DIR=""
  FRIGATE_HIDE_CHROME="false"
  FRIGATE_BIRDSEYE_WIDTH=""
  FRIGATE_BIRDSEYE_HEIGHT=""
  FRIGATE_BIRDSEYE_MARGIN=80
  FRIGATE_DARK_MODE=""
  FRIGATE_THEME=""
  FRIGATE_THEME_STORAGE_KEY="frigate-ui-theme"
  FRIGATE_COLOR_STORAGE_KEY="frigate-ui-color-scheme"
  FRIGATE_USER=""
  FRIGATE_PASSWORD=""
  FRIGATE_CREDENTIALS_FILE=""
  CHROME_VIA_JSMPEG="auto"
  CHROME_VIA_JSMPEG_CONFIG=""
  CHROME_VIA_JSMPEG_RESOLVED_REASON=""
  _FRIGATE_DARK_EXPLICIT_NONE="no"
  _FRIGATE_THEME_EXPLICIT_NONE="no"
  DEVTOOLS_AUTO_OPEN="false"
  DEVTOOLS_REMOTE_PORT=""
  VLC_BIN=""
  VLC_LOOP="true"
  VLC_NO_AUDIO="false"
  VLC_EXTRA_ARGS=""
  VLC_NETWORK_CACHING=""
  VLC_RTSP_HARDENING="auto"
  VLC_CLOCK_JITTER=0
  VLC_CLOCK_SYNCHRO=0
  VLC_NETWORK_CACHING_DEFAULT=1500
  PROFILE_ROOT=""
  PROFILE_TMPFS="false"
  PROFILE_TMPFS_PATH="/dev/shm/kiosk-monitor"
  PROFILE_SYNC_BACK="false"
  PROFILE_TMPFS_PURGE="false"
  PROFILE_ARCHIVE=""
  PROFILE_SYNC_INTERVAL=0
  SESSION_READY_DELAY=0
  SESSION_READY_CMD=""
  SESSION_READY_TIMEOUT=0
  GUI_SESSION_WAIT_TIMEOUT=300
  WAYLAND_READY_TIMEOUT=300
  WAIT_FOR_URL="true"
  WAIT_FOR_URL_TIMEOUT=0
  WAIT_FOR_RTSP_TIMEOUT=60
  MIN_UPTIME_BEFORE_START=60
  CHROME_LAUNCH_DELAY=3
  CHROME_READY_DELAY=2
  VLC_LAUNCH_DELAY=3
  SCREEN_DELAY=120
  SCREEN_SAMPLE_BYTES=524288
  SCREEN_SAMPLE_MODE="sample"
  HEALTH_INTERVAL=30
  HEALTH_CONNECT_TIMEOUT=3
  HEALTH_TOTAL_TIMEOUT=8
  HEALTH_ACCEPT_AUTH_REQUIRED="true"
  STALL_RETRIES=3
  VLC_STALL_RETRIES=20
  CORRUPT_DETECT="auto"
  CORRUPT_RETRIES=3
  HEALTH_RETRIES=6
  HEALTH_RTSP="auto"
  RESTART_WINDOW=600
  MAX_RESTARTS=10
  CLEAN_RESET=600
  OUTPUT_MISS_GRACE=3
  WAYLAND_REROUTE_GRACE=60
  WAYLAND_REROUTE_SETTLE_TICKS=3
  WAYLAND_REROUTE_SETTLE_INTERVAL=4
  WAYLAND_CURSOR_ROUTING="auto"
  WAYLAND_MAP_TIMEOUT=25
  WAYLAND_PLACEMENT_VERIFY="auto"
  WAYLAND_PLACEMENT_BAD_TICKS=2
  WAYLAND_NO_WINDOW_TICKS=4
  LOG="$LOG_DEFAULT"
  LOG_MAX_BYTES=2097152
  LOG_ROTATE_KEEP=1
  INSTANCE_MAX_MEM_MB=0
  RESTART_SCHEDULE=""
  DISPLAY_OFF_AT=""
  DISPLAY_ON_AT=""
  SERVICE_MEMORY_MAX=""
  REMOTE_CONFIG_URL=""
  REMOTE_CONFIG_INTERVAL=300
  REMOTE_CONFIG_AUTH_FILE=""
  REMOTE_CONFIG_SHA256=""
  REMOTE_CONFIG_ALLOW_INSECURE_HTTP="false"
  MQTT_HOST=""
  MQTT_PORT="1883"
  MQTT_TLS="false"
  MQTT_TLS_INSECURE="false"
  MQTT_USER=""
  MQTT_PASSWORD=""
  MQTT_PASSWORD_FILE=""
  MQTT_TOPIC_PREFIX="kiosk-monitor"
  MQTT_DISCOVERY_PREFIX="homeassistant"
  MQTT_NODE_ID=""
  MQTT_ALLOW_COMMANDS="true"
  MQTT_ALLOW_NAVIGATE="true"
  MQTT_NAVIGATE_ALLOWED_HOSTS=""
  ALERT_WEBHOOK_URL=""
  ALERT_WEBHOOK_FORMAT="auto"
  ALERT_WEBHOOK_AUTH_FILE=""
  ALERT_COOLDOWN=900
  ALERT_WEBHOOK_ALLOW_INSECURE_HTTP="false"
  LOCAL_BASE_MODE=""
  LOCAL_BASE_MODE2=""
}

apply_legacy_config_aliases() {
  if [ -z "${MODE:-}" ] && [ -n "${BROWSER:-}" ]; then
    MODE="$BROWSER"
  fi
  [ -z "${FRIGATE_BIRDSEYE_AUTO_FILL:-}" ]     && [ -n "${BIRDSEYE_AUTO_FILL:-}" ]     && FRIGATE_BIRDSEYE_AUTO_FILL="$BIRDSEYE_AUTO_FILL"
  [ -z "${FRIGATE_BIRDSEYE_MATCH_PATTERN:-}" ] && [ -n "${BIRDSEYE_MATCH_PATTERN:-}" ] && FRIGATE_BIRDSEYE_MATCH_PATTERN="$BIRDSEYE_MATCH_PATTERN"
  [ -z "${FRIGATE_BIRDSEYE_EXTENSION_DIR:-}" ] && [ -n "${BIRDSEYE_EXTENSION_DIR:-}" ] && FRIGATE_BIRDSEYE_EXTENSION_DIR="$BIRDSEYE_EXTENSION_DIR"
  [ -z "${URL_LIST_2:-}" ]                     && [ -n "${URL_LIST2:-}" ]              && URL_LIST_2="$URL_LIST2"
  if [ "${URL_ROTATE_INTERVAL_2:-0}" = "0" ] && [ -n "${URL_ROTATE_INTERVAL2:-}" ]; then
    URL_ROTATE_INTERVAL_2="$URL_ROTATE_INTERVAL2"
  fi
  return 0
}

# --- URL hygiene & credential redaction -------------------------------
_url_is_safe_arg() {
  local u=${1:-}
  [ -n "$u" ] || return 1
  case "$u" in -*) return 1 ;; esac
  [[ "$u" =~ [[:cntrl:][:space:]] ]] && return 1
  return 0
}

_redact_url_credentials() {
  local url=${1:-}
  [ -n "$url" ] || return 0
  local out="$url"
  if [[ "$out" == *"://"* ]]; then
    local scheme="${out%%://*}"
    local after="${out#*://}"
    local auth="${after%%[/?#]*}"
    local rest="${after#"$auth"}"
    if [[ "$auth" == *@* ]]; then
      auth="***@${auth##*@}"
    fi
    out="${scheme}://${auth}${rest}"
  fi
  if [[ "$out" == *"?"* && "$out" == *"="* ]]; then
    local base="${out%%\?*}"
    local q_and_frag="${out#*\?}"
    local q="$q_and_frag" frag=""
    if [[ "$q_and_frag" == *"#"* ]]; then
      q="${q_and_frag%%#*}"
      frag="#${q_and_frag#*#}"
    fi
    local new_q="" part key key_lc
    local -a qparts=()
    IFS='&' read -r -a qparts <<< "$q"
    for part in "${qparts[@]}"; do
      if [[ "$part" == *"="* ]]; then
        key="${part%%=*}"
        key_lc="${key,,}"
        case "$key_lc" in
          api_key|apikey|token|access_token|auth_token|password|passwd|pass|secret)
            part="${key}=***"
            ;;
        esac
      fi
      new_q+="${new_q:+&}${part}"
    done
    out="${base}?${new_q}${frag}"
  fi
  printf '%s\n' "$out"
}

_redact_url_list() {
  local raw=${1:-}
  [ -n "$raw" ] || return 0
  local -a entries=()
  local item out="" r
  IFS='|' read -r -a entries <<< "$raw"
  for item in "${entries[@]}"; do
    item="${item#"${item%%[![:space:]]*}"}"
    item="${item%"${item##*[![:space:]]}"}"
    [ -n "$item" ] || continue
    r=$(_redact_url_credentials "$item")
    out+="${out:+|}${r}"
  done
  printf '%s\n' "$out"
}

_split_url_list() {
  local raw=${1:-} fallback=${2:-}
  local count=0 item
  if [ -n "$raw" ]; then
    local -a entries=()
    IFS='|' read -r -a entries <<< "$raw"
    for item in "${entries[@]}"; do
      item="${item#"${item%%[![:space:]]*}"}"
      item="${item%"${item##*[![:space:]]}"}"
      [ -n "$item" ] || continue
      printf '%s\n' "$item"
      count=$((count + 1))
    done
  fi
  if [ "$count" -eq 0 ] && [ -n "$fallback" ]; then
    printf '%s\n' "$fallback"
  fi
}

_instance_playlist_urls() {
  local id=$1
  local raw="" fallback=""
  if declare -p INSTANCE_URL_LIST >/dev/null 2>&1; then
    raw="${INSTANCE_URL_LIST[$id]:-}"
  fi
  if declare -p INSTANCE_URL >/dev/null 2>&1; then
    fallback="${INSTANCE_URL[$id]:-}"
  fi
  _split_url_list "$raw" "$fallback"
}

_instance_playlist_active() {
  local id=$1
  [ "${INSTANCE_MODE[$id]:-}" = "chrome" ] || return 1
  local len=0 iv=0
  if declare -p INSTANCE_PLAYLIST_LEN >/dev/null 2>&1; then
    len="${INSTANCE_PLAYLIST_LEN[$id]:-0}"
  fi
  if declare -p INSTANCE_ROTATE_INTERVAL >/dev/null 2>&1; then
    iv="${INSTANCE_ROTATE_INTERVAL[$id]:-0}"
  fi
  [[ "$len" =~ ^[0-9]+$ ]] && [ "$len" -gt 1 ] || return 1
  [[ "$iv" =~ ^[0-9]+$ ]] && [ "$iv" -gt 0 ] || return 1
  return 0
}

# --- Frigate URL detection + smart defaults ---------------------------
declare -A _FRIGATE_ORIGIN_CACHE=()

_frigate_verify_origin() {
  local origin=$1
  [ -n "$origin" ] || return 1
  if [ -n "${_FRIGATE_ORIGIN_CACHE[$origin]:-}" ]; then
    [ "${_FRIGATE_ORIGIN_CACHE[$origin]}" = "yes" ]
    return $?
  fi
  declare -F _frigate_api_get >/dev/null 2>&1 || return 1
  local insecure="${IGNORE_TLS_ERRORS:-false}"
  local got_http_reply="no"
  # Probe strictly without Frigate credentials so we never POST
  # FRIGATE_USER/FRIGATE_PASSWORD to an unverified non-Frigate host.
  if _frigate_api_get "$origin" "/api/auth/first_time_login" 2 "" "" "$insecure"; then
    got_http_reply="yes"
    if [[ "$_FRIGATE_API_BODY" == *admin_first_time_login* ]]; then
      _FRIGATE_ORIGIN_CACHE[$origin]="yes"
      return 0
    fi
  elif [ -n "${_FRIGATE_API_HTTP_CODE:-}" ] || [ "${_FRIGATE_API_CURL_RC:-1}" -eq 22 ]; then
    got_http_reply="yes"
  fi
  if _frigate_api_get "$origin" "/api/version" 2 "" "" "$insecure"; then
    got_http_reply="yes"
    local ver_trim
    ver_trim=$(printf '%s' "$_FRIGATE_API_BODY" | tr -d '\r\n' | sed -e 's/^"//' -e 's/"$//')
    if [[ "$ver_trim" =~ ^[0-9]+\.[0-9]+([.-][A-Za-z0-9._-]+)*$ ]] && [ "${#ver_trim}" -le 48 ]; then
      _FRIGATE_ORIGIN_CACHE[$origin]="yes"
      return 0
    fi
  elif [ -n "${_FRIGATE_API_HTTP_CODE:-}" ] || [ "${_FRIGATE_API_CURL_RC:-1}" -eq 22 ]; then
    got_http_reply="yes"
  fi
  if _frigate_api_get "$origin" "/api/config" 2 "" "" "$insecure"; then
    got_http_reply="yes"
    if printf '%s' "$_FRIGATE_API_BODY" | python3 -c '
import json, sys
try:
    d = json.loads(sys.stdin.read())
    ok = isinstance(d, dict) and ("birdseye" in d or ("cameras" in d and ("go2rtc" in d or "detectors" in d or "mqtt" in d)))
    sys.exit(0 if ok else 1)
except Exception:
    sys.exit(1)
' 2>/dev/null; then
      _FRIGATE_ORIGIN_CACHE[$origin]="yes"
      return 0
    fi
  elif [ -n "${_FRIGATE_API_HTTP_CODE:-}" ] || [ "${_FRIGATE_API_CURL_RC:-1}" -eq 22 ]; then
    got_http_reply="yes"
  fi
  # Only negative-cache when the origin actually replied over HTTP; transient
  # boot-time DNS/connect/timeout errors stay uncached so recovery succeeds.
  if [ "$got_http_reply" = "yes" ]; then
    _FRIGATE_ORIGIN_CACHE[$origin]="no"
  fi
  return 1
}

is_frigate_birdseye_url() {
  local url=$1 lc
  [ -n "$url" ] || return 1
  lc=$(printf '%s' "$url" | tr '[:upper:]' '[:lower:]')
  # Matches Frigate's native hash-route ("/#birdseye"), camera-group query
  # ("/?group=birdseye"), and legacy query-style ("/?birdseye", "&birdseye").
  case "$lc" in
    *\?birdseye|*\?birdseye=*|*\?birdseye\&*|*\&birdseye|*\&birdseye=*|*\&birdseye\&*) return 0 ;;
    *\#birdseye|*\#birdseye/*|*\#birdseye\?*) return 0 ;;
    *\?group=birdseye|*\?group=birdseye\&*|*\?group=birdseye\#*|*\&group=birdseye|*\&group=birdseye\&*|*\&group=birdseye\#*) return 0 ;;
    *) return 1 ;;
  esac
}

is_frigate_url() {
  local url=$1 lc host origin weak="no"
  [ -n "$url" ] || return 1
  is_frigate_birdseye_url "$url" && return 0
  case "$url" in http://*|https://*) ;; *) return 1 ;; esac
  lc=$(printf '%s' "$url" | tr '[:upper:]' '[:lower:]')
  host="${lc#*://}"
  host="${host%%[/?#]*}"
  host="${host##*@}"
  case "$lc" in
    *\?group=*|*\&group=*) weak="yes" ;;
  esac
  case "$host" in
    *frigate*|*:5000|*:8971) weak="yes" ;;
  esac
  [ "$weak" = "yes" ] || return 1
  # Verify weak heuristic candidates against Frigate's API (cached per origin)
  # so Blue Iris UI3 (?group=...), Grafana, or other :5000/:8971 apps never get
  # Frigate CSS/JS injected or FRIGATE_USER/FRIGATE_PASSWORD POSTed to them.
  declare -F _frigate_extract_origin >/dev/null 2>&1 || return 1
  declare -F _frigate_verify_origin >/dev/null 2>&1 || return 1
  origin=$(_frigate_extract_origin "$url" || true)
  [ -n "$origin" ] || return 1
  _frigate_verify_origin "$origin"
}

_load_frigate_credentials() {
  local cf="${FRIGATE_CREDENTIALS_FILE:-}"
  [ -n "$cf" ] && [ -r "$cf" ] || return 0
  local line key val
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line#"${line%%[![:space:]]*}"}"
    case "$line" in ""|\#*) continue ;; esac
    case "$line" in *=*) ;; *) continue ;; esac
    key="${line%%=*}"
    val="${line#*=}"
    key="${key%"${key##*[![:space:]]}"}"
    val="${val#"${val%%[![:space:]]*}"}"
    val="${val%"${val##*[![:space:]]}"}"
    if [[ "$val" == \'*\' && "${#val}" -ge 2 ]]; then
      val="${val#\'}"
      val="${val%\'}"
    elif [[ "$val" == \"*\" && "${#val}" -ge 2 ]]; then
      val="${val#\"}"
      val="${val%\"}"
    fi
    case "$key" in
      FRIGATE_USER)     [ -z "${FRIGATE_USER:-}" ]     && FRIGATE_USER="$val" ;;
      FRIGATE_PASSWORD) [ -z "${FRIGATE_PASSWORD:-}" ] && FRIGATE_PASSWORD="$val" ;;
    esac
  done < "$cf"
  return 0
}

_load_mqtt_credentials() {
  local pf="${MQTT_PASSWORD_FILE:-}"
  [ -n "$pf" ] && [ -r "$pf" ] || return 0
  local line trimmed key val kv_mode="no" first_raw=""
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line%$'\r'}"
    trimmed="${line#"${line%%[![:space:]]*}"}"
    case "$trimmed" in ""|\#*) continue ;; esac
    if [[ "$trimmed" =~ ^MQTT_(USER|PASSWORD)[[:space:]]*= ]]; then
      kv_mode="yes"
      break
    fi
    [ -z "$first_raw" ] && first_raw="$line"
  done < "$pf"
  if [ "$kv_mode" = "yes" ]; then
    while IFS= read -r line || [ -n "$line" ]; do
      line="${line%$'\r'}"
      line="${line#"${line%%[![:space:]]*}"}"
      case "$line" in ""|\#*) continue ;; esac
      case "$line" in *=*) ;; *) continue ;; esac
      key="${line%%=*}"
      val="${line#*=}"
      key="${key%"${key##*[![:space:]]}"}"
      val="${val#"${val%%[![:space:]]*}"}"
      val="${val%"${val##*[![:space:]]}"}"
      if [[ "$val" == \'*\' && "${#val}" -ge 2 ]]; then
        val="${val#\'}"
        val="${val%\'}"
      elif [[ "$val" == \"*\" && "${#val}" -ge 2 ]]; then
        val="${val#\"}"
        val="${val%\"}"
      fi
      case "$key" in
        MQTT_USER)     [ -z "${MQTT_USER:-}" ]     && MQTT_USER="$val" ;;
        MQTT_PASSWORD) [ -z "${MQTT_PASSWORD:-}" ] && MQTT_PASSWORD="$val" ;;
      esac
    done < "$pf"
  elif [ -n "$first_raw" ] && [ -z "${MQTT_PASSWORD:-}" ]; then
    MQTT_PASSWORD="$first_raw"
  fi
  return 0
}

_mqtt_effective_node_id() {
  local raw="${1:-${MQTT_NODE_ID:-}}"
  if [ -z "$raw" ]; then
    raw=$(hostname -s 2>/dev/null || hostname 2>/dev/null || echo "kiosk")
  fi
  raw=$(printf '%s' "$raw" | tr -cd 'A-Za-z0-9_-')
  [ -n "$raw" ] || raw="kiosk"
  printf '%s\n' "$raw"
}

_mqtt_host_allowed() {
  local url=$1 allow="${2:-${MQTT_NAVIGATE_ALLOWED_HOSTS:-}}"
  [ -n "$allow" ] || return 0
  local after="${url#*://}"
  local authority="${after%%[/?#]*}"
  authority="${authority##*@}"
  local host=""
  if [[ "$authority" == \[* ]]; then
    host="${authority#\[}"
    host="${host%%\]*}"
  else
    host="${authority%%:*}"
  fi
  host=$(printf '%s' "$host" | tr '[:upper:]' '[:lower:]')
  [ -n "$host" ] || return 1
  local -a entries=()
  local item
  IFS=',' read -r -a entries <<< "$allow"
  for item in "${entries[@]}"; do
    item="${item#"${item%%[![:space:]]*}"}"
    item="${item%"${item##*[![:space:]]}"}"
    item="${item#\[}"
    item="${item%\]}"
    item=$(printf '%s' "$item" | tr '[:upper:]' '[:lower:]')
    [ -n "$item" ] || continue
    [ "$host" = "$item" ] && return 0
  done
  return 1
}

_valid_hhmm() {
  [[ "${1:-}" =~ ^([01][0-9]|2[0-3]):[0-5][0-9]$ ]]
}

apply_frigate_smart_defaults() {
  local is_frigate="no" u
  if [ "${MODE:-}" = "chrome" ] || [ "${MODE:-}" = "chromium" ]; then
    if declare -F _split_url_list >/dev/null 2>&1; then
      while IFS= read -r u; do
        is_frigate_birdseye_url "$u" && { is_frigate="yes"; break; }
      done < <(_split_url_list "${URL_LIST:-}" "${URL:-}")
    else
      is_frigate_birdseye_url "${URL:-}" && is_frigate="yes"
    fi
  fi
  if [ "$is_frigate" = "no" ] && { [ "${MODE2:-}" = "chrome" ] || [ "${MODE2:-}" = "chromium" ]; }; then
    if declare -F _split_url_list >/dev/null 2>&1; then
      while IFS= read -r u; do
        is_frigate_birdseye_url "$u" && { is_frigate="yes"; break; }
      done < <(_split_url_list "${URL_LIST_2:-}" "${URL2:-}")
    else
      is_frigate_birdseye_url "${URL2:-}" && is_frigate="yes"
    fi
  fi
  [ "$is_frigate" = "yes" ] || return 0
  # Fill in opinionated defaults only when the user left the value empty
  # (not when they explicitly opted out via "None"/"Default").
  [ -z "${FRIGATE_BIRDSEYE_AUTO_FILL:-}" ] && FRIGATE_BIRDSEYE_AUTO_FILL="true"
  [ -z "${FRIGATE_DARK_MODE:-}" ] && [ "${_FRIGATE_DARK_EXPLICIT_NONE:-no}" != "yes" ] && FRIGATE_DARK_MODE="Dark"
  [ -z "${FRIGATE_THEME:-}" ]     && [ "${_FRIGATE_THEME_EXPLICIT_NONE:-no}" != "yes" ] && FRIGATE_THEME="High Contrast"
  return 0
}

_sanitize_uint_var() {
  local var=$1 min=$2 fallback=$3
  local cur="${!var:-}"
  if [ -z "$cur" ]; then
    printf -v "$var" '%s' "$fallback"
    return 0
  fi
  if ! [[ "$cur" =~ ^[0-9]+$ ]] || [ "$cur" -lt "$min" ]; then
    echo "Warning: invalid ${var}='${cur}' (must be an integer >= ${min}; falling back to ${fallback})" >&2
    printf -v "$var" '%s' "$fallback"
  fi
}

_normalize_tristate_var() {
  local var=$1
  local lc
  lc=$(printf '%s' "${!var:-auto}" | tr '[:upper:]' '[:lower:]')
  case "$lc" in
    true|1|yes|on)  printf -v "$var" '%s' "true" ;;
    false|0|no|off) printf -v "$var" '%s' "false" ;;
    *)              printf -v "$var" '%s' "auto" ;;
  esac
}

normalize_config_values() {
  local _var val _theme_lc
  for _var in MODE MODE2 VLC_LOOP VLC_NO_AUDIO PROFILE_TMPFS PROFILE_SYNC_BACK PROFILE_TMPFS_PURGE \
              FRIGATE_BIRDSEYE_AUTO_FILL FRIGATE_HIDE_CHROME IGNORE_TLS_ERRORS DEVTOOLS_AUTO_OPEN WAIT_FOR_URL \
              HEALTH_ACCEPT_AUTH_REQUIRED REMOTE_CONFIG_ALLOW_INSECURE_HTTP \
              MQTT_TLS MQTT_TLS_INSECURE MQTT_ALLOW_COMMANDS MQTT_ALLOW_NAVIGATE \
              ALERT_WEBHOOK_ALLOW_INSECURE_HTTP; do
    val="${!_var:-}"
    val="$(printf '%s' "$val" | tr '[:upper:]' '[:lower:]')"
    printf -v "$_var" '%s' "$val"
  done
  case "${HEALTH_ACCEPT_AUTH_REQUIRED:-true}" in true|false) ;; *) HEALTH_ACCEPT_AUTH_REQUIRED="true" ;; esac
  case "${REMOTE_CONFIG_ALLOW_INSECURE_HTTP:-false}" in true|false) ;; *) REMOTE_CONFIG_ALLOW_INSECURE_HTTP="false" ;; esac
  case "${MQTT_TLS:-false}" in true|false) ;; *) MQTT_TLS="false" ;; esac
  case "${MQTT_TLS_INSECURE:-false}" in true|false) ;; *) MQTT_TLS_INSECURE="false" ;; esac
  case "${MQTT_ALLOW_COMMANDS:-true}" in true|false) ;; *) MQTT_ALLOW_COMMANDS="true" ;; esac
  case "${MQTT_ALLOW_NAVIGATE:-true}" in true|false) ;; *) MQTT_ALLOW_NAVIGATE="true" ;; esac
  case "${ALERT_WEBHOOK_ALLOW_INSECURE_HTTP:-false}" in true|false) ;; *) ALERT_WEBHOOK_ALLOW_INSECURE_HTTP="false" ;; esac
  ALERT_WEBHOOK_FORMAT=$(printf '%s' "${ALERT_WEBHOOK_FORMAT:-auto}" | tr '[:upper:]' '[:lower:]')
  case "$ALERT_WEBHOOK_FORMAT" in
    auto|json|ntfy|discord|slack) ;;
    *)
      echo "Warning: invalid ALERT_WEBHOOK_FORMAT='${ALERT_WEBHOOK_FORMAT}' (expected auto|json|ntfy|discord|slack; falling back to auto)" >&2
      ALERT_WEBHOOK_FORMAT="auto"
      ;;
  esac

  for _var in CHROME_VIA_JSMPEG HEALTH_RTSP VLC_RTSP_HARDENING WAYLAND_CURSOR_ROUTING WAYLAND_PLACEMENT_VERIFY CORRUPT_DETECT; do
    _normalize_tristate_var "$_var"
  done

  case "$MODE" in chromium|chrome) MODE="chrome" ;; esac
  case "$MODE2" in chromium|chrome) MODE2="chrome" ;; esac

  case "$(printf '%s' "${FRIGATE_DARK_MODE:-}" | tr '[:upper:]' '[:lower:]')" in
    light)  FRIGATE_DARK_MODE="light";  _FRIGATE_DARK_EXPLICIT_NONE="no" ;;
    dark)   FRIGATE_DARK_MODE="dark";   _FRIGATE_DARK_EXPLICIT_NONE="no" ;;
    system) FRIGATE_DARK_MODE="system"; _FRIGATE_DARK_EXPLICIT_NONE="no" ;;
    none)   FRIGATE_DARK_MODE="";       _FRIGATE_DARK_EXPLICIT_NONE="yes" ;;
    *)      FRIGATE_DARK_MODE="" ;;
  esac

  _theme_lc=$(printf '%s' "${FRIGATE_THEME:-}" | tr '[:upper:]' '[:lower:]' | tr ' ' '-')
  _theme_lc="${_theme_lc#theme-}"
  case "$_theme_lc" in
    blue|green|nord|red|high-contrast) FRIGATE_THEME="$_theme_lc"; _FRIGATE_THEME_EXPLICIT_NONE="no" ;;
    default|none)                      FRIGATE_THEME="";           _FRIGATE_THEME_EXPLICIT_NONE="yes" ;;
    "")                                FRIGATE_THEME="" ;;
    *)  echo "Warning: unrecognized FRIGATE_THEME='$FRIGATE_THEME' (passing through as-is)" >&2
        FRIGATE_THEME="$_theme_lc"; _FRIGATE_THEME_EXPLICIT_NONE="no" ;;
  esac

  if [ -n "${CHROME_SCALE:-}" ]; then
    if ! [[ "$CHROME_SCALE" =~ ^[0-9]+(\.[0-9]+)?$ ]] || ! awk -v v="$CHROME_SCALE" 'BEGIN{exit !(v+0 > 0)}'; then
      echo "Warning: invalid CHROME_SCALE='$CHROME_SCALE' (must be a positive number; ignoring)" >&2
      CHROME_SCALE=""
    fi
  fi

  if [ -n "${RESTART_SCHEDULE:-}" ] && ! _valid_hhmm "$RESTART_SCHEDULE"; then
    echo "Warning: invalid RESTART_SCHEDULE='$RESTART_SCHEDULE' (expected HH:MM 24h; disabling)" >&2
    RESTART_SCHEDULE=""
  fi
  if [ -n "${DISPLAY_OFF_AT:-}" ] && ! _valid_hhmm "$DISPLAY_OFF_AT"; then
    echo "Warning: invalid DISPLAY_OFF_AT='$DISPLAY_OFF_AT' (expected HH:MM 24h; disabling)" >&2
    DISPLAY_OFF_AT=""
  fi
  if [ -n "${DISPLAY_ON_AT:-}" ] && ! _valid_hhmm "$DISPLAY_ON_AT"; then
    echo "Warning: invalid DISPLAY_ON_AT='$DISPLAY_ON_AT' (expected HH:MM 24h; disabling)" >&2
    DISPLAY_ON_AT=""
  fi

  case "${SCREEN_SAMPLE_MODE:-sample}" in full|sample) ;; *) SCREEN_SAMPLE_MODE="sample" ;; esac
  if ! [[ "${SCREEN_SAMPLE_BYTES:-524288}" =~ ^[0-9]+$ ]] || [ "${SCREEN_SAMPLE_BYTES:-524288}" -le 0 ]; then
    SCREEN_SAMPLE_BYTES=524288
  fi

  # Sanitize every integer knob used in arithmetic or numeric comparisons
  # so a typo in kiosk-monitor.conf cannot abort the watchdog under set -e.
  _sanitize_uint_var WAYLAND_PLACEMENT_BAD_TICKS     1 2
  _sanitize_uint_var WAYLAND_NO_WINDOW_TICKS         1 4
  _sanitize_uint_var WAYLAND_MAP_TIMEOUT             1 25
  _sanitize_uint_var WAIT_FOR_RTSP_TIMEOUT           0 60
  _sanitize_uint_var WAIT_FOR_URL_TIMEOUT            0 0
  _sanitize_uint_var HEALTH_CONNECT_TIMEOUT          1 3
  _sanitize_uint_var HEALTH_TOTAL_TIMEOUT            1 8
  _sanitize_uint_var HEALTH_INTERVAL                 1 30
  _sanitize_uint_var HEALTH_RETRIES                  1 6
  _sanitize_uint_var STALL_RETRIES                   0 3
  _sanitize_uint_var VLC_STALL_RETRIES               0 20
  _sanitize_uint_var CORRUPT_RETRIES                 0 3
  _sanitize_uint_var OUTPUT_MISS_GRACE               1 3
  _sanitize_uint_var RESTART_WINDOW                  1 600
  _sanitize_uint_var MAX_RESTARTS                    1 10
  _sanitize_uint_var CLEAN_RESET                     1 600
  _sanitize_uint_var SCREEN_DELAY                    0 120
  _sanitize_uint_var WAYLAND_REROUTE_GRACE           0 60
  _sanitize_uint_var WAYLAND_REROUTE_SETTLE_TICKS    0 3
  _sanitize_uint_var WAYLAND_REROUTE_SETTLE_INTERVAL 1 4
  _sanitize_uint_var LOG_MAX_BYTES                   0 2097152
  _sanitize_uint_var LOG_ROTATE_KEEP                 0 1
  _sanitize_uint_var MIN_UPTIME_BEFORE_START         0 60
  _sanitize_uint_var GUI_SESSION_WAIT_TIMEOUT        0 300
  _sanitize_uint_var WAYLAND_READY_TIMEOUT           0 300
  _sanitize_uint_var SESSION_READY_DELAY             0 0
  _sanitize_uint_var SESSION_READY_TIMEOUT           0 0
  _sanitize_uint_var CHROME_LAUNCH_DELAY             0 3
  _sanitize_uint_var CHROME_READY_DELAY              0 2
  _sanitize_uint_var VLC_LAUNCH_DELAY                0 3
  _sanitize_uint_var PROFILE_SYNC_INTERVAL           0 0
  _sanitize_uint_var INSTANCE_MAX_MEM_MB             0 0
  _sanitize_uint_var URL_ROTATE_INTERVAL             0 0
  _sanitize_uint_var URL_ROTATE_INTERVAL_2           0 0
  _sanitize_uint_var REMOTE_CONFIG_INTERVAL          0 300
  _sanitize_uint_var ALERT_COOLDOWN                  0 900
  if [ "$REMOTE_CONFIG_INTERVAL" -gt 0 ] && [ "$REMOTE_CONFIG_INTERVAL" -lt 60 ]; then
    echo "Warning: REMOTE_CONFIG_INTERVAL='${REMOTE_CONFIG_INTERVAL}' is below minimum 60s; clamping to 60" >&2
    REMOTE_CONFIG_INTERVAL=60
  fi
  if [ -n "${REMOTE_CONFIG_SHA256:-}" ]; then
    REMOTE_CONFIG_SHA256=$(printf '%s' "$REMOTE_CONFIG_SHA256" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]')
    if ! [[ "$REMOTE_CONFIG_SHA256" =~ ^[0-9a-f]{64}$ ]]; then
      echo "Warning: invalid REMOTE_CONFIG_SHA256 (expected 64 hex chars)" >&2
    fi
  fi

  if [ -n "${MQTT_HOST:-}" ]; then
    MQTT_HOST="${MQTT_HOST#"${MQTT_HOST%%[![:space:]]*}"}"
    MQTT_HOST="${MQTT_HOST%"${MQTT_HOST##*[![:space:]]}"}"
  fi
  if [ "$MQTT_TLS" = "true" ] && { [ -z "${MQTT_PORT:-}" ] || [ "${MQTT_PORT}" = "1883" ]; }; then
    MQTT_PORT="8883"
  elif [ -z "${MQTT_PORT:-}" ]; then
    MQTT_PORT="1883"
  fi
  if ! [[ "$MQTT_PORT" =~ ^[0-9]+$ ]] || [ "$MQTT_PORT" -lt 1 ] || [ "$MQTT_PORT" -gt 65535 ]; then
    local _mqtt_def_port="1883"
    [ "$MQTT_TLS" = "true" ] && _mqtt_def_port="8883"
    echo "Warning: invalid MQTT_PORT='${MQTT_PORT}' (must be 1..65535; falling back to ${_mqtt_def_port})" >&2
    MQTT_PORT="$_mqtt_def_port"
  fi
  local _mqtt_clean
  if [ -z "${MQTT_TOPIC_PREFIX:-}" ]; then
    MQTT_TOPIC_PREFIX="kiosk-monitor"
  else
    _mqtt_clean=$(printf '%s' "$MQTT_TOPIC_PREFIX" | tr -cd 'A-Za-z0-9/_-' | sed -E 's#/+#/#g; s#^/+##; s#/+$##')
    if [ -z "$_mqtt_clean" ]; then
      echo "Warning: invalid MQTT_TOPIC_PREFIX='${MQTT_TOPIC_PREFIX}' (falling back to kiosk-monitor)" >&2
      MQTT_TOPIC_PREFIX="kiosk-monitor"
    else
      [ "$_mqtt_clean" != "$MQTT_TOPIC_PREFIX" ] && echo "Warning: sanitized MQTT_TOPIC_PREFIX to '${_mqtt_clean}'" >&2
      MQTT_TOPIC_PREFIX="$_mqtt_clean"
    fi
  fi
  if [ -n "${MQTT_DISCOVERY_PREFIX:-}" ]; then
    _mqtt_clean=$(printf '%s' "$MQTT_DISCOVERY_PREFIX" | tr -cd 'A-Za-z0-9/_-' | sed -E 's#/+#/#g; s#^/+##; s#/+$##')
    [ "$_mqtt_clean" != "$MQTT_DISCOVERY_PREFIX" ] && echo "Warning: sanitized MQTT_DISCOVERY_PREFIX to '${_mqtt_clean}'" >&2
    MQTT_DISCOVERY_PREFIX="$_mqtt_clean"
  fi
  if [ -n "${MQTT_NODE_ID:-}" ]; then
    _mqtt_clean=$(printf '%s' "$MQTT_NODE_ID" | tr -cd 'A-Za-z0-9_-')
    [ "$_mqtt_clean" != "$MQTT_NODE_ID" ] && echo "Warning: sanitized MQTT_NODE_ID to '${_mqtt_clean}'" >&2
    MQTT_NODE_ID="$_mqtt_clean"
  fi
  if [ -n "${MQTT_NAVIGATE_ALLOWED_HOSTS:-}" ]; then
    local -a _mhosts=()
    local _mh _mh_out=""
    IFS=',' read -r -a _mhosts <<< "$MQTT_NAVIGATE_ALLOWED_HOSTS"
    for _mh in "${_mhosts[@]}"; do
      _mh="${_mh#"${_mh%%[![:space:]]*}"}"
      _mh="${_mh%"${_mh##*[![:space:]]}"}"
      _mh=$(printf '%s' "$_mh" | tr '[:upper:]' '[:lower:]')
      [ -n "$_mh" ] || continue
      _mh_out+="${_mh_out:+,}${_mh}"
    done
    MQTT_NAVIGATE_ALLOWED_HOSTS="$_mh_out"
  fi
}

# main_init: applies legacy aliases, credentials file, Frigate smart defaults, and normalization.
# Invoked only by actions that evaluate effective runtime config (--run,
# --doctor, --status) — never before --version/--help/--configure/--reconfig.
main_init() {
  apply_legacy_config_aliases
  _load_frigate_credentials
  declare -F _load_mqtt_credentials >/dev/null 2>&1 && _load_mqtt_credentials
  apply_frigate_smart_defaults
  # Ensure autofill has a concrete value once smart defaults have run.
  FRIGATE_BIRDSEYE_AUTO_FILL="${FRIGATE_BIRDSEYE_AUTO_FILL:-false}"
  normalize_config_values
}

SHUTDOWN_REQUESTED=false
INSTANCES_STOPPED=false
RELOAD_REQUESTED=false
DEFERRED_LAUNCH_DONE=false
PROFILE_SYNC_PID=""
MQTT_BRIDGE_PID=""
MQTT_BRIDGE_PID_FILE=""
MQTT_BRIDGE_CFG=""
MQTT_CMD_FILE=""
CLI_CMD_FILE=""
_MQTT_WAKE=0
_CLI_DRAINED_COUNT=0
_SLEEP_PID=""
_DISPLAY_MANUAL_STATE=""
_DISPLAY_SCHED_PREV=""
_ALERT_LAST_PID=""
RESOLVED_LAUNCH_URL=""
declare -A ALERT_LAST_SENT=()
declare -A _INSTANCE_CLI_CDP=()
declare -A OUTPUT_GEOMETRY=()
OUTPUTS_NAMES=()

# Per-instance state (associative arrays keyed by instance id 1/2)
declare -A INSTANCE_MODE=()
declare -A INSTANCE_URL=()
declare -A INSTANCE_OUTPUT=()
declare -A INSTANCE_PID=()
declare -A INSTANCE_LAST_HASH=()
declare -A INSTANCE_STALL_COUNT=()
declare -A INSTANCE_CORRUPT_COUNT=()
declare -A INSTANCE_CORRUPT_STREAK=()
declare -A INSTANCE_CORRUPT_COOLDOWN_UNTIL=()
declare -A INSTANCE_RELAUNCH_AT=()
CAPTURED_HASH=""
CAPTURED_CORRUPT="no"
CAPTURED_CORRUPT_DETAIL=""
_CAPTURE_TMP=""
declare -A INSTANCE_FAIL_COUNT=()
declare -A INSTANCE_HEALTHY_SINCE=()
declare -A INSTANCE_BACKOFF_UNTIL=()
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
declare -A INSTANCE_IS_FRIGATE=()
declare -A INSTANCE_JSMPEG=()
declare -A INSTANCE_JSMPEG_REASON=()
declare -A INSTANCE_RSS_MB=()
declare -A INSTANCE_LAST_RECYCLE_DAY=()
declare -A INSTANCE_DISPLAY_OFF=()
declare -A INSTANCE_URL_LIST=()
declare -A INSTANCE_ROTATE_INTERVAL=()
declare -A INSTANCE_ACTIVE_URL=()
declare -A INSTANCE_PLAYLIST_IDX=()
declare -A INSTANCE_PLAYLIST_LEN=()
declare -A INSTANCE_NEXT_ROTATE=()
declare -A INSTANCE_FRIGATE_MATCHES=()
declare -A INSTANCE_NAV_RETURN_AT=()
declare -A INSTANCE_NAV_RETURN_URL=()
INSTANCES=()
REMOTE_CONFIG_STATUS="disabled"
REMOTE_CONFIG_SOURCE="local"
REMOTE_CONFIG_LAST_SYNC=0
REMOTE_CONFIG_APPLIED_HASH=""
REMOTE_CONFIG_LAST_URL=""
LOCAL_BASE_MODE="${MODE:-chrome}"
LOCAL_BASE_MODE2="${MODE2:-}"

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

gui_user_home() {
  local u="${1:-${GUI_USER:-}}" h=""
  if [ -n "$u" ]; then
    h=$(getent passwd "$u" 2>/dev/null | cut -d: -f6 || true)
  fi
  if [ -n "$h" ]; then
    printf '%s\n' "$h"
  elif [ -n "$u" ]; then
    printf '/home/%s\n' "$u"
  else
    printf '%s\n' "${HOME:-/tmp}"
  fi
}

_wayland_find_socket() {
  local rt=$1 sock
  [ -d "$rt" ] || return 1
  for sock in "$rt"/wayland-*; do
    case "$sock" in *.lock) continue ;; esac
    if [ -S "$sock" ]; then
      basename "$sock"
      return 0
    fi
  done
  return 1
}

_validate_xml_file() {
  local path=$1
  [ -r "$path" ] || return 1
  command -v python3 >/dev/null 2>&1 || return 0
  python3 -c 'import sys, xml.etree.ElementTree as ET; ET.parse(sys.argv[1])' "$path" >/dev/null 2>&1
}

rotate_log_if_needed() {
  local target="${1:-${LOG:-}}"
  local runner="${2:-}"
  local max="${LOG_MAX_BYTES:-2097152}"
  [[ "$max" =~ ^[0-9]+$ ]] || return 0
  [ "$max" -gt 0 ] || return 0
  [ -n "$target" ] && [ -f "$target" ] || return 0
  local size
  size=$(stat -c %s "$target" 2>/dev/null || echo 0)
  [[ "$size" =~ ^[0-9]+$ ]] || return 0
  [ "$size" -gt "$max" ] || return 0
  local keep="${LOG_ROTATE_KEEP:-1}"
  [[ "$keep" =~ ^[0-9]+$ ]] || keep=1
  # copy-truncate keeps open fds (tee, vlc --logfile) valid; use as_gui for
  # GUI-user-owned files in sticky /tmp so root doesn't hit fs.protected_regular.
  if [ "$runner" = "as_gui" ]; then
    if [ "$keep" -gt 0 ]; then
      as_gui cp -f "$target" "${target}.1" 2>/dev/null || true
    fi
    as_gui sh -c ': > "$1"' _ "$target" 2>/dev/null || true
  else
    if [ "$keep" -gt 0 ]; then
      cp -f "$target" "${target}.1" 2>/dev/null || true
    fi
    : > "$target" 2>/dev/null || true
  fi
  return 0
}

open_lock_file() {
  local requested=$1
  local uid="${EUID:-$(id -u)}"
  local -a candidates=()
  [ -n "$requested" ] && candidates+=( "$requested" )
  if [ "$uid" -ne 0 ] && [ -n "${XDG_RUNTIME_DIR:-}" ]; then
    candidates+=( "${XDG_RUNTIME_DIR%/}/kiosk-monitor.lock" )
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
  # Strip path, query, fragment, and any embedded userinfo (all invalid in Chrome match patterns).
  local netloc="${remainder%%[/?#]*}"
  netloc="${netloc##*@}"
  [ -z "$netloc" ] && netloc="*"
  printf '%s://%s/*\n' "$scheme" "$netloc"
}

_frigate_extract_origin() {
  local raw=$1
  case "$raw" in http://*|https://*) ;; *) return 1 ;; esac
  local scheme="${raw%%://*}"
  local rest="${raw#*://}"
  local netloc="${rest%%[/?#]*}"
  netloc="${netloc##*@}"
  [ -n "$netloc" ] || return 1
  printf '%s://%s\n' "$scheme" "$netloc"
}

_FRIGATE_API_BODY=""
_FRIGATE_API_HTTP_CODE=""
_FRIGATE_API_CURL_RC=0
_FRIGATE_API_AUTH_USED="no"

# _frigate_api_get: fetch a Frigate API path, handling self-signed TLS and
# optional port-8971 /api/login JWT cookie auth on HTTP 401 without exposing
# passwords on the command line. Preserves bare-URL-last curl invocation so
# offline test mocks work identically.
_frigate_api_get() {
  local origin=$1 path=$2 timeout=${3:-5}
  local user pass insecure
  if [ "$#" -ge 4 ]; then user=$4; else user="${FRIGATE_USER:-}"; fi
  if [ "$#" -ge 5 ]; then pass=$5; else pass="${FRIGATE_PASSWORD:-}"; fi
  if [ "$#" -ge 6 ]; then insecure=$6; else insecure="${IGNORE_TLS_ERRORS:-false}"; fi
  _FRIGATE_API_BODY=""
  _FRIGATE_API_HTTP_CODE=""
  _FRIGATE_API_CURL_RC=0
  _FRIGATE_API_AUTH_USED="no"
  local full_url="${origin%/}${path}"
  if declare -F _url_is_safe_arg >/dev/null 2>&1 && ! _url_is_safe_arg "$full_url"; then
    return 1
  fi
  local -a cflags=( -fsSL --connect-timeout 3 --max-time "$timeout" )
  local -a pflags=( -sS -L --connect-timeout 3 --max-time "$timeout" )
  if [ "$insecure" = "true" ]; then
    cflags+=( -k )
    pflags+=( -k )
  fi
  local body="" rc=0
  body=$(curl "${cflags[@]}" -- "$full_url" 2>/dev/null) || rc=$?
  if [ "$rc" -eq 0 ] && [ -n "$body" ]; then
    _FRIGATE_API_BODY="$body"
    _FRIGATE_API_HTTP_CODE="200"
    _FRIGATE_API_CURL_RC=0
    return 0
  fi
  _FRIGATE_API_CURL_RC="$rc"
  if [ "$rc" -eq 22 ]; then
    local code=""
    code=$(curl "${pflags[@]}" -o /dev/null -w "%{http_code}" -- "$full_url" 2>/dev/null || true)
    [[ "$code" =~ ^[0-9]{3}$ ]] && _FRIGATE_API_HTTP_CODE="$code"
    if [ "$_FRIGATE_API_HTTP_CODE" = "401" ] && [ -n "$user" ] && [ -n "$pass" ]; then
      local jar payload login_rc=0
      jar=$(mktemp /dev/shm/km-frigate-cookie.XXXXXX 2>/dev/null || mktemp)
      chmod 0600 "$jar" 2>/dev/null || true
      payload=$(KM_AUTH_USER="$user" KM_AUTH_PASS="$pass" python3 - <<'PY' 2>/dev/null
import json, os
print(json.dumps({"user": os.environ["KM_AUTH_USER"], "password": os.environ["KM_AUTH_PASS"]}))
PY
      ) || payload=""
      if [ -n "$payload" ]; then
        printf '%s' "$payload" | curl "${cflags[@]}" -X POST \
          -H "Content-Type: application/json" \
          -H "X-CSRF-TOKEN: 1" \
          -c "$jar" \
          --data-binary @- \
          -- "${origin%/}/api/login" >/dev/null 2>&1 || login_rc=$?
        if [ "$login_rc" -eq 0 ]; then
          rc=0
          body=$(curl "${cflags[@]}" -b "$jar" -- "$full_url" 2>/dev/null) || rc=$?
          if [ "$rc" -eq 0 ] && [ -n "$body" ]; then
            rm -f "$jar"
            _FRIGATE_API_BODY="$body"
            _FRIGATE_API_HTTP_CODE="200"
            _FRIGATE_API_CURL_RC=0
            _FRIGATE_API_AUTH_USED="yes"
            return 0
          fi
          _FRIGATE_API_CURL_RC="$rc"
        fi
      fi
      rm -f "$jar"
    fi
  fi
  return 1
}

_frigate_parse_birdseye_restream() {
  python3 -c '
import json, sys
try:
    c = json.loads(sys.stdin.read())
    if not isinstance(c, dict):
        print("error")
    else:
        bs = c.get("birdseye")
        bs = bs if isinstance(bs, dict) else {}
        print("true" if bs.get("restream") else "false")
except Exception:
    print("error")
' 2>/dev/null || printf 'error\n'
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
  if grep -q '[^[:space:]]' < <(loginctl show-user "$GUI_USER" -p Sessions --value 2>/dev/null); then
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
  # Set WAYLAND_DISPLAY / SESSION_TYPE / SESSION_COMPOSITOR if a live socket
  # and matching Wayland compositor exist for uid $1.
  local uid=$1 rt="/run/user/$1" found="" comp=""
  local -a KNOWN=( labwc sway hyprland river weston )
  found=$(_wayland_find_socket "$rt" || true)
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
  local xauth="${XAUTHORITY:-$(gui_user_home "$GUI_USER")/.Xauthority}"
  local -a candidates=()
  [ -n "${DISPLAY:-}" ] && candidates+=( "$DISPLAY" )
  local sock
  for sock in /tmp/.X11-unix/X*; do
    [ -S "$sock" ] || continue
    candidates+=( ":${sock#/tmp/.X11-unix/X}" )
  done
  local cand
  command -v xset >/dev/null 2>&1 || return 1
  for cand in "${candidates[@]}"; do
    [ -n "$cand" ] || continue
    if [ "${EUID:-$(id -u)}" -eq "$uid" ] 2>/dev/null; then
      if DISPLAY="$cand" XAUTHORITY="$xauth" xset q >/dev/null 2>&1; then
        disp="$cand"; break
      fi
    elif sudo -n -u "$GUI_USER" env DISPLAY="$cand" XAUTHORITY="$xauth" xset q >/dev/null 2>&1; then
      disp="$cand"; break
    fi
  done
  [ -n "$disp" ] || return 1
  DISPLAY="$disp"
  export DISPLAY
  XAUTHORITY="$xauth"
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
    local xauth="${XAUTHORITY:-$(gui_user_home "$GUI_USER")/.Xauthority}"
    sudo -n -u "$GUI_USER" \
      env XDG_RUNTIME_DIR="/run/user/$GUI_UID" \
          WAYLAND_DISPLAY="${WAYLAND_DISPLAY:-}" \
          DISPLAY="${DISPLAY:-}" \
          XAUTHORITY="$xauth" \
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
    geom=$(printf '%s' "$line" | grep -oE '[0-9]+x[0-9]+\+[0-9-]+\+[0-9-]+' | head -1 || true)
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
    if scale > 0 and scale != 1.0:
        w = int(round(w / scale)); h = int(round(h / scale))
    transform = str(o.get("transform", "normal") or "normal")
    if transform in ("90", "270", "flipped-90", "flipped-270"):
        w, h = h, w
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
    user_home=$(gui_user_home "$GUI_USER")
  fi
  # Plain conf files / fragments. No *.conf restriction — Debian's actual
  # filename is /etc/chromium.d/default-flags with no extension.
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
  local wrapper
  wrapper=$(chromium_binary)
  [ -n "$wrapper" ] && [ -r "$wrapper" ] && files+=( "$wrapper" )
  local combined="" path features
  for path in "${files[@]}"; do
    [ -e "$path" ] || continue          # glob may produce literal pattern
    [ -d "$path" ] && continue          # skip dirs that fell out of /*
    [ -r "$path" ] || continue
    # Skip binary files (-I) and strip full-line shell comments so commented-out
    # CHROMIUM_FLAGS examples don't get merged into the active switch list.
    grep -Iq . "$path" 2>/dev/null || continue
    while IFS= read -r features; do
      [ -n "$features" ] || continue
      combined+="${combined:+,}$features"
    done < <(
      sed -e '/^[[:space:]]*#/d' "$path" 2>/dev/null \
        | grep -hoE -- "${switch}[\"']?[A-Za-z0-9_,/-]+" 2>/dev/null \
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
  command -v vlc >/dev/null 2>&1 && { command -v vlc; return 0; }
  command -v cvlc >/dev/null 2>&1 && { command -v cvlc; return 0; }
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
  if declare -p INSTANCE_ACTIVE_URL >/dev/null 2>&1 && [ -n "${INSTANCE_ACTIVE_URL[$id]:-}" ]; then
    url="${INSTANCE_ACTIVE_URL[$id]}"
  fi
  mkdir -p "$profile_dir"
  local pref="$profile_dir/Preferences"
  local local_state="$profile_root/Local State"
  [ -f "$pref" ] || printf '{}\n' > "$pref"
  PREF_PATH="$pref" STATE_PATH="$local_state" TARGET_URL="$url" python3 <<'PYTHON'
import json, os, tempfile

def load_json(p):
    try:
        with open(p, 'r', encoding='utf-8') as fh:
            data = json.load(fh)
            return data if isinstance(data, dict) else {}
    except (FileNotFoundError, json.JSONDecodeError, OSError):
        return {}

def write_json_atomic(p, data):
    d = os.path.dirname(p) or '.'
    fd, tmp = tempfile.mkstemp(prefix='.km-json-', dir=d)
    try:
        with os.fdopen(fd, 'w', encoding='utf-8') as fh:
            json.dump(data, fh, indent=2, sort_keys=True)
        os.chmod(tmp, 0o644)
        os.replace(tmp, p)
    except Exception:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise

pref_path = os.environ['PREF_PATH']
state_path = os.environ['STATE_PATH']
target_url = os.environ.get('TARGET_URL', '')

prefs = load_json(pref_path)
profile = prefs.setdefault('profile', {})
if not isinstance(profile, dict):
    profile = {}; prefs['profile'] = profile
profile['exit_type'] = 'Normal'
profile['exited_cleanly'] = True
session = prefs.setdefault('session', {})
if not isinstance(session, dict):
    session = {}; prefs['session'] = session
session['restore_on_startup'] = 0
session['startup_urls'] = []
session['urls_to_restore_on_startup'] = []
session['recently_closed_tabs'] = []
browser = prefs.setdefault('browser', {})
if not isinstance(browser, dict):
    browser = {}; prefs['browser'] = browser
browser['last_opened_urls'] = [target_url] if target_url else []
browser['show_home_button'] = False
browser['check_default_browser'] = False
dist = prefs.setdefault('distribution', {})
if not isinstance(dist, dict):
    dist = {}; prefs['distribution'] = dist
dist['show_welcome_page'] = False
dist['skip_first_run_ui'] = True
write_json_atomic(pref_path, prefs)

state = load_json(state_path)
sp = state.setdefault('profile', {})
if not isinstance(sp, dict):
    sp = {}; state['profile'] = sp
sp['exit_type'] = 'Normal'
sp.setdefault('last_used', 'Default')
write_json_atomic(state_path, state)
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
  local url="${INSTANCE_URL[$id]:-}"
  local is_frig=""
  if declare -p INSTANCE_IS_FRIGATE >/dev/null 2>&1; then
    is_frig="${INSTANCE_IS_FRIGATE[$id]:-}"
  fi
  local inst_count=0
  if declare -p INSTANCES >/dev/null 2>&1; then
    inst_count="${#INSTANCES[@]}"
  fi
  # Scope Frigate helper per Chrome instance so a non-Frigate second display
  # never inherits Frigate CSS/JS/localStorage mutations.
  if [ "$is_frig" = "no" ] && [ -z "${FRIGATE_BIRDSEYE_MATCH_PATTERN:-}" ]; then
    return 1
  fi
  if [ -z "$is_frig" ] && [ "$inst_count" -ge 2 ] \
     && [ -z "${FRIGATE_BIRDSEYE_MATCH_PATTERN:-}" ] \
     && declare -F is_frigate_url >/dev/null 2>&1 && ! is_frigate_url "$url"; then
    return 1
  fi

  local autofill="${FRIGATE_BIRDSEYE_AUTO_FILL:-false}"
  local hide_chrome="${FRIGATE_HIDE_CHROME:-false}"
  local dark="${FRIGATE_DARK_MODE:-}" theme="${FRIGATE_THEME:-}"
  local jsmpeg="${CHROME_VIA_JSMPEG:-false}"
  if declare -p INSTANCE_JSMPEG >/dev/null 2>&1 && [ -n "${INSTANCE_JSMPEG[$id]:-}" ]; then
    jsmpeg="${INSTANCE_JSMPEG[$id]}"
  fi
  local has_auth="no"
  if [ -n "${FRIGATE_USER:-}" ] && [ -n "${FRIGATE_PASSWORD:-}" ]; then
    has_auth="yes"
  fi
  # Skip entirely when nothing is customised
  [ "$autofill" = "true" ] || [ "$hide_chrome" = "true" ] || [ -n "$dark" ] \
    || [ -n "$theme" ] || [ "$jsmpeg" = "true" ] || [ "$has_auth" = "yes" ] || return 1

  local profile_root=${INSTANCE_PROFILE_DIR[$id]}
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
  local -a match_patterns=()
  if [ -n "$match_pattern" ]; then
    match_patterns=( "$match_pattern" )
  elif declare -p INSTANCE_FRIGATE_MATCHES >/dev/null 2>&1 && [ -n "${INSTANCE_FRIGATE_MATCHES[$id]:-}" ]; then
    local _mp
    while IFS= read -r _mp; do
      [ -n "$_mp" ] && match_patterns+=( "$_mp" )
    done <<< "${INSTANCE_FRIGATE_MATCHES[$id]}"
  elif declare -p INSTANCE_URL_LIST >/dev/null 2>&1 && [ -n "${INSTANCE_URL_LIST[$id]:-}" ] \
       && declare -F _instance_playlist_urls >/dev/null 2>&1 && declare -F is_frigate_url >/dev/null 2>&1; then
    local _pu _pm
    local -A _seen_mp=()
    while IFS= read -r _pu; do
      [ -n "$_pu" ] || continue
      if is_frigate_url "$_pu"; then
        _pm=$(derive_match_pattern "$_pu")
        if [ -z "${_seen_mp[$_pm]:-}" ]; then
          _seen_mp[$_pm]=1
          match_patterns+=( "$_pm" )
        fi
        # Prefer a Frigate URL for TARGET_URL redirect after auto-login.
        if ! is_frigate_url "$url"; then
          url="$_pu"
        fi
      fi
    done < <(_instance_playlist_urls "$id")
    [ "${#match_patterns[@]}" -gt 0 ] || return 1
  else
    match_patterns=( "$(derive_match_pattern "$url")" )
  fi
  # Ensure auto-login TARGET_URL points to a Frigate slide (never a non-Frigate
  # Slide 1 in a mixed playlist) regardless of which branch populated match_patterns.
  if declare -p INSTANCE_URL_LIST >/dev/null 2>&1 && [ -n "${INSTANCE_URL_LIST[$id]:-}" ] \
     && declare -F _instance_playlist_urls >/dev/null 2>&1 && declare -F is_frigate_url >/dev/null 2>&1 \
     && ! is_frigate_url "$url"; then
    local _fu
    while IFS= read -r _fu; do
      [ -n "$_fu" ] || continue
      if is_frigate_url "$_fu"; then
        url="$_fu"
        break
      fi
    done < <(_instance_playlist_urls "$id")
  fi

  # --- Compute initial CSS fallback dimensions from wlr-randr -----------
  local bw="${FRIGATE_BIRDSEYE_WIDTH:-}" bh="${FRIGATE_BIRDSEYE_HEIGHT:-}"
  local pin_w=0 pin_h=0
  [[ "$bw" =~ ^[0-9]+$ ]] && [ "$bw" -gt 0 ] && pin_w="$bw"
  [[ "$bh" =~ ^[0-9]+$ ]] && [ "$bh" -gt 0 ] && pin_h="$bh"
  local margin="${FRIGATE_BIRDSEYE_MARGIN:-80}"
  [[ "$margin" =~ ^[0-9]+$ ]] || margin=80
  if [ -z "$bw" ] || [ -z "$bh" ]; then
    local out_name="${INSTANCE_OUTPUT[$id]:-}"
    local geo=""
    [ -n "$out_name" ] && geo="${OUTPUT_GEOMETRY[$out_name]:-}"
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
  log_instance "$id" "Birdseye fallback grid ${bw}x${bh} (output=${INSTANCE_OUTPUT[$id]:-?}, hide_chrome=${hide_chrome}, jsmpeg=${jsmpeg})" >&2

  # --- CSS: first-paint layout + optional frameless kiosk chrome hide ---
  local has_css=0
  if [ "$autofill" = "true" ] || [ "$hide_chrome" = "true" ]; then
    has_css=1
    : > "$dir/fullscreen.css"
    if [ "$hide_chrome" = "true" ]; then
      cat >> "$dir/fullscreen.css" <<'CSS'
/* Frigate frameless kiosk mode: hide desktop sidebar, bottom statusbar,
   and dedicated-view Back/PiP toolbar so live video fills the display. */
aside[class*="w-[52px]"] {
  display: none !important;
}
div.absolute.bottom-0.left-0.right-0[class*="h-8"] {
  display: none !important;
}
#pageRoot {
  left: 0 !important;
  bottom: 0 !important;
}
#pageRoot:has(#player-container) > div > div > div.h-12 {
  display: none !important;
}
#pageRoot:has(#player-container) > div > div {
  padding: 0 !important;
  background: #000 !important;
}
CSS
    fi
    if [ "$autofill" = "true" ]; then
      cat >> "$dir/fullscreen.css" <<CSS
/* Camera-group DraggableGridLayout (/?group=...) first-paint fallback */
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
/* Dedicated LiveBirdseyeView (/#birdseye) container fill */
#player-container,
#player-container .react-transform-wrapper,
#player-container .react-transform-component {
  width: 100% !important;
  height: 100% !important;
}
#player-container canvas,
#player-container video {
  max-width: 100% !important;
  max-height: 100% !important;
  object-fit: contain;
}
CSS
    fi
  else
    rm -f "$dir/fullscreen.css"
  fi

  # --- JS: theme JSON + runtime birdseye sizing + optional auto-login ---
  local has_helper_js=0
  if [ -n "$dark" ] || [ -n "$theme" ] || [ "$autofill" = "true" ] \
     || [ "$hide_chrome" = "true" ] || [ "$has_auth" = "yes" ]; then
    has_helper_js=1
    local esc_dark esc_theme esc_tkey esc_url esc_user esc_pass
    esc_dark=$(js_escape "$dark")
    esc_theme=$(js_escape "$theme")
    esc_tkey=$(js_escape "$FRIGATE_THEME_STORAGE_KEY")
    esc_url=$(js_escape "$url")
    esc_user=""
    esc_pass=""
    if [ "$has_auth" = "yes" ]; then
      esc_user=$(js_escape "$FRIGATE_USER")
      esc_pass=$(js_escape "$FRIGATE_PASSWORD")
    fi
    local js_autofill="false" js_hide_chrome="false"
    [ "$autofill" = "true" ]    && js_autofill="true"
    [ "$hide_chrome" = "true" ] && js_hide_chrome="true"
    cat > "$dir/frigate-helper.js" <<JS
(function() {
  var DARK        = "$esc_dark";
  var THEME       = "$esc_theme";
  var TKEY        = "$esc_tkey";
  var AUTOFILL    = $js_autofill;
  var HIDE_CHROME = $js_hide_chrome;
  var MARGIN      = $margin;
  var PIN_W       = $pin_w;
  var PIN_H       = $pin_h;
  var TARGET_URL  = "$esc_url";
  var AUTH_USER   = "$esc_user";
  var AUTH_PASS   = "$esc_pass";
  var GRID_SEL    = "#pageRoot > div > div > div > div.react-grid-layout.grid-layout";

  // Frigate 0.14-0.18+ ThemeProvider reads a single JSON object from
  // localStorage[TKEY]: {"theme":"dark"|"light"|"system","colorScheme":"theme-..."}.
  function syncThemeStorage() {
    if (!DARK && !THEME) return;
    var data = {};
    try {
      var raw = localStorage.getItem(TKEY);
      if (raw) {
        var parsed = JSON.parse(raw);
        if (parsed && typeof parsed === "object" && !Array.isArray(parsed)) {
          data = parsed;
        }
      }
    } catch (e) {
      data = {};
    }
    if (DARK) data.theme = DARK;
    if (THEME) {
      data.colorScheme = (THEME.indexOf("theme-") === 0) ? THEME : ("theme-" + THEME);
    } else if (!data.colorScheme) {
      data.colorScheme = "theme-default";
    }
    try { localStorage.setItem(TKEY, JSON.stringify(data)); } catch (e) {}
  }

  function applyHtmlClass() {
    var h = document.documentElement;
    if (!h) return;
    var activeDark = DARK;
    if (activeDark === "system" && window.matchMedia) {
      activeDark = window.matchMedia("(prefers-color-scheme: dark)").matches ? "dark" : "light";
    }
    if (activeDark === "dark")  { h.classList.add("dark");  h.classList.remove("light"); }
    if (activeDark === "light") { h.classList.add("light"); h.classList.remove("dark"); }
    if (THEME) {
      var scheme = (THEME.indexOf("theme-") === 0) ? THEME : ("theme-" + THEME);
      var classes = (h.className || "").split(/\s+/).filter(function (c) {
        return c && c.indexOf("theme-") !== 0;
      });
      classes.push(scheme);
      h.className = classes.join(" ");
    }
  }

  function pxImportant(el, prop, px) {
    if (!el || !el.style) return;
    el.style.setProperty(prop, px + "px", "important");
  }

  function resizeBirdseye() {
    if (!AUTOFILL) return;
    var vw = window.innerWidth  || document.documentElement.clientWidth  || 1920;
    var vh = window.innerHeight || document.documentElement.clientHeight || 1080;
    var effMargin = HIDE_CHROME ? 0 : MARGIN;
    var w = PIN_W > 0 ? PIN_W : Math.max(320, vw - effMargin);
    var h = PIN_H > 0 ? PIN_H : Math.max(240, vh - effMargin);

    // Path 1: Camera-group dashboard DraggableGridLayout (/?group=...)
    var grid = document.querySelector(GRID_SEL);
    if (grid) {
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
      var gcanvas = grid.querySelector("canvas");
      if (gcanvas) {
        pxImportant(gcanvas, "width",  w);
        pxImportant(gcanvas, "height", h);
      }
      return;
    }

    // Path 2: Dedicated LiveBirdseyeView (/#birdseye)
    var player = document.getElementById("player-container");
    if (player) {
      var media = player.querySelector("canvas, video");
      var wrap = player.querySelector(".react-transform-component > div");
      if (PIN_W > 0 || PIN_H > 0) {
        if (wrap) {
          if (PIN_W > 0) pxImportant(wrap, "width", PIN_W);
          if (PIN_H > 0) pxImportant(wrap, "height", PIN_H);
        }
        if (media) {
          if (PIN_W > 0) pxImportant(media, "width", PIN_W);
          if (PIN_H > 0) pxImportant(media, "height", PIN_H);
        }
      } else {
        if (wrap) {
          wrap.style.setProperty("width", "100%", "important");
          wrap.style.setProperty("height", "100%", "important");
          wrap.style.setProperty("max-width", "100%", "important");
          wrap.style.setProperty("max-height", "100%", "important");
        }
        if (media) {
          media.style.setProperty("width", "100%", "important");
          media.style.setProperty("height", "100%", "important");
          media.style.setProperty("object-fit", "contain", "important");
        }
      }
    }
  }

  var loginAttempted = false;
  function maybeAutoLogin() {
    if (loginAttempted || !AUTH_USER || !AUTH_PASS) return;
    var path = window.location.pathname || "";
    if (!/(?:^|\/)login\/?$/.test(path)) return;
    loginAttempted = true;
    // Cap retries in sessionStorage so bad credentials never hit Frigate's login rate limit.
    var SKEY = "km_frigate_login_attempts";
    var now = Date.now();
    var state = { count: 0, since: now };
    try {
      var saved = JSON.parse(sessionStorage.getItem(SKEY) || "{}");
      if (saved && typeof saved.since === "number" && (now - saved.since) < 300000) {
        state = saved;
      }
    } catch (e) {}
    if (state.count >= 3) return;
    state.count += 1;
    try { sessionStorage.setItem(SKEY, JSON.stringify(state)); } catch (e) {}
    var base = path.replace(/login\/?$/, "");
    fetch(base + "api/login", {
      method: "POST",
      credentials: "same-origin",
      headers: { "Content-Type": "application/json", "X-CSRF-TOKEN": "1" },
      body: JSON.stringify({ user: AUTH_USER, password: AUTH_PASS })
    }).then(function (res) {
      if (res && res.ok) {
        try { sessionStorage.removeItem(SKEY); } catch (e) {}
        window.location.replace(TARGET_URL || base || "/");
      }
    }).catch(function () {});
  }

  function applyAll() {
    applyHtmlClass();
    resizeBirdseye();
    maybeAutoLogin();
  }
  syncThemeStorage();
  applyAll();
  document.addEventListener("DOMContentLoaded", applyAll);
  window.addEventListener("resize", resizeBirdseye);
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
  [ "$has_helper_js" = "1" ] && rm -f "$dir/frigate-theme.js"

  # --- JS: force-jsmpeg shim (CHROME_VIA_JSMPEG path) -------------------
  # Frigate's LiveBirdseyeView.tsx & DraggableGridLayout.tsx pick JSMpeg only
  # when config.birdseye.restream is falsy (otherwise MSE, or WebRTC if MSE is
  # absent). Frigate's React app fetches /api/config via axios (XMLHttpRequest),
  # so patching XHR (primary) and fetch (fallback) in world:MAIN rewrites
  # birdseye.restream to false client-side without touching server RTSP.
  local has_mse_shim=0
  if [ "$jsmpeg" = "true" ]; then
    has_mse_shim=1
    cat > "$dir/force-jsmpeg.js" <<'JS'
// Run at document_start in MAIN world. Intercepts /api/config responses
// so Frigate's WebUI sees birdseye.restream=false and picks JSMpeg.
// Server-side restream config is untouched — RTSP stays available.
(function () {
  'use strict';
  // Match exact /api/config endpoint only (excludes /api/config/save,
  // /api/config/raw, /api/config/raw_paths, /api/config/schema.json).
  var CONFIG_RE = /(?:^|\/)api\/config(?:\?.*)?$/;
  function shouldRewrite(url) {
    return typeof url === 'string' && CONFIG_RE.test(url);
  }
  function patchBody(body) {
    try {
      var cfg = JSON.parse(body);
      if (cfg && cfg.birdseye) cfg.birdseye.restream = false;
      return JSON.stringify(cfg);
    } catch (e) { return body; }
  }
  // XHR — primary path used by Frigate's axios client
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
      } catch (e) { /* property locked — fetch fallback still active */ }
      return x;
    }
    PatchedXHR.prototype = OrigXHR.prototype;
    ['UNSENT', 'OPENED', 'HEADERS_RECEIVED', 'LOADING', 'DONE'].forEach(function (k) {
      if (k in OrigXHR) PatchedXHR[k] = OrigXHR[k];
    });
    window.XMLHttpRequest = PatchedXHR;
  }
  // fetch — defensive fallback
  var origFetch = window.fetch;
  if (typeof origFetch === 'function') {
    window.fetch = function (input, init) {
      var url = (typeof input === 'string') ? input : (input && (input.url || input.href)) || '';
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
})();
JS
  else
    rm -f "$dir/force-jsmpeg.js"
  fi

  # --- manifest ---
  local matches_json="" _mp _esc_mp
  for _mp in "${match_patterns[@]}"; do
    _esc_mp=$(js_escape "$_mp")
    matches_json+="${matches_json:+, }\"$_esc_mp\""
  done
  local -a entries=()
  if [ "$has_css" = "1" ] || [ "$has_helper_js" = "1" ]; then
    local entry="    {"$'\n'"      \"matches\": [${matches_json}],"$'\n'
    [ "$has_css" = "1" ]       && entry+="      \"css\": [\"fullscreen.css\"],"$'\n'
    [ "$has_helper_js" = "1" ] && entry+="      \"js\": [\"frigate-helper.js\"],"$'\n'
    entry+="      \"run_at\": \"document_start\""$'\n'"    }"
    entries+=( "$entry" )
  fi
  if [ "$has_mse_shim" = "1" ]; then
    local entry="    {"$'\n'"      \"matches\": [${matches_json}],"$'\n'
    entry+="      \"js\": [\"force-jsmpeg.js\"],"$'\n'
    entry+="      \"run_at\": \"document_start\","$'\n'
    entry+="      \"world\": \"MAIN\""$'\n'"    }"
    entries+=( "$entry" )
  fi
  local entries_joined
  entries_joined=$(printf '%s,\n' "${entries[@]}")
  entries_joined=${entries_joined%,}
  cat > "$dir/manifest.json" <<MANIFEST
{
  "name": "Kiosk-Monitor Frigate Helper",
  "version": "1.0",
  "manifest_version": 3,
  "description": "Inject Frigate kiosk tweaks: birdseye auto-fill, frameless chrome hide, dark-mode, theme, auto-login, and MSE-bypass.",
  "content_scripts": [
$entries_joined
  ]
}
MANIFEST

  if [ "$has_auth" = "yes" ]; then
    chmod 0700 "$dir"
    find "$dir" -maxdepth 1 -type f -exec chmod 0644 {} +
    [ -f "$dir/frigate-helper.js" ] && chmod 0600 "$dir/frigate-helper.js"
  else
    chmod 0755 "$dir"
    find "$dir" -maxdepth 1 -type f -exec chmod 0644 {} +
  fi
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
  local -a pids=()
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
  # Render a local HTML file that shows "Waiting for target" and has inline JS
  # that polls the target URL and auto-navigates to it once it responds.
  # Written inside the instance profile dir (not sticky /tmp) via atomic install
  # so Debian 13's fs.protected_regular=2 cannot reject root-vs-user overwrites.
  local id=$1
  local url="${2:-}"
  if [ -z "$url" ]; then
    if declare -p INSTANCE_ACTIVE_URL >/dev/null 2>&1 && [ -n "${INSTANCE_ACTIVE_URL[$id]:-}" ]; then
      url="${INSTANCE_ACTIVE_URL[$id]}"
    else
      url="${INSTANCE_URL[$id]}"
    fi
  fi
  local disp_url="$url"
  if declare -F _redact_url_credentials >/dev/null 2>&1; then
    disp_url=$(_redact_url_credentials "$url")
  fi
  local base_dir="${INSTANCE_PROFILE_DIR[$id]:-/tmp}"
  local path="${base_dir%/}/kiosk-monitor-waiting-${id}.html"
  local esc_js esc_html tmp
  esc_js=$(js_escape "$url")
  # Escape </ so a URL containing </script> cannot break out of the script tag.
  esc_js=${esc_js//<\//<\\/}
  esc_html=$(printf '%s' "$disp_url" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g' -e 's/"/\&quot;/g')
  tmp=$(mktemp)
  cat > "$tmp" <<HTML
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
  chmod 0600 "$tmp"
  mkdir -p "$base_dir" 2>/dev/null || true
  if declare -F as_gui >/dev/null 2>&1; then
    local tmp_dst="${path}.tmp.$$"
    if as_gui sh -c 'umask 077; cat > "$1" && chmod 0600 "$1" && mv -f "$1" "$2"' _ "$tmp_dst" "$path" < "$tmp" 2>/dev/null; then
      :
    else
      install -m 0600 "$tmp" "$path"
      if [ "${EUID:-$(id -u)}" -eq 0 ] && [ -n "${GUI_USER:-}" ]; then
        chown "$GUI_USER":"$GUI_USER" "$path" 2>/dev/null || true
      fi
    fi
  else
    install -m 0600 "$tmp" "$path"
  fi
  rm -f "$tmp"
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
    Translate ChromeWhatsNewUI
    IntensiveWakeUpThrottling BackForwardCache
    CalculateNativeWinOcclusion
    GlobalVaapiLock
    MediaSessionService HardwareMediaKeyHandling
  )
  merged_disable=$(merge_chromium_features disable "${feature_disable[@]}")
  merged_enable=$(merge_chromium_features enable \
    OverlayScrollbar \
    AcceleratedVideoDecoder AcceleratedVideoEncoder \
    AcceleratedVideoDecodeLinuxGL AcceleratedVideoDecodeLinuxZeroCopyGL \
    VaapiVideoDecoder VaapiVideoEncoder \
    VaapiVideoDecodeLinuxGL)

  _flags_dst=(
    --no-memcheck
    --kiosk
    --start-fullscreen
    --no-first-run
    --no-default-browser-check
    --disable-restore-session-state
    --disable-session-crashed-bubble
    --disable-component-update
    --disable-sync
    --noerrdialogs
    --disable-logging
    --disable-logging-redirect
    --log-level=3
    # Keep JS timers, video pumps, and the page itself running even when
    # Chromium thinks the kiosk window is occluded or backgrounded.
    --disable-background-timer-throttling
    --disable-renderer-backgrounding
    --disable-backgrounding-occluded-windows
    # Let MSE / autoplay video elements start and resume after buffer stalls
    # without a synthetic user gesture.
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
  # Pair --remote-debugging-port with --remote-allow-origins=*, offsetting the
  # port per instance so dual-chrome setups do not fight over one port.
  if [ -n "$DEVTOOLS_REMOTE_PORT" ]; then
    local cdp_port="$DEVTOOLS_REMOTE_PORT"
    if [[ "$cdp_port" =~ ^[0-9]+$ ]] && [[ "$id" =~ ^[0-9]+$ ]] && [ "$id" -gt 1 ]; then
      cdp_port=$((cdp_port + id - 1))
    fi
    _flags_dst+=( "--remote-debugging-port=$cdp_port" "--remote-allow-origins=*" )
  elif { declare -F _instance_playlist_active >/dev/null 2>&1 && _instance_playlist_active "$id"; } \
       || { [ -n "${MQTT_HOST:-}" ] && [ "${MQTT_ALLOW_COMMANDS:-true}" = "true" ] && [ "${MQTT_ALLOW_NAVIGATE:-true}" = "true" ]; } \
       || { declare -p _INSTANCE_CLI_CDP >/dev/null 2>&1 && [ "${_INSTANCE_CLI_CDP[$id]:-no}" = "yes" ]; }; then
    # Internal localhost-only CDP for playlist / MQTT / CLI navigation. Omit
    # --remote-allow-origins=* so browser JS cannot hijack CDP; our Python
    # stdlib client sends no Origin header and connects locally via
    # $profile_root/DevToolsActivePort.
    _flags_dst+=( --remote-debugging-port=0 --remote-debugging-address=127.0.0.1 )
  fi
  [ "${IGNORE_TLS_ERRORS:-false}" = "true" ] && _flags_dst+=( --ignore-certificate-errors )
  [ -n "${CHROME_SCALE:-}" ] && _flags_dst+=( "--force-device-scale-factor=$CHROME_SCALE" )
  # Operator extra args go LAST so they override managed flags above.
  if [ -n "${CHROME_EXTRA_ARGS:-}" ]; then
    local -a extra=()
    set -f
    # shellcheck disable=SC2206
    extra=( $CHROME_EXTRA_ARGS )
    set +f
    _flags_dst+=( "${extra[@]}" )
  fi
}

# resolve_chrome_launch_url: pick what URL to hand Chromium and store it in
# RESOLVED_LAUNCH_URL (no subshell capture so INSTANCE_ON_WAITING_PAGE[id]
# persists in the parent shell and log_instance cannot pollute the URL).
resolve_chrome_launch_url() {
  local id=$1
  local url="${INSTANCE_URL[$id]}"
  if declare -p INSTANCE_ACTIVE_URL >/dev/null 2>&1 && [ -n "${INSTANCE_ACTIVE_URL[$id]:-}" ]; then
    url="${INSTANCE_ACTIVE_URL[$id]}"
  fi
  INSTANCE_ON_WAITING_PAGE[$id]="no"
  RESOLVED_LAUNCH_URL="$url"
  if [ "$WAIT_FOR_URL" = "true" ]; then
    case "$url" in
      http://*|https://*)
        if ! health_check_instance "$id" "$url" >/dev/null 2>&1; then
          # For playlists, try remaining slides before falling back to waiting page.
          if declare -F _instance_playlist_active >/dev/null 2>&1 && _instance_playlist_active "$id"; then
            local -a _pl=()
            mapfile -t _pl < <(_instance_playlist_urls "$id")
            local _total="${#_pl[@]}" _cur="${INSTANCE_PLAYLIST_IDX[$id]:-0}" _off _ci _cu
            for (( _off = 1; _off < _total; _off++ )); do
              _ci=$(( (_cur + _off) % _total ))
              _cu="${_pl[$_ci]}"
              if health_check_instance "$id" "$_cu" >/dev/null 2>&1; then
                INSTANCE_PLAYLIST_IDX[$id]="$_ci"
                INSTANCE_ACTIVE_URL[$id]="$_cu"
                RESOLVED_LAUNCH_URL="$_cu"
                local _safe_cu="$_cu"
                declare -F _redact_url_credentials >/dev/null 2>&1 && _safe_cu=$(_redact_url_credentials "$_cu")
                log_instance "$id" "Initial slide unreachable — starting on reachable slide $((_ci + 1))/${_total}: $_safe_cu"
                return 0
              fi
            done
          fi
          local waiting_url safe_url="$url"
          declare -F _redact_url_credentials >/dev/null 2>&1 && safe_url=$(_redact_url_credentials "$url")
          waiting_url=$(write_waiting_page "$id" "$url")
          INSTANCE_ON_WAITING_PAGE[$id]="yes"
          RESOLVED_LAUNCH_URL="$waiting_url"
          log_instance "$id" "Target not reachable yet — launching with waiting page, JS will redirect when $safe_url responds."
          return 0
        fi
        ;;
    esac
  fi
  return 0
}

# _chrome_cdp_navigate: navigate an active Chromium instance in-place over
# localhost Chrome DevTools Protocol using pure Python 3 stdlib RFC-6455
# WebSocket framing (zero browser restart, zero pip/apt deps).
_chrome_cdp_navigate() {
  local profile_dir=$1 target_url=$2 explicit_port=${3:-}
  if declare -F _url_is_safe_arg >/dev/null 2>&1 && ! _url_is_safe_arg "$target_url"; then
    return 1
  fi
  case "$target_url" in http://*|https://*) ;; *) return 1 ;; esac
  local port=""
  if [ -n "$explicit_port" ] && [[ "$explicit_port" =~ ^[0-9]+$ ]] \
     && [ "$explicit_port" -ge 1 ] && [ "$explicit_port" -le 65535 ]; then
    port="$explicit_port"
  else
    local port_file="${profile_dir%/}/DevToolsActivePort"
    [ -r "$port_file" ] || return 1
    IFS= read -r port < "$port_file" || true
    port=$(printf '%s' "$port" | tr -d '\r\n[:space:]')
    [[ "$port" =~ ^[0-9]+$ ]] && [ "$port" -ge 1 ] && [ "$port" -le 65535 ] || return 1
  fi
  command -v python3 >/dev/null 2>&1 || return 1
  KM_CDP_PORT="$port" KM_CDP_URL="$target_url" python3 - <<'PY' 2>/dev/null
import base64, hashlib, json, os, socket, struct, sys, time
import urllib.request
from urllib.parse import urlparse

port = int(os.environ["KM_CDP_PORT"])
target_url = os.environ["KM_CDP_URL"]
deadline = time.monotonic() + 5.0

def rem():
    r = deadline - time.monotonic()
    if r <= 0:
        raise TimeoutError("CDP timeout")
    return r

opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
with opener.open(f"http://127.0.0.1:{port}/json/list", timeout=min(3.0, rem())) as resp:
    targets = json.loads(resp.read().decode("utf-8", "replace"))

if not isinstance(targets, list):
    sys.exit(1)

ws_url = ""
for t in targets:
    if not isinstance(t, dict) or t.get("type") != "page":
        continue
    u = str(t.get("url") or "")
    if u.startswith("devtools://") or u.startswith("chrome-extension://"):
        continue
    if t.get("webSocketDebuggerUrl"):
        ws_url = str(t["webSocketDebuggerUrl"])
        break
if not ws_url:
    for t in targets:
        if isinstance(t, dict) and t.get("type") == "page" and t.get("webSocketDebuggerUrl"):
            ws_url = str(t["webSocketDebuggerUrl"])
            break
if not ws_url:
    sys.exit(1)

p = urlparse(ws_url)
if p.scheme != "ws" or p.hostname not in ("127.0.0.1", "localhost"):
    sys.exit(1)
ws_port = p.port or port
ws_path = p.path or "/"
if p.query:
    ws_path += "?" + p.query

sock = socket.create_connection(("127.0.0.1", ws_port), timeout=rem())
try:
    sock.settimeout(rem())
    key = base64.b64encode(os.urandom(16)).decode("ascii")
    # Omit Origin header intentionally so localhost CDP works without --remote-allow-origins=*.
    req = (
        f"GET {ws_path} HTTP/1.1\r\n"
        f"Host: 127.0.0.1:{ws_port}\r\n"
        f"Upgrade: websocket\r\n"
        f"Connection: Upgrade\r\n"
        f"Sec-WebSocket-Key: {key}\r\n"
        f"Sec-WebSocket-Version: 13\r\n\r\n"
    ).encode("ascii")
    sock.sendall(req)

    buf = bytearray()
    while b"\r\n\r\n" not in buf:
        sock.settimeout(rem())
        chunk = sock.recv(4096)
        if not chunk:
            sys.exit(1)
        buf.extend(chunk)
        if len(buf) > 65536:
            sys.exit(1)
    hdr_end = buf.index(b"\r\n\r\n")
    hdr_raw = bytes(buf[:hdr_end]).decode("iso-8859-1", "replace")
    buf = buf[hdr_end + 4:]
    hdr_lines = hdr_raw.split("\r\n")
    if not hdr_lines or " 101 " not in hdr_lines[0]:
        sys.exit(1)
    expected_accept = base64.b64encode(
        hashlib.sha1((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").encode("ascii")).digest()
    ).decode("ascii")
    hdrs = {}
    for ln in hdr_lines[1:]:
        if ":" in ln:
            k, v = ln.split(":", 1)
            hdrs[k.strip().lower()] = v.strip()
    if hdrs.get("sec-websocket-accept") != expected_accept:
        sys.exit(1)

    def send_frame(opcode, payload_bytes):
        mask = os.urandom(4)
        n = len(payload_bytes)
        header = bytearray([0x80 | opcode])
        if n < 126:
            header.append(0x80 | n)
        elif n < 65536:
            header.append(0x80 | 126)
            header.extend(struct.pack("!H", n))
        else:
            header.append(0x80 | 127)
            header.extend(struct.pack("!Q", n))
        masked = bytes(b ^ mask[i & 3] for i, b in enumerate(payload_bytes))
        sock.settimeout(rem())
        sock.sendall(bytes(header) + mask + masked)

    def read_exact(n):
        while len(buf) < n:
            sock.settimeout(rem())
            chunk = sock.recv(65536)
            if not chunk:
                raise EOFError("ws closed")
            buf.extend(chunk)
        out = bytes(buf[:n])
        del buf[:n]
        return out

    def recv_message():
        parts = []
        while True:
            b1, b2 = read_exact(2)
            fin = (b1 & 0x80) != 0
            opcode = b1 & 0x0F
            masked = (b2 & 0x80) != 0
            length = b2 & 0x7F
            if length == 126:
                length = struct.unpack("!H", read_exact(2))[0]
            elif length == 127:
                length = struct.unpack("!Q", read_exact(8))[0]
            if length > 4 * 1024 * 1024:
                raise ValueError("frame too large")
            mkey = read_exact(4) if masked else None
            payload = read_exact(length)
            if mkey:
                payload = bytes(b ^ mkey[i & 3] for i, b in enumerate(payload))
            if opcode == 0x9:  # ping
                send_frame(0xA, payload)
                continue
            if opcode == 0xA:  # pong
                continue
            if opcode == 0x8:  # close
                raise EOFError("ws close")
            parts.append(payload)
            if fin:
                return b"".join(parts)

    cmd = json.dumps({"id": 1, "method": "Page.navigate", "params": {"url": target_url}}).encode("utf-8")
    send_frame(0x1, cmd)

    while True:
        raw_msg = recv_message()
        try:
            msg = json.loads(raw_msg.decode("utf-8", "replace"))
        except Exception:
            continue
        if isinstance(msg, dict) and msg.get("id") == 1:
            if "error" in msg:
                sys.exit(1)
            res = msg.get("result")
            if isinstance(res, dict) and res.get("errorText"):
                sys.exit(1)
            sys.exit(0)
finally:
    try:
        sock.close()
    except Exception:
        pass
PY
}

_rotate_playlist_instance() {
  local id=$1 now=$2
  _instance_playlist_active "$id" || return 0
  local interval="${INSTANCE_ROTATE_INTERVAL[$id]:-0}"
  local -a slides=()
  mapfile -t slides < <(_instance_playlist_urls "$id")
  local total="${#slides[@]}"
  [ "$total" -gt 1 ] || return 0
  local cur_idx="${INSTANCE_PLAYLIST_IDX[$id]:-0}"
  [[ "$cur_idx" =~ ^[0-9]+$ ]] || cur_idx=0
  local next_idx=-1 next_url="" off ci cu safe_cu
  for (( off = 1; off <= total; off++ )); do
    ci=$(( (cur_idx + off) % total ))
    cu="${slides[$ci]}"
    if health_check_instance "$id" "$cu" >/dev/null 2>&1; then
      next_idx="$ci"
      next_url="$cu"
      break
    fi
    safe_cu=$(_redact_url_credentials "$cu")
    debug_instance "$id" "playlist: skipping unreachable slide $((ci + 1))/${total} ($safe_cu)"
  done
  if [ "$next_idx" -lt 0 ]; then
    log_instance "$id" "playlist: all ${total} slides unreachable — holding current view"
    INSTANCE_NEXT_ROTATE[$id]=$((now + interval))
    return 0
  fi
  if [ "$next_idx" -eq "$cur_idx" ] && [ "${INSTANCE_ON_WAITING_PAGE[$id]:-no}" != "yes" ]; then
    debug_instance "$id" "playlist: only current slide $((cur_idx + 1))/${total} is reachable — staying put"
    INSTANCE_NEXT_ROTATE[$id]=$((now + interval))
    return 0
  fi
  local explicit_port=""
  if [ -n "${DEVTOOLS_REMOTE_PORT:-}" ] && [[ "$DEVTOOLS_REMOTE_PORT" =~ ^[0-9]+$ ]]; then
    explicit_port="$DEVTOOLS_REMOTE_PORT"
    if [[ "$id" =~ ^[0-9]+$ ]] && [ "$id" -gt 1 ]; then
      explicit_port=$((explicit_port + id - 1))
    fi
  fi
  local safe_next
  safe_next=$(_redact_url_credentials "$next_url")
  if _chrome_cdp_navigate "${INSTANCE_PROFILE_DIR[$id]}" "$next_url" "$explicit_port"; then
    INSTANCE_PLAYLIST_IDX[$id]="$next_idx"
    INSTANCE_ACTIVE_URL[$id]="$next_url"
    INSTANCE_ON_WAITING_PAGE[$id]="no"
    INSTANCE_LAST_HASH[$id]=""
    INSTANCE_STALL_COUNT[$id]=0
    INSTANCE_CORRUPT_COUNT[$id]=0
    INSTANCE_CORRUPT_STREAK[$id]=0
    INSTANCE_CORRUPT_COOLDOWN_UNTIL[$id]=0
    INSTANCE_RELAUNCH_AT[$id]=0
    INSTANCE_FAIL_COUNT[$id]=0
    INSTANCE_FIRST_FRAME_SEEN[$id]="no"
    INSTANCE_NEXT_ROTATE[$id]=$((now + interval))
    log_instance "$id" "playlist rotated to slide $((next_idx + 1))/${total}: $safe_next"
    return 0
  fi
  log_instance "$id" "playlist CDP navigation failed for slide $((next_idx + 1))/${total} ($safe_next) — restarting instance"
  INSTANCE_PLAYLIST_IDX[$id]="$next_idx"
  INSTANCE_ACTIVE_URL[$id]="$next_url"
  INSTANCE_NEXT_ROTATE[$id]=$((now + interval))
  record_restart_instance "$id"
  return 1
}

launch_chrome_instance() {
  local id=$1
  need_cmd curl
  local chrome
  chrome=$(chromium_binary)
  [ -x "$chrome" ] || { log_instance "$id" "Chromium not found at $chrome"; return 1; }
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
  if [ -z "${INSTANCE_OUTPUT[$id]:-}" ] && [ -n "$name" ] && [ -n "${OUTPUT_GEOMETRY[$name]:-}" ]; then
    INSTANCE_OUTPUT[$id]="$name"
  fi

  cleanup_stray_processes "$id"
  rm -f "$profile_root/DevToolsActivePort" 2>/dev/null || true

  resolve_chrome_launch_url "$id"
  local launch_url="$RESOLVED_LAUNCH_URL"

  local -a flags=()
  build_chrome_flags "$id" flags "$profile_root" "$x" "$y" "$w" "$h"
  flags+=( -- "$launch_url" )

  local safe_launch_url="$launch_url"
  declare -F _redact_url_credentials >/dev/null 2>&1 && safe_launch_url=$(_redact_url_credentials "$launch_url")
  log_instance "$id" "Launching Chromium on $name (${w}x${h}+${x}+${y}) → $safe_launch_url"
  # Close FD 200 (flock) so Chromium children never hold the daemon lock.
  as_gui "$chrome" "${flags[@]}" >/dev/null 2>&1 200>&- &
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
  if [ -z "${INSTANCE_OUTPUT[$id]:-}" ] && [ -n "$name" ] && [ -n "${OUTPUT_GEOMETRY[$name]:-}" ]; then
    INSTANCE_OUTPUT[$id]="$name"
  fi

  cleanup_stray_processes "$id"

  local url="${INSTANCE_URL[$id]}"
  local logfile="/tmp/kiosk-monitor-vlc-${id}.log"
  # Create/truncate as GUI_USER so root runs do not hit Debian 13's
  # fs.protected_regular=2 in sticky /tmp.
  if [ "${EUID:-$(id -u)}" -eq 0 ] && [ -e "$logfile" ]; then
    rm -f "$logfile" 2>/dev/null || true
  fi
  as_gui sh -c ': > "$1"' _ "$logfile" 2>/dev/null || true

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
    set -f
    # shellcheck disable=SC2206
    local -a extra=( $VLC_EXTRA_ARGS )
    set +f
    flags+=( "${extra[@]}" )
  fi
  flags+=( -- "$url" )

  local safe_url="$url"
  declare -F _redact_url_credentials >/dev/null 2>&1 && safe_url=$(_redact_url_credentials "$url")
  log_instance "$id" "Launching VLC on $name (${w}x${h}+${x}+${y}) → $safe_url"
  # exec -a sets argv[0] so the process (and its X11 WM_CLASS res_name in
  # most toolkits) matches ${INSTANCE_CLASS[$id]}, which lines up with the
  # labwc window rule below.
  local esc_cmd
  printf -v esc_cmd 'exec -a %q %q' "${INSTANCE_CLASS[$id]}" "$vlc"
  local f
  for f in "${flags[@]}"; do
    printf -v esc_cmd '%s %q' "$esc_cmd" "$f"
  done
  # Close FD 200 (flock) so VLC never holds the daemon lock.
  as_gui bash -c "$esc_cmd" >/dev/null 2>&1 200>&- &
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
# A bare SIGHUP without an rc.xml content change is a no-op for rule
# re-application in labwc 0.9+/0.20+, so we update a trailing timestamp
# comment first, then SIGHUP. The comment MUST go after </labwc_config>
# (XML 1.0 forbids anything — even comments — before <?xml ...?>).
# Stripping prior relayout-nudge lines also auto-heals rc.xml files that
# were corrupted by earlier versions prepending the comment to line 1.
reload_labwc_window_rules() {
  local id=${1:-}
  [ "${SESSION_TYPE:-}" = "wayland" ] || return 0
  # KIOSK_LABWC_RC_XML overrides the rc.xml path; only set by tests.
  local rc="${KIOSK_LABWC_RC_XML:-}"
  if [ -z "$rc" ]; then
    if declare -F gui_user_home >/dev/null 2>&1; then
      rc="$(gui_user_home "$GUI_USER")/.config/labwc/rc.xml"
    else
      rc="/home/${GUI_USER}/.config/labwc/rc.xml"
    fi
  fi
  local marker="kiosk-monitor: managed rc.xml"
  local was_invalid="no" healed="no"
  if [ -f "$rc" ] && grep -qF "$marker" "$rc" 2>/dev/null; then
    if command -v python3 >/dev/null 2>&1; then
      python3 -c 'import sys, xml.etree.ElementTree as ET; ET.parse(sys.argv[1])' "$rc" >/dev/null 2>&1 || was_invalid="yes"
    fi
    local ts tmp
    ts=$(date '+%Y-%m-%dT%H:%M:%S.%N')
    tmp=$(mktemp)
    grep -v '<!-- kiosk-monitor: relayout-nudge:' "$rc" > "$tmp" 2>/dev/null || true
    if [ -s "$tmp" ]; then
      printf '<!-- kiosk-monitor: relayout-nudge: %s -->\n' "$ts" >> "$tmp"
      local xml_ok="yes"
      if command -v python3 >/dev/null 2>&1; then
        python3 -c 'import sys, xml.etree.ElementTree as ET; ET.parse(sys.argv[1])' "$tmp" >/dev/null 2>&1 || xml_ok="no"
      fi
      if [ "$xml_ok" = "yes" ]; then
        chmod 0644 "$tmp"
        if as_gui install -m 0644 "$tmp" "$rc" >/dev/null 2>&1; then
          [ "$was_invalid" = "yes" ] && healed="yes"
        fi
      fi
    fi
    rm -f "$tmp"
  fi
  if pkill -SIGHUP -u "$GUI_USER" -x labwc 2>/dev/null; then
    if [ -n "$id" ]; then
      debug_instance "$id" "labwc rc.xml nudged + SIGHUP (re-evaluate window rules)"
    fi
  fi
  if [ "$healed" = "yes" ]; then
    # Dismiss any stale labnag error banner raised before rc.xml was healed.
    as_gui pkill -x labnag 2>/dev/null || true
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
  if declare -F _instance_playlist_active >/dev/null 2>&1 && _instance_playlist_active "$id"; then
    INSTANCE_NEXT_ROTATE[$id]=$(( $(date +%s) + ${INSTANCE_ROTATE_INTERVAL[$id]:-0} ))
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
disp = os.environ.get("WAYLAND_DISPLAY") or "wayland-0"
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
    if size < 8:
        die("invalid wayland message size %d" % size)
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
    outs = ",".join(sorted((outputs.get(o) or "?") for o in t["outputs"])) or "-"
    title = (t["title"] or "-").replace("\t", " ").replace("\n", " ").replace("\r", " ")
    print("%s\t%s" % (title, outs))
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
    declare -F _send_alert_webhook >/dev/null 2>&1 \
      && _send_alert_webhook "$id" "no_window" "No window mapped on output '${INSTANCE_OUTPUT[$id]:-?}' for ${WAYLAND_NO_WINDOW_TICKS:-4} consecutive checks — restarting" || true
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
  if [ "${INSTANCE_DISPLAY_OFF[$id]:-no}" = "yes" ]; then printf 'display-off'; return; fi
  if [ "${INSTANCE_PAUSED[$id]:-no}" = "yes" ]; then printf 'output-disconnected'; return; fi
  if [ "${INSTANCE_BACKOFF_UNTIL[$id]:-0}" -gt 0 ] 2>/dev/null; then printf 'backoff'; return; fi
  if declare -p INSTANCE_RELAUNCH_AT >/dev/null 2>&1 && [ "${INSTANCE_RELAUNCH_AT[$id]:-0}" -gt 0 ] 2>/dev/null; then
    printf 'restarting'; return
  fi
  if ! process_alive "${INSTANCE_PID[$id]:-}"; then printf 'process-down'; return; fi
  if [ "${INSTANCE_WINDOW_ABSENT[$id]:-}" = "yes" ]; then printf 'no-window'; return; fi
  local hret="${HEALTH_RETRIES:-6}"
  [[ "$hret" =~ ^[0-9]+$ ]] && [ "$hret" -ge 1 ] || hret=6
  if [ "$(( ${INSTANCE_FAIL_COUNT[$id]:-0} * 2 ))" -ge "$hret" ]; then printf 'source-unreachable'; return; fi
  if ! instance_placement_ok "$id"; then printf 'wrong-output'; return; fi
  local cret="${CORRUPT_RETRIES:-3}" ccnt=0
  [[ "$cret" =~ ^[0-9]+$ ]] || cret=3
  if declare -p INSTANCE_CORRUPT_COUNT >/dev/null 2>&1; then
    ccnt="${INSTANCE_CORRUPT_COUNT[$id]:-0}"
  fi
  [[ "$ccnt" =~ ^[0-9]+$ ]] || ccnt=0
  if [ "$cret" -gt 0 ] && [ "$((ccnt * 2))" -ge "$cret" ]; then printf 'corrupt-video'; return; fi
  local sth="${INSTANCE_STALL_THRESHOLD[$id]:-${STALL_RETRIES:-3}}"
  [[ "$sth" =~ ^[0-9]+$ ]] || sth=3
  if [ "$sth" -gt 0 ] && [ "$(( ${INSTANCE_STALL_COUNT[$id]:-0} * 2 ))" -ge "$sth" ]; then printf 'stalling'; return; fi
  if [ "${INSTANCE_ON_WAITING_PAGE[$id]:-no}" = "yes" ]; then printf 'waiting-for-target'; return; fi
  printf 'healthy'
}

_instance_tree_rss_mb() {
  local root_pid=${1:-}
  shift || true
  [ -d /proc ] && [[ "$root_pid" =~ ^[0-9]+$ ]] || { printf '0\n'; return 0; }
  python3 - "$root_pid" "$@" <<'PY' 2>/dev/null || printf '0\n'
import os, sys

roots = {int(arg) for arg in sys.argv[1:] if arg.isdigit()}
if not roots:
    print(0)
    raise SystemExit(0)

children = {}
rss_kb = {}
try:
    entries = os.listdir("/proc")
except OSError:
    print(0)
    raise SystemExit(0)

for name in entries:
    if not name.isdigit():
        continue
    pid = int(name)
    ppid = 0
    rss = 0
    try:
        with open(f"/proc/{pid}/status", "r", encoding="utf-8", errors="replace") as fh:
            for line in fh:
                if line.startswith("PPid:"):
                    parts = line.split()
                    if len(parts) >= 2 and parts[1].isdigit():
                        ppid = int(parts[1])
                elif line.startswith("VmRSS:"):
                    parts = line.split()
                    if len(parts) >= 2 and parts[1].isdigit():
                        rss = int(parts[1])
    except OSError:
        continue
    children.setdefault(ppid, []).append(pid)
    rss_kb[pid] = rss

seen = set()
stack = list(roots)
total_kb = 0
while stack:
    p = stack.pop()
    if p in seen:
        continue
    seen.add(p)
    total_kb += rss_kb.get(p, 0)
    for ch in children.get(p, ()):
        if ch not in seen:
            stack.append(ch)

print(total_kb // 1024)
PY
}

_hhmm_to_min() {
  local hhmm=$1
  local h="${hhmm%%:*}" m="${hhmm#*:}"
  printf '%d\n' $(( 10#$h * 60 + 10#$m ))
}

_is_in_display_off_window() {
  local off_t=${1:-} on_t=${2:-} cur_t="${3:-$(date '+%H:%M')}"
  [ -n "$off_t" ] && [ -n "$on_t" ] || return 1
  _valid_hhmm "$off_t" && _valid_hhmm "$on_t" && _valid_hhmm "$cur_t" || return 1
  [ "$off_t" != "$on_t" ] || return 1
  local off_m on_m cur_m
  off_m=$(_hhmm_to_min "$off_t")
  on_m=$(_hhmm_to_min "$on_t")
  cur_m=$(_hhmm_to_min "$cur_t")
  if [ "$off_m" -lt "$on_m" ]; then
    [ "$cur_m" -ge "$off_m" ] && [ "$cur_m" -lt "$on_m" ]
  else
    [ "$cur_m" -ge "$off_m" ] || [ "$cur_m" -lt "$on_m" ]
  fi
}

_set_display_power() {
  local id=$1 state=$2
  if [ "${SESSION_TYPE:-}" = "x11" ]; then
    command -v xset >/dev/null 2>&1 || return 1
    case "$state" in
      off) as_gui xset -display "${DISPLAY:-:0}" dpms force off >/dev/null 2>&1 || return 1 ;;
      on)  as_gui xset -display "${DISPLAY:-:0}" dpms force on  >/dev/null 2>&1 || return 1 ;;
      *)   return 1 ;;
    esac
    return 0
  fi
  command -v wlopm >/dev/null 2>&1 || return 1
  local out="${INSTANCE_OUTPUT[$id]:-}"
  [ -n "$out" ] || return 1
  # Pass explicit output name (never '*') so multi-display layout stays intact.
  case "$state" in
    off) as_gui wlopm --off "$out" >/dev/null 2>&1 || return 1 ;;
    on)  as_gui wlopm --on  "$out" >/dev/null 2>&1 || return 1 ;;
    *)   return 1 ;;
  esac
  return 0
}

_display_schedule_boundary_check() {
  local cur_t="${1:-$(date '+%H:%M')}"
  [ -n "${DISPLAY_OFF_AT:-}" ] && [ -n "${DISPLAY_ON_AT:-}" ] || return 0
  local sched_now="on"
  if _is_in_display_off_window "$DISPLAY_OFF_AT" "$DISPLAY_ON_AT" "$cur_t"; then
    sched_now="off"
  fi
  if [ -n "${_DISPLAY_SCHED_PREV:-}" ] && [ "$sched_now" != "$_DISPLAY_SCHED_PREV" ]; then
    if [ -n "${_DISPLAY_MANUAL_STATE:-}" ]; then
      log "Display schedule boundary crossed (${_DISPLAY_SCHED_PREV} -> ${sched_now}) — clearing manual override"
      _DISPLAY_MANUAL_STATE=""
    fi
  fi
  _DISPLAY_SCHED_PREV="$sched_now"
}

_should_scheduled_recycle() {
  local id=$1 proc_age=${2:-0}
  local sched="${RESTART_SCHEDULE:-}"
  [ -n "$sched" ] && _valid_hhmm "$sched" || return 1
  [ "$proc_age" -ge 300 ] || return 1
  local today="${3:-$(date '+%F')}"
  [ "${INSTANCE_LAST_RECYCLE_DAY[$id]:-}" != "$today" ] || return 1
  local cur_hm="${4:-$(date '+%H:%M')}"
  local cur_s="${5:-$(date '+%S')}"
  local sched_sec cur_sec stagger=0
  sched_sec=$(( $(_hhmm_to_min "$sched") * 60 ))
  cur_sec=$(( $(_hhmm_to_min "$cur_hm") * 60 + 10#$cur_s ))
  [[ "$id" =~ ^[0-9]+$ ]] && [ "$id" -gt 1 ] && stagger=$(( (id - 1) * 60 ))
  local target_sec=$(( sched_sec + stagger ))
  local delta=$(( cur_sec - target_sec ))
  if [ "$delta" -lt -43200 ]; then
    delta=$(( delta + 86400 ))
  fi
  [ "$delta" -ge 0 ] && [ "$delta" -lt 600 ]
}

# write_runtime_state: one shell-parseable snapshot per watchdog tick so
# --status can report what the watchdog actually sees instead of only
# config + systemd uptime (which read "all fine" straight through a
# 13-hour dead-source outage with the desktop on screen). Atomic
# tmp+rename; consumed read-only by status_self.
write_runtime_state() {
  local tmp id window active_u pl_idx pl_len remote_u
  tmp="${STATE_FILE}.tmp.$$"
  {
    printf 'STATE_TIME=%s\n' "$(date +%s)"
    printf 'STATE_PID=%s\n' "$$"
    printf 'STATE_VERSION=%s\n' "$SCRIPT_VERSION"
    printf 'STATE_IDS=%s\n' "${INSTANCES[*]}"
    remote_u=""
    if [ -n "${REMOTE_CONFIG_LAST_URL:-${REMOTE_CONFIG_URL:-}}" ]; then
      remote_u="${REMOTE_CONFIG_LAST_URL:-$REMOTE_CONFIG_URL}"
      declare -F _redact_url_credentials >/dev/null 2>&1 && remote_u=$(_redact_url_credentials "$remote_u")
    fi
    printf 'STATE_REMOTE_STATUS=%s\n' "${REMOTE_CONFIG_STATUS:-disabled}"
    printf 'STATE_REMOTE_SOURCE=%s\n' "${REMOTE_CONFIG_SOURCE:-local}"
    printf 'STATE_REMOTE_LAST_SYNC=%s\n' "${REMOTE_CONFIG_LAST_SYNC:-0}"
    printf 'STATE_REMOTE_URL=%s\n' "$remote_u"
    local disp_power="ON" any_on="no"
    if declare -p INSTANCE_DISPLAY_OFF >/dev/null 2>&1; then
      for id in "${INSTANCES[@]}"; do
        if [ "${INSTANCE_DISPLAY_OFF[$id]:-no}" != "yes" ]; then
          any_on="yes"
          break
        fi
      done
      [ "${#INSTANCES[@]}" -gt 0 ] && [ "$any_on" = "no" ] && disp_power="OFF"
    fi
    local mqtt_en="false" mqtt_run="false" mqtt_nid=""
    if [ -n "${MQTT_HOST:-}" ]; then
      mqtt_en="true"
      if declare -F _mqtt_effective_node_id >/dev/null 2>&1; then
        mqtt_nid=$(_mqtt_effective_node_id)
      else
        mqtt_nid="${MQTT_NODE_ID:-}"
      fi
      if [ -n "${MQTT_BRIDGE_PID:-}" ] && kill -0 "$MQTT_BRIDGE_PID" 2>/dev/null; then
        mqtt_run="true"
      fi
    fi
    printf 'STATE_DISPLAY_POWER=%s\n' "$disp_power"
    printf 'STATE_MQTT_ENABLED=%s\n' "$mqtt_en"
    printf 'STATE_MQTT_BRIDGE_RUNNING=%s\n' "$mqtt_run"
    printf 'STATE_MQTT_BRIDGE_PID=%s\n' "${MQTT_BRIDGE_PID:-0}"
    printf 'STATE_MQTT_NODE_ID=%s\n' "$mqtt_nid"
    for id in "${INSTANCES[@]}"; do
      case "${INSTANCE_WINDOW_ABSENT[$id]:-}" in
        yes) window="absent" ;;
        no)  window="mapped" ;;
        *)   window="unknown" ;;
      esac
      active_u="${INSTANCE_URL[$id]:-}"
      if declare -p INSTANCE_ACTIVE_URL >/dev/null 2>&1 && [ -n "${INSTANCE_ACTIVE_URL[$id]:-}" ]; then
        active_u="${INSTANCE_ACTIVE_URL[$id]}"
      fi
      declare -F _redact_url_credentials >/dev/null 2>&1 && active_u=$(_redact_url_credentials "$active_u")
      pl_idx=0
      pl_len=1
      if declare -p INSTANCE_PLAYLIST_IDX >/dev/null 2>&1; then
        pl_idx="${INSTANCE_PLAYLIST_IDX[$id]:-0}"
      fi
      if declare -p INSTANCE_PLAYLIST_LEN >/dev/null 2>&1; then
        pl_len="${INSTANCE_PLAYLIST_LEN[$id]:-1}"
      fi
      [[ "$pl_idx" =~ ^[0-9]+$ ]] || pl_idx=0
      [[ "$pl_len" =~ ^[0-9]+$ ]] && [ "$pl_len" -ge 1 ] || pl_len=1
      printf 'STATE_%s_MODE=%s\n' "$id" "${INSTANCE_MODE[$id]:-}"
      printf 'STATE_%s_TARGET=%s\n' "$id" "${INSTANCE_OUTPUT[$id]:-}"
      printf 'STATE_%s_ACTUAL=%s\n' "$id" "${INSTANCE_ACTUAL_OUTPUT[$id]:-unknown}"
      printf 'STATE_%s_WINDOW=%s\n' "$id" "$window"
      local ccnt=0
      if declare -p INSTANCE_CORRUPT_COUNT >/dev/null 2>&1; then
        ccnt="${INSTANCE_CORRUPT_COUNT[$id]:-0}"
      fi
      [[ "$ccnt" =~ ^[0-9]+$ ]] || ccnt=0
      printf 'STATE_%s_HEALTH_FAILS=%s\n' "$id" "${INSTANCE_FAIL_COUNT[$id]:-0}"
      printf 'STATE_%s_STALL=%s\n' "$id" "${INSTANCE_STALL_COUNT[$id]:-0}"
      printf 'STATE_%s_CORRUPT=%s\n' "$id" "$ccnt"
      printf 'STATE_%s_RSS_MB=%s\n' "$id" "${INSTANCE_RSS_MB[$id]:-0}"
      printf 'STATE_%s_ACTIVE_URL=%s\n' "$id" "$active_u"
      printf 'STATE_%s_PLAYLIST_INDEX=%s\n' "$id" "$((pl_idx + 1))"
      printf 'STATE_%s_PLAYLIST_TOTAL=%s\n' "$id" "$pl_len"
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
  if declare -F _url_is_safe_arg >/dev/null 2>&1 && ! _url_is_safe_arg "$url"; then
    return 1
  fi
  command -v ffprobe >/dev/null 2>&1 || return 0
  local out
  out=$(timeout "$((total + 4))" ffprobe -v quiet -rtsp_transport tcp \
    -select_streams v:0 -show_entries stream=codec_type -of csv=p=0 \
    -- "$url" 2>/dev/null) || return 1
  [[ "$out" == *video* ]]
}

health_check_instance() {
  local id=$1
  local url="${2:-}"
  local force_probe="${3:-}"
  if [ -z "$url" ]; then
    if declare -p INSTANCE_ACTIVE_URL >/dev/null 2>&1 && [ -n "${INSTANCE_ACTIVE_URL[$id]:-}" ]; then
      url="${INSTANCE_ACTIVE_URL[$id]}"
    else
      url="${INSTANCE_URL[$id]}"
    fi
  fi
  local safe_url="$url"
  declare -F _redact_url_credentials >/dev/null 2>&1 && safe_url=$(_redact_url_credentials "$url")
  if [ "${INSTANCE_MODE[$id]}" = "vlc" ]; then
    # http(s) sources for vlc keep the historic no-probe behaviour (GCS
    # returns 403 to HEAD, playlists 404 mid-rotation) — process liveness
    # and frame-freeze cover those. rtsp:// gets a real probe: VLC --loop
    # never exits on a dead stream and maps no window, so nothing else in
    # the watchdog can see the outage.
    case "$url" in
      rtsp://*|rtsps://*)
        vlc_rtsp_health_enabled || return 0
        if [ "$force_probe" != "force" ] \
           && declare -p INSTANCE_WINDOW_ABSENT >/dev/null 2>&1 \
           && [ "${INSTANCE_WINDOW_ABSENT[$id]:-}" = "no" ]; then
          debug_instance "$id" "RTSP probe skipped (window confirmed mapped)"
          return 0
        fi
        probe_rtsp_url "$url" && return 0
        log_instance "$id" "RTSP probe failed for $safe_url"
        return 1
        ;;
      *) return 0 ;;
    esac
  fi
  case "$url" in
    http://*|https://*) ;;
    *) return 0 ;;
  esac
  if declare -F _url_is_safe_arg >/dev/null 2>&1 && ! _url_is_safe_arg "$url"; then
    log_instance "$id" "Health check rejected unsafe URL ($safe_url)"
    return 1
  fi
  local connect="${HEALTH_CONNECT_TIMEOUT:-3}"
  local total="${HEALTH_TOTAL_TIMEOUT:-8}"
  local mode code rc
  local -a cmd=() tls_args=()
  [ "${IGNORE_TLS_ERRORS:-false}" = "true" ] && tls_args+=( -k )
  for mode in head get; do
    if [ "$mode" = head ]; then
      cmd=( curl -sS -I "${tls_args[@]}" --connect-timeout "$connect" --max-time "$total" -o /dev/null -w "%{http_code}" -- "$url" )
    else
      cmd=( curl -sS "${tls_args[@]}" --connect-timeout "$connect" --max-time "$total" -o /dev/null -w "%{http_code}" -- "$url" )
    fi
    rc=0
    code=$("${cmd[@]}" 2>/dev/null) || rc=$?
    if [ "$rc" -ne 0 ] || ! [[ "$code" =~ ^[0-9]{3}$ ]]; then
      code="000"
    fi
    debug_instance "$id" "health ${mode^^} -> $code"
    [ "$code" -ge 200 ] 2>/dev/null && [ "$code" -lt 400 ] 2>/dev/null && return 0
    if [ "${HEALTH_ACCEPT_AUTH_REQUIRED:-true}" = "true" ] \
       && { [ "$code" = "401" ] || [ "$code" = "403" ]; }; then
      return 0
    fi
  done
  log_instance "$id" "Health check failed for $safe_url (last HTTP $code)"
  return 1
}

wait_for_url_ready_instance() {
  local id=$1
  local url="${INSTANCE_URL[$id]}"
  local safe_url="$url"
  declare -F _redact_url_credentials >/dev/null 2>&1 && safe_url=$(_redact_url_credentials "$url")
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
    if health_check_instance "$id" "" "force"; then
      log_instance "$id" "Target $safe_url reachable — continuing."
      return 0
    fi
    log_instance "$id" "target $safe_url still down…"
    sleep 1
    now=$(date +%s)
    if [ "$timeout" -gt 0 ] && [ "$((now - start))" -ge "$timeout" ]; then
      log_instance "$id" "Health check still failing after ${timeout}s — continuing anyway."
      return 1
    fi
  done
}

_corrupt_cooldown_seconds() {
  local streak=${1:-1}
  [[ "$streak" =~ ^[0-9]+$ ]] || streak=1
  if [ "$streak" -le 1 ]; then
    printf '300\n'
  elif [ "$streak" -eq 2 ]; then
    printf '900\n'
  else
    printf '1800\n'
  fi
}

_corrupt_detect_active_for_instance() {
  local id=$1
  local cret="${CORRUPT_RETRIES:-3}"
  [[ "$cret" =~ ^[0-9]+$ ]] && [ "$cret" -gt 0 ] || return 1
  case "${CORRUPT_DETECT:-auto}" in
    false) return 1 ;;
    true)  return 0 ;;
    auto)
      [ "${INSTANCE_MODE[$id]:-}" = "vlc" ] && return 0
      if [ "${INSTANCE_MODE[$id]:-}" = "chrome" ]; then
        local active_u="${INSTANCE_URL[$id]:-}"
        if declare -p INSTANCE_ACTIVE_URL >/dev/null 2>&1 && [ -n "${INSTANCE_ACTIVE_URL[$id]:-}" ]; then
          active_u="${INSTANCE_ACTIVE_URL[$id]}"
        fi
        if declare -F is_frigate_birdseye_url >/dev/null 2>&1 && is_frigate_birdseye_url "$active_u"; then
          return 0
        fi
        if declare -F _frigate_extract_origin >/dev/null 2>&1 && declare -p _FRIGATE_ORIGIN_CACHE >/dev/null 2>&1; then
          local origin
          origin=$(_frigate_extract_origin "$active_u" 2>/dev/null || true)
          if [ -n "$origin" ] && [ "${_FRIGATE_ORIGIN_CACHE[$origin]:-}" = "yes" ]; then
            return 0
          fi
        fi
        if [ "$active_u" = "${INSTANCE_URL[$id]:-}" ] \
           && declare -p INSTANCE_IS_FRIGATE >/dev/null 2>&1 \
           && [ "${INSTANCE_IS_FRIGATE[$id]:-}" = "yes" ]; then
          return 0
        fi
      fi
      return 1
      ;;
  esac
  return 1
}

_capture_output_ppm() {
  local id=$1 tmp=$2
  local name="${INSTANCE_OUTPUT[$id]:-}"
  if [ "${SESSION_TYPE:-}" = "x11" ]; then
    # On dual-display X11 crop to the instance's output rectangle when
    # imagemagick `import` or `maim` is available; fall back to `xwd -root`.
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
      if as_gui maim -g "${gw}x${gh}+${gx}+${gy}" -f ppm >"$tmp" 2>/dev/null \
         && [ -s "$tmp" ]; then
        captured="yes"
      fi
    fi
    if [ "$captured" = "no" ]; then
      if ! as_gui xwd -silent -root -display "$DISPLAY" >"$tmp" 2>/dev/null; then
        debug_instance "$id" "xwd capture failed (DISPLAY=$DISPLAY)"
        return 1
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
      return 1
    fi
  fi
  [ -s "$tmp" ] || return 1
  return 0
}

_analyze_ppm_frame() {
  local tmp=$1 want_corrupt="${2:-0}"
  local sample_mode="${SCREEN_SAMPLE_MODE:-sample}"
  local sample_bytes="${SCREEN_SAMPLE_BYTES:-524288}"
  local res=""
  res=$(HASH_MODE="$sample_mode" CHECK_CORRUPT="$want_corrupt" python3 - "$tmp" <<'PY_PPM' 2>/dev/null
import hashlib, os, sys

MODE = os.environ.get("HASH_MODE", "sample").strip().lower()
if MODE not in ("sample", "full"):
    MODE = "sample"
WANT_CORRUPT = os.environ.get("CHECK_CORRUPT", "0").strip() in ("1", "true", "yes")

def half_or_full(v):
    return v if MODE == "full" else (v // 2 if v > 1 else v)

def analyze_ppm(path):
    with open(path, "rb") as fh:
        magic = fh.read(2)
        if magic != b"P6":
            return None
        def read_token():
            tok = bytearray()
            while True:
                ch = fh.read(1)
                if not ch:
                    return None
                if ch == b"#":
                    fh.readline()
                    continue
                if ch in b" \t\r\n":
                    if tok:
                        return tok.decode("ascii")
                    continue
                tok.append(ch[0])
        # Netpbm P6: read_token() for maxval already consumed the single
        # mandatory whitespace delimiter before binary pixel data.
        wt = read_token(); ht = read_token(); mt = read_token()
        if not wt or not ht or not mt:
            return None
        w = int(wt); h = int(ht); mv = int(mt)
        if w <= 0 or h <= 0 or mv <= 0:
            return None
        bpc = 2 if mv > 255 else 1
        base = fh.tell()
        row_bytes = w * 3 * bpc
        if os.fstat(fh.fileno()).st_size < base + h * row_bytes:
            return None
        rw = half_or_full(w); rh = half_or_full(h)
        region = rw * 3 * bpc
        hasher = hashlib.sha256()

        check_chroma = WANT_CORRUPT and (mv in (255, 65535))
        sx = 1 if w < 64 else (max(1, w // 200) | 1)
        sy = 1 if h < 64 else (max(1, h // 112) | 1)
        step = sx * 3 * bpc
        off_g, off_b, h2 = bpc, 2 * bpc, h >> 1
        q_cg = [0] * 4; q_sg = [0] * 4; q_mg = [0] * 4
        q_sp = [0] * 4; q_mp = [0] * 4; q_tot = [0] * 4

        def scan_row(row, qr):
            rs = row[0::step]; gs = row[off_g::step]; bs = row[off_b::step]
            n = len(rs); mid = n >> 1
            for q, sl in ((qr, slice(0, mid)), (qr + 1, slice(mid, n))):
                r_s = rs[sl]
                if not r_s:
                    continue
                q_tot[q] += len(r_s)
                cg = sg = mg = sp = mp = 0
                for R, G, B in zip(r_s, gs[sl], bs[sl]):
                    if G > R + 50:
                        if G >= 70:
                            if R <= 20 and B <= 20 and G - R >= 60 and G - B >= 60:
                                cg += 1; sg += 1; mg += 1
                            elif G - B > 50:
                                if G > 80:
                                    mg += 1
                                if G >= 75 and G - R >= 75 and G - B >= 75:
                                    sg += 1
                    elif R > G + 45:
                        if R > 100 and B > 100 and B - G > 45:
                            mp += 1
                            if R > 120 and B > 120 and R - G > 75 and B - G > 75:
                                sp += 1
                q_cg[q] += cg; q_sg[q] += sg; q_mg[q] += mg
                q_sp[q] += sp; q_mp[q] += mp

        for r in range(rh):
            row = fh.read(row_bytes)
            if len(row) != row_bytes:
                return None
            hasher.update(row[:region])
            if check_chroma and (r % sy == 0):
                scan_row(row, 2 if r >= h2 else 0)

        if check_chroma and rh < h:
            first_bot = ((rh + sy - 1) // sy) * sy
            for r in range(first_bot, h, sy):
                fh.seek(base + r * row_bytes)
                row = fh.read(row_bytes)
                if len(row) != row_bytes:
                    return None
                scan_row(row, 2 if r >= h2 else 0)

        digest = hasher.hexdigest()
        if not WANT_CORRUPT:
            return f"{digest}\t0\t"
        if not check_chroma:
            return f"{digest}\tskip\t"

        tot = sum(q_tot)
        if tot == 0:
            return f"{digest}\tskip\t"
        cg_p = 100.0 * sum(q_cg) / tot
        sg_p = 100.0 * sum(q_sg) / tot
        mg_p = 100.0 * sum(q_mg) / tot
        sp_p = 100.0 * sum(q_sp) / tot
        mp_p = 100.0 * sum(q_mp) / tot
        active_q = sum(1 for t in q_tot if t > 0)
        min_q = min(2, active_q)
        q_dual_mod = sum(1 for q in range(4) if q_tot[q] and (100.0 * q_mg[q] / q_tot[q] >= 3.0 and 100.0 * q_mp[q] / q_tot[q] >= 3.0))
        q_dual_str = sum(1 for q in range(4) if q_tot[q] and (100.0 * q_sg[q] / q_tot[q] >= 1.5 and 100.0 * q_sp[q] / q_tot[q] >= 1.5))
        q_clip_g   = sum(1 for q in range(4) if q_tot[q] and (100.0 * q_cg[q] / q_tot[q] >= 10.0))
        q_str_g    = sum(1 for q in range(4) if q_tot[q] and (100.0 * q_sg[q] / q_tot[q] >= 15.0))
        r1 = (q_dual_mod >= min_q and mg_p >= 4.0 and mp_p >= 4.0) or (q_dual_str >= min_q and sg_p >= 2.0 and sp_p >= 2.0)
        r2 = (cg_p >= 18.0 and q_clip_g >= min_q)
        r3 = (sg_p >= 20.0 and cg_p >= 4.0 and q_str_g >= min_q)
        corrupt = 1 if (r1 or r2 or r3) else 0
        q_hit = max(q_dual_mod, q_dual_str, q_clip_g, q_str_g)
        detail = f"cg:{cg_p:.1f}% sg:{sg_p:.1f}% sp:{sp_p:.1f}% mg:{mg_p:.1f}% mp:{mp_p:.1f}% q:{q_hit}/{active_q}"
        return f"{digest}\t{corrupt}\t{detail}"

out = analyze_ppm(sys.argv[1])
if out is None:
    raise SystemExit(1)
print(out)
PY_PPM
  ) || res=""
  if [ -n "$res" ]; then
    printf '%s\n' "$res"
    return 0
  fi
  local fallback_hash=""
  if [ "$sample_mode" = "full" ]; then
    fallback_hash=$(sha256sum "$tmp" 2>/dev/null | awk '{print $1}' || true)
  else
    fallback_hash=$(head -c "$sample_bytes" "$tmp" 2>/dev/null | sha256sum | awk '{print $1}' || true)
  fi
  [ -n "$fallback_hash" ] || return 1
  printf '%s\tskip\t\n' "$fallback_hash"
  return 0
}

capture_output_frame() {
  local id=$1 want_corrupt="${2:-0}"
  CAPTURED_HASH=""
  CAPTURED_CORRUPT="no"
  CAPTURED_CORRUPT_DETAIL=""
  local tmp
  tmp=$(mktemp 2>/dev/null) || return 1
  _CAPTURE_TMP="$tmp"
  if ! _capture_output_ppm "$id" "$tmp"; then
    rm -f "$tmp"
    _CAPTURE_TMP=""
    return 1
  fi
  local line=""
  if ! line=$(_analyze_ppm_frame "$tmp" "$want_corrupt"); then
    rm -f "$tmp"
    _CAPTURE_TMP=""
    return 1
  fi
  rm -f "$tmp"
  _CAPTURE_TMP=""
  local _h="" _c="" _d=""
  IFS=$'\t' read -r _h _c _d <<< "$line"
  _h=$(printf '%s' "$_h" | tr -d '[:space:]')
  [ -n "$_h" ] || return 1
  CAPTURED_HASH="$_h"
  CAPTURED_CORRUPT_DETAIL="${_d//$'\r'/}"
  case "$_c" in
    1)    CAPTURED_CORRUPT="yes" ;;
    skip) CAPTURED_CORRUPT="skip" ;;
    *)    CAPTURED_CORRUPT="no" ;;
  esac
  return 0
}

capture_output_hash() {
  local id=$1
  capture_output_frame "$id" 0 || return 1
  [ -n "$CAPTURED_HASH" ] || return 1
  printf '%s\n' "$CAPTURED_HASH"
}

# ======================================================================
# Restart bookkeeping
# ======================================================================
record_restart_instance() {
  local id=$1 relaunch_delay="${2:-0}"
  stop_instance "$id"
  local now; now=$(date +%s)
  local rlog="${INSTANCE_RESTART_LOG[$id]:-}"
  local entry new=""
  for entry in $rlog; do
    if [ $((now - entry)) -le "$RESTART_WINDOW" ]; then
      new+=" $entry"
    fi
  done
  new+=" $now"
  INSTANCE_RESTART_LOG[$id]="${new# }"
  local count; count=$(printf '%s\n' "${INSTANCE_RESTART_LOG[$id]}" | wc -w)
  INSTANCE_LAST_HASH[$id]=""
  INSTANCE_STALL_COUNT[$id]=0
  INSTANCE_CORRUPT_COUNT[$id]=0
  INSTANCE_RELAUNCH_AT[$id]=0
  INSTANCE_FAIL_COUNT[$id]=0
  # Re-arm the connect-grace gate so the freshly-relaunched instance
  # gets the same "wait for first rendered frame" treatment as a
  # cold-boot launch.
  INSTANCE_FIRST_FRAME_SEEN[$id]="no"
  INSTANCE_HEALTHY_SINCE[$id]=0
  if [ "$count" -gt "$MAX_RESTARTS" ]; then
    # Non-blocking per-instance backoff so one flapping display never stalls
    # the other display, STATE_FILE updates, or SIGHUP reload handling.
    log_instance "$id" "Too many restarts ($count in ${RESTART_WINDOW}s) — backing off 5 minutes"
    declare -F _send_alert_webhook >/dev/null 2>&1 \
      && _send_alert_webhook "$id" "backoff" "Too many restarts ($count in ${RESTART_WINDOW}s) — backing off 5 minutes" || true
    INSTANCE_BACKOFF_UNTIL[$id]=$((now + 300))
    INSTANCE_RESTART_LOG[$id]=""
    return 0
  fi
  INSTANCE_BACKOFF_UNTIL[$id]=0
  if [[ "$relaunch_delay" =~ ^[0-9]+$ ]] && [ "$relaunch_delay" -gt 0 ]; then
    INSTANCE_RELAUNCH_AT[$id]=$((now + relaunch_delay))
    return 0
  fi
  refresh_outputs || true
  launch_instance "$id" || log_instance "$id" "relaunch failed; will retry"
}

restart_instance() {
  local id=$1
  [ -n "${INSTANCE_MODE[$id]:-}" ] || return 1
  log_instance "$id" "restarting instance"
  stop_instance "$id"
  if declare -p INSTANCE_NAV_RETURN_URL >/dev/null 2>&1 && [ -n "${INSTANCE_NAV_RETURN_URL[$id]:-}" ]; then
    INSTANCE_ACTIVE_URL[$id]="${INSTANCE_NAV_RETURN_URL[$id]}"
    INSTANCE_NAV_RETURN_URL[$id]=""
    INSTANCE_NAV_RETURN_AT[$id]=0
  fi
  INSTANCE_LAST_HASH[$id]=""
  INSTANCE_STALL_COUNT[$id]=0
  INSTANCE_CORRUPT_COUNT[$id]=0
  INSTANCE_CORRUPT_STREAK[$id]=0
  INSTANCE_CORRUPT_COOLDOWN_UNTIL[$id]=0
  INSTANCE_RELAUNCH_AT[$id]=0
  INSTANCE_FAIL_COUNT[$id]=0
  INSTANCE_FIRST_FRAME_SEEN[$id]="no"
  INSTANCE_HEALTHY_SINCE[$id]=0
  INSTANCE_BACKOFF_UNTIL[$id]=0
  refresh_outputs || true
  launch_instance "$id" || log_instance "$id" "relaunch failed; will retry"
  INSTANCE_LAST_HASH[$id]=$(capture_output_hash "$id" || true)
}

# ======================================================================
# Instance configuration
# ======================================================================
setup_instances() {
  INSTANCES=( 1 )
  INSTANCE_MODE[1]="$MODE"
  INSTANCE_URL[1]="$URL"
  INSTANCE_URL_LIST[1]="${URL_LIST:-}"
  INSTANCE_ROTATE_INTERVAL[1]="${URL_ROTATE_INTERVAL:-0}"
  INSTANCE_OUTPUT[1]="$OUTPUT"
  INSTANCE_FORCE_RESOLUTION[1]="$FORCE_RESOLUTION"
  INSTANCE_FORCE_ROTATION[1]="$FORCE_ROTATION"
  if [ -n "$MODE2" ]; then
    INSTANCES+=( 2 )
    INSTANCE_MODE[2]="$MODE2"
    INSTANCE_URL[2]="${URL2:-}"
    INSTANCE_URL_LIST[2]="${URL_LIST_2:-}"
    INSTANCE_ROTATE_INTERVAL[2]="${URL_ROTATE_INTERVAL_2:-0}"
    INSTANCE_OUTPUT[2]="$OUTPUT2"
    INSTANCE_FORCE_RESOLUTION[2]="$FORCE_RESOLUTION_2"
    INSTANCE_FORCE_ROTATION[2]="$FORCE_ROTATION_2"
  fi
  local id
  local -a _pl_urls=()
  for id in "${INSTANCES[@]}"; do
    _pl_urls=()
    if declare -F _instance_playlist_urls >/dev/null 2>&1; then
      mapfile -t _pl_urls < <(_instance_playlist_urls "$id")
    elif [ -n "${INSTANCE_URL[$id]:-}" ]; then
      _pl_urls=( "${INSTANCE_URL[$id]}" )
    fi
    if [ "${#_pl_urls[@]}" -gt 0 ]; then
      INSTANCE_URL[$id]="${_pl_urls[0]}"
      INSTANCE_ACTIVE_URL[$id]="${_pl_urls[0]}"
      INSTANCE_PLAYLIST_LEN[$id]="${#_pl_urls[@]}"
    else
      INSTANCE_ACTIVE_URL[$id]="${INSTANCE_URL[$id]:-}"
      INSTANCE_PLAYLIST_LEN[$id]=1
    fi
    INSTANCE_PLAYLIST_IDX[$id]=0
    INSTANCE_NEXT_ROTATE[$id]=0
    INSTANCE_NAV_RETURN_AT[$id]=0
    INSTANCE_NAV_RETURN_URL[$id]=""
    INSTANCE_FRIGATE_MATCHES[$id]=""
    INSTANCE_PID[$id]=""
    INSTANCE_LAST_HASH[$id]=""
    INSTANCE_STALL_COUNT[$id]=0
    INSTANCE_CORRUPT_COUNT[$id]=0
    INSTANCE_CORRUPT_STREAK[$id]=0
    INSTANCE_CORRUPT_COOLDOWN_UNTIL[$id]=0
    INSTANCE_RELAUNCH_AT[$id]=0
    INSTANCE_FAIL_COUNT[$id]=0
    INSTANCE_FIRST_FRAME_SEEN[$id]="no"
    INSTANCE_HEALTHY_SINCE[$id]=0
    INSTANCE_BACKOFF_UNTIL[$id]=0
    INSTANCE_RESTART_LOG[$id]=""
    INSTANCE_PAUSED[$id]="no"
    INSTANCE_OUTPUT_MISS[$id]=0
    INSTANCE_ON_WAITING_PAGE[$id]="no"
    INSTANCE_WINDOW_ABSENT[$id]=""
    INSTANCE_NO_WINDOW_COUNT[$id]=0
    INSTANCE_IS_FRIGATE[$id]=""
    INSTANCE_JSMPEG[$id]=""
    INSTANCE_JSMPEG_REASON[$id]=""
    INSTANCE_RSS_MB[$id]=0
    INSTANCE_LAST_RECYCLE_DAY[$id]=""
    INSTANCE_DISPLAY_OFF[$id]="no"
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
  local safe_url="$url"
  declare -F _redact_url_credentials >/dev/null 2>&1 && safe_url=$(_redact_url_credentials "$url")
  if declare -F _url_is_safe_arg >/dev/null 2>&1 && ! _url_is_safe_arg "$url"; then
    echo "Config error: $label='$safe_url' cannot start with '-' or contain whitespace/control characters." >&2
    return 1
  fi
  case "$url" in
    http://*|https://*|rtsp://*|rtsps://*|rtmp://*|rtmps://*|udp://*|file://*|/*) ;;
    *) echo "Config warning: $label='$safe_url' has no recognised scheme." >&2; return 0 ;;
  esac
  if [ "$mode" = "vlc" ]; then
    case "$url" in
      http://*|https://*)
        if ! _url_looks_like_media_for_vlc "$url"; then
          echo "Config warning: $label='$safe_url' looks like an HTTP web page rather than a media stream — VLC needs a media container (mp4/m3u8/etc) or RTSP/RTMP/UDP. Issue #1 reporter hit this exact mis-config: VLC stayed running but never decoded a frame, the screen-hash watchdog called it frozen, and the kiosk restart-looped. If you're trying to display Frigate Birdseye via VLC, point this at the go2rtc RTSP stream — e.g. rtsp://<frigate>:8554/birdseye." >&2
        fi
        ;;
    esac
  fi
  return 0
}

validate_runtime_config() {
  local errors=0 u
  local -a urls1=() urls2=()
  # instance 1
  case "$MODE" in
    chrome|vlc) ;;
    *) echo "Config error: MODE must be 'chrome' or 'vlc' (got '$MODE')" >&2; errors=$((errors+1)) ;;
  esac
  local lbl1="URL" lbl2="URL2"
  [ -n "${URL_LIST:-}" ] && lbl1="URL_LIST"
  [ -n "${URL_LIST_2:-}" ] && lbl2="URL_LIST_2"
  mapfile -t urls1 < <(_split_url_list "${URL_LIST:-}" "${URL:-}")
  if [ "${#urls1[@]}" -eq 0 ]; then
    echo "Config error: URL is required for instance 1." >&2
    errors=$((errors+1))
  else
    for u in "${urls1[@]}"; do
      _validate_instance_url "$lbl1" "$MODE" "$u" || errors=$((errors+1))
    done
  fi
  # instance 2
  if [ -n "${MODE2:-}" ]; then
    case "$MODE2" in
      chrome|vlc) ;;
      *) echo "Config error: MODE2 must be 'chrome', 'vlc', or empty (got '$MODE2')" >&2; errors=$((errors+1)) ;;
    esac
    mapfile -t urls2 < <(_split_url_list "${URL_LIST_2:-}" "${URL2:-}")
    if [ "${#urls2[@]}" -eq 0 ]; then
      echo "Config error: URL2 is required when MODE2 is set." >&2
      errors=$((errors+1))
    else
      for u in "${urls2[@]}"; do
        _validate_instance_url "$lbl2" "$MODE2" "$u" || errors=$((errors+1))
      done
    fi
    if [ -n "${OUTPUT:-}" ] && [ -n "${OUTPUT2:-}" ] && [ "$OUTPUT" = "$OUTPUT2" ]; then
      echo "Config warning: OUTPUT and OUTPUT2 are both '$OUTPUT'; the two instances will overlap on the same display." >&2
    fi
  fi
  if [ -n "${MQTT_HOST:-}" ]; then
    if [[ "$MQTT_HOST" == -* ]] || [[ "$MQTT_HOST" =~ [[:cntrl:][:space:]] ]]; then
      echo "Config error: MQTT_HOST='$MQTT_HOST' cannot start with '-' or contain whitespace/control characters." >&2
      errors=$((errors+1))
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

_wlr_output_info() {
  # Prints "WxH@FREQ<TAB>transform" for a connected Wayland output in one query.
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
    mode = ""
    for m in o.get("modes", []):
        if m.get("current"):
            w = int(m.get("width", 0))
            h = int(m.get("height", 0))
            r = float(m.get("refresh", 0))
            mode = "%dx%d@%.3f" % (w, h, r)
            break
    transform = o.get("transform", "normal") or "normal"
    print("%s\t%s" % (mode, transform))
    sys.exit(0)
' 2>/dev/null
}

_heal_managed_labwc_rc_xml() {
  # Repair a kiosk-monitor-managed rc.xml that either fails XML parsing
  # (pre-6.15 line-1 relayout-nudge comment before <?xml ...?>) or still carries
  # skipTaskbar="yes" (which omits zwlr_foreign_toplevel_handle_v1 in labwc and
  # blinds wlrctl / WAYLAND_PLACEMENT_VERIFY).
  local gui_user=${1:-${GUI_USER:-}}
  [ -n "$gui_user" ] || return 0
  local rc="${KIOSK_LABWC_RC_XML:-$(gui_user_home "$gui_user")/.config/labwc/rc.xml}"
  local marker="kiosk-monitor: managed rc.xml"
  [ -f "$rc" ] && grep -qF "$marker" "$rc" 2>/dev/null || return 0
  local xml_invalid="no" has_skip_taskbar="no"
  _validate_xml_file "$rc" || xml_invalid="yes"
  grep -qF 'skipTaskbar="yes"' "$rc" 2>/dev/null && has_skip_taskbar="yes"
  [ "$xml_invalid" = "yes" ] || [ "$has_skip_taskbar" = "yes" ] || return 0

  local tmp
  tmp=$(mktemp)
  grep -v '<!-- kiosk-monitor: relayout-nudge:' "$rc" 2>/dev/null \
    | sed -e 's/[[:space:]]*skipTaskbar="yes"//g' > "$tmp" || true
  if [ -s "$tmp" ] && _validate_xml_file "$tmp"; then
    chmod 0644 "$tmp"
    local installed="no"
    if [ "${EUID:-$(id -u)}" -eq 0 ]; then
      sudo -n -u "$gui_user" install -m 0644 "$tmp" "$rc" 2>/dev/null && installed="yes"
    else
      install -m 0644 "$tmp" "$rc" 2>/dev/null && installed="yes"
    fi
    if [ "$installed" = "yes" ]; then
      pkill -SIGHUP -u "$gui_user" -x labwc 2>/dev/null || true
      if [ "$xml_invalid" = "yes" ]; then
        pkill -u "$gui_user" -x labnag 2>/dev/null || true
        echo "Healed broken labwc rc.xml at $rc and reloaded labwc."
      else
        echo "Updated managed labwc rc.xml at $rc (removed skipTaskbar) and reloaded labwc."
      fi
    fi
  fi
  rm -f "$tmp"
  return 0
}

ensure_labwc_window_rules() {
  # Generate ~/.config/labwc/rc.xml with window rules that route each kiosk
  # window to its configured output. Under Wayland the client can't choose
  # its output — the compositor decides — so we have to tell labwc.
  #
  # Only writes the file when it doesn't exist yet or when a previous
  # kiosk-monitor run placed the managed marker. Anything else is left
  # alone so we don't clobber a user's hand-rolled compositor config.
  [ "${SESSION_TYPE:-}" = "wayland" ] || return 0
  local rc="${KIOSK_LABWC_RC_XML:-$(gui_user_home "$GUI_USER")/.config/labwc/rc.xml}"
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
      local was_invalid="no"
      _validate_xml_file "$rc" || was_invalid="yes"
      as_gui rm -f "$rc" 2>/dev/null || true
      pkill -SIGHUP -u "$GUI_USER" -x labwc 2>/dev/null || true
      [ "$was_invalid" = "yes" ] && { as_gui pkill -x labnag 2>/dev/null || true; }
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

  local was_invalid="no"
  if [ -f "$rc" ]; then
    _validate_xml_file "$rc" || was_invalid="yes"
  fi

  local tmp
  tmp=$(mktemp)
  {
    printf '<?xml version="1.0" encoding="UTF-8"?>\n'
    printf '<!-- %s — remove this comment to opt out of auto-management -->\n' "$marker"
    printf '<labwc_config>\n'
    # Window placement policy "cursor" opens new windows on the output under
    # the pointer, routing fullscreen VLC windows where MoveToOutput is a no-op.
    printf '  <placement><policy>cursor</policy></placement>\n'
    printf '  <windowRules>\n'
    for id in "${INSTANCES[@]}"; do
      local out="${INSTANCE_OUTPUT[$id]:-}"
      local cls="${INSTANCE_CLASS[$id]:-}"
      local mode="${INSTANCE_MODE[$id]}"
      [ -n "$out" ] && [ -n "$cls" ] || continue
      # Do NOT set skipTaskbar="yes": labwc removes zwlr_foreign_toplevel_handle_v1
      # for skipTaskbar windows, which blinds wlrctl and WAYLAND_PLACEMENT_VERIFY.
      if [ "$mode" = "vlc" ]; then
        printf '    <windowRule title="%s" serverDecoration="no" skipWindowSwitcher="yes">\n' "$cls"
      else
        printf '    <windowRule identifier="%s" serverDecoration="no" skipWindowSwitcher="yes">\n' "$cls"
      fi
      printf '      <action name="MoveToOutput" output="%s"/>\n' "$out"
      printf '    </windowRule>\n'
    done
    printf '  </windowRules>\n'
    printf '</labwc_config>\n'
  } > "$tmp"
  if ! _validate_xml_file "$tmp"; then
    log "Warning: generated labwc rc.xml failed XML validation — leaving $rc unchanged."
    rm -f "$tmp"
    return 1
  fi
  # Make readable before as_gui install so manual root runs don't fail on 0600 mktemp.
  chmod 0644 "$tmp"
  if ! as_gui install -m 0644 "$tmp" "$rc"; then
    log "Warning: failed to install labwc window rules to $rc."
    rm -f "$tmp"
    return 1
  fi
  rm -f "$tmp"
  if pkill -SIGHUP -u "$GUI_USER" -x labwc 2>/dev/null; then
    log "labwc window rules written to $rc and compositor reloaded."
  else
    log "labwc window rules written to $rc (could not SIGHUP labwc)."
  fi
  if [ "$was_invalid" = "yes" ]; then
    as_gui pkill -x labnag 2>/dev/null || true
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
    # wmctrl -lxG columns: 1=WID 2=DESKTOP 3=X 4=Y 5=W 6=H 7=WM_CLASS ...
    cur_line=$(as_gui wmctrl -lxG 2>/dev/null | awk -v t="$cls" '($7 ~ t) || index($0,t){print; exit}')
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
    if [ -n "$mode" ]; then
      args+=( --mode "${mode%@*}" )
      if [[ "$mode" == *@* ]]; then
        args+=( --rate "${mode#*@}" )
      fi
    fi
    case "$rot" in
      "") ;;
      normal) args+=( --rotate normal ) ;;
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
  local info cur_mode="" cur_rot=""
  info=$(_wlr_output_info "$out" || true)
  IFS=$'\t' read -r cur_mode cur_rot <<< "$info"
  local need_mode="no" need_rot="no"
  if [ "$mode_valid" = "yes" ]; then
    local want_dim="${mode%@*}"
    local cur_dim="${cur_mode%@*}"
    if [ "$cur_dim" != "$want_dim" ]; then
      need_mode="yes"
    elif [[ "$mode" == *@* ]]; then
      # Compare requested rate against reported rate with +/-100 mHz tolerance
      # so e.g. 60 matches 59.94/59.998/60.001 without fighting kanshi.
      local want_rate="${mode#*@}" cur_rate="${cur_mode#*@}"
      local w_ms c_ms diff
      w_ms=$(awk -v v="$want_rate" 'BEGIN{printf "%d", v*1000}')
      c_ms=$(awk -v v="$cur_rate"  'BEGIN{printf "%d", v*1000}')
      diff=$(( w_ms - c_ms ))
      [ "${diff#-}" -gt 100 ] && need_mode="yes"
    fi
  fi
  if [ "$rot_valid" = "yes" ]; then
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
    exec 200>&-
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
EOF
    if [ -n "${SERVICE_MEMORY_MAX:-}" ]; then
      printf 'MemoryMax=%s\n' "$SERVICE_MEMORY_MAX"
      printf 'OOMPolicy=continue\n'
    fi
    cat <<'EOF'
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
    emit_config_line URL_LIST     "${URL_LIST:-}"
    emit_config_line URL_ROTATE_INTERVAL "${URL_ROTATE_INTERVAL:-0}"
    emit_config_line OUTPUT       "${OUTPUT:-}"
    emit_config_line FORCE_RESOLUTION "${FORCE_RESOLUTION:-}"
    emit_config_line FORCE_ROTATION   "${FORCE_ROTATION:-}"
    emit_config_line MODE2        "${MODE2:-}"
    emit_config_line URL2         "${URL2:-}"
    emit_config_line URL_LIST_2   "${URL_LIST_2:-}"
    emit_config_line URL_ROTATE_INTERVAL_2 "${URL_ROTATE_INTERVAL_2:-0}"
    emit_config_line OUTPUT2      "${OUTPUT2:-}"
    emit_config_line FORCE_RESOLUTION_2 "${FORCE_RESOLUTION_2:-}"
    emit_config_line FORCE_ROTATION_2   "${FORCE_ROTATION_2:-}"
    emit_config_line DEBUG        "${DEBUG:-false}"
    emit_config_line CHROMIUM_BIN "${CHROMIUM_BIN:-}"
    emit_config_line CHROME_SCALE "${CHROME_SCALE:-}"
    emit_config_line CHROME_EXTRA_ARGS "${CHROME_EXTRA_ARGS:-}"
    emit_config_line IGNORE_TLS_ERRORS "${IGNORE_TLS_ERRORS:-false}"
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
    emit_config_line HEALTH_ACCEPT_AUTH_REQUIRED "${HEALTH_ACCEPT_AUTH_REQUIRED:-true}"
    emit_config_line STALL_RETRIES "${STALL_RETRIES:-3}"
    emit_config_line VLC_STALL_RETRIES "${VLC_STALL_RETRIES:-20}"
    emit_config_line CORRUPT_DETECT "${CORRUPT_DETECT:-auto}"
    emit_config_line CORRUPT_RETRIES "${CORRUPT_RETRIES:-3}"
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
    emit_config_line FRIGATE_BIRDSEYE_AUTO_FILL "${FRIGATE_BIRDSEYE_AUTO_FILL:-}"
    emit_config_line FRIGATE_HIDE_CHROME "${FRIGATE_HIDE_CHROME:-false}"
    emit_config_line FRIGATE_BIRDSEYE_WIDTH  "${FRIGATE_BIRDSEYE_WIDTH:-}"
    emit_config_line FRIGATE_BIRDSEYE_HEIGHT "${FRIGATE_BIRDSEYE_HEIGHT:-}"
    emit_config_line FRIGATE_BIRDSEYE_MARGIN "${FRIGATE_BIRDSEYE_MARGIN:-80}"
    emit_config_line FRIGATE_BIRDSEYE_MATCH_PATTERN "${FRIGATE_BIRDSEYE_MATCH_PATTERN:-}"
    emit_config_line FRIGATE_BIRDSEYE_EXTENSION_DIR "${FRIGATE_BIRDSEYE_EXTENSION_DIR:-}"
    emit_config_line FRIGATE_DARK_MODE "${FRIGATE_DARK_MODE:-}"
    emit_config_line FRIGATE_THEME "${FRIGATE_THEME:-}"
    emit_config_line FRIGATE_THEME_STORAGE_KEY "${FRIGATE_THEME_STORAGE_KEY:-frigate-ui-theme}"
    emit_config_line FRIGATE_COLOR_STORAGE_KEY "${FRIGATE_COLOR_STORAGE_KEY:-frigate-ui-color-scheme}"
    emit_config_line FRIGATE_USER "${FRIGATE_USER:-}"
    emit_config_line FRIGATE_PASSWORD "${FRIGATE_PASSWORD:-}"
    emit_config_line FRIGATE_CREDENTIALS_FILE "${FRIGATE_CREDENTIALS_FILE:-}"
    emit_config_line CHROME_VIA_JSMPEG "${CHROME_VIA_JSMPEG:-auto}"
    emit_config_line DEVTOOLS_AUTO_OPEN "${DEVTOOLS_AUTO_OPEN:-false}"
    emit_config_line DEVTOOLS_REMOTE_PORT "${DEVTOOLS_REMOTE_PORT:-}"
    emit_config_line INSTANCE_MAX_MEM_MB "${INSTANCE_MAX_MEM_MB:-0}"
    emit_config_line RESTART_SCHEDULE "${RESTART_SCHEDULE:-}"
    emit_config_line DISPLAY_OFF_AT "${DISPLAY_OFF_AT:-}"
    emit_config_line DISPLAY_ON_AT "${DISPLAY_ON_AT:-}"
    emit_config_line SERVICE_MEMORY_MAX "${SERVICE_MEMORY_MAX:-}"
    emit_config_line REMOTE_CONFIG_URL "${REMOTE_CONFIG_URL:-}"
    emit_config_line REMOTE_CONFIG_INTERVAL "${REMOTE_CONFIG_INTERVAL:-300}"
    emit_config_line REMOTE_CONFIG_AUTH_FILE "${REMOTE_CONFIG_AUTH_FILE:-}"
    emit_config_line REMOTE_CONFIG_SHA256 "${REMOTE_CONFIG_SHA256:-}"
    emit_config_line REMOTE_CONFIG_ALLOW_INSECURE_HTTP "${REMOTE_CONFIG_ALLOW_INSECURE_HTTP:-false}"
    emit_config_line MQTT_HOST "${MQTT_HOST:-}"
    emit_config_line MQTT_PORT "${MQTT_PORT:-1883}"
    emit_config_line MQTT_TLS "${MQTT_TLS:-false}"
    emit_config_line MQTT_TLS_INSECURE "${MQTT_TLS_INSECURE:-false}"
    emit_config_line MQTT_USER "${MQTT_USER:-}"
    emit_config_line MQTT_PASSWORD "${MQTT_PASSWORD:-}"
    emit_config_line MQTT_PASSWORD_FILE "${MQTT_PASSWORD_FILE:-}"
    emit_config_line MQTT_TOPIC_PREFIX "${MQTT_TOPIC_PREFIX:-kiosk-monitor}"
    emit_config_line MQTT_DISCOVERY_PREFIX "${MQTT_DISCOVERY_PREFIX-homeassistant}"
    emit_config_line MQTT_NODE_ID "${MQTT_NODE_ID:-}"
    emit_config_line MQTT_ALLOW_COMMANDS "${MQTT_ALLOW_COMMANDS:-true}"
    emit_config_line MQTT_ALLOW_NAVIGATE "${MQTT_ALLOW_NAVIGATE:-true}"
    emit_config_line MQTT_NAVIGATE_ALLOWED_HOSTS "${MQTT_NAVIGATE_ALLOWED_HOSTS:-}"
    emit_config_line ALERT_WEBHOOK_URL "${ALERT_WEBHOOK_URL:-}"
    emit_config_line ALERT_WEBHOOK_FORMAT "${ALERT_WEBHOOK_FORMAT:-auto}"
    emit_config_line ALERT_WEBHOOK_AUTH_FILE "${ALERT_WEBHOOK_AUTH_FILE:-}"
    emit_config_line ALERT_COOLDOWN "${ALERT_COOLDOWN:-900}"
    emit_config_line ALERT_WEBHOOK_ALLOW_INSECURE_HTTP "${ALERT_WEBHOOK_ALLOW_INSECURE_HTTP:-false}"
    emit_config_line LOCK_FILE "${LOCK_FILE:-/var/lock/kiosk-monitor.lock}"
    emit_config_line STATE_FILE "${STATE_FILE:-/dev/shm/kiosk-monitor.state}"
    emit_config_line INSTALL_DIR "${INSTALL_DIR:-/usr/local/bin}"
    emit_config_line SERVICE_PATH "${SERVICE_PATH:-/etc/systemd/system/kiosk-monitor.service}"
    emit_config_line BASE_URL "${BASE_URL:-$DEFAULT_BASE_URL}"
    emit_config_line LOG_MAX_BYTES "${LOG_MAX_BYTES:-2097152}"
    emit_config_line LOG_ROTATE_KEEP "${LOG_ROTATE_KEEP:-1}"
  } > "$tmp"
  if [ -n "${FRIGATE_PASSWORD:-}" ] || [ -n "${MQTT_PASSWORD:-}" ]; then
    install -m 0640 "$tmp" "$target"
    if [ "${EUID:-$(id -u)}" -eq 0 ] && [ -n "${GUI_USER:-}" ] && id -gn "$GUI_USER" >/dev/null 2>&1; then
      chgrp "$(id -gn "$GUI_USER")" "$target" 2>/dev/null || true
    fi
  else
    install -m 0644 "$tmp" "$target"
  fi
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
    emit_config_line CHROME_VIA_JSMPEG "${CHROME_VIA_JSMPEG:-auto}"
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
  local jsmpeg_override=${8:-}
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
  [ -n "$jsmpeg_override" ]  && set_or_append_conf_value CHROME_VIA_JSMPEG "$jsmpeg_override" "$target"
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

  # Core packages (most are preinstalled on stock Raspberry Pi OS trixie).
  declare -A pkg_for=(
    [curl]=curl
    [python3]=python3
    [whiptail]=whiptail
    [flock]=util-linux
    [sha256sum]=coreutils
  )

  # Gate Wayland vs X11 fallback packages on the host session so stock
  # Wayland trixie installs do not pull in X11-only packages unnecessarily.
  local host_has_wayland="no" host_has_x11="no" sock
  if pgrep -x labwc >/dev/null 2>&1 || pgrep -x sway >/dev/null 2>&1 \
     || pgrep -x hyprland >/dev/null 2>&1 || pgrep -x river >/dev/null 2>&1 \
     || pgrep -x weston >/dev/null 2>&1; then
    host_has_wayland="yes"
  else
    for sock in /run/user/*/wayland-*; do
      case "$sock" in *.lock) continue ;; esac
      [ -S "$sock" ] && { host_has_wayland="yes"; break; }
    done
  fi
  if [ "$host_has_wayland" = "no" ]; then
    if [ -n "${DISPLAY:-}" ] || pgrep -x Xorg >/dev/null 2>&1; then
      host_has_x11="yes"
    else
      for sock in /tmp/.X11-unix/X*; do
        [ -S "$sock" ] && { host_has_x11="yes"; break; }
      done
    fi
  fi

  if [ "$host_has_x11" = "yes" ]; then
    pkg_for[xwd]=x11-apps
    pkg_for[xset]=x11-xserver-utils
    pkg_for[xrandr]=x11-xserver-utils
    pkg_for[wmctrl]=wmctrl
  else
    pkg_for[grim]=grim
    pkg_for[wlr-randr]=wlr-randr
    pkg_for[wlrctl]=wlrctl
  fi

  # chromium / vlc: install only if neither command is present.
  local bin has_chromium="no" has_vlc="no"
  for bin in chromium chromium-browser; do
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
  local autostart="yes" skip_apt="no" jsmpeg_override="" no_interactive="no"
  local config_existed="no"
  [ -f "$CONFIG_FILE" ] && config_existed="yes"
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --url)        shift; url_override="${1:-}";      [ -n "$url_override" ]     || { echo 'Error: --url requires a value' >&2; exit 1; } ;;
      --url2)       shift; url2_override="${1:-}";     [ -n "$url2_override" ]    || { echo 'Error: --url2 requires a value' >&2; exit 1; } ;;
      --mode)       shift; [ "$#" -gt 0 ] || { echo 'Error: --mode requires a value' >&2; exit 1; }
                    mode_override=$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')
                    case "$mode_override" in chromium|chrome) mode_override="chrome" ;; vlc) ;; *) echo "Error: unsupported --mode '$1' (expected chrome or vlc)" >&2; exit 1 ;; esac ;;
      --mode2)      shift; [ "$#" -gt 0 ] || { echo 'Error: --mode2 requires a value' >&2; exit 1; }
                    mode2_override=$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')
                    case "$mode2_override" in chromium|chrome) mode2_override="chrome" ;; vlc) ;; *) echo "Error: unsupported --mode2 '$1' (expected chrome or vlc)" >&2; exit 1 ;; esac ;;
      --output)     shift; output_override="${1:-}";   [ -n "$output_override" ]  || { echo 'Error: --output requires a value' >&2; exit 1; } ;;
      --output2)    shift; output2_override="${1:-}";  [ -n "$output2_override" ] || { echo 'Error: --output2 requires a value' >&2; exit 1; } ;;
      --browser)    shift; [ "$#" -gt 0 ] || { echo 'Error: --browser requires a value' >&2; exit 1; }
                    mode_override=$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')
                    case "$mode_override" in chromium|chrome) mode_override="chrome" ;; vlc) ;; *) echo "Error: unsupported --browser '$1' (expected chrome or vlc)" >&2; exit 1 ;; esac ;;
      --gui-user|--user) shift; gui_override="${1:-}"; [ -n "$gui_override" ]     || { echo 'Error: --gui-user requires a value' >&2; exit 1; } ;;
      --no-start)   autostart="no" ;;
      --no-interactive) no_interactive="yes" ;;
      --skip-apt)   skip_apt="yes" ;;
      --chrome-via-jsmpeg)      jsmpeg_override="true"  ;;
      --no-chrome-via-jsmpeg)   jsmpeg_override="false" ;;
      --auto-chrome-via-jsmpeg) jsmpeg_override="auto"  ;;
      --base-url)   shift; BASE_URL="${1:-}";          [ -n "$BASE_URL" ]         || { echo 'Error: --base-url requires a value' >&2; exit 1; } ;;
      *) printf 'Error: unknown install option %s\n' "$1" >&2; usage; exit 1 ;;
    esac
    shift
  done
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
  wayland_display=$(_wayland_find_socket "$runtime_dir" || true)
  [ -z "$wayland_display" ] && wayland_display="wayland-0"

  mkdir -p "$INSTALL_DIR" "$CONFIG_DIR"

  local src_script="${BASH_SOURCE[0]:-}"
  if [ -n "$src_script" ] && [ -f "$src_script" ]; then
    local resolved_script script_dir
    resolved_script=$(readlink -f "$src_script" 2>/dev/null || printf '%s' "$src_script")
    script_dir=$(dirname "$resolved_script")
    ensure_script_installed "$resolved_script" "$INSTALL_DIR/kiosk-monitor"
    install_bash_completion "$script_dir"
    if [ ! -f "$CONFIG_DIR/kiosk-monitor.conf.sample" ] && [ -f "$script_dir/kiosk-monitor.conf.sample" ]; then
      install -m 0644 "$script_dir/kiosk-monitor.conf.sample" "$CONFIG_DIR/kiosk-monitor.conf.sample"
    fi
  else
    # Piped install (e.g. `curl ... | sudo bash -s -- --install`): no on-disk
    # script file exists, so download the script and companion files directly.
    echo "Downloading kiosk-monitor.sh from $BASE_URL…"
    download_component kiosk-monitor.sh "$INSTALL_DIR/kiosk-monitor" 0755 || exit 1
    rm -f "$INSTALL_DIR/kiosk-monitor.sh"
    install_bash_completion /nonexistent
    if [ ! -f "$CONFIG_DIR/kiosk-monitor.conf.sample" ]; then
      download_component kiosk-monitor.conf.sample "$CONFIG_DIR/kiosk-monitor.conf.sample" 0644 || true
    fi
  fi
  ensure_config_file "$url_override" "$gui_override" "$mode_override" \
                     "$output_override" "$mode2_override" "$url2_override" "$output2_override" \
                     "$jsmpeg_override"

  local service_dependency=""
  local dep
  if dep=$(tailscaled_dependency_unit); then service_dependency="$dep"; fi
  write_service_unit "$effective_gui" "$runtime_dir" "$wayland_display" "$SERVICE_PATH" "$service_dependency"
  systemctl daemon-reload
  # On an interactive TTY with no --url/--url2 and no prior config, offer the
  # TUI (including Quick-Start Presets) before starting on the placeholder URL.
  if [ "$autostart" = "yes" ] && [ "$no_interactive" = "no" ] \
     && [ "$config_existed" = "no" ] && [ -z "$url_override" ] && [ -z "$url2_override" ] \
     && [ -t 0 ] && [ -t 1 ] && command -v whiptail >/dev/null 2>&1; then
    systemctl enable kiosk-monitor.service
    echo "kiosk-monitor installed (config: $CONFIG_FILE)."
    local ans=""
    if read -r -p "No --url specified. Open interactive setup menu (--configure) now? [Y/n] " ans; then
      case "$(printf '%s' "$ans" | tr '[:upper:]' '[:lower:]')" in
        ""|y|yes)
          configure_self
          return 0
          ;;
      esac
    fi
    systemctl start kiosk-monitor.service
    echo 'kiosk-monitor service started.'
    return 0
  fi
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
  if ! curl -fsSL --connect-timeout 10 --max-time 60 -o "$tmp" -- "${BASE_URL%/}/$source"; then
    printf 'Error: failed to download %s from %s\n' "$source" "$BASE_URL" >&2
    rm -f "$tmp"; return 1
  fi
  case "$source" in
    *.sh)
      local first_line=""
      IFS= read -r first_line < "$tmp" || true
      if [[ "$first_line" != '#!'* ]]; then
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
  if curl -fsSL --connect-timeout 10 --max-time 30 -o "$tmp" -- "${BASE_URL%/}/kiosk-monitor.sh" 2>/dev/null; then
    ver=$(grep -m1 '^SCRIPT_VERSION=' "$tmp" 2>/dev/null | sed -E 's/^SCRIPT_VERSION="?([^"]+)"?.*$/\1/' || true)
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
      --mode)       shift; [ "$#" -gt 0 ] || { echo 'Error: --mode requires a value' >&2; exit 1; }
                    mode_override=$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')
                    case "$mode_override" in chromium|chrome) mode_override="chrome" ;; vlc) ;; *) echo "Error: unsupported --mode '$1' (expected chrome or vlc)" >&2; exit 1 ;; esac ;;
      --browser)    shift; [ "$#" -gt 0 ] || { echo 'Error: --browser requires a value' >&2; exit 1; }
                    mode_override=$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')
                    case "$mode_override" in chromium|chrome) mode_override="chrome" ;; vlc) ;; *) echo "Error: unsupported --browser '$1' (expected chrome or vlc)" >&2; exit 1 ;; esac ;;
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
      if [ "$remote_ver" = "$SCRIPT_VERSION" ]; then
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
  wayland_display=$(_wayland_find_socket "$runtime_dir" || true)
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

  if [ -n "$gui_override" ] || [ -n "$mode_override" ]; then
    ensure_config_file "" "$gui_override" "$mode_override" "" "" "" ""
  fi

  _heal_managed_labwc_rc_xml "$effective_gui"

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
  if grep -qx 'kiosk-monitor.service' < <(systemctl list-unit-files --no-legend 2>/dev/null | awk '{print $1}'); then
    systemctl stop kiosk-monitor.service 2>/dev/null || true
    systemctl disable kiosk-monitor.service 2>/dev/null || true
  fi
  rm -f "$SERVICE_PATH"
  rm -f "$INSTALL_DIR/kiosk-monitor.sh" "$INSTALL_DIR/kiosk-monitor"
  rm -f /etc/bash_completion.d/kiosk-monitor
  if [ "$purge" = "yes" ]; then
    rm -f "$CONFIG_FILE" "$CONFIG_DIR/kiosk-monitor.conf.sample"
    [ -d "$CONFIG_DIR" ] && rmdir "$CONFIG_DIR" 2>/dev/null || true
  fi
  systemctl daemon-reload
  echo 'kiosk-monitor removed.'
}

reconfigure_self() {
  require_root
  reset_config_defaults
  if [ -f "$CONFIG_FILE" ]; then
    # shellcheck disable=SC1090
    . "$CONFIG_FILE"
  fi
  apply_legacy_config_aliases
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
  c=$(stty size 2>/dev/null | awk '{print $2}' || true)
  [ -z "$c" ] && c=$(tput cols 2>/dev/null || true)
  [ -z "$c" ] && c="${COLUMNS:-80}"
  [[ "$c" =~ ^[0-9]+$ ]] || c=80
  [ "$c" -lt 40 ] && c=80
  printf '%d\n' "$c"
}

_wt_term_rows() {
  local r=""
  r=$(stty size 2>/dev/null | awk '{print $1}' || true)
  [ -z "$r" ] && r=$(tput lines 2>/dev/null || true)
  [ -z "$r" ] && r="${LINES:-24}"
  [[ "$r" =~ ^[0-9]+$ ]] || r=24
  [ "$r" -lt 16 ] && r=24
  printf '%d\n' "$r"
}

_wt_fit_box_dims() {
  # Echo "H W" clamped to fit inside the current terminal with a 4-cell margin.
  local req_h=$1 req_w=$2
  local max_r max_c
  max_r=$(( $(_wt_term_rows) - 4 ))
  max_c=$(( $(_wt_term_cols) - 4 ))
  [ "$max_r" -lt 12 ] && max_r=12
  [ "$max_c" -lt 50 ] && max_c=50
  local h=$req_h w=$req_w
  [ "$h" -gt "$max_r" ] && h=$max_r
  [ "$w" -gt "$max_c" ] && w=$max_c
  printf '%d %d\n' "$h" "$w"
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

_wt_password() {
  local title=$1 prompt=$2 default=${3:-}
  local w=78
  local max_term; max_term=$(( $(_wt_term_cols) - 4 ))
  [ "$w" -gt "$max_term" ] && w=$max_term
  [ "$w" -lt 60          ] && w=60
  _wt_run whiptail --title "$title" --passwordbox "$prompt" 10 "$w" "$default"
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
TUI_URL_LIST=""; TUI_URL_ROTATE_INTERVAL=""
TUI_MODE2=""; TUI_URL2=""; TUI_OUTPUT2=""; TUI_RES2=""; TUI_ROT2=""
TUI_URL_LIST_2=""; TUI_URL_ROTATE_INTERVAL_2=""
TUI_FRIGATE_DARK=""; TUI_FRIGATE_THEME=""; TUI_FRIGATE_AUTOFILL=""
TUI_FRIGATE_HIDE_CHROME=""
TUI_FRIGATE_WIDTH=""; TUI_FRIGATE_HEIGHT=""; TUI_FRIGATE_MARGIN=""
TUI_FRIGATE_USER=""; TUI_FRIGATE_PASSWORD=""; TUI_FRIGATE_CREDS_FILE=""
TUI_IGNORE_TLS=""
TUI_CHROME_VIA_JSMPEG=""
TUI_CHROME_SCALE=""; TUI_CHROME_EXTRA_ARGS=""
TUI_GUI_USER=""
TUI_HEALTH_INTERVAL=""; TUI_SCREEN_DELAY=""; TUI_STALL_RETRIES=""
TUI_VLC_STALL_RETRIES=""; TUI_CORRUPT_DETECT=""; TUI_CORRUPT_RETRIES=""
TUI_HEALTH_RETRIES=""; TUI_HEALTH_ACCEPT_AUTH=""
TUI_MIN_UPTIME=""; TUI_SESSION_WAIT=""; TUI_WAYLAND_WAIT=""
TUI_MAX_MEM_MB=""; TUI_RESTART_SCHEDULE=""
TUI_DISPLAY_OFF_AT=""; TUI_DISPLAY_ON_AT=""; TUI_SERVICE_MEMORY_MAX=""
TUI_LOG_MAX_BYTES=""; TUI_LOG_ROTATE_KEEP=""
TUI_PROFILE_TMPFS=""; TUI_PROFILE_SYNC_BACK=""
TUI_VLC_LOOP=""; TUI_VLC_NO_AUDIO=""; TUI_VLC_NETWORK_CACHING=""
TUI_REMOTE_CONFIG_URL=""; TUI_REMOTE_CONFIG_INTERVAL=""
TUI_REMOTE_CONFIG_AUTH_FILE=""; TUI_REMOTE_CONFIG_SHA256=""
TUI_REMOTE_CONFIG_ALLOW_HTTP=""
TUI_MQTT_HOST=""; TUI_MQTT_PORT=""; TUI_MQTT_TLS=""; TUI_MQTT_TLS_INSECURE=""
TUI_MQTT_USER=""; TUI_MQTT_PASSWORD=""; TUI_MQTT_PASSWORD_FILE=""
TUI_MQTT_TOPIC_PREFIX=""; TUI_MQTT_DISCOVERY_PREFIX=""; TUI_MQTT_NODE_ID=""
TUI_MQTT_ALLOW_COMMANDS=""; TUI_MQTT_ALLOW_NAVIGATE=""; TUI_MQTT_ALLOWED_HOSTS=""
TUI_ALERT_URL=""; TUI_ALERT_FORMAT=""; TUI_ALERT_AUTH_FILE=""
TUI_ALERT_COOLDOWN=""; TUI_ALERT_ALLOW_HTTP=""
TUI_DIRTY="no"
declare -a TUI_OUTPUT_TAGS=()

_tui_load_config() {
  reset_config_defaults
  if [ -f "$CONFIG_FILE" ]; then
    # shellcheck disable=SC1090
    . "$CONFIG_FILE"
  fi
  apply_legacy_config_aliases
  TUI_MODE="${MODE:-chrome}";        TUI_URL="${URL:-}";        TUI_OUTPUT="${OUTPUT:-}"
  TUI_URL_LIST="${URL_LIST:-}";      TUI_URL_ROTATE_INTERVAL="${URL_ROTATE_INTERVAL:-0}"
  TUI_RES="${FORCE_RESOLUTION:-}";   TUI_ROT="${FORCE_ROTATION:-}"
  TUI_MODE2="${MODE2:-}";            TUI_URL2="${URL2:-}";      TUI_OUTPUT2="${OUTPUT2:-}"
  TUI_URL_LIST_2="${URL_LIST_2:-}";  TUI_URL_ROTATE_INTERVAL_2="${URL_ROTATE_INTERVAL_2:-0}"
  TUI_RES2="${FORCE_RESOLUTION_2:-}"; TUI_ROT2="${FORCE_ROTATION_2:-}"
  TUI_FRIGATE_DARK="${FRIGATE_DARK_MODE:-}"
  TUI_FRIGATE_THEME="${FRIGATE_THEME:-}"
  TUI_FRIGATE_AUTOFILL="${FRIGATE_BIRDSEYE_AUTO_FILL:-}"
  TUI_FRIGATE_HIDE_CHROME="${FRIGATE_HIDE_CHROME:-false}"
  TUI_FRIGATE_WIDTH="${FRIGATE_BIRDSEYE_WIDTH:-}"
  TUI_FRIGATE_HEIGHT="${FRIGATE_BIRDSEYE_HEIGHT:-}"
  TUI_FRIGATE_MARGIN="${FRIGATE_BIRDSEYE_MARGIN:-80}"
  TUI_FRIGATE_USER="${FRIGATE_USER:-}"
  TUI_FRIGATE_PASSWORD="${FRIGATE_PASSWORD:-}"
  TUI_FRIGATE_CREDS_FILE="${FRIGATE_CREDENTIALS_FILE:-}"
  TUI_IGNORE_TLS="${IGNORE_TLS_ERRORS:-false}"
  TUI_CHROME_VIA_JSMPEG="${CHROME_VIA_JSMPEG:-auto}"
  TUI_CHROME_SCALE="${CHROME_SCALE:-}"
  TUI_CHROME_EXTRA_ARGS="${CHROME_EXTRA_ARGS:-}"
  TUI_GUI_USER="${GUI_USER:-}"
  TUI_HEALTH_INTERVAL="${HEALTH_INTERVAL:-30}"
  TUI_SCREEN_DELAY="${SCREEN_DELAY:-120}"
  TUI_STALL_RETRIES="${STALL_RETRIES:-3}"
  TUI_VLC_STALL_RETRIES="${VLC_STALL_RETRIES:-20}"
  TUI_CORRUPT_DETECT="${CORRUPT_DETECT:-auto}"
  TUI_CORRUPT_RETRIES="${CORRUPT_RETRIES:-3}"
  TUI_HEALTH_RETRIES="${HEALTH_RETRIES:-6}"
  TUI_HEALTH_ACCEPT_AUTH="${HEALTH_ACCEPT_AUTH_REQUIRED:-true}"
  TUI_MIN_UPTIME="${MIN_UPTIME_BEFORE_START:-60}"
  TUI_SESSION_WAIT="${GUI_SESSION_WAIT_TIMEOUT:-300}"
  TUI_WAYLAND_WAIT="${WAYLAND_READY_TIMEOUT:-300}"
  TUI_MAX_MEM_MB="${INSTANCE_MAX_MEM_MB:-0}"
  TUI_RESTART_SCHEDULE="${RESTART_SCHEDULE:-}"
  TUI_DISPLAY_OFF_AT="${DISPLAY_OFF_AT:-}"
  TUI_DISPLAY_ON_AT="${DISPLAY_ON_AT:-}"
  TUI_SERVICE_MEMORY_MAX="${SERVICE_MEMORY_MAX:-}"
  TUI_LOG_MAX_BYTES="${LOG_MAX_BYTES:-2097152}"
  TUI_LOG_ROTATE_KEEP="${LOG_ROTATE_KEEP:-1}"
  TUI_PROFILE_TMPFS="${PROFILE_TMPFS:-false}"
  TUI_PROFILE_SYNC_BACK="${PROFILE_SYNC_BACK:-false}"
  TUI_VLC_LOOP="${VLC_LOOP:-true}"
  TUI_VLC_NO_AUDIO="${VLC_NO_AUDIO:-false}"
  TUI_VLC_NETWORK_CACHING="${VLC_NETWORK_CACHING:-}"
  TUI_REMOTE_CONFIG_URL="${REMOTE_CONFIG_URL:-}"
  TUI_REMOTE_CONFIG_INTERVAL="${REMOTE_CONFIG_INTERVAL:-300}"
  TUI_REMOTE_CONFIG_AUTH_FILE="${REMOTE_CONFIG_AUTH_FILE:-}"
  TUI_REMOTE_CONFIG_SHA256="${REMOTE_CONFIG_SHA256:-}"
  TUI_REMOTE_CONFIG_ALLOW_HTTP="${REMOTE_CONFIG_ALLOW_INSECURE_HTTP:-false}"
  TUI_MQTT_HOST="${MQTT_HOST:-}"
  TUI_MQTT_PORT="${MQTT_PORT:-1883}"
  TUI_MQTT_TLS="${MQTT_TLS:-false}"
  TUI_MQTT_TLS_INSECURE="${MQTT_TLS_INSECURE:-false}"
  TUI_MQTT_USER="${MQTT_USER:-}"
  TUI_MQTT_PASSWORD="${MQTT_PASSWORD:-}"
  TUI_MQTT_PASSWORD_FILE="${MQTT_PASSWORD_FILE:-}"
  TUI_MQTT_TOPIC_PREFIX="${MQTT_TOPIC_PREFIX:-kiosk-monitor}"
  TUI_MQTT_DISCOVERY_PREFIX="${MQTT_DISCOVERY_PREFIX-homeassistant}"
  TUI_MQTT_NODE_ID="${MQTT_NODE_ID:-}"
  TUI_MQTT_ALLOW_COMMANDS="${MQTT_ALLOW_COMMANDS:-true}"
  TUI_MQTT_ALLOW_NAVIGATE="${MQTT_ALLOW_NAVIGATE:-true}"
  TUI_MQTT_ALLOWED_HOSTS="${MQTT_NAVIGATE_ALLOWED_HOSTS:-}"
  TUI_ALERT_URL="${ALERT_WEBHOOK_URL:-}"
  TUI_ALERT_FORMAT="${ALERT_WEBHOOK_FORMAT:-auto}"
  TUI_ALERT_AUTH_FILE="${ALERT_WEBHOOK_AUTH_FILE:-}"
  TUI_ALERT_COOLDOWN="${ALERT_COOLDOWN:-900}"
  TUI_ALERT_ALLOW_HTTP="${ALERT_WEBHOOK_ALLOW_INSECURE_HTTP:-false}"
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
    _detect_wayland "$GUI_UID" 2>/dev/null || _detect_x11 "$GUI_UID" 2>/dev/null || true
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
  # args: id (1 or 2), vref_mode, vref_url, vref_output, vref_res, vref_rot, vref_list, vref_rotiv
  local id=$1
  # shellcheck disable=SC2034  # referenced via nameref
  local -n m=$2 u=$3 o=$4 r=$5 rot=$6 ul=$7 uiv=$8
  while true; do
    local m_disp; m_disp=$(_tui_preview_value "$m" "(not set)")
    local u_disp; u_disp=$(_tui_preview_value "$u" "(not set)")
    local ul_disp; ul_disp=$(_tui_preview_value "$ul" "(single URL)")
    local uiv_disp; uiv_disp="${uiv:-0}s (0=off)"
    local o_disp; o_disp=$(_tui_preview_value "$o" "(auto)")
    local r_disp; r_disp=$(_tui_preview_value "$r" "(compositor default)")
    local rot_disp; rot_disp=$(_tui_preview_value "$rot" "(compositor default)")
    local choice
    choice=$(_wt_menu "Instance $id" "Edit instance-$id settings. Pick a field to change, or Back to return." 19 74 9 \
      "mode"       "$m_disp" \
      "url"        "$u_disp" \
      "playlist"   "$ul_disp" \
      "rotate"     "$uiv_disp" \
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
      playlist)
        local v; v=$(_wt_input "Instance $id — URL playlist (URL_LIST)" "Pipe-delimited URLs to rotate via CDP (blank = use single URL above):" "$ul") || continue
        ul="$v"; TUI_DIRTY="yes" ;;
      rotate)
        local v; v=$(_wt_input "Instance $id — playlist interval" "Seconds between slide rotations (0 = disabled):" "${uiv:-0}") || continue
        uiv="$v"; TUI_DIRTY="yes" ;;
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
          TUI_URL_LIST_2=""; TUI_URL_ROTATE_INTERVAL_2="0"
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
        _tui_edit_instance 2 TUI_MODE2 TUI_URL2 TUI_OUTPUT2 TUI_RES2 TUI_ROT2 TUI_URL_LIST_2 TUI_URL_ROTATE_INTERVAL_2 ;;
      help)
        whiptail --title "Instance 2" --scrolltext --msgbox \
"Dual-display is tested end-to-end on both Wayland (labwc) and X11
(Chromium on one HDMI and VLC RTSP on the other, both
kiosk-fullscreen, both supervised independently).

On Wayland fullscreen windows are placed on the requested output by
moving the pointer there before each launch (wlrctl + labwc placement
policy cursor). Labwc window rules are still written for decoration /
window-switcher behavior and as a backup for non-fullscreen windows.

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
    local size_disp auth_disp
    if [ -n "$TUI_FRIGATE_WIDTH" ] || [ -n "$TUI_FRIGATE_HEIGHT" ]; then
      size_disp="$(_tui_preview_value "$TUI_FRIGATE_WIDTH" auto)x$(_tui_preview_value "$TUI_FRIGATE_HEIGHT" auto) (fixed)"
    else
      size_disp="auto (viewport minus ${TUI_FRIGATE_MARGIN}px margin)"
    fi
    if [ -n "$TUI_FRIGATE_CREDS_FILE" ]; then
      auth_disp="file: $TUI_FRIGATE_CREDS_FILE"
    elif [ -n "$TUI_FRIGATE_USER" ]; then
      auth_disp="user=$TUI_FRIGATE_USER (password $([ -n "$TUI_FRIGATE_PASSWORD" ] && echo set || echo unset))"
    else
      auth_disp="(none — unauthenticated port 5000)"
    fi
    local choice
    choice=$(_wt_menu "Frigate helper" \
"Tweaks applied by the injected Chrome extension when the URL points at Frigate." 22 76 10 \
      "dark"       "Dark mode: $(_tui_preview_value "$TUI_FRIGATE_DARK" smart-default)" \
      "theme"      "Colour theme: $(_tui_preview_value "$TUI_FRIGATE_THEME" smart-default)" \
      "autofill"   "Birdseye auto-fill: $(_tui_preview_value "$TUI_FRIGATE_AUTOFILL" smart-default)" \
      "hidechrome" "Hide Frigate UI chrome (frameless): $TUI_FRIGATE_HIDE_CHROME" \
      "jsmpeg"     "Chrome → JSMpeg (bypass MSE): $(_tui_preview_value "$TUI_CHROME_VIA_JSMPEG" auto)" \
      "auth"       "Frigate auth (:8971): $auth_disp" \
      "tls"        "Ignore self-signed TLS errors: $TUI_IGNORE_TLS" \
      "size"       "Birdseye grid size: $size_disp" \
      "margin"     "Auto-size margin: ${TUI_FRIGATE_MARGIN}px" \
      "back"       "Return to the main menu") || return 0
    case "$choice" in
      dark)
        local v; v=$(_wt_menu "Dark mode" "Force Frigate's theme." 13 60 5 \
          ""       "Smart default (based on URL)" \
          "None"   "Explicitly leave unchanged" \
          "Light"  "Force light theme" \
          "Dark"   "Force dark theme" \
          "System" "Follow browser/OS preference") || continue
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
      hidechrome)
        TUI_FRIGATE_HIDE_CHROME=$(_tui_bool_toggle "$TUI_FRIGATE_HIDE_CHROME")
        TUI_DIRTY="yes" ;;
      jsmpeg)
        local v
        v=$(_wt_menu "Chrome → JSMpeg" \
"Inject the kiosk-monitor extension's MAIN-world shim that makes Frigate's React WebUI pick JSMpeg instead of MSE — bypasses the Chromium chunk-demuxer freeze on Birdseye (issue #1). Leaves Frigate's birdseye.restream config untouched, so VLC/HomeKit RTSP keeps working." 16 72 4 \
          "auto"  "Auto: probe Frigate; enable if birdseye.restream=true (default)" \
          "true"  "Force on:  always inject the shim" \
          "false" "Force off: never inject the shim") || continue
        TUI_CHROME_VIA_JSMPEG="$v"; TUI_DIRTY="yes" ;;
      auth)
        local u p cf
        u=$(_wt_input "Frigate username" "Username for Frigate port 8971 auto-login & probes (blank = none):" "$TUI_FRIGATE_USER") || continue
        p=$(_wt_password "Frigate password" "Password for Frigate auth (leave blank to clear or use credentials file):" "$TUI_FRIGATE_PASSWORD") || continue
        cf=$(_wt_input "Frigate credentials file (optional)" "Path to 0600 file containing FRIGATE_USER= and FRIGATE_PASSWORD= (keeps secrets out of kiosk-monitor.conf):" "$TUI_FRIGATE_CREDS_FILE") || continue
        TUI_FRIGATE_USER="$u"; TUI_FRIGATE_PASSWORD="$p"; TUI_FRIGATE_CREDS_FILE="$cf"; TUI_DIRTY="yes" ;;
      tls)
        TUI_IGNORE_TLS=$(_tui_bool_toggle "$TUI_IGNORE_TLS")
        TUI_DIRTY="yes" ;;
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
    local choice v blank_disp
    if [ -n "$TUI_DISPLAY_OFF_AT" ] && [ -n "$TUI_DISPLAY_ON_AT" ]; then
      blank_disp="${TUI_DISPLAY_OFF_AT} -> ${TUI_DISPLAY_ON_AT}"
    else
      blank_disp="disabled"
    fi
    choice=$(_wt_menu "Timing, limits & schedules" "Watchdog cadence, memory guard, schedules, and desktop user." 22 78 13 \
      "guiuser"     "Desktop user (GUI_USER): $(_tui_preview_value "$TUI_GUI_USER" auto-detect)" \
      "health"      "Health-check interval: ${TUI_HEALTH_INTERVAL}s" \
      "acceptauth"  "Accept HTTP 401/403 as reachable: ${TUI_HEALTH_ACCEPT_AUTH}" \
      "screen"      "Screen-freeze check delay: ${TUI_SCREEN_DELAY}s" \
      "stall"       "Screen-stall retries (chrome, 0=off): ${TUI_STALL_RETRIES}" \
      "vlcstall"    "Screen-stall retries (vlc, 0=off):    ${TUI_VLC_STALL_RETRIES}" \
      "corrupt"     "Corrupt-video detect (auto/true/false): ${TUI_CORRUPT_DETECT:-auto}" \
      "corruptret"  "Corrupt-video retries (0=off):          ${TUI_CORRUPT_RETRIES:-3}" \
      "fail"        "HTTP health-fail retries: ${TUI_HEALTH_RETRIES}" \
      "maxmem"      "Per-instance memory cap (MiB, 0=off): ${TUI_MAX_MEM_MB}" \
      "recycle"     "Daily recycle time (HH:MM, blank=off): $(_tui_preview_value "$TUI_RESTART_SCHEDULE" off)" \
      "blank"       "Display power schedule: ${blank_disp}" \
      "svcmem"      "Systemd MemoryMax (e.g. 2G, blank=off): $(_tui_preview_value "$TUI_SERVICE_MEMORY_MAX" off)" \
      "uptime"      "Minimum system uptime before start: ${TUI_MIN_UPTIME}s" \
      "session"     "GUI session wait timeout: ${TUI_SESSION_WAIT}s" \
      "wayland"     "Wayland/labwc ready timeout: ${TUI_WAYLAND_WAIT}s" \
      "back"        "Return to the main menu") || return 0
    case "$choice" in
      guiuser)    v=$(_wt_input "Desktop user (GUI_USER)" "Username running the desktop session (blank = auto-detect):" "$TUI_GUI_USER") || continue; TUI_GUI_USER="$v"; TUI_DIRTY="yes" ;;
      health)     v=$(_wt_input "Health interval (seconds)" "Seconds between watchdog ticks:" "$TUI_HEALTH_INTERVAL") || continue; TUI_HEALTH_INTERVAL="$v"; TUI_DIRTY="yes" ;;
      acceptauth) TUI_HEALTH_ACCEPT_AUTH=$(_tui_bool_toggle "$TUI_HEALTH_ACCEPT_AUTH"); TUI_DIRTY="yes" ;;
      screen)     v=$(_wt_input "Screen delay (seconds)" "Grace period before freeze detection kicks in:" "$TUI_SCREEN_DELAY") || continue; TUI_SCREEN_DELAY="$v"; TUI_DIRTY="yes" ;;
      stall)      v=$(_wt_input "Chrome stall retries" "Identical-frame hashes before restarting chrome (0 = disable for static signage):" "$TUI_STALL_RETRIES") || continue; TUI_STALL_RETRIES="$v"; TUI_DIRTY="yes" ;;
      vlcstall)   v=$(_wt_input "VLC stall retries" "Identical-frame hashes before restarting VLC (0 = disable):" "$TUI_VLC_STALL_RETRIES") || continue; TUI_VLC_STALL_RETRIES="$v"; TUI_DIRTY="yes" ;;
      corrupt)
        case "${TUI_CORRUPT_DETECT:-auto}" in
          auto)  TUI_CORRUPT_DETECT="true" ;;
          true)  TUI_CORRUPT_DETECT="false" ;;
          *)     TUI_CORRUPT_DETECT="auto" ;;
        esac
        TUI_DIRTY="yes" ;;
      corruptret) v=$(_wt_input "Corrupt-video retries" "Consecutive corrupt-color frames before recovery (0 = disable):" "${TUI_CORRUPT_RETRIES:-3}") || continue; TUI_CORRUPT_RETRIES="$v"; TUI_DIRTY="yes" ;;
      fail)     v=$(_wt_input "Health retries" "Failed HTTP probes before restarting:" "$TUI_HEALTH_RETRIES") || continue; TUI_HEALTH_RETRIES="$v"; TUI_DIRTY="yes" ;;
      maxmem)   v=$(_wt_input "Per-instance memory cap (MiB)" "Restart an instance if its process tree RSS exceeds this many MiB (0 = disabled):" "$TUI_MAX_MEM_MB") || continue; TUI_MAX_MEM_MB="$v"; TUI_DIRTY="yes" ;;
      recycle)  v=$(_wt_input "Scheduled daily recycle" "24-hour local time HH:MM to recycle instances cleanly once per day (blank = disabled):" "$TUI_RESTART_SCHEDULE") || continue; TUI_RESTART_SCHEDULE="$v"; TUI_DIRTY="yes" ;;
      blank)
        local boff bon
        boff=$(_wt_input "Display power OFF time" "24-hour local time HH:MM to blank display(s) (blank = disabled):" "$TUI_DISPLAY_OFF_AT") || continue
        bon=$(_wt_input "Display power ON time" "24-hour local time HH:MM to wake display(s) (blank = disabled):" "$TUI_DISPLAY_ON_AT") || continue
        TUI_DISPLAY_OFF_AT="$boff"; TUI_DISPLAY_ON_AT="$bon"; TUI_DIRTY="yes" ;;
      svcmem)   v=$(_wt_input "Systemd MemoryMax" "Optional systemd MemoryMax limit (e.g. 2G; re-install service unit to apply):" "$TUI_SERVICE_MEMORY_MAX") || continue; TUI_SERVICE_MEMORY_MAX="$v"; TUI_DIRTY="yes" ;;
      uptime)   v=$(_wt_input "Min uptime (seconds)" "Wait until system uptime >= N seconds:" "$TUI_MIN_UPTIME") || continue; TUI_MIN_UPTIME="$v"; TUI_DIRTY="yes" ;;
      session)  v=$(_wt_input "Session wait timeout" "Seconds to wait for a loginctl session:" "$TUI_SESSION_WAIT") || continue; TUI_SESSION_WAIT="$v"; TUI_DIRTY="yes" ;;
      wayland)  v=$(_wt_input "Wayland wait timeout" "Seconds to wait for labwc + wayland socket:" "$TUI_WAYLAND_WAIT") || continue; TUI_WAYLAND_WAIT="$v"; TUI_DIRTY="yes" ;;
      back) return 0 ;;
    esac
  done
}

_tui_edit_profile_logs() {
  while true; do
    local choice v
    choice=$(_wt_menu "Profile, Chromium & VLC" "Log rotation, Chromium options, profile, and VLC options." 19 74 10 \
      "logmax"    "Log max bytes: $TUI_LOG_MAX_BYTES" \
      "logkeep"   "Rotate keep (.1 file): $TUI_LOG_ROTATE_KEEP" \
      "tmpfs"     "Profile in tmpfs: $TUI_PROFILE_TMPFS" \
      "syncback"  "Profile sync back on exit: $TUI_PROFILE_SYNC_BACK" \
      "cscale"    "Chromium scale factor: $(_tui_preview_value "$TUI_CHROME_SCALE" default)" \
      "cextra"    "Chromium extra args: $(_tui_preview_value "$TUI_CHROME_EXTRA_ARGS" none)" \
      "vlcloop"   "VLC --loop: $TUI_VLC_LOOP" \
      "vlcmute"   "VLC --no-audio: $TUI_VLC_NO_AUDIO" \
      "vlccache"  "VLC network-caching (ms): $(_tui_preview_value "$TUI_VLC_NETWORK_CACHING" default)" \
      "back"      "Return to the main menu") || return 0
    case "$choice" in
      logmax)   v=$(_wt_input "Log max bytes" "Truncate /dev/shm/kiosk.log once it exceeds N bytes:" "$TUI_LOG_MAX_BYTES") || continue; TUI_LOG_MAX_BYTES="$v"; TUI_DIRTY="yes" ;;
      logkeep)  v=$(_wt_input "Log rotate keep" "Keep N previous copies (.1):" "$TUI_LOG_ROTATE_KEEP") || continue; TUI_LOG_ROTATE_KEEP="$v"; TUI_DIRTY="yes" ;;
      tmpfs)    TUI_PROFILE_TMPFS=$(_tui_bool_toggle "$TUI_PROFILE_TMPFS"); TUI_DIRTY="yes" ;;
      syncback) TUI_PROFILE_SYNC_BACK=$(_tui_bool_toggle "$TUI_PROFILE_SYNC_BACK"); TUI_DIRTY="yes" ;;
      cscale)   v=$(_wt_input "Chromium scale factor" "Positive number for --force-device-scale-factor (e.g. 1.25 for 4K TV; blank = default):" "$TUI_CHROME_SCALE") || continue; TUI_CHROME_SCALE="$v"; TUI_DIRTY="yes" ;;
      cextra)   v=$(_wt_input "Chromium extra args" "Additional flags appended last to Chromium (blank = none):" "$TUI_CHROME_EXTRA_ARGS") || continue; TUI_CHROME_EXTRA_ARGS="$v"; TUI_DIRTY="yes" ;;
      vlcloop)  TUI_VLC_LOOP=$(_tui_bool_toggle "$TUI_VLC_LOOP"); TUI_DIRTY="yes" ;;
      vlcmute)  TUI_VLC_NO_AUDIO=$(_tui_bool_toggle "$TUI_VLC_NO_AUDIO"); TUI_DIRTY="yes" ;;
      vlccache) v=$(_wt_input "VLC network caching" "Milliseconds (blank = VLC default; raise for flaky RTSP):" "$TUI_VLC_NETWORK_CACHING") || continue; TUI_VLC_NETWORK_CACHING="$v"; TUI_DIRTY="yes" ;;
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
  set_or_append_conf_value URL_LIST                    "$TUI_URL_LIST"             "$cf"
  set_or_append_conf_value URL_ROTATE_INTERVAL         "$TUI_URL_ROTATE_INTERVAL"  "$cf"
  set_or_append_conf_value OUTPUT                      "$TUI_OUTPUT"               "$cf"
  set_or_append_conf_value FORCE_RESOLUTION            "$TUI_RES"                  "$cf"
  set_or_append_conf_value FORCE_ROTATION              "$TUI_ROT"                  "$cf"
  set_or_append_conf_value MODE2                       "$TUI_MODE2"                "$cf"
  set_or_append_conf_value URL2                        "$TUI_URL2"                 "$cf"
  set_or_append_conf_value URL_LIST_2                  "$TUI_URL_LIST_2"           "$cf"
  set_or_append_conf_value URL_ROTATE_INTERVAL_2       "$TUI_URL_ROTATE_INTERVAL_2" "$cf"
  set_or_append_conf_value OUTPUT2                     "$TUI_OUTPUT2"              "$cf"
  set_or_append_conf_value FORCE_RESOLUTION_2          "$TUI_RES2"                 "$cf"
  set_or_append_conf_value FORCE_ROTATION_2            "$TUI_ROT2"                 "$cf"
  set_or_append_conf_value FRIGATE_DARK_MODE           "$TUI_FRIGATE_DARK"         "$cf"
  set_or_append_conf_value FRIGATE_THEME               "$TUI_FRIGATE_THEME"        "$cf"
  set_or_append_conf_value FRIGATE_BIRDSEYE_AUTO_FILL  "$TUI_FRIGATE_AUTOFILL"     "$cf"
  set_or_append_conf_value FRIGATE_HIDE_CHROME         "$TUI_FRIGATE_HIDE_CHROME"  "$cf"
  set_or_append_conf_value FRIGATE_BIRDSEYE_WIDTH      "$TUI_FRIGATE_WIDTH"        "$cf"
  set_or_append_conf_value FRIGATE_BIRDSEYE_HEIGHT     "$TUI_FRIGATE_HEIGHT"       "$cf"
  set_or_append_conf_value FRIGATE_BIRDSEYE_MARGIN     "$TUI_FRIGATE_MARGIN"       "$cf"
  set_or_append_conf_value FRIGATE_USER                "$TUI_FRIGATE_USER"         "$cf"
  set_or_append_conf_value FRIGATE_PASSWORD            "$TUI_FRIGATE_PASSWORD"     "$cf"
  set_or_append_conf_value FRIGATE_CREDENTIALS_FILE    "$TUI_FRIGATE_CREDS_FILE"   "$cf"
  set_or_append_conf_value IGNORE_TLS_ERRORS           "$TUI_IGNORE_TLS"           "$cf"
  set_or_append_conf_value CHROME_VIA_JSMPEG           "$TUI_CHROME_VIA_JSMPEG"    "$cf"
  set_or_append_conf_value CHROME_SCALE                "$TUI_CHROME_SCALE"         "$cf"
  set_or_append_conf_value CHROME_EXTRA_ARGS           "$TUI_CHROME_EXTRA_ARGS"    "$cf"
  set_or_append_conf_value GUI_USER                    "$TUI_GUI_USER"             "$cf"
  set_or_append_conf_value HEALTH_INTERVAL             "$TUI_HEALTH_INTERVAL"      "$cf"
  set_or_append_conf_value SCREEN_DELAY                "$TUI_SCREEN_DELAY"         "$cf"
  set_or_append_conf_value STALL_RETRIES               "$TUI_STALL_RETRIES"        "$cf"
  set_or_append_conf_value VLC_STALL_RETRIES           "$TUI_VLC_STALL_RETRIES"    "$cf"
  set_or_append_conf_value CORRUPT_DETECT              "${TUI_CORRUPT_DETECT:-auto}" "$cf"
  set_or_append_conf_value CORRUPT_RETRIES             "${TUI_CORRUPT_RETRIES:-3}" "$cf"
  set_or_append_conf_value HEALTH_RETRIES              "$TUI_HEALTH_RETRIES"       "$cf"
  set_or_append_conf_value HEALTH_ACCEPT_AUTH_REQUIRED "$TUI_HEALTH_ACCEPT_AUTH"   "$cf"
  set_or_append_conf_value INSTANCE_MAX_MEM_MB         "$TUI_MAX_MEM_MB"           "$cf"
  set_or_append_conf_value RESTART_SCHEDULE            "$TUI_RESTART_SCHEDULE"     "$cf"
  set_or_append_conf_value DISPLAY_OFF_AT              "$TUI_DISPLAY_OFF_AT"       "$cf"
  set_or_append_conf_value DISPLAY_ON_AT               "$TUI_DISPLAY_ON_AT"        "$cf"
  set_or_append_conf_value SERVICE_MEMORY_MAX          "$TUI_SERVICE_MEMORY_MAX"   "$cf"
  set_or_append_conf_value REMOTE_CONFIG_URL           "$TUI_REMOTE_CONFIG_URL"    "$cf"
  set_or_append_conf_value REMOTE_CONFIG_INTERVAL      "$TUI_REMOTE_CONFIG_INTERVAL" "$cf"
  set_or_append_conf_value REMOTE_CONFIG_AUTH_FILE     "$TUI_REMOTE_CONFIG_AUTH_FILE" "$cf"
  set_or_append_conf_value REMOTE_CONFIG_SHA256        "$TUI_REMOTE_CONFIG_SHA256" "$cf"
  set_or_append_conf_value REMOTE_CONFIG_ALLOW_INSECURE_HTTP "$TUI_REMOTE_CONFIG_ALLOW_HTTP" "$cf"
  set_or_append_conf_value MQTT_HOST                   "$TUI_MQTT_HOST"            "$cf"
  set_or_append_conf_value MQTT_PORT                   "$TUI_MQTT_PORT"            "$cf"
  set_or_append_conf_value MQTT_TLS                    "$TUI_MQTT_TLS"             "$cf"
  set_or_append_conf_value MQTT_TLS_INSECURE           "$TUI_MQTT_TLS_INSECURE"    "$cf"
  set_or_append_conf_value MQTT_USER                   "$TUI_MQTT_USER"            "$cf"
  set_or_append_conf_value MQTT_PASSWORD               "$TUI_MQTT_PASSWORD"        "$cf"
  set_or_append_conf_value MQTT_PASSWORD_FILE          "$TUI_MQTT_PASSWORD_FILE"   "$cf"
  set_or_append_conf_value MQTT_TOPIC_PREFIX           "$TUI_MQTT_TOPIC_PREFIX"    "$cf"
  set_or_append_conf_value MQTT_DISCOVERY_PREFIX       "$TUI_MQTT_DISCOVERY_PREFIX" "$cf"
  set_or_append_conf_value MQTT_NODE_ID                "$TUI_MQTT_NODE_ID"         "$cf"
  set_or_append_conf_value MQTT_ALLOW_COMMANDS         "$TUI_MQTT_ALLOW_COMMANDS"  "$cf"
  set_or_append_conf_value MQTT_ALLOW_NAVIGATE         "$TUI_MQTT_ALLOW_NAVIGATE"  "$cf"
  set_or_append_conf_value MQTT_NAVIGATE_ALLOWED_HOSTS "$TUI_MQTT_ALLOWED_HOSTS"   "$cf"
  set_or_append_conf_value ALERT_WEBHOOK_URL           "$TUI_ALERT_URL"            "$cf"
  set_or_append_conf_value ALERT_WEBHOOK_FORMAT        "$TUI_ALERT_FORMAT"         "$cf"
  set_or_append_conf_value ALERT_WEBHOOK_AUTH_FILE     "$TUI_ALERT_AUTH_FILE"      "$cf"
  set_or_append_conf_value ALERT_COOLDOWN              "$TUI_ALERT_COOLDOWN"       "$cf"
  set_or_append_conf_value ALERT_WEBHOOK_ALLOW_INSECURE_HTTP "$TUI_ALERT_ALLOW_HTTP" "$cf"
  set_or_append_conf_value MIN_UPTIME_BEFORE_START     "$TUI_MIN_UPTIME"           "$cf"
  set_or_append_conf_value GUI_SESSION_WAIT_TIMEOUT    "$TUI_SESSION_WAIT"         "$cf"
  set_or_append_conf_value WAYLAND_READY_TIMEOUT       "$TUI_WAYLAND_WAIT"         "$cf"
  set_or_append_conf_value LOG_MAX_BYTES               "$TUI_LOG_MAX_BYTES"        "$cf"
  set_or_append_conf_value LOG_ROTATE_KEEP             "$TUI_LOG_ROTATE_KEEP"      "$cf"
  set_or_append_conf_value PROFILE_TMPFS               "$TUI_PROFILE_TMPFS"        "$cf"
  set_or_append_conf_value PROFILE_SYNC_BACK           "$TUI_PROFILE_SYNC_BACK"    "$cf"
  set_or_append_conf_value VLC_LOOP                    "$TUI_VLC_LOOP"             "$cf"
  set_or_append_conf_value VLC_NO_AUDIO                "$TUI_VLC_NO_AUDIO"         "$cf"
  set_or_append_conf_value VLC_NETWORK_CACHING         "$TUI_VLC_NETWORK_CACHING"  "$cf"
  if [ -n "$TUI_FRIGATE_PASSWORD" ] || [ -n "$TUI_MQTT_PASSWORD" ]; then
    chmod 0640 "$cf" 2>/dev/null || true
    local grp_user="${TUI_GUI_USER:-${GUI_USER:-}}"
    if [ "${EUID:-$(id -u)}" -eq 0 ] && [ -n "$grp_user" ] && id -gn "$grp_user" >/dev/null 2>&1; then
      chgrp "$(id -gn "$grp_user")" "$cf" 2>/dev/null || true
    fi
  fi
  TUI_DIRTY="no"
}

_tui_service_installed() {
  command -v systemctl >/dev/null 2>&1 || return 1
  [ -f "$SERVICE_PATH" ] || return 1
  grep -qx 'kiosk-monitor.service' < <(systemctl list-unit-files --no-legend 2>/dev/null | awk '{print $1}')
}

_tui_systemctl() {
  # Run systemctl without polluting the whiptail screen or aborting under set -e;
  # display an error dialog if systemctl returns non-zero.
  local action_title=$1; shift
  local out rc=0
  out=$(systemctl "$@" 2>&1) || rc=$?
  if [ "$rc" -ne 0 ]; then
    local bh bw
    read -r bh bw < <(_wt_fit_box_dims 16 74)
    whiptail --title "$action_title — failed (exit $rc)" --scrolltext --msgbox "${out:-systemctl $* failed}" "$bh" "$bw" || true
    return "$rc"
  fi
  return 0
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
  local runtime_dir="/run/user/$uid" wayland_display=""
  wayland_display=$(_wayland_find_socket "$runtime_dir" || true)
  [ -z "$wayland_display" ] && wayland_display="wayland-0"
  local dep=""; dep=$(tailscaled_dependency_unit 2>/dev/null || true)
  write_service_unit "$gui" "$runtime_dir" "$wayland_display" "$SERVICE_PATH" "$dep"
  _tui_systemctl "Reload systemd" daemon-reload || return 1
  return 0
}

_tui_service_menu() {
  while true; do
    local label; label=$(_tui_service_state_label)
    local choice bh bw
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
          # systemctl status exits 3 when stopped — capture without tripping set -e/pipefail.
          out=$(systemctl status kiosk-monitor.service --no-pager --lines=0 2>&1 \
            | sed -E 's#([a-zA-Z][a-zA-Z0-9+.-]*://)[^/@[:space:]]+@#\1***@#g' || true)
          out=$(printf '%s\n' "$out" | head -12)
        else
          out="kiosk-monitor.service is not installed.
Use 'install' above to create the systemd unit and enable auto-start on boot."
        fi
        read -r bh bw < <(_wt_fit_box_dims 20 78)
        whiptail --title "Service status" --scrolltext --msgbox "$out" "$bh" "$bw" || true ;;
      install)
        _wt_yesno "Install service" \
"Write /etc/systemd/system/kiosk-monitor.service, enable it on boot,
and start it now.
Proceed?" || continue
        if _tui_service_install_unit && _tui_systemctl "Install service" enable --now kiosk-monitor.service; then
          whiptail --title "Installed" --msgbox \
"Service installed, enabled at boot, and started." 10 70 || true
        fi ;;
      enable)
        _tui_service_installed || { _tui_service_install_unit || continue; }
        if _tui_systemctl "Enable service" enable kiosk-monitor.service; then
          whiptail --title "Enabled" --msgbox "Service will start automatically on boot." 10 70 || true
        fi ;;
      disable)
        _tui_service_installed || { whiptail --title "Not installed" --msgbox "Nothing to disable." 10 50 || true; continue; }
        if _tui_systemctl "Disable service" disable kiosk-monitor.service; then
          whiptail --title "Disabled" --msgbox "Service will no longer auto-start on boot." 10 70 || true
        fi ;;
      start)
        _tui_service_installed || { _tui_service_install_unit || continue; }
        if _tui_systemctl "Start service" start kiosk-monitor.service; then
          whiptail --title "Started" --msgbox "Service started." 10 50 || true
        fi ;;
      stop)
        _tui_service_installed || { whiptail --title "Not installed" --msgbox "Nothing to stop." 10 50 || true; continue; }
        if _tui_systemctl "Stop service" stop kiosk-monitor.service; then
          whiptail --title "Stopped" --msgbox "Service stopped." 10 50 || true
        fi ;;
      restart)
        _tui_service_installed || { _tui_service_install_unit || continue; }
        if _tui_systemctl "Restart service" restart kiosk-monitor.service; then
          whiptail --title "Restarted" --msgbox "Service restarted (current config applied)." 10 60 || true
        fi ;;
      logs)
        local logs
        logs=$(journalctl -u kiosk-monitor.service --no-pager -n 40 2>&1 \
          | sed -E 's#([a-zA-Z][a-zA-Z0-9+.-]*://)[^/@[:space:]]+@#\1***@#g' || echo "journalctl unavailable")
        read -r bh bw < <(_wt_fit_box_dims 24 100)
        whiptail --title "Last 40 log lines" --scrolltext --msgbox "$logs" "$bh" "$bw" || true ;;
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
      if _tui_systemctl "Install service" enable --now kiosk-monitor.service; then
        whiptail --title "Installed" --msgbox \
"Service installed, enabled at boot, and running with the new config." 10 70 || true
      fi
      return 0
    fi
    whiptail --title "Saved" --msgbox \
"Configuration saved to $CONFIG_FILE.
The service is not installed, so nothing was (re)started." 11 70 || true
    return 0
  fi
  if systemctl is-active --quiet kiosk-monitor.service; then
    if _tui_systemctl "Restart service" restart kiosk-monitor.service; then
      whiptail --title "Applied" --msgbox \
"Saved and restarted — new config is live." 10 60 || true
    fi
  else
    if _tui_systemctl "Start service" start kiosk-monitor.service; then
      whiptail --title "Applied" --msgbox \
"Saved and started — new config is live." 10 60 || true
    fi
  fi
}

_tui_save_and_exit() {
  if [ "$TUI_DIRTY" = "no" ]; then
    whiptail --title "Save" --msgbox "No pending changes to save." 10 50 || true
    return 0
  fi
  _tui_write_all
  whiptail --title "Saved" --msgbox "Configuration written to $CONFIG_FILE." 10 70 || true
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
      _tui_systemctl "Install service" enable --now kiosk-monitor.service || true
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
      _tui_systemctl "Restart service" restart kiosk-monitor.service || true
    else
      _tui_systemctl "Start service" start kiosk-monitor.service || true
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

  local -a disc_args=( "$frigate_url" )
  [ -n "$rtsp_port" ] && disc_args+=( --rtsp-port "$rtsp_port" )
  [ "${TUI_IGNORE_TLS:-false}" = "true" ] && disc_args+=( --insecure )
  [ -n "${TUI_FRIGATE_USER:-}" ] && disc_args+=( --user "$TUI_FRIGATE_USER" )
  [ -n "${TUI_FRIGATE_PASSWORD:-}" ] && disc_args+=( --password "$TUI_FRIGATE_PASSWORD" )

  local out rc
  set +e
  out=$(discover_frigate_streams "${disc_args[@]}" 2>&1)
  rc=$?
  set -e

  local box_title="Discovery result" bh bw
  [ "$rc" -ne 0 ] && box_title="Discovery failed (exit $rc)"
  read -r bh bw < <(_wt_fit_box_dims 24 100)
  whiptail --title "$box_title" --scrolltext --msgbox "$out" "$bh" "$bw" || true

  [ "$rc" -eq 0 ] || return 0

  # Pull both Frigate WebUI URLs (chrome) and RTSP URLs (vlc) out of the output.
  local -a found_urls=() found_modes=()
  local line
  while IFS= read -r line; do
    case "$line" in
      "  rtsp://"*)
        found_urls+=("${line#  }")
        found_modes+=("vlc")
        ;;
      "  http://"*|"  https://"*)
        found_urls+=("${line#  }")
        found_modes+=("chrome")
        ;;
    esac
  done <<<"$out"
  if [ "${#found_urls[@]}" -eq 0 ]; then
    return 0
  fi
  local -A seen=()
  local -a unique_urls=() unique_modes=()
  local idx
  for idx in "${!found_urls[@]}"; do
    line="${found_urls[$idx]}"
    [ -n "${seen[$line]:-}" ] && continue
    seen[$line]=1
    unique_urls+=("$line")
    unique_modes+=("${found_modes[$idx]}")
  done

  local -a radio_items=()
  local i=1 select_state
  for idx in "${!unique_urls[@]}"; do
    if [ "$i" -eq 1 ]; then select_state="on"; else select_state="off"; fi
    radio_items+=("url-$i" "[${unique_modes[$idx]}] ${unique_urls[$idx]}" "$select_state")
    i=$((i + 1))
  done

  local picked r_lh
  read -r bh bw < <(_wt_fit_box_dims 20 110)
  r_lh="${#unique_urls[@]}"
  [ "$r_lh" -gt $((bh - 8)) ] && r_lh=$((bh - 8))
  [ "$r_lh" -lt 1 ] && r_lh=1
  picked=$(_wt_run whiptail --title "Pick a view or stream" --radiolist \
    "Select a Frigate WebUI view ([chrome]) or RTSP stream ([vlc]) to assign (or Cancel):" \
    "$bh" "$bw" "$r_lh" "${radio_items[@]}") || return 0
  [ -n "$picked" ] || return 0
  local picked_idx="${picked#url-}"
  local picked_url="${unique_urls[$((picked_idx - 1))]}"
  local picked_mode="${unique_modes[$((picked_idx - 1))]}"

  local target
  target=$(_wt_menu "Apply to which instance?" \
    "Set MODE=${picked_mode} + URL on the chosen instance. Saved to kiosk-monitor.conf when you Save or Apply." \
    14 80 3 \
    "1"      "Instance 1 — current: $(_tui_preview_value "$TUI_URL" "(unset)")" \
    "2"      "Instance 2 — current: $(_tui_preview_value "$TUI_URL2" "(unset)")" \
    "cancel" "Don't apply — just close") || return 0
  case "$target" in
    1)
      TUI_MODE="$picked_mode"
      TUI_URL="$picked_url"
      TUI_DIRTY="yes"
      whiptail --title "Applied" --msgbox \
        "Instance 1 set to:\n  MODE=$picked_mode\n  URL=$picked_url\n\nUse 'Apply' or 'Save' from the main menu to write it to $CONFIG_FILE." 14 80 || true
      ;;
    2)
      TUI_MODE2="$picked_mode"
      TUI_URL2="$picked_url"
      TUI_DIRTY="yes"
      whiptail --title "Applied" --msgbox \
        "Instance 2 set to:\n  MODE2=$picked_mode\n  URL2=$picked_url\n\nUse 'Apply' or 'Save' from the main menu to write it to $CONFIG_FILE." 14 80 || true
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
  local box_title="Doctor" bh bw
  [ "$rc" -ne 0 ] && box_title="Doctor (exit $rc — issues found)"
  read -r bh bw < <(_wt_fit_box_dims 28 110)
  whiptail --title "$box_title" --scrolltext --msgbox "$out" "$bh" "$bw" || true
}

_tui_edit_remote_config() {
  while true; do
    local choice v
    choice=$(_wt_menu "Remote config sync" \
      "Pull-based allowlisted remote config overlay (HTTPS-only by default)." 17 78 7 \
      "url"      "Remote URL: $(_tui_preview_value "$TUI_REMOTE_CONFIG_URL" disabled)" \
      "interval" "Poll interval (s, 0=boot/SIGHUP, >=60): ${TUI_REMOTE_CONFIG_INTERVAL}" \
      "authfile" "Auth header file (0600): $(_tui_preview_value "$TUI_REMOTE_CONFIG_AUTH_FILE" none)" \
      "sha256"   "Pinned SHA256 (optional): $(_tui_preview_value "$TUI_REMOTE_CONFIG_SHA256" none)" \
      "http"     "Allow insecure HTTP: ${TUI_REMOTE_CONFIG_ALLOW_HTTP}" \
      "back"     "Return to the main menu") || return 0
    case "$choice" in
      url)      v=$(_wt_input "Remote config URL" "HTTPS URL to flat KEY=VALUE or JSON config (supports {hostname} token; blank = disabled):" "$TUI_REMOTE_CONFIG_URL") || continue; TUI_REMOTE_CONFIG_URL="$v"; TUI_DIRTY="yes" ;;
      interval) v=$(_wt_input "Remote poll interval" "Seconds between conditional polls (0 = boot/SIGHUP only, minimum 60):" "$TUI_REMOTE_CONFIG_INTERVAL") || continue; TUI_REMOTE_CONFIG_INTERVAL="$v"; TUI_DIRTY="yes" ;;
      authfile) v=$(_wt_input "Remote auth header file" "Path to 0600 file containing HTTP header lines (e.g. Authorization: Bearer ...):" "$TUI_REMOTE_CONFIG_AUTH_FILE") || continue; TUI_REMOTE_CONFIG_AUTH_FILE="$v"; TUI_DIRTY="yes" ;;
      sha256)   v=$(_wt_input "Remote config SHA256" "Optional 64-hex pinned SHA256 digest (blank = disabled):" "$TUI_REMOTE_CONFIG_SHA256") || continue; TUI_REMOTE_CONFIG_SHA256="$v"; TUI_DIRTY="yes" ;;
      http)     TUI_REMOTE_CONFIG_ALLOW_HTTP=$(_tui_bool_toggle "$TUI_REMOTE_CONFIG_ALLOW_HTTP"); TUI_DIRTY="yes" ;;
      back)     return 0 ;;
    esac
  done
}

_tui_edit_mqtt() {
  while true; do
    local choice v auth_disp node_disp
    if [ -n "$TUI_MQTT_PASSWORD_FILE" ]; then
      auth_disp="file: $TUI_MQTT_PASSWORD_FILE${TUI_MQTT_USER:+ (user=$TUI_MQTT_USER)}"
    elif [ -n "$TUI_MQTT_USER" ] || [ -n "$TUI_MQTT_PASSWORD" ]; then
      auth_disp="user=$(_tui_preview_value "$TUI_MQTT_USER" unset) (password $([ -n "$TUI_MQTT_PASSWORD" ] && echo set || echo unset))"
    else
      auth_disp="(anonymous)"
    fi
    node_disp=$(_tui_preview_value "$TUI_MQTT_NODE_ID" "auto ($(_mqtt_effective_node_id ""))")
    choice=$(_wt_menu "Home Assistant / MQTT" \
      "Zero-dependency MQTT 3.1.1 bridge with Home Assistant Auto-Discovery and remote control." 23 80 12 \
      "host"      "Broker host (blank=off): $(_tui_preview_value "$TUI_MQTT_HOST" disabled)" \
      "port"      "Broker port: ${TUI_MQTT_PORT:-1883}" \
      "tls"       "Use TLS: ${TUI_MQTT_TLS:-false}" \
      "insecure"  "Allow self-signed TLS cert: ${TUI_MQTT_TLS_INSECURE:-false}" \
      "auth"      "Credentials: $auth_disp" \
      "node"      "Node ID: $node_disp" \
      "prefix"    "Topic prefix: $(_tui_preview_value "$TUI_MQTT_TOPIC_PREFIX" kiosk-monitor)" \
      "discovery" "HA discovery prefix (blank=off): $(_tui_preview_value "$TUI_MQTT_DISCOVERY_PREFIX" disabled)" \
      "commands"  "Allow remote commands: ${TUI_MQTT_ALLOW_COMMANDS:-true}" \
      "navigate"  "Allow remote URL navigate: ${TUI_MQTT_ALLOW_NAVIGATE:-true}" \
      "hosts"     "Allowed navigate hosts: $(_tui_preview_value "$TUI_MQTT_ALLOWED_HOSTS" any)" \
      "back"      "Return to the main menu") || return 0
    case "$choice" in
      host)      v=$(_wt_input "MQTT broker host" "Hostname or IP of MQTT broker (blank disables MQTT bridge):" "$TUI_MQTT_HOST") || continue; TUI_MQTT_HOST="$v"; TUI_DIRTY="yes" ;;
      port)      v=$(_wt_input "MQTT broker port" "TCP port (1883 plain, 8883 TLS):" "${TUI_MQTT_PORT:-1883}") || continue; TUI_MQTT_PORT="$v"; TUI_DIRTY="yes" ;;
      tls)
        TUI_MQTT_TLS=$(_tui_bool_toggle "${TUI_MQTT_TLS:-false}")
        if [ "$TUI_MQTT_TLS" = "true" ] && { [ -z "$TUI_MQTT_PORT" ] || [ "$TUI_MQTT_PORT" = "1883" ]; }; then
          TUI_MQTT_PORT="8883"
        elif [ "$TUI_MQTT_TLS" = "false" ] && [ "$TUI_MQTT_PORT" = "8883" ]; then
          TUI_MQTT_PORT="1883"
        fi
        TUI_DIRTY="yes" ;;
      insecure)  TUI_MQTT_TLS_INSECURE=$(_tui_bool_toggle "${TUI_MQTT_TLS_INSECURE:-false}"); TUI_DIRTY="yes" ;;
      auth)
        local u p pf
        u=$(_wt_input "MQTT username" "MQTT broker username (blank = anonymous):" "$TUI_MQTT_USER") || continue
        p=$(_wt_password "MQTT password" "MQTT password (leave blank to clear or use MQTT_PASSWORD_FILE):" "$TUI_MQTT_PASSWORD") || continue
        pf=$(_wt_input "MQTT password file (optional)" "Path to 0600 file containing password or MQTT_USER=/MQTT_PASSWORD=:" "$TUI_MQTT_PASSWORD_FILE") || continue
        TUI_MQTT_USER="$u"; TUI_MQTT_PASSWORD="$p"; TUI_MQTT_PASSWORD_FILE="$pf"; TUI_DIRTY="yes" ;;
      node)      v=$(_wt_input "MQTT node ID" "Device identifier [A-Za-z0-9_-] (blank = sanitized hostname):" "$TUI_MQTT_NODE_ID") || continue; TUI_MQTT_NODE_ID="$v"; TUI_DIRTY="yes" ;;
      prefix)    v=$(_wt_input "MQTT topic prefix" "Base topic prefix (default: kiosk-monitor):" "${TUI_MQTT_TOPIC_PREFIX:-kiosk-monitor}") || continue; TUI_MQTT_TOPIC_PREFIX="$v"; TUI_DIRTY="yes" ;;
      discovery) v=$(_wt_input "HA discovery prefix" "Home Assistant MQTT discovery prefix (default: homeassistant; blank disables discovery):" "$TUI_MQTT_DISCOVERY_PREFIX") || continue; TUI_MQTT_DISCOVERY_PREFIX="$v"; TUI_DIRTY="yes" ;;
      commands)  TUI_MQTT_ALLOW_COMMANDS=$(_tui_bool_toggle "${TUI_MQTT_ALLOW_COMMANDS:-true}"); TUI_DIRTY="yes" ;;
      navigate)  TUI_MQTT_ALLOW_NAVIGATE=$(_tui_bool_toggle "${TUI_MQTT_ALLOW_NAVIGATE:-true}"); TUI_DIRTY="yes" ;;
      hosts)     v=$(_wt_input "Allowed navigate hosts" "Comma-separated host allowlist for cmd/navigate (e.g. frigate.local,192.168.1.50; blank = any https?:// host):" "$TUI_MQTT_ALLOWED_HOSTS") || continue; TUI_MQTT_ALLOWED_HOSTS="$v"; TUI_DIRTY="yes" ;;
      back)      return 0 ;;
    esac
  done
}

_tui_edit_alerts() {
  while true; do
    local choice v
    choice=$(_wt_menu "Alerts (Webhook)" \
      "Async fault alerts (backoff, OOM, output disconnect, dead RTSP, freeze) — HTTPS-only by default." 17 78 7 \
      "url"      "Webhook URL (blank=off): $(_tui_preview_value "$(_redact_url_credentials "$TUI_ALERT_URL")" disabled)" \
      "format"   "Payload format: ${TUI_ALERT_FORMAT:-auto}" \
      "authfile" "Auth header file (0600): $(_tui_preview_value "$TUI_ALERT_AUTH_FILE" none)" \
      "cooldown" "Cooldown per event (s, 0=off): ${TUI_ALERT_COOLDOWN:-900}" \
      "http"     "Allow insecure HTTP: ${TUI_ALERT_ALLOW_HTTP:-false}" \
      "back"     "Return to the main menu") || return 0
    case "$choice" in
      url)      v=$(_wt_input "Alert webhook URL" "HTTPS webhook URL (ntfy, Discord, Slack, or generic JSON; blank disables alerts):" "$TUI_ALERT_URL") || continue; TUI_ALERT_URL="$v"; TUI_DIRTY="yes" ;;
      format)
        v=$(_wt_menu "Alert payload format" "Choose webhook payload format:" 14 66 5 \
          "auto"    "Auto-detect from URL (ntfy / Discord / Slack / JSON)" \
          "json"    "Generic JSON object" \
          "ntfy"    "ntfy plain text + Title/Priority/Tags headers" \
          "discord" "Discord webhook JSON (content)" \
          "slack"   "Slack incoming webhook JSON (text)") || continue
        TUI_ALERT_FORMAT="$v"; TUI_DIRTY="yes" ;;
      authfile) v=$(_wt_input "Alert auth header file" "Path to 0600 file containing HTTP header lines (e.g. Authorization: Bearer ...):" "$TUI_ALERT_AUTH_FILE") || continue; TUI_ALERT_AUTH_FILE="$v"; TUI_DIRTY="yes" ;;
      cooldown) v=$(_wt_input "Alert cooldown" "Minimum seconds between repeated alerts for the same (instance, event) key (0 = no cooldown):" "${TUI_ALERT_COOLDOWN:-900}") || continue; TUI_ALERT_COOLDOWN="$v"; TUI_DIRTY="yes" ;;
      http)     TUI_ALERT_ALLOW_HTTP=$(_tui_bool_toggle "${TUI_ALERT_ALLOW_HTTP:-false}"); TUI_DIRTY="yes" ;;
      back)     return 0 ;;
    esac
  done
}

_tui_presets_menu() {
  local choice
  choice=$(_wt_menu "Quick-Start Presets" \
    "Select a preset to populate Instance 1 with recommended defaults (you can customize afterwards)." 22 82 11 \
    "frigate"    "1. Frigate NVR (Birdseye / Camera Group)" \
    "ha"         "2. Home Assistant Wall Dashboard" \
    "unifi"      "3. UniFi Protect (Live View or RTSP Viewport)" \
    "go2rtc"     "4. go2rtc Multi-Camera Grid / RTSP" \
    "mediamtx"   "5. MediaMTX WebRTC / RTSP" \
    "blueiris"   "6. Blue Iris UI3 (ui3.htm?group=...&maximize=1&timeout=0)" \
    "viseron"    "7. Viseron / Scrypted NVR" \
    "noc"        "8. Grafana / Uptime Kuma NOC TV" \
    "signage"    "9. Rotating Signage Playlist (URL_LIST + STALL_RETRIES=0)" \
    "fleet"      "10. Remote-Managed Fleet Kiosk (REMOTE_CONFIG_URL)" \
    "back"       "Return to the main menu") || return 0

  local base host grp sub cams url_in iv_in key_in
  case "$choice" in
    frigate)
      base=$(_wt_input "Frigate NVR preset" "Frigate base URL (e.g. http://frigate.local:5000 or https://frigate.local:8971):" "http://frigate.local:5000") || return 0
      base="${base%/}"
      sub=$(_wt_menu "Frigate view" "Choose default Frigate view:" 12 68 2 \
        "birdseye" "Dedicated Birdseye (/#birdseye)" \
        "group"    "Camera Group (/?group=<Name>)") || return 0
      if [ "$sub" = "group" ]; then
        grp=$(_wt_input "Frigate camera group" "Camera group name:" "Entrance") || return 0
        TUI_URL="${base}/?group=${grp}"
      else
        TUI_URL="${base}/#birdseye"
      fi
      TUI_MODE="chrome"; TUI_URL_LIST=""; TUI_URL_ROTATE_INTERVAL="0"
      TUI_CHROME_VIA_JSMPEG="auto"
      TUI_FRIGATE_AUTOFILL=""; TUI_FRIGATE_DARK=""; TUI_FRIGATE_THEME=""
      case "$base" in https://*:8971*) TUI_IGNORE_TLS="true" ;; esac
      TUI_HEALTH_ACCEPT_AUTH="true"
      TUI_DIRTY="yes"
      whiptail --title "Preset applied" --msgbox "Frigate NVR preset applied:\n  MODE=chrome\n  URL=$TUI_URL\n  CHROME_VIA_JSMPEG=auto" 11 74 || true
      ;;
    ha)
      url_in=$(_wt_input "Home Assistant preset" "Home Assistant dashboard URL:" "http://homeassistant.local:8123/lovelace/0?kiosk") || return 0
      local mqtt_in=""
      mqtt_in=$(_wt_input "Home Assistant MQTT (optional)" "MQTT broker host for HA Auto-Discovery & remote display/camera control (blank to skip):" "${TUI_MQTT_HOST:-homeassistant.local}") || mqtt_in=""
      TUI_MODE="chrome"; TUI_URL="$url_in"; TUI_URL_LIST=""; TUI_URL_ROTATE_INTERVAL="0"
      TUI_STALL_RETRIES="0"; TUI_HEALTH_ACCEPT_AUTH="true"
      TUI_MAX_MEM_MB="1024"; TUI_RESTART_SCHEDULE="04:00"
      local ha_mqtt_note=""
      if [ -n "$mqtt_in" ]; then
        TUI_MQTT_HOST="$mqtt_in"
        TUI_MQTT_ALLOW_COMMANDS="true"
        TUI_MQTT_ALLOW_NAVIGATE="true"
        ha_mqtt_note="\n  MQTT_HOST=$TUI_MQTT_HOST (configure credentials in Home Assistant / MQTT menu)"
      fi
      TUI_DIRTY="yes"
      whiptail --title "Preset applied" --msgbox "Home Assistant preset applied:\n  MODE=chrome\n  URL=$TUI_URL\n  STALL_RETRIES=0, INSTANCE_MAX_MEM_MB=1024, RESTART_SCHEDULE=04:00${ha_mqtt_note}" 13 78 || true
      ;;
    unifi)
      sub=$(_wt_menu "UniFi Protect preset" "Choose display mode:" 12 72 2 \
        "liveview" "Chromium Live View (https://<host>/protect/liveview)" \
        "rtsp"     "VLC RTSP Viewport (plain rtsp://<host>:7447/<token>)") || return 0
      if [ "$sub" = "liveview" ]; then
        host=$(_wt_input "UniFi Protect host" "UniFi Protect console host or URL (e.g. https://192.168.1.1):" "https://unifi.local") || return 0
        host="${host%/}"
        case "$host" in http://*|https://*) ;; *) host="https://${host}" ;; esac
        TUI_MODE="chrome"; TUI_URL="${host}/protect/liveview"; TUI_URL_LIST=""; TUI_URL_ROTATE_INTERVAL="0"
        TUI_IGNORE_TLS="true"; TUI_HEALTH_ACCEPT_AUTH="true"
        TUI_MAX_MEM_MB="1024"; TUI_RESTART_SCHEDULE="04:00"
        TUI_DIRTY="yes"
      else
        url_in=$(_wt_input "UniFi Protect RTSP URL" "Paste Protect RTSPS/RTSP URL (or leave blank to enter host + API key for discovery):" "") || return 0
        if [ -z "$url_in" ]; then
          host=$(_wt_input "UniFi Protect host" "UniFi Protect console URL (e.g. https://192.168.1.1):" "https://unifi.local") || return 0
          key_in=$(_wt_password "UniFi Protect API Key" "Integration API key (from Protect Settings -> Control Plane -> Integrations):" "") || return 0
          if [ -n "$host" ] && [ -n "$key_in" ]; then
            local disc_out=""
            set +e
            disc_out=$(discover_frigate_streams "$host" --api-key "$key_in" --insecure 2>&1)
            set -e
            local bh bw; read -r bh bw < <(_wt_fit_box_dims 22 100)
            whiptail --title "UniFi Protect discovery" --scrolltext --msgbox "$disc_out" "$bh" "$bw" || true
            url_in=$(printf '%s\n' "$disc_out" | awk '/^  rtsp:\/\//{print $1; exit}')
          fi
        fi
        [ -n "$url_in" ] || return 0
        # Normalize Protect UI copy-paste rtsps://host:7441/token?enableSrtp -> rtsp://host:7447/token
        url_in=$(printf '%s' "$url_in" | sed -E 's|^[Rr][Tt][Ss][Pp][Ss]://([^/:?#]+):7441/([^?#]+).*|rtsp://\1:7447/\2|')
        TUI_MODE="vlc"; TUI_URL="$url_in"; TUI_URL_LIST=""; TUI_URL_ROTATE_INTERVAL="0"
        TUI_VLC_LOOP="true"; TUI_VLC_STALL_RETRIES="20"
        TUI_DIRTY="yes"
      fi
      whiptail --title "Preset applied" --msgbox "UniFi Protect preset applied:\n  MODE=$TUI_MODE\n  URL=$(_redact_url_credentials "$TUI_URL")" 11 76 || true
      ;;
    go2rtc)
      base=$(_wt_input "go2rtc preset" "go2rtc web URL (e.g. http://go2rtc.local:1984):" "http://go2rtc.local:1984") || return 0
      base="${base%/}"
      cams=$(_wt_input "go2rtc streams" "Comma-separated stream names (e.g. front_door,back_yard,driveway,garage):" "front_door,back_yard") || return 0
      sub=$(_wt_menu "go2rtc mode" "Choose player mode:" 12 72 2 \
        "grid" "Chromium multi-camera WebRTC/MSE grid (stream.html)" \
        "rtsp" "VLC hardware RTSP single stream (rtsp://<host>:8554/<stream>)") || return 0
      if [ "$sub" = "grid" ]; then
        local qs="" c n=0 width="50%"
        local IFS=','
        local -a cam_arr=()
        read -r -a cam_arr <<< "$cams"
        for c in "${cam_arr[@]}"; do
          c="${c#"${c%%[![:space:]]*}"}"; c="${c%"${c##*[![:space:]]}"}"
          [ -n "$c" ] || continue
          qs+="${qs:+&}src=${c}"
          n=$((n + 1))
        done
        [ "$n" -gt 4 ] && width="33%"
        TUI_MODE="chrome"
        if [ "$n" -gt 1 ]; then
          TUI_URL="${base}/stream.html?${qs}&mode=webrtc,mse&width=${width}"
        else
          TUI_URL="${base}/stream.html?${qs}&mode=webrtc,mse"
        fi
        TUI_URL_LIST=""; TUI_URL_ROTATE_INTERVAL="0"
        TUI_HEALTH_ACCEPT_AUTH="true"
      else
        local first_cam="${cams%%,*}"
        first_cam="${first_cam#"${first_cam%%[![:space:]]*}"}"; first_cam="${first_cam%"${first_cam##*[![:space:]]}"}"
        local g_host="${base#*://}"; g_host="${g_host%%[:/?#]*}"
        TUI_MODE="vlc"; TUI_URL="rtsp://${g_host}:8554/${first_cam}"
        TUI_URL_LIST=""; TUI_URL_ROTATE_INTERVAL="0"; TUI_VLC_LOOP="true"
      fi
      TUI_DIRTY="yes"
      whiptail --title "Preset applied" --msgbox "go2rtc preset applied:\n  MODE=$TUI_MODE\n  URL=$TUI_URL" 11 78 || true
      ;;
    mediamtx)
      host=$(_wt_input "MediaMTX host" "MediaMTX hostname or IP:" "mediamtx.local") || return 0
      local mpath
      mpath=$(_wt_input "MediaMTX path" "Stream path name (e.g. cam1):" "cam1") || return 0
      sub=$(_wt_menu "MediaMTX mode" "Choose player mode:" 12 72 2 \
        "webrtc" "Chromium built-in WebRTC player (:8889)" \
        "rtsp"   "VLC hardware RTSP player (:8554)") || return 0
      if [ "$sub" = "webrtc" ]; then
        TUI_MODE="chrome"; TUI_URL="http://${host}:8889/${mpath}?controls=false&muted=true&autoplay=true"
      else
        TUI_MODE="vlc"; TUI_URL="rtsp://${host}:8554/${mpath}"; TUI_VLC_LOOP="true"
      fi
      TUI_URL_LIST=""; TUI_URL_ROTATE_INTERVAL="0"; TUI_DIRTY="yes"
      whiptail --title "Preset applied" --msgbox "MediaMTX preset applied:\n  MODE=$TUI_MODE\n  URL=$TUI_URL" 11 78 || true
      ;;
    blueiris)
      base=$(_wt_input "Blue Iris UI3 preset" "Blue Iris web server base URL (e.g. http://blueiris.local:81):" "http://blueiris.local:81") || return 0
      base="${base%/}"
      grp=$(_wt_input "Blue Iris camera group" "UI3 group name (e.g. AllCameras or Index):" "AllCameras") || return 0
      TUI_MODE="chrome"; TUI_URL="${base}/ui3.htm?group=${grp}&maximize=1&timeout=0"
      TUI_URL_LIST=""; TUI_URL_ROTATE_INTERVAL="0"
      TUI_HEALTH_ACCEPT_AUTH="true"; TUI_MAX_MEM_MB="1024"; TUI_RESTART_SCHEDULE="04:00"
      TUI_DIRTY="yes"
      whiptail --title "Preset applied" --msgbox "Blue Iris UI3 preset applied:\n  MODE=chrome\n  URL=$TUI_URL\n  HEALTH_ACCEPT_AUTH_REQUIRED=true, INSTANCE_MAX_MEM_MB=1024" 12 78 || true
      ;;
    viseron)
      sub=$(_wt_menu "Viseron / Scrypted preset" "Choose NVR platform:" 13 74 3 \
        "viseron"       "Viseron Live View (http://<host>:8888/live)" \
        "scrypted-web"  "Scrypted NVR Web UI (https://<host>:10443/)" \
        "scrypted-rtsp" "Scrypted Rebroadcast RTSP (MODE=vlc)") || return 0
      case "$sub" in
        viseron)
          base=$(_wt_input "Viseron base URL" "Viseron web URL:" "http://viseron.local:8888") || return 0
          TUI_MODE="chrome"; TUI_URL="${base%/}/live"; TUI_HEALTH_ACCEPT_AUTH="true" ;;
        scrypted-web)
          base=$(_wt_input "Scrypted base URL" "Scrypted HTTPS URL:" "https://scrypted.local:10443") || return 0
          TUI_MODE="chrome"; TUI_URL="${base%/}/"; TUI_IGNORE_TLS="true"; TUI_HEALTH_ACCEPT_AUTH="true" ;;
        scrypted-rtsp)
          url_in=$(_wt_input "Scrypted Rebroadcast RTSP" "RTSP stream URL from Scrypted Rebroadcast plugin:" "rtsp://scrypted.local:8554/front_door") || return 0
          TUI_MODE="vlc"; TUI_URL="$url_in"; TUI_VLC_LOOP="true" ;;
      esac
      TUI_URL_LIST=""; TUI_URL_ROTATE_INTERVAL="0"; TUI_DIRTY="yes"
      whiptail --title "Preset applied" --msgbox "Preset applied:\n  MODE=$TUI_MODE\n  URL=$(_redact_url_credentials "$TUI_URL")" 11 76 || true
      ;;
    noc)
      url_in=$(_wt_input "Grafana / Uptime Kuma preset" "Dashboard or status page URL (add ?kiosk for Grafana):" "https://grafana.local/d/noc?kiosk") || return 0
      TUI_MODE="chrome"; TUI_URL="$url_in"; TUI_URL_LIST=""; TUI_URL_ROTATE_INTERVAL="0"
      TUI_STALL_RETRIES="0"; TUI_HEALTH_ACCEPT_AUTH="true"
      TUI_MAX_MEM_MB="1024"; TUI_RESTART_SCHEDULE="04:00"
      TUI_DIRTY="yes"
      whiptail --title "Preset applied" --msgbox "NOC TV preset applied:\n  MODE=chrome\n  URL=$TUI_URL\n  STALL_RETRIES=0, HEALTH_ACCEPT_AUTH_REQUIRED=true, INSTANCE_MAX_MEM_MB=1024" 12 78 || true
      ;;
    signage)
      url_in=$(_wt_input "Rotating Signage Playlist" "Pipe-delimited URLs (URL_LIST):" "https://board.local/slide1|https://board.local/slide2") || return 0
      iv_in=$(_wt_input "Rotation interval" "Seconds per slide (URL_ROTATE_INTERVAL):" "30") || return 0
      TUI_MODE="chrome"
      TUI_URL_LIST="$url_in"
      TUI_URL="${url_in%%|*}"
      TUI_URL_ROTATE_INTERVAL="${iv_in:-30}"
      TUI_STALL_RETRIES="0"
      TUI_HEALTH_ACCEPT_AUTH="true"
      TUI_DIRTY="yes"
      whiptail --title "Preset applied" --msgbox "Rotating Signage preset applied:\n  MODE=chrome\n  URL_LIST=$TUI_URL_LIST\n  URL_ROTATE_INTERVAL=${TUI_URL_ROTATE_INTERVAL}s\n  STALL_RETRIES=0" 12 78 || true
      ;;
    fleet)
      url_in=$(_wt_input "Remote-Managed Fleet Kiosk" "HTTPS URL for remote config (supports {hostname} token):" "https://config.example.com/kiosks/{hostname}.conf") || return 0
      iv_in=$(_wt_input "Sync interval" "Poll interval in seconds (0 = boot/SIGHUP only, >=60):" "300") || return 0
      key_in=$(_wt_input "Auth header file (optional)" "Path to 0600 file with Authorization header (blank = public):" "") || return 0
      TUI_REMOTE_CONFIG_URL="$url_in"
      TUI_REMOTE_CONFIG_INTERVAL="${iv_in:-300}"
      TUI_REMOTE_CONFIG_AUTH_FILE="$key_in"
      TUI_REMOTE_CONFIG_ALLOW_HTTP="false"
      TUI_DIRTY="yes"
      whiptail --title "Preset applied" --msgbox "Fleet remote-config preset applied:\n  REMOTE_CONFIG_URL=$TUI_REMOTE_CONFIG_URL\n  REMOTE_CONFIG_INTERVAL=${TUI_REMOTE_CONFIG_INTERVAL}s" 11 78 || true
      ;;
    back) return 0 ;;
  esac
}

_tui_main_menu() {
  local inst1_label inst2_label frig_label adv_label svc_label rem_label mqtt_label alert_label
  while true; do
    inst1_label="$TUI_MODE @ $(_tui_preview_value "$TUI_OUTPUT" auto) → $(_tui_preview_value "$(_redact_url_credentials "$TUI_URL")" not-set)"
    if [ -n "$TUI_URL_LIST" ] && [ "${TUI_URL_ROTATE_INTERVAL:-0}" -gt 0 ] 2>/dev/null; then
      inst1_label+=" [playlist ${TUI_URL_ROTATE_INTERVAL}s]"
    fi
    if [ -n "$TUI_MODE2" ]; then
      inst2_label="$TUI_MODE2 @ $(_tui_preview_value "$TUI_OUTPUT2" auto) → $(_tui_preview_value "$(_redact_url_credentials "$TUI_URL2")" not-set)"
    else
      inst2_label="disabled"
    fi
    frig_label="dark=$(_tui_preview_value "$TUI_FRIGATE_DARK" auto), theme=$(_tui_preview_value "$TUI_FRIGATE_THEME" auto), autofill=$TUI_FRIGATE_AUTOFILL, jsmpeg=$TUI_CHROME_VIA_JSMPEG"
    adv_label="interval=${TUI_HEALTH_INTERVAL}s, stall=${TUI_STALL_RETRIES}/${TUI_VLC_STALL_RETRIES}"
    rem_label=$(_tui_preview_value "$(_redact_url_credentials "$TUI_REMOTE_CONFIG_URL")" disabled)
    if [ -n "$TUI_MQTT_HOST" ]; then
      mqtt_label="${TUI_MQTT_HOST}:${TUI_MQTT_PORT:-1883}"
      [ "${TUI_MQTT_TLS:-false}" = "true" ] && mqtt_label+=" TLS"
    else
      mqtt_label="disabled"
    fi
    if [ -n "$TUI_ALERT_URL" ]; then
      alert_label="${TUI_ALERT_FORMAT:-auto} → $(_redact_url_credentials "$TUI_ALERT_URL")"
    else
      alert_label="disabled"
    fi
    svc_label=$(_tui_service_state_label)

    local dirty_marker=""
    [ "$TUI_DIRTY" = "yes" ] && dirty_marker=" *"
    local choice
    choice=$(_wt_menu "kiosk-monitor ${SCRIPT_VERSION}${dirty_marker}" \
      "Main menu — pick an area to edit, or save and apply." 26 80 18 \
      "presets"    "Quick-Start Presets (NVR / Dashboard / Signage / Fleet)" \
      "instance1"  "Instance 1:  $inst1_label" \
      "instance2"  "Instance 2:  $inst2_label" \
      "frigate"    "Frigate helper:  $frig_label" \
      "mqtt"       "Home Assistant / MQTT:  $mqtt_label" \
      "alerts"     "Alerts (Webhook):  $alert_label" \
      "timing"     "Timing & restart thresholds:  $adv_label" \
      "profile"    "Profile / logging / VLC options" \
      "remote"     "Remote config sync:  $rem_label" \
      "service"    "Service:  $svc_label" \
      "discover"   "Discover Frigate / go2rtc RTSP streams" \
      "doctor"     "Run read-only diagnostic checks (--doctor)" \
      "editor"     "Open $CONFIG_FILE in \$EDITOR" \
      "reload"     "Reload config file (discard in-memory edits)" \
      "apply"      "Save and restart the service (stay in menu)" \
      "save"       "Save changes and exit" \
      "quit"       "Discard changes and exit") || return 0
    case "$choice" in
      presets)   _tui_presets_menu ;;
      instance1) _tui_edit_instance 1 TUI_MODE TUI_URL TUI_OUTPUT TUI_RES TUI_ROT TUI_URL_LIST TUI_URL_ROTATE_INTERVAL ;;
      instance2) _tui_edit_instance2 ;;
      frigate)   _tui_edit_frigate ;;
      mqtt)      _tui_edit_mqtt ;;
      alerts)    _tui_edit_alerts ;;
      timing)    _tui_edit_timing ;;
      profile)   _tui_edit_profile_logs ;;
      remote)    _tui_edit_remote_config ;;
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
      --lines)         shift; [ "$#" -gt 0 ] || { echo 'Error: --lines requires a value' >&2; exit 1; }
                       lines="$1" ;;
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
  local json_mode="no"
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --json) json_mode="yes" ;;
      *) printf 'Error: unknown status option %s\n' "$1" >&2; usage; return 2 ;;
    esac
    shift
  done
  main_init
  if [ "$json_mode" = "yes" ]; then
    need_cmd python3
    local svc_installed="false" svc_enabled="unknown" svc_active="unknown"
    if command -v systemctl >/dev/null 2>&1; then
      if [ -f "$SERVICE_PATH" ]; then svc_installed="true"; fi
      svc_enabled=$(systemctl is-enabled kiosk-monitor.service 2>/dev/null || echo "disabled")
      svc_active=$(systemctl is-active kiosk-monitor.service 2>/dev/null || echo "inactive")
    fi
    local backend="unknown"
    if [ -n "${GUI_USER:-}" ] && [ "$GUI_USER" != "root" ] && id -u "$GUI_USER" >/dev/null 2>&1; then
      local g_uid; g_uid=$(id -u "$GUI_USER")
      if _detect_wayland "$g_uid" 2>/dev/null; then
        backend="wayland"
      elif _detect_x11 "$g_uid" 2>/dev/null; then
        backend="x11"
      fi
    fi
    local sf="${STATE_FILE:-/dev/shm/kiosk-monitor.state}"
    local safe_u1 safe_u2 safe_ul1 safe_ul2 safe_rc_url safe_alert_url eff_mqtt_node
    safe_u1=$(_redact_url_credentials "${URL:-}")
    safe_u2=$(_redact_url_credentials "${URL2:-}")
    safe_ul1=$(_redact_url_list "${URL_LIST:-}")
    safe_ul2=$(_redact_url_list "${URL_LIST_2:-}")
    safe_rc_url=$(_redact_url_credentials "${REMOTE_CONFIG_URL:-}")
    safe_alert_url=$(_redact_url_credentials "${ALERT_WEBHOOK_URL:-}")
    eff_mqtt_node=$(_mqtt_effective_node_id)
    KM_VERSION="$SCRIPT_VERSION" \
    KM_CONFIG="$CONFIG_FILE" \
    KM_GUI_USER="${GUI_USER:-}" \
    KM_BACKEND="$backend" \
    KM_SVC_INSTALLED="$svc_installed" \
    KM_SVC_ENABLED="$svc_enabled" \
    KM_SVC_ACTIVE="$svc_active" \
    KM_STATE_FILE="$sf" \
    KM_HEALTH_INTERVAL="${HEALTH_INTERVAL:-30}" \
    KM_HEALTH_ACCEPT_AUTH="${HEALTH_ACCEPT_AUTH_REQUIRED:-true}" \
    KM_MODE="${MODE:-}" KM_URL="$safe_u1" KM_URL_LIST="$safe_ul1" \
    KM_ROTATE_INTERVAL="${URL_ROTATE_INTERVAL:-0}" KM_OUTPUT="${OUTPUT:-}" \
    KM_RES="${FORCE_RESOLUTION:-}" KM_ROT="${FORCE_ROTATION:-}" \
    KM_MODE2="${MODE2:-}" KM_URL2="$safe_u2" KM_URL_LIST_2="$safe_ul2" \
    KM_ROTATE_INTERVAL_2="${URL_ROTATE_INTERVAL_2:-0}" KM_OUTPUT2="${OUTPUT2:-}" \
    KM_RES2="${FORCE_RESOLUTION_2:-}" KM_ROT2="${FORCE_ROTATION_2:-}" \
    KM_FRIGATE_DARK="${FRIGATE_DARK_MODE:-}" \
    KM_FRIGATE_THEME="${FRIGATE_THEME:-}" \
    KM_FRIGATE_AUTOFILL="${FRIGATE_BIRDSEYE_AUTO_FILL:-false}" \
    KM_FRIGATE_HIDE_CHROME="${FRIGATE_HIDE_CHROME:-false}" \
    KM_CHROME_VIA_JSMPEG="${CHROME_VIA_JSMPEG:-auto}" \
    KM_FRIGATE_USER="${FRIGATE_USER:-}" \
    KM_FRIGATE_PASS_SET="$( [ -n "${FRIGATE_PASSWORD:-}" ] && echo true || echo false )" \
    KM_IGNORE_TLS="${IGNORE_TLS_ERRORS:-false}" \
    KM_CHROME_SCALE="${CHROME_SCALE:-}" \
    KM_MAX_MEM_MB="${INSTANCE_MAX_MEM_MB:-0}" \
    KM_CORRUPT_DETECT="${CORRUPT_DETECT:-auto}" \
    KM_CORRUPT_RETRIES="${CORRUPT_RETRIES:-3}" \
    KM_RESTART_SCHEDULE="${RESTART_SCHEDULE:-}" \
    KM_DISPLAY_OFF_AT="${DISPLAY_OFF_AT:-}" \
    KM_DISPLAY_ON_AT="${DISPLAY_ON_AT:-}" \
    KM_SERVICE_MEMORY_MAX="${SERVICE_MEMORY_MAX:-}" \
    KM_REMOTE_URL="$safe_rc_url" \
    KM_REMOTE_INTERVAL="${REMOTE_CONFIG_INTERVAL:-300}" \
    KM_REMOTE_INSECURE_HTTP="${REMOTE_CONFIG_ALLOW_INSECURE_HTTP:-false}" \
    KM_MQTT_HOST="${MQTT_HOST:-}" \
    KM_MQTT_PORT="${MQTT_PORT:-1883}" \
    KM_MQTT_TLS="${MQTT_TLS:-false}" \
    KM_MQTT_TLS_INSECURE="${MQTT_TLS_INSECURE:-false}" \
    KM_MQTT_USER="${MQTT_USER:-}" \
    KM_MQTT_PASS_SET="$( [ -n "${MQTT_PASSWORD:-}" ] && echo true || echo false )" \
    KM_MQTT_TOPIC_PREFIX="${MQTT_TOPIC_PREFIX:-kiosk-monitor}" \
    KM_MQTT_DISCOVERY_PREFIX="${MQTT_DISCOVERY_PREFIX-homeassistant}" \
    KM_MQTT_NODE_ID="$eff_mqtt_node" \
    KM_MQTT_ALLOW_COMMANDS="${MQTT_ALLOW_COMMANDS:-true}" \
    KM_MQTT_ALLOW_NAVIGATE="${MQTT_ALLOW_NAVIGATE:-true}" \
    KM_MQTT_ALLOWED_HOSTS="${MQTT_NAVIGATE_ALLOWED_HOSTS:-}" \
    KM_ALERT_URL="$safe_alert_url" \
    KM_ALERT_FORMAT="${ALERT_WEBHOOK_FORMAT:-auto}" \
    KM_ALERT_COOLDOWN="${ALERT_COOLDOWN:-900}" \
    KM_ALERT_INSECURE_HTTP="${ALERT_WEBHOOK_ALLOW_INSECURE_HTTP:-false}" \
    python3 - <<'PY'
import json, os, time

e = os.environ
sf = e.get("KM_STATE_FILE", "")
state = {}
if sf and os.path.isfile(sf) and not os.path.islink(sf):
    try:
        with open(sf, "r", encoding="utf-8", errors="replace") as fh:
            for line in fh:
                line = line.rstrip("\r\n")
                if "=" in line:
                    k, v = line.split("=", 1)
                    state[k] = v
    except OSError:
        state = {}

now = int(time.time())
st_time = int(state["STATE_TIME"]) if state.get("STATE_TIME", "").isdigit() else None
age = (now - st_time) if st_time is not None else None
hi = int(e.get("KM_HEALTH_INTERVAL", "30") or "30")
stale = (age is None) or (age < 0) or (age > hi * 3)

def _int_or_zero(val):
    return int(val) if isinstance(val, str) and val.isdigit() else 0

instances = []
specs = [
    (1, e.get("KM_MODE", ""), e.get("KM_URL", ""), e.get("KM_URL_LIST", ""),
     _int_or_zero(e.get("KM_ROTATE_INTERVAL", "0")),
     e.get("KM_OUTPUT", ""), e.get("KM_RES", ""), e.get("KM_ROT", "")),
]
mode2 = e.get("KM_MODE2", "") or state.get("STATE_2_MODE", "")
if mode2:
    specs.append(
        (2, mode2, e.get("KM_URL2", "") or state.get("STATE_2_ACTIVE_URL", ""), e.get("KM_URL_LIST_2", ""),
         _int_or_zero(e.get("KM_ROTATE_INTERVAL_2", "0")),
         e.get("KM_OUTPUT2", "") or state.get("STATE_2_TARGET", ""), e.get("KM_RES2", ""), e.get("KM_ROT2", ""))
    )

for idx, mode, url, url_list, rot_iv, out, res, rot in specs:
    pfx = f"STATE_{idx}_"
    rt = None
    if state:
        pl_idx = _int_or_zero(state.get(pfx + "PLAYLIST_INDEX", "1")) or 1
        pl_tot = _int_or_zero(state.get(pfx + "PLAYLIST_TOTAL", "1")) or 1
        rt = {
            "verdict": state.get(pfx + "VERDICT", "unknown"),
            "window": state.get(pfx + "WINDOW", "unknown"),
            "target_output": state.get(pfx + "TARGET", "") or None,
            "actual_output": state.get(pfx + "ACTUAL", "unknown"),
            "health_fails": _int_or_zero(state.get(pfx + "HEALTH_FAILS", "0")),
            "stall_count": _int_or_zero(state.get(pfx + "STALL", "0")),
            "corrupt_count": _int_or_zero(state.get(pfx + "CORRUPT", "0")),
            "rss_mb": _int_or_zero(state.get(pfx + "RSS_MB", "0")),
            "active_url": state.get(pfx + "ACTIVE_URL", "") or url or None,
            "playlist_index": pl_idx,
            "playlist_total": pl_tot,
        }
    pl_items = [u.strip() for u in url_list.split("|") if u.strip()] if url_list else []
    instances.append({
        "id": idx,
        "mode": mode,
        "url": url,
        "url_list": pl_items or None,
        "url_rotate_interval": rot_iv,
        "output": out or None,
        "force_resolution": res or None,
        "force_rotation": rot or None,
        "runtime": rt,
    })

rc_url = e.get("KM_REMOTE_URL", "") or state.get("STATE_REMOTE_URL", "")
rc_last_sync = _int_or_zero(state.get("STATE_REMOTE_LAST_SYNC", "0"))
mqtt_host = e.get("KM_MQTT_HOST", "")
mqtt_allowed = [h.strip() for h in e.get("KM_MQTT_ALLOWED_HOSTS", "").split(",") if h.strip()]
mqtt_bridge_running = (not stale) and (state.get("STATE_MQTT_BRIDGE_RUNNING") == "true")
alert_url = e.get("KM_ALERT_URL", "")
out_obj = {
    "version": e.get("KM_VERSION", ""),
    "config_file": e.get("KM_CONFIG", ""),
    "gui_user": e.get("KM_GUI_USER", "") or None,
    "display_backend": e.get("KM_BACKEND", "unknown"),
    "service": {
        "installed": e.get("KM_SVC_INSTALLED") == "true",
        "enabled": e.get("KM_SVC_ENABLED", "unknown"),
        "active": e.get("KM_SVC_ACTIVE", "unknown"),
    },
    "frigate": {
        "dark_mode": e.get("KM_FRIGATE_DARK", "") or None,
        "theme": e.get("KM_FRIGATE_THEME", "") or None,
        "birdseye_autofill": e.get("KM_FRIGATE_AUTOFILL") == "true",
        "hide_chrome": e.get("KM_FRIGATE_HIDE_CHROME") == "true",
        "chrome_via_jsmpeg": e.get("KM_CHROME_VIA_JSMPEG", "auto"),
        "auth_user": e.get("KM_FRIGATE_USER", "") or None,
        "auth_password": "***" if e.get("KM_FRIGATE_PASS_SET") == "true" else None,
        "ignore_tls_errors": e.get("KM_IGNORE_TLS") == "true",
    },
    "limits": {
        "instance_max_mem_mb": _int_or_zero(e.get("KM_MAX_MEM_MB", "0")),
        "service_memory_max": e.get("KM_SERVICE_MEMORY_MAX", "") or None,
        "chrome_scale": e.get("KM_CHROME_SCALE", "") or None,
        "health_accept_auth_required": e.get("KM_HEALTH_ACCEPT_AUTH", "true") == "true",
        "corrupt_detect": e.get("KM_CORRUPT_DETECT", "auto"),
        "corrupt_retries": _int_or_zero(e.get("KM_CORRUPT_RETRIES", "3")),
    },
    "schedules": {
        "restart_schedule": e.get("KM_RESTART_SCHEDULE", "") or None,
        "display_off_at": e.get("KM_DISPLAY_OFF_AT", "") or None,
        "display_on_at": e.get("KM_DISPLAY_ON_AT", "") or None,
    },
    "remote_config": {
        "enabled": bool(rc_url),
        "url": rc_url or None,
        "interval": _int_or_zero(e.get("KM_REMOTE_INTERVAL", "300")),
        "allow_insecure_http": e.get("KM_REMOTE_INSECURE_HTTP") == "true",
        "status": state.get("STATE_REMOTE_STATUS", "configured" if rc_url else "disabled"),
        "source": state.get("STATE_REMOTE_SOURCE", "local"),
        "last_sync": rc_last_sync or None,
    },
    "mqtt": {
        "enabled": bool(mqtt_host),
        "host": mqtt_host or None,
        "port": _int_or_zero(e.get("KM_MQTT_PORT", "1883")) or 1883,
        "tls": e.get("KM_MQTT_TLS") == "true",
        "tls_insecure": e.get("KM_MQTT_TLS_INSECURE") == "true",
        "user": e.get("KM_MQTT_USER", "") or None,
        "password": "***" if e.get("KM_MQTT_PASS_SET") == "true" else None,
        "topic_prefix": e.get("KM_MQTT_TOPIC_PREFIX", "kiosk-monitor"),
        "discovery_prefix": e.get("KM_MQTT_DISCOVERY_PREFIX", "") or None,
        "node_id": e.get("KM_MQTT_NODE_ID", "") or None,
        "allow_commands": e.get("KM_MQTT_ALLOW_COMMANDS", "true") == "true",
        "allow_navigate": e.get("KM_MQTT_ALLOW_NAVIGATE", "true") == "true",
        "navigate_allowed_hosts": mqtt_allowed or None,
        "bridge_running": mqtt_bridge_running,
    },
    "alerts": {
        "enabled": bool(alert_url),
        "url": alert_url or None,
        "format": e.get("KM_ALERT_FORMAT", "auto"),
        "cooldown": _int_or_zero(e.get("KM_ALERT_COOLDOWN", "900")),
        "allow_insecure_http": e.get("KM_ALERT_INSECURE_HTTP") == "true",
    },
    "runtime_snapshot": {
        "path": sf,
        "present": bool(state),
        "age_seconds": age,
        "stale": stale,
    },
    "instances": instances,
}
print(json.dumps(out_obj, indent=2))
PY
    return 0
  fi

  local safe_u1 safe_u2 safe_ul1 safe_ul2 safe_rc_url safe_alert_url
  safe_u1=$(_redact_url_credentials "${URL:-}")
  safe_u2=$(_redact_url_credentials "${URL2:-}")
  safe_ul1=$(_redact_url_list "${URL_LIST:-}")
  safe_ul2=$(_redact_url_list "${URL_LIST_2:-}")
  safe_rc_url=$(_redact_url_credentials "${REMOTE_CONFIG_URL:-}")
  safe_alert_url=$(_redact_url_credentials "${ALERT_WEBHOOK_URL:-}")
  printf 'kiosk-monitor version: %s\n' "$SCRIPT_VERSION"
  printf 'Config file:           %s\n' "$CONFIG_FILE"
  printf 'Desktop user (config): %s\n' "${GUI_USER:-auto-detect}"
  printf '\nInstance 1:\n'
  printf '  mode        : %s\n' "${MODE:-unset}"
  printf '  url         : %s\n' "${safe_u1:-unset}"
  if [ -n "$safe_ul1" ]; then
    printf '  playlist    : %s (rotate every %ss)\n' "$safe_ul1" "${URL_ROTATE_INTERVAL:-0}"
  fi
  printf '  output      : %s\n' "${OUTPUT:-(auto)}"
  printf '  resolution  : %s\n' "${FORCE_RESOLUTION:-(compositor)}"
  printf '  rotation    : %s\n' "${FORCE_ROTATION:-(compositor)}"
  if [ -n "${MODE2:-}" ]; then
    printf '\nInstance 2:\n'
    printf '  mode        : %s\n' "$MODE2"
    printf '  url         : %s\n' "${safe_u2:-unset}"
    if [ -n "$safe_ul2" ]; then
      printf '  playlist    : %s (rotate every %ss)\n' "$safe_ul2" "${URL_ROTATE_INTERVAL_2:-0}"
    fi
    printf '  output      : %s\n' "${OUTPUT2:-(auto)}"
    printf '  resolution  : %s\n' "${FORCE_RESOLUTION_2:-(compositor)}"
    printf '  rotation    : %s\n' "${FORCE_ROTATION_2:-(compositor)}"
  else
    printf '\nInstance 2: disabled\n'
  fi
  if [ -n "$safe_rc_url" ]; then
    printf '\nRemote config sync:\n'
    printf '  url         : %s\n' "$safe_rc_url"
    printf '  interval    : %ss (0 = boot/SIGHUP only)\n' "${REMOTE_CONFIG_INTERVAL:-300}"
    printf '  http policy : %s\n' "$([ "${REMOTE_CONFIG_ALLOW_INSECURE_HTTP:-false}" = "true" ] && echo "http+https allowed" || echo "https-only")"
  fi
  if [ -n "${MQTT_HOST:-}" ]; then
    local eff_mqtt_node mqtt_proto="plain"
    eff_mqtt_node=$(_mqtt_effective_node_id)
    if [ "${MQTT_TLS:-false}" = "true" ]; then
      mqtt_proto="TLS"
      [ "${MQTT_TLS_INSECURE:-false}" = "true" ] && mqtt_proto="TLS (insecure)"
    fi
    printf '\nHome Assistant / MQTT:\n'
    printf '  broker      : %s:%s (%s)\n' "$MQTT_HOST" "${MQTT_PORT:-1883}" "$mqtt_proto"
    printf '  node id     : %s\n' "$eff_mqtt_node"
    printf '  topics      : %s/%s/# (HA discovery: %s)\n' "${MQTT_TOPIC_PREFIX:-kiosk-monitor}" "$eff_mqtt_node" "${MQTT_DISCOVERY_PREFIX:-(disabled)}"
    if [ -n "${MQTT_USER:-}" ] || [ -n "${MQTT_PASSWORD:-}" ]; then
      printf '  auth        : user=%s password=%s\n' "${MQTT_USER:-(unset)}" "$([ -n "${MQTT_PASSWORD:-}" ] && echo '***' || echo '(unset)')"
    else
      printf '  auth        : (anonymous)\n'
    fi
    printf '  commands    : %s (navigate: %s%s)\n' \
      "${MQTT_ALLOW_COMMANDS:-true}" "${MQTT_ALLOW_NAVIGATE:-true}" \
      "${MQTT_NAVIGATE_ALLOWED_HOSTS:+; allowed hosts: $MQTT_NAVIGATE_ALLOWED_HOSTS}"
  fi
  if [ -n "$safe_alert_url" ]; then
    local alert_eff_fmt
    alert_eff_fmt=$(_detect_alert_webhook_format "$ALERT_WEBHOOK_URL" "${ALERT_WEBHOOK_FORMAT:-auto}")
    printf '\nAlerts (webhook):\n'
    printf '  url         : %s\n' "$safe_alert_url"
    if [ "${ALERT_WEBHOOK_FORMAT:-auto}" = "auto" ]; then
      printf '  format      : auto (%s)\n' "$alert_eff_fmt"
    else
      printf '  format      : %s\n' "${ALERT_WEBHOOK_FORMAT}"
    fi
    printf '  cooldown    : %ss (0 = disabled)\n' "${ALERT_COOLDOWN:-900}"
    printf '  http policy : %s\n' "$([ "${ALERT_WEBHOOK_ALLOW_INSECURE_HTTP:-false}" = "true" ] && echo "http+https allowed" || echo "https-only")"
  fi
  if [ "$MODE" = "chrome" ] || { [ -n "${MODE2:-}" ] && [ "${MODE2:-}" = "chrome" ]; }; then
    printf '\nFrigate helper:\n'
    printf '  dark-mode         : %s\n' "${FRIGATE_DARK_MODE:-(none)}"
    printf '  theme             : %s\n' "${FRIGATE_THEME:-(none)}"
    printf '  birdseye autofill : %s\n' "${FRIGATE_BIRDSEYE_AUTO_FILL:-false}"
    printf '  hide chrome       : %s\n' "${FRIGATE_HIDE_CHROME:-false}"
    printf '  chrome-via-jsmpeg : %s\n' "${CHROME_VIA_JSMPEG:-auto}"
    if [ -n "${FRIGATE_USER:-}" ] || [ -n "${FRIGATE_PASSWORD:-}" ]; then
      printf '  frigate auth      : user=%s password=%s\n' "${FRIGATE_USER:-(unset)}" "$([ -n "${FRIGATE_PASSWORD:-}" ] && echo '***' || echo '(unset)')"
    else
      printf '  frigate auth      : (none)\n'
    fi
    printf '  ignore-tls-errors : %s\n' "${IGNORE_TLS_ERRORS:-false}"
    [ -n "${CHROME_SCALE:-}" ] && printf '  chrome scale      : %s\n' "$CHROME_SCALE"
    if [ -n "${FRIGATE_BIRDSEYE_WIDTH:-}" ] || [ -n "${FRIGATE_BIRDSEYE_HEIGHT:-}" ]; then
      printf '  birdseye size     : %sx%s (fixed)\n' "${FRIGATE_BIRDSEYE_WIDTH:-auto}" "${FRIGATE_BIRDSEYE_HEIGHT:-auto}"
    else
      printf '  birdseye size     : auto (viewport minus %spx margin)\n' "${FRIGATE_BIRDSEYE_MARGIN:-80}"
    fi
  fi
  if [ "${INSTANCE_MAX_MEM_MB:-0}" -gt 0 ] || [ -n "${RESTART_SCHEDULE:-}" ] \
     || { [ -n "${DISPLAY_OFF_AT:-}" ] && [ -n "${DISPLAY_ON_AT:-}" ]; } \
     || [ -n "${SERVICE_MEMORY_MAX:-}" ]; then
    printf '\nLimits & schedules:\n'
    [ "${INSTANCE_MAX_MEM_MB:-0}" -gt 0 ] && printf '  instance max RSS  : %s MiB\n' "$INSTANCE_MAX_MEM_MB"
    [ -n "${RESTART_SCHEDULE:-}" ]         && printf '  daily recycle     : %s\n' "$RESTART_SCHEDULE"
    [ -n "${DISPLAY_OFF_AT:-}" ] && [ -n "${DISPLAY_ON_AT:-}" ] && printf '  display blanking  : %s -> %s\n' "$DISPLAY_OFF_AT" "$DISPLAY_ON_AT"
    [ -n "${SERVICE_MEMORY_MAX:-}" ]       && printf '  systemd MemoryMax : %s\n' "$SERVICE_MEMORY_MAX"
  fi
  if [ -n "${LOG:-}" ] && [ -f "$LOG" ]; then
    local lsize
    lsize=$(stat -c %s "$LOG" 2>/dev/null || echo 0)
    printf '\nLog file:   %s (%s bytes; cap %s)\n' "$LOG" "$lsize" "${LOG_MAX_BYTES:-2097152}"
  fi
  status_runtime_health
  echo
  if command -v systemctl >/dev/null 2>&1; then
    systemctl status kiosk-monitor.service --no-pager 2>/dev/null \
      | sed -E 's#([a-zA-Z][a-zA-Z0-9+.-]*://)[^/@[:space:]]+@#\1***@#g' || true
  fi
}

# _state_get: one key from the runtime snapshot. Parsed with awk rather
# than sourced — status may run as root and the snapshot lives in a
# world-writable tmpfs directory; treating it as data, not shell, keeps
# that boundary clean. Never fails: the snapshot can be deleted between
# the caller's -f check and this read (watchdog exiting), and under
# set -e a non-zero awk would abort --status mid-output.
_state_get() {
  awk -F= -v k="$1" '$1==k{sub(/^[^=]*=/,""); print; exit}' "$2" 2>/dev/null || true
}

# status_runtime_health: the watchdog's own per-tick snapshot (see
# write_runtime_state), so --status reflects what is actually on the
# screens.
status_runtime_health() {
  local sf="${STATE_FILE:-/dev/shm/kiosk-monitor.state}"
  printf '\nRuntime health:\n'
  if [ ! -f "$sf" ] || [ -L "$sf" ]; then
    printf '  (no watchdog snapshot at %s — service not running, or pre-6.14 version)\n' "$sf"
    return 0
  fi
  local st_time st_ids now age id verdict window target actual fails stall corrupt corrupt_note rss mode marker rss_note
  local active_u pl_idx pl_tot slide_note rc_st rc_src rc_ts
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
  rc_st=$(_state_get "STATE_REMOTE_STATUS" "$sf")
  rc_src=$(_state_get "STATE_REMOTE_SOURCE" "$sf")
  rc_ts=$(_state_get "STATE_REMOTE_LAST_SYNC" "$sf")
  if [ -n "$rc_st" ] && [ "$rc_st" != "disabled" ]; then
    printf '  remote config: status=%s, source=%s, last_sync=%s\n' "$rc_st" "${rc_src:-local}" "${rc_ts:-0}"
  fi
  local mq_en mq_run mq_nid
  mq_en=$(_state_get "STATE_MQTT_ENABLED" "$sf")
  mq_run=$(_state_get "STATE_MQTT_BRIDGE_RUNNING" "$sf")
  mq_nid=$(_state_get "STATE_MQTT_NODE_ID" "$sf")
  if [ "$mq_en" = "true" ]; then
    printf '  mqtt bridge  : %s (node %s)\n' "$([ "$mq_run" = "true" ] && echo "running" || echo "stopped")" "${mq_nid:-?}"
  fi
  for id in $st_ids; do
    mode=$(_state_get "STATE_${id}_MODE" "$sf")
    verdict=$(_state_get "STATE_${id}_VERDICT" "$sf")
    window=$(_state_get "STATE_${id}_WINDOW" "$sf")
    target=$(_state_get "STATE_${id}_TARGET" "$sf")
    actual=$(_state_get "STATE_${id}_ACTUAL" "$sf")
    fails=$(_state_get "STATE_${id}_HEALTH_FAILS" "$sf")
    stall=$(_state_get "STATE_${id}_STALL" "$sf")
    corrupt=$(_state_get "STATE_${id}_CORRUPT" "$sf")
    rss=$(_state_get "STATE_${id}_RSS_MB" "$sf")
    active_u=$(_state_get "STATE_${id}_ACTIVE_URL" "$sf")
    pl_idx=$(_state_get "STATE_${id}_PLAYLIST_INDEX" "$sf")
    pl_tot=$(_state_get "STATE_${id}_PLAYLIST_TOTAL" "$sf")
    corrupt_note=""
    [[ "$corrupt" =~ ^[0-9]+$ ]] && [ "$corrupt" -gt 0 ] && corrupt_note=", corrupt ${corrupt}"
    rss_note=""
    [[ "$rss" =~ ^[0-9]+$ ]] && [ "$rss" -gt 0 ] && rss_note=", rss ${rss}MiB"
    slide_note=""
    if [[ "$pl_tot" =~ ^[0-9]+$ ]] && [ "$pl_tot" -gt 1 ]; then
      slide_note=", slide ${pl_idx:-1}/${pl_tot}${active_u:+ (${active_u})}"
    fi
    marker='ok'
    [ "${verdict:-healthy}" != "healthy" ] && [ "${verdict:-}" != "display-off" ] && marker='!!'
    printf '  [%s] Instance %s (%s @ %s): %s — window %s on %s, health-fails %s, stall %s%s%s%s\n' \
      "$marker" "$id" "${mode:-?}" "${target:-auto}" "${verdict:-unknown}" \
      "${window:-unknown}" "${actual:-unknown}" "${fails:-0}" "${stall:-0}" "$corrupt_note" "$rss_note" "$slide_note"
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

_curl_cfg_escape() {
  local s=${1:-}
  s=$(printf '%s' "$s" | tr -d '\000-\037\177')
  s=${s//\\/\\\\}
  s=${s//\"/\\\"}
  printf '%s' "$s"
}

_DISCOVER_HTTP_BODY=""
_DISCOVER_HTTP_CODE=""
_DISCOVER_CURL_RC=0

# _discover_http_get: HTTP GET for multi-NVR stream discovery. Sends Basic Auth
# and X-API-KEY strictly via `curl -K -` stdin so secrets never appear in ps argv.
_discover_http_get() {
  local full_url=$1 timeout=${2:-5} insecure=${3:-false}
  local user=${4:-} pass=${5:-} api_key=${6:-}
  _DISCOVER_HTTP_BODY=""
  _DISCOVER_HTTP_CODE=""
  _DISCOVER_CURL_RC=0
  if declare -F _url_is_safe_arg >/dev/null 2>&1 && ! _url_is_safe_arg "$full_url"; then
    return 1
  fi
  local -a cflags=( -fsS --connect-timeout 3 --max-time "$timeout" )
  local -a pflags=( -sS --connect-timeout 3 --max-time "$timeout" )
  # Never follow redirects when sending a custom API key header (curl forwards
  # non-Authorization custom headers like X-API-KEY across third-party redirects).
  if [ -z "$api_key" ]; then
    cflags+=( -L )
    pflags+=( -L )
  fi
  if [ "$insecure" = "true" ]; then
    cflags+=( -k )
    pflags+=( -k )
  fi
  local cfg_stdin=""
  if [ -n "$api_key" ]; then
    cfg_stdin+="header = \"X-API-KEY: $(_curl_cfg_escape "$api_key")\""$'\n'
    cfg_stdin+="header = \"Accept: application/json\""$'\n'
  fi
  if [ -n "$user" ] && [ -n "$pass" ]; then
    cfg_stdin+="user = \"$(_curl_cfg_escape "$user"):$(_curl_cfg_escape "$pass")\""$'\n'
  fi
  local body="" rc=0
  if [ -n "$cfg_stdin" ]; then
    body=$(printf '%s' "$cfg_stdin" | curl "${cflags[@]}" -K - -- "$full_url" 2>/dev/null) || rc=$?
  else
    body=$(curl "${cflags[@]}" -- "$full_url" 2>/dev/null) || rc=$?
  fi
  if [ "$rc" -eq 0 ] && [ -n "$body" ]; then
    _DISCOVER_HTTP_BODY="$body"
    _DISCOVER_HTTP_CODE="200"
    _DISCOVER_CURL_RC=0
    return 0
  fi
  _DISCOVER_CURL_RC="$rc"
  if [ "$rc" -eq 22 ]; then
    local code=""
    if [ -n "$cfg_stdin" ]; then
      code=$(printf '%s' "$cfg_stdin" | curl "${pflags[@]}" -K - -o /dev/null -w "%{http_code}" -- "$full_url" 2>/dev/null || true)
    else
      code=$(curl "${pflags[@]}" -o /dev/null -w "%{http_code}" -- "$full_url" 2>/dev/null || true)
    fi
    [[ "$code" =~ ^[0-9]{3}$ ]] && _DISCOVER_HTTP_CODE="$code"
  fi
  return 1
}

_json_is_object() {
  python3 -c 'import json,sys; d=json.loads(sys.stdin.read()); sys.exit(0 if isinstance(d, dict) else 1)' >/dev/null 2>&1
}

# discover_frigate_streams: unified multi-NVR stream/view discoverer.
# Probes Frigate, standalone go2rtc, MediaMTX, Viseron, and UniFi Protect
# Integration API (v5.3-v7.x) and prints copy-pasteable Chromium / VLC URLs.
discover_frigate_streams() {
  local url="" rtsp_port_override=""
  local opt_user="" opt_pass="" opt_insecure=""
  local opt_api_key="" opt_api_key_file="" explicit_api_key="no"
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
      --user)
        shift
        [ "$#" -gt 0 ] || { printf 'Error: --user requires a value\n' >&2; return 2; }
        opt_user=$1
        shift
        ;;
      --user=*)
        opt_user=${1#--user=}
        shift
        ;;
      --password)
        shift
        [ "$#" -gt 0 ] || { printf 'Error: --password requires a value\n' >&2; return 2; }
        opt_pass=$1
        shift
        ;;
      --password=*)
        opt_pass=${1#--password=}
        shift
        ;;
      --api-key)
        shift
        [ "$#" -gt 0 ] || { printf 'Error: --api-key requires a value\n' >&2; return 2; }
        opt_api_key=$1
        explicit_api_key="yes"
        shift
        ;;
      --api-key=*)
        opt_api_key=${1#--api-key=}
        explicit_api_key="yes"
        shift
        ;;
      --api-key-file)
        shift
        [ "$#" -gt 0 ] || { printf 'Error: --api-key-file requires a path\n' >&2; return 2; }
        opt_api_key_file=$1
        explicit_api_key="yes"
        shift
        ;;
      --api-key-file=*)
        opt_api_key_file=${1#--api-key-file=}
        explicit_api_key="yes"
        shift
        ;;
      --insecure|-k)
        opt_insecure="true"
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
    printf 'usage: kiosk-monitor --discover-streams <url> [--rtsp-port N] [--user USER] [--password PASS] [--api-key KEY | --api-key-file PATH] [--insecure]\n' >&2
    printf 'examples:\n' >&2
    printf '  kiosk-monitor --discover-streams http://frigate.local:5000\n' >&2
    printf '  kiosk-monitor --discover-streams https://frigate.local:8971 --user viewer --password secret --insecure\n' >&2
    printf '  kiosk-monitor --discover-streams http://go2rtc.local:1984\n' >&2
    printf '  kiosk-monitor --discover-streams http://mediamtx.local:9997\n' >&2
    printf '  kiosk-monitor --discover-streams http://viseron.local:8888\n' >&2
    printf '  kiosk-monitor --discover-streams https://unifi.local --api-key-file /etc/kiosk-monitor/protect.key --insecure\n' >&2
    return 2
  fi
  if [ -n "$rtsp_port_override" ] && ! [[ "$rtsp_port_override" =~ ^[0-9]+$ ]]; then
    printf 'Error: --rtsp-port must be an integer, got %q\n' "$rtsp_port_override" >&2
    return 2
  fi
  need_cmd curl
  need_cmd python3
  _load_frigate_credentials
  local eff_user="${opt_user:-${FRIGATE_USER:-}}"
  local eff_pass="${opt_pass:-${FRIGATE_PASSWORD:-}}"
  local eff_insecure="${opt_insecure:-${IGNORE_TLS_ERRORS:-false}}"
  local eff_api_key="$opt_api_key"
  if [ -z "$eff_api_key" ] && [ -n "$opt_api_key_file" ]; then
    if [ ! -r "$opt_api_key_file" ]; then
      printf 'Error: --api-key-file %s is not readable\n' "$opt_api_key_file" >&2
      return 2
    fi
    eff_api_key=$(awk 'NF && $1 !~ /^#/ {print; exit}' "$opt_api_key_file" 2>/dev/null | tr -d '\r\n' || true)
    eff_api_key="${eff_api_key#"${eff_api_key%%[![:space:]]*}"}"
    eff_api_key="${eff_api_key%"${eff_api_key##*[![:space:]]}"}"
    if [ -z "$eff_api_key" ]; then
      printf 'Error: --api-key-file %s is empty\n' "$opt_api_key_file" >&2
      return 2
    fi
  fi
  if [ -z "$eff_api_key" ] && [ -n "${UNIFI_PROTECT_API_KEY:-}" ]; then
    eff_api_key="$UNIFI_PROTECT_API_KEY"
  fi

  # Strip path, query, and fragment so URLs like http://host:30059/#birdseye
  # (e.g. forwarded by --doctor) probe http://host:30059/api/... cleanly.
  url=$(printf '%s' "$url" | sed -E 's|^(https?://[^/?#]+).*|\1|')
  url=${url%/}
  if ! _url_is_safe_arg "$url"; then
    printf 'Error: invalid URL for --discover-streams\n' >&2
    return 2
  fi
  local safe_url
  safe_url=$(_redact_url_credentials "$url")

  local body="" kind="" cfg_body="" ver_body=""
  local last_http="" last_rc=0 protect_http="" saw_tls_err="no" saw_401="no"
  local mediamtx_rc=0 mediamtx_http=""

  # When the operator explicitly passed --api-key / --api-key-file, try
  # UniFi Protect Integration API first before probing other NVR endpoints.
  if [ "$explicit_api_key" = "yes" ] && [ -n "$eff_api_key" ]; then
    if _discover_http_get "${url}/proxy/protect/integration/v1/cameras" 5 "$eff_insecure" "" "" "$eff_api_key" \
       && printf '%s' "$_DISCOVER_HTTP_BODY" | python3 -c 'import json,sys; d=json.loads(sys.stdin.read()); sys.exit(0 if isinstance(d, (list, dict)) else 1)' >/dev/null 2>&1; then
      body="$_DISCOVER_HTTP_BODY"
      kind="unifi-protect"
    else
      protect_http="$_DISCOVER_HTTP_CODE"
      [ -n "$_DISCOVER_HTTP_CODE" ] && last_http="$_DISCOVER_HTTP_CODE"
      [ "$_DISCOVER_CURL_RC" -ne 0 ] && last_rc="$_DISCOVER_CURL_RC"
      [ "$_DISCOVER_CURL_RC" -eq 60 ] && saw_tls_err="yes"
      [ "$_DISCOVER_HTTP_CODE" = "401" ] && saw_401="yes"
    fi
  fi

  # 1. Frigate NVR (/api/go2rtc/streams -> /api/config)
  if [ -z "$kind" ] && [ "$saw_tls_err" = "no" ]; then
    if _frigate_api_get "$url" "/api/go2rtc/streams" 5 "$eff_user" "$eff_pass" "$eff_insecure" \
       && printf '%s' "$_FRIGATE_API_BODY" | _json_is_object; then
      body="$_FRIGATE_API_BODY"
      kind="frigate-proxy"
    else
      [ -n "$_FRIGATE_API_HTTP_CODE" ] && last_http="$_FRIGATE_API_HTTP_CODE"
      [ "$_FRIGATE_API_CURL_RC" -ne 0 ] && last_rc="$_FRIGATE_API_CURL_RC"
      [ "$_FRIGATE_API_CURL_RC" -eq 60 ] && saw_tls_err="yes"
      [ "$_FRIGATE_API_HTTP_CODE" = "401" ] && saw_401="yes"
      if [ "$saw_tls_err" = "no" ]; then
        if _frigate_api_get "$url" "/api/config" 5 "$eff_user" "$eff_pass" "$eff_insecure" \
           && printf '%s' "$_FRIGATE_API_BODY" | _json_is_object; then
          body="$_FRIGATE_API_BODY"
          kind="frigate"
        else
          [ -n "$_FRIGATE_API_HTTP_CODE" ] && last_http="$_FRIGATE_API_HTTP_CODE"
          [ "$_FRIGATE_API_CURL_RC" -ne 0 ] && last_rc="$_FRIGATE_API_CURL_RC"
          [ "$_FRIGATE_API_CURL_RC" -eq 60 ] && saw_tls_err="yes"
          [ "$_FRIGATE_API_HTTP_CODE" = "401" ] && saw_401="yes"
        fi
      fi
    fi
  fi

  # 2. Standalone go2rtc (/api/streams + optional Basic Auth via curl -K -)
  if [ -z "$kind" ] && [ "$saw_tls_err" = "no" ]; then
    if _discover_http_get "${url}/api/streams" 5 "$eff_insecure" "$eff_user" "$eff_pass" "" \
       && printf '%s' "$_DISCOVER_HTTP_BODY" | _json_is_object; then
      body="$_DISCOVER_HTTP_BODY"
      kind="go2rtc"
    else
      [ -n "$_DISCOVER_HTTP_CODE" ] && last_http="$_DISCOVER_HTTP_CODE"
      [ "$_DISCOVER_CURL_RC" -ne 0 ] && last_rc="$_DISCOVER_CURL_RC"
      [ "$_DISCOVER_CURL_RC" -eq 60 ] && saw_tls_err="yes"
      [ "$_DISCOVER_HTTP_CODE" = "401" ] && saw_401="yes"
    fi
  fi

  # 3. MediaMTX (/v3/paths/list + /v3/config/global/get)
  if [ -z "$kind" ] && [ "$saw_tls_err" = "no" ]; then
    if _discover_http_get "${url}/v3/paths/list" 5 "$eff_insecure" "$eff_user" "$eff_pass" "" \
       && printf '%s' "$_DISCOVER_HTTP_BODY" | python3 -c 'import json,sys; d=json.loads(sys.stdin.read()); sys.exit(0 if isinstance(d, dict) and isinstance(d.get("items"), list) else 1)' >/dev/null 2>&1; then
      body="$_DISCOVER_HTTP_BODY"
      kind="mediamtx"
    else
      mediamtx_rc="$_DISCOVER_CURL_RC"
      mediamtx_http="$_DISCOVER_HTTP_CODE"
      [ -n "$_DISCOVER_HTTP_CODE" ] && last_http="$_DISCOVER_HTTP_CODE"
      [ "$_DISCOVER_CURL_RC" -ne 0 ] && last_rc="$_DISCOVER_CURL_RC"
      [ "$_DISCOVER_CURL_RC" -eq 60 ] && saw_tls_err="yes"
      [ "$_DISCOVER_HTTP_CODE" = "401" ] && saw_401="yes"
    fi
  fi

  # 4. Viseron (/api/v1/cameras)
  if [ -z "$kind" ] && [ "$saw_tls_err" = "no" ]; then
    if _discover_http_get "${url}/api/v1/cameras" 5 "$eff_insecure" "$eff_user" "$eff_pass" "" \
       && printf '%s' "$_DISCOVER_HTTP_BODY" | python3 -c 'import json,sys; d=json.loads(sys.stdin.read()); sys.exit(0 if isinstance(d, dict) and all(isinstance(v, dict) for v in d.values()) else 1)' >/dev/null 2>&1; then
      body="$_DISCOVER_HTTP_BODY"
      kind="viseron"
    else
      [ -n "$_DISCOVER_HTTP_CODE" ] && last_http="$_DISCOVER_HTTP_CODE"
      [ "$_DISCOVER_CURL_RC" -ne 0 ] && last_rc="$_DISCOVER_CURL_RC"
      [ "$_DISCOVER_CURL_RC" -eq 60 ] && saw_tls_err="yes"
      [ "$_DISCOVER_HTTP_CODE" = "401" ] && saw_401="yes"
    fi
  fi

  # 5. UniFi Protect Integration API (/proxy/protect/integration/v1/cameras)
  if [ -z "$kind" ] && [ "$saw_tls_err" = "no" ]; then
    if [ -n "$eff_api_key" ] && [ "$explicit_api_key" != "yes" ]; then
      if _discover_http_get "${url}/proxy/protect/integration/v1/cameras" 5 "$eff_insecure" "" "" "$eff_api_key" \
         && printf '%s' "$_DISCOVER_HTTP_BODY" | python3 -c 'import json,sys; d=json.loads(sys.stdin.read()); sys.exit(0 if isinstance(d, (list, dict)) else 1)' >/dev/null 2>&1; then
        body="$_DISCOVER_HTTP_BODY"
        kind="unifi-protect"
      else
        protect_http="$_DISCOVER_HTTP_CODE"
        [ -n "$_DISCOVER_HTTP_CODE" ] && last_http="$_DISCOVER_HTTP_CODE"
        [ "$_DISCOVER_CURL_RC" -ne 0 ] && last_rc="$_DISCOVER_CURL_RC"
        [ "$_DISCOVER_CURL_RC" -eq 60 ] && saw_tls_err="yes"
      fi
    elif [ -z "$eff_api_key" ]; then
      _discover_http_get "${url}/proxy/protect/integration/v1/cameras" 3 "$eff_insecure" "" "" "" || true
      if [ "$_DISCOVER_HTTP_CODE" = "401" ] || [ "$_DISCOVER_HTTP_CODE" = "403" ]; then
        protect_http="$_DISCOVER_HTTP_CODE"
        last_http="$_DISCOVER_HTTP_CODE"
      fi
    fi
  fi

  if [ -z "$kind" ]; then
    printf 'Error: none of these probes returned JSON at %s:\n' "$safe_url" >&2
    printf '  - %s/api/go2rtc/streams                     (Frigate-proxied go2rtc — usually richest)\n' "$safe_url" >&2
    printf '  - %s/api/config                             (Frigate config)\n' "$safe_url" >&2
    printf '  - %s/api/streams                            (standalone go2rtc)\n' "$safe_url" >&2
    printf '  - %s/v3/paths/list                          (MediaMTX API)\n' "$safe_url" >&2
    printf '  - %s/api/v1/cameras                         (Viseron API)\n' "$safe_url" >&2
    printf '  - %s/proxy/protect/integration/v1/cameras   (UniFi Protect Integration API)\n' "$safe_url" >&2
    if [ "$saw_tls_err" = "yes" ] || [ "$last_rc" -eq 60 ]; then
      printf '       TLS certificate verification failed — retry with --insecure (-k) or set IGNORE_TLS_ERRORS=true.\n' >&2
    elif [ "$protect_http" = "401" ] || [ "$protect_http" = "403" ]; then
      printf '       UniFi Protect API returned HTTP %s — pass --api-key KEY, --api-key-file PATH, or set UNIFI_PROTECT_API_KEY.\n' "$protect_http" >&2
    elif [ "$saw_401" = "yes" ] || [ "$last_http" = "401" ]; then
      printf '       HTTP 401 Authentication required — pass --user USER --password PASS (or probe internal port 5000).\n' >&2
    else
      printf '       Check the host, port, and that Frigate / go2rtc / MediaMTX / Viseron / UniFi Protect is running.\n' >&2
    fi
    case "$url" in
      *:9997)
        if [ "$mediamtx_rc" -ne 0 ] || [ "$mediamtx_http" = "404" ]; then
          printf "       MediaMTX hint: the control API on :9997 is disabled by default — set 'api: yes' in mediamtx.yml and restart MediaMTX.\n" >&2
        fi
        ;;
    esac
    return 1
  fi

  local cfg_tmp="" extra_tmp=""
  if [ "$kind" = "frigate-proxy" ]; then
    if _frigate_api_get "$url" "/api/config" 5 "$eff_user" "$eff_pass" "$eff_insecure"; then
      cfg_body="$_FRIGATE_API_BODY"
    fi
  elif [ "$kind" = "go2rtc" ]; then
    if _discover_http_get "${url}/api/config" 5 "$eff_insecure" "$eff_user" "$eff_pass" ""; then
      cfg_body="$_DISCOVER_HTTP_BODY"
    fi
  elif [ "$kind" = "mediamtx" ]; then
    if _discover_http_get "${url}/v3/config/global/get" 5 "$eff_insecure" "$eff_user" "$eff_pass" ""; then
      cfg_body="$_DISCOVER_HTTP_BODY"
    fi
  elif [ "$kind" = "unifi-protect" ]; then
    # Fetch RTSPS stream aliases per camera via stdin curl config (-K -)
    local cam_ids="" cid sbody
    cam_ids=$(printf '%s' "$body" | python3 -c '
import json, re, sys
try:
    data = json.loads(sys.stdin.read())
    cams = data if isinstance(data, list) else (data.get("cameras") or data.get("data") or [])
    for c in cams:
        if isinstance(c, dict):
            cid = str(c.get("id") or "")
            if cid and re.fullmatch(r"[A-Za-z0-9._-]+", cid):
                print(cid)
except Exception:
    pass
' 2>/dev/null || true)
    extra_tmp=$(mktemp)
    chmod 0600 "$extra_tmp" 2>/dev/null || true
    while IFS= read -r cid; do
      [ -n "$cid" ] || continue
      if _discover_http_get "${url}/proxy/protect/integration/v1/cameras/${cid}/rtsps-stream" 5 "$eff_insecure" "" "" "$eff_api_key"; then
        sbody=$(printf '%s' "$_DISCOVER_HTTP_BODY" | tr -d '\r\n')
        printf '%s\t%s\n' "$cid" "$sbody" >> "$extra_tmp"
      fi
    done <<< "$cam_ids"
  fi
  if [ "$kind" = "frigate" ] || [ "$kind" = "frigate-proxy" ]; then
    if _frigate_api_get "$url" "/api/version" 3 "$eff_user" "$eff_pass" "$eff_insecure"; then
      ver_body=$(printf '%s' "$_FRIGATE_API_BODY" | tr -d '\r\n' | head -c 64)
    fi
  fi
  if [ -n "$cfg_body" ]; then
    cfg_tmp=$(mktemp)
    chmod 0600 "$cfg_tmp" 2>/dev/null || true
    printf '%s' "$cfg_body" > "$cfg_tmp"
  fi

  local py_rc=0
  KM_DISCOVER_URL=$url KM_DISCOVER_KIND=$kind \
  KM_DISCOVER_RTSP_OVERRIDE=$rtsp_port_override \
  KM_DISCOVER_CFG_FILE=$cfg_tmp \
  KM_DISCOVER_EXTRA_FILE=$extra_tmp \
  KM_DISCOVER_VERSION=$ver_body \
  python3 -c "$(cat <<'PY'
import json, os, re, sys
from urllib.parse import quote, urlparse

url        = os.environ["KM_DISCOVER_URL"]
kind       = os.environ["KM_DISCOVER_KIND"]
override   = os.environ.get("KM_DISCOVER_RTSP_OVERRIDE", "") or ""
cfg_file   = os.environ.get("KM_DISCOVER_CFG_FILE", "")
extra_file = os.environ.get("KM_DISCOVER_EXTRA_FILE", "")
frigate_ver = (os.environ.get("KM_DISCOVER_VERSION", "") or "").strip()
cfg_body   = ""
if cfg_file:
    try:
        with open(cfg_file, "r", encoding="utf-8", errors="replace") as fh:
            cfg_body = fh.read()
    except OSError:
        cfg_body = ""
body      = sys.stdin.read()
parsed    = urlparse(url)
host      = parsed.hostname or url
scheme    = parsed.scheme or "http"
ws_scheme = "wss" if scheme == "https" else "ws"
web_port  = parsed.port or (443 if scheme == "https" else 80)
disp_host = host + (":" + str(parsed.port) if parsed.port else "")

def parse_listen(listen_str):
    if not listen_str:
        return None
    s = str(listen_str).strip().strip('"').strip("'")
    if ":" in s:
        cand = s.rsplit(":", 1)[1].split("/")[0]
        if cand.isdigit():
            return cand
    return None

def parse_go2rtc_yaml(text):
    rtsp_listen = ""
    api_base_path = ""
    section = ""
    for raw in text.splitlines():
        line = raw.split("#", 1)[0].rstrip()
        if not line.strip():
            continue
        indent = len(line) - len(line.lstrip(" "))
        stripped = line.strip()
        if indent == 0 and stripped.endswith(":"):
            section = stripped[:-1].strip()
            continue
        if indent == 0 and ":" in stripped:
            section = ""
            continue
        if ":" in stripped and section in ("rtsp", "api"):
            k, v = stripped.split(":", 1)
            k = k.strip()
            v = v.strip().strip('"').strip("'")
            if section == "rtsp" and k == "listen":
                rtsp_listen = v
            elif section == "api" and k == "base_path":
                api_base_path = v
    return rtsp_listen, api_base_path

if kind == "mediamtx":
    data = json.loads(body)
    items = data.get("items") or []
    gcfg = {}
    if cfg_body:
        try:
            gcfg = json.loads(cfg_body)
            if not isinstance(gcfg, dict):
                gcfg = {}
        except Exception:
            gcfg = {}
    rtsp_port = override or parse_listen(gcfg.get("rtspAddress", ":8554")) or "8554"
    webrtc_port = parse_listen(gcfg.get("webrtcAddress", ":8889")) or "8889"
    hls_port = parse_listen(gcfg.get("hlsAddress", ":8888")) or "8888"
    rtsp_scheme = "rtsps" if str(gcfg.get("rtspEncryption", "no")).lower() == "strict" else "rtsp"
    webrtc_scheme = "https" if gcfg.get("webrtcEncryption") else "http"
    hls_scheme = "https" if gcfg.get("hlsEncryption") else "http"
    print("MediaMTX detected at " + disp_host + " (via /v3/paths/list)")
    paths = []
    for it in items:
        if isinstance(it, dict) and it.get("name"):
            paths.append((str(it["name"]), bool(it.get("ready"))))
    if not paths:
        print()
        print("  no paths configured or published.")
        sys.exit(1)
    print()
    print("WebRTC kiosk views (MODE=\"chrome\"):")
    for name, _ in paths:
        print(f"  {webrtc_scheme}://{host}:{webrtc_port}/{name}?controls=false&muted=true&autoplay=true")
    print()
    print("RTSP streams (MODE=\"vlc\"):")
    for name, _ in paths:
        print(f"  {rtsp_scheme}://{host}:{rtsp_port}/{name}")
    print()
    print("HLS fallback streams:")
    for name, _ in paths:
        print(f"  {hls_scheme}://{host}:{hls_port}/{name}/index.m3u8")
    first = paths[0][0]
    print()
    print("Suggested kiosk-monitor.conf snippet (WebRTC via Chromium):")
    print('  MODE="chrome"')
    print(f'  URL="{webrtc_scheme}://{host}:{webrtc_port}/{first}?controls=false&muted=true&autoplay=true"')
    print()
    print("Suggested kiosk-monitor.conf snippet (RTSP via VLC):")
    print('  MODE="vlc"')
    print(f'  URL="{rtsp_scheme}://{host}:{rtsp_port}/{first}"')
    sys.exit(0)

if kind == "viseron":
    data = json.loads(body)
    cams = sorted(data.keys()) if isinstance(data, dict) else []
    print("Viseron detected at " + disp_host + " (via /api/v1/cameras)")
    print()
    print("Viseron Live View (MODE=\"chrome\"):")
    print("  " + url + "/live")
    if cams:
        print()
        print("Discovered cameras:")
        for cid in cams:
            info = data.get(cid) if isinstance(data.get(cid), dict) else {}
            cname = info.get("name") or cid
            if cname != cid:
                print(f"  - {cid} ({cname})")
            else:
                print(f"  - {cid}")
    print()
    print("Suggested kiosk-monitor.conf snippet:")
    print('  MODE="chrome"')
    print('  URL="' + url + '/live"')
    sys.exit(0)

if kind == "unifi-protect":
    data = json.loads(body)
    cams = data if isinstance(data, list) else (data.get("cameras") or data.get("data") or [])
    stream_map = {}
    if extra_file:
        try:
            with open(extra_file, "r", encoding="utf-8", errors="replace") as fh:
                for line in fh:
                    if "\t" not in line:
                        continue
                    cid, raw_json = line.rstrip("\r\n").split("\t", 1)
                    try:
                        stream_map[cid] = json.loads(raw_json)
                    except Exception:
                        pass
        except OSError:
            pass
    vlc_port = override or "7447"
    print("UniFi Protect detected at " + disp_host + " (Integration API)")
    print()
    print("UniFi Protect Live View (MODE=\"chrome\"):")
    print("  " + url + "/protect/liveview")
    vlc_urls = []
    rtsps_urls = []
    for c in cams:
        if not isinstance(c, dict):
            continue
        cid = str(c.get("id") or "")
        cname = str(c.get("name") or cid or "camera")
        sinfo = stream_map.get(cid)
        if not isinstance(sinfo, dict):
            continue
        keys = [k for k in ("high", "medium", "low") if k in sinfo] + [k for k in sorted(sinfo.keys()) if k not in ("high", "medium", "low")]
        for q in keys:
            val = sinfo.get(q)
            if not isinstance(val, str) or not val:
                continue
            rtsps_urls.append((cname, q, val))
            m = re.match(r"^rtsps?://([^/:?#]+)(?::\d+)?/([^?#]+)", val, re.I)
            if m:
                shost = m.group(1)
                token = m.group(2)
                vlc_urls.append((cname, q, f"rtsp://{shost}:{vlc_port}/{token}"))
    if vlc_urls:
        print()
        print("VLC-ready RTSP streams (MODE=\"vlc\", port " + vlc_port + ", no ?enableSrtp):")
        for cname, q, vurl in vlc_urls:
            print(f"  {vurl}")
        print()
        print("Raw RTSPS streams (from Protect API):")
        for cname, q, rurl in rtsps_urls:
            print(f"  # {cname} ({q}): {rurl}")
        print()
        print("NOTE: UniFi Protect RTSP URL tokens act as bearer credentials.")
        print("      Treat kiosk-monitor.conf as sensitive (keep permissions 0640 or stricter).")
        print()
        print("Suggested kiosk-monitor.conf snippet:")
        print('  MODE="vlc"')
        print('  URL="' + vlc_urls[0][2] + '"')
    else:
        print()
        print(f"Discovered {len(cams)} camera(s), but no RTSPS stream aliases are currently enabled.")
        print("Enable RTSPS streams in UniFi Protect camera settings or use Live View with MODE=\"chrome\" + IGNORE_TLS_ERRORS=true.")
    sys.exit(0)

streams   = []
rtsp_port = "8554"   # go2rtc default
rtsp_port_source = "default (go2rtc)"
rtsp_user = ""
rtsp_pass = ""
rtsp_pass_masked = False
birdseye_enabled = False
birdseye_restream = False
birdseye_heartbeat = None
camera_groups = []
cameras = []
go2rtc_base_path = ""

def harvest_rtsp_meta(cfg):
    if not isinstance(cfg, dict):
        return "", "", "", [], False, False, None, [], []
    g2 = cfg.get("go2rtc") if isinstance(cfg.get("go2rtc"), dict) else {}
    rtsp = g2.get("rtsp") if isinstance(g2.get("rtsp"), dict) else {}
    bs = cfg.get("birdseye") if isinstance(cfg.get("birdseye"), dict) else {}
    raw_streams = g2.get("streams") if isinstance(g2.get("streams"), dict) else {}
    cgroups = cfg.get("camera_groups") if isinstance(cfg.get("camera_groups"), dict) else {}
    cams_dict = cfg.get("cameras") if isinstance(cfg.get("cameras"), dict) else {}
    enabled_cams = sorted(
        k for k, v in cams_dict.items()
        if not isinstance(v, dict) or v.get("enabled", True) is not False
    )
    hb = bs.get("idle_heartbeat_fps")
    return (
        rtsp.get("listen", "") or "",
        rtsp.get("username", "") or "",
        rtsp.get("password", "") or "",
        sorted(raw_streams.keys()),
        bool(bs.get("enabled")),
        bool(bs.get("restream")),
        hb,
        sorted(cgroups.keys()),
        enabled_cams,
    )

ver_str = frigate_ver

if kind == "frigate-proxy":
    data = json.loads(body)
    streams = sorted(data.keys()) if isinstance(data, dict) else []
    if cfg_body:
        try:
            cfg = json.loads(cfg_body)
            if not ver_str and isinstance(cfg, dict) and isinstance(cfg.get("version"), str):
                ver_str = cfg["version"]
            (listen, rtsp_user, rtsp_pass, _, birdseye_enabled,
             birdseye_restream, birdseye_heartbeat, camera_groups, cameras) = harvest_rtsp_meta(cfg)
            p = parse_listen(listen)
            if p:
                rtsp_port = p
                rtsp_port_source = "go2rtc.rtsp.listen in Frigate config (internal)"
        except Exception:
            pass
    ver_note = ("v" + ver_str + ", ") if ver_str else ""
    print("Frigate detected at " + disp_host + " (" + ver_note + "via /api/go2rtc/streams)")
elif kind == "frigate":
    cfg = json.loads(body)
    if not ver_str and isinstance(cfg, dict) and isinstance(cfg.get("version"), str):
        ver_str = cfg["version"]
    (listen, rtsp_user, rtsp_pass, streams, birdseye_enabled,
     birdseye_restream, birdseye_heartbeat, camera_groups, cameras) = harvest_rtsp_meta(cfg)
    p = parse_listen(listen)
    if p:
        rtsp_port = p
        rtsp_port_source = "go2rtc.rtsp.listen in Frigate config (internal)"
    ver_note = ("v" + ver_str + ", ") if ver_str else ""
    print("Frigate detected at " + disp_host + " (" + ver_note + "via /api/config; /api/go2rtc/streams unavailable)")
else:  # go2rtc
    data = json.loads(body)
    streams = sorted(data.keys()) if isinstance(data, dict) else []
    if cfg_body:
        listen, base_path = parse_go2rtc_yaml(cfg_body)
        p = parse_listen(listen)
        if p:
            rtsp_port = p
            rtsp_port_source = "rtsp.listen in go2rtc /api/config"
        if base_path:
            go2rtc_base_path = "/" + base_path.strip("/")
    print("go2rtc detected at " + host + ":" + str(parsed.port or 1984))

if override:
    rtsp_port = override
    rtsp_port_source = "--rtsp-port override"

if kind in ("frigate", "frigate-proxy"):
    webui_views = []
    if birdseye_enabled:
        webui_views.append(url + "/#birdseye")
    for g in camera_groups:
        webui_views.append(url + "/?group=" + quote(g, safe=""))
    for c in cameras:
        webui_views.append(url + "/#" + quote(c, safe=""))
    if webui_views:
        print()
        print("Frigate WebUI views (MODE=\"chrome\"):")
        for view in webui_views:
            print("  " + view)

if not streams:
    print()
    print("  no streams configured.")
    if kind in ("frigate", "frigate-proxy"):
        print("  Add streams under go2rtc.streams in Frigate config.yml, or")
        print("  enable birdseye.restream: true if you want Birdseye exposed.")
    sys.exit(1)

if kind == "go2rtc":
    web_base = url + go2rtc_base_path
    print()
    print("go2rtc WebRTC/MSE views (MODE=\"chrome\"):")
    for name in streams:
        print("  " + web_base + "/stream.html?src=" + quote(name, safe="") + "&mode=webrtc,mse")
    if len(streams) >= 2:
        grid_w = "50%" if len(streams) <= 4 else ("33%" if len(streams) <= 9 else "25%")
        src_qs = "&".join("src=" + quote(name, safe="") for name in streams)
        print()
        print("go2rtc multi-camera grid (MODE=\"chrome\"):")
        print("  " + web_base + "/stream.html?" + src_qs + "&mode=webrtc,mse&width=" + grid_w)

print()
print("RTSP port: " + rtsp_port + "  [" + rtsp_port_source + "]")

if (kind in ("frigate", "frigate-proxy")
        and not override
        and rtsp_port == "8554"
        and web_port not in (80, 443, 5000, 8971)):
    print()
    print("NOTE: Frigate web is on " + host + ":" + str(web_port) + " (non-default), which usually")
    print("      means Docker port-mapping. The RTSP port reported above (" + rtsp_port + ") is")
    print("      go2rtc's INTERNAL listen port — your externally-reachable RTSP")
    print("      port is whatever you mapped it to. Find it with e.g.")
    print("        docker compose port frigate 8554")
    print("      and re-run with --rtsp-port N to confirm:")
    print("        kiosk-monitor --discover-streams " + url + " --rtsp-port N")

if rtsp_pass and set(rtsp_pass) == {"*"}:
    rtsp_pass_masked = True
    rtsp_pass = ""

def _userinfo():
    if not (rtsp_user and rtsp_pass):
        return ""
    return quote(rtsp_user, safe="") + ":" + quote(rtsp_pass, safe="") + "@"
ui = _userinfo()

if rtsp_pass_masked:
    print()
    print("NOTE: Frigate redacted go2rtc.rtsp.password as '*'. Replace <password>")
    print("      with your real go2rtc RTSP password before pasting into kiosk-monitor.conf.")
elif rtsp_user and rtsp_pass:
    print()
    print("NOTE: Frigate config reports RTSP credentials (go2rtc.rtsp.username /")
    print("      .password). The suggested URLs below embed them so kiosk-monitor")
    print("      can connect without modification. Treat the kiosk-monitor.conf")
    print("      copy as sensitive (keep permissions 0640 or stricter).")

print()
print("Available streams:")
for name in streams:
    print("  rtsp://" + ui + host + ":" + rtsp_port + "/" + name)
print()
print("Suggested kiosk-monitor.conf snippet:")
print('  MODE="vlc"')
print('  URL="rtsp://' + ui + host + ":" + rtsp_port + "/" + streams[0] + '"')

if kind in ("frigate", "frigate-proxy") and birdseye_enabled:
    print()
    if birdseye_restream:
        print("NOTE: birdseye.restream is currently `true` on this Frigate.")
        print("      Chromium kiosks pointed at " + url + "/#birdseye")
        print("      can hit the Chromium MSE chunk-demuxer freeze after a few minutes.")
        print("      Two viable fixes (pick one):")
        print("        (a) keep restream: true with CHROME_VIA_JSMPEG=auto (default) or true")
        print("            (or --chrome-via-jsmpeg at install) — the kiosk-monitor extension")
        print("            injects force-jsmpeg.js so Frigate's WebUI picks its native JSMpeg")
        print("            player (" + ws_scheme + "://" + disp_host + "/live/jsmpeg/birdseye). VLC's")
        print("            rtsp://" + host + ":" + rtsp_port + "/birdseye keeps working in parallel.")
        print("        (b) set `birdseye.restream: false` on Frigate — Chromium then")
        print("            uses Frigate's JSMpeg path natively (freeze-free); trade-off is")
        print("            rtsp://" + host + ":" + rtsp_port + "/birdseye disappears (per-camera RTSP unaffected).")
        if birdseye_heartbeat is not None and float(birdseye_heartbeat) == 0.0:
            print("      TIP: For VLC RTSP on birdseye, set `birdseye.idle_heartbeat_fps: 1.0`")
            print("           (Frigate 0.17+) to avoid idle-period frame cadence gaps.")
    else:
        print("NOTE: birdseye.restream is currently `false` on this Frigate. Chromium")
        print("      kiosks pointed at " + url + "/#birdseye get the freeze-free")
        print("      JSMpeg path automatically — no kiosk-monitor flag required. If you")
        print("      also want rtsp://" + host + ":" + rtsp_port + "/birdseye for VLC, flip restream to true")
        print("      and keep CHROME_VIA_JSMPEG=auto (or true) for any Chromium instances.")
PY
)" <<<"$body" || py_rc=$?
  [ -n "$cfg_tmp" ] && rm -f "$cfg_tmp"
  [ -n "$extra_tmp" ] && rm -f "$extra_tmp"
  return "$py_rc"
}

# When the VLC+HTTP-URL guard fires for an instance, run the live
# discovery against that URL so the operator sees the actual RTSP
# candidates inline with the warning. Each unique HTTP-shaped VLC URL
# is probed at most once per --doctor invocation. Only used in the
# doctor flow; validate_runtime_config itself stays synchronous so
# startup doesn't hang on a slow Frigate.
_doctor_discover_for_vlc_urls() {
  local id mode url safe_url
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
    safe_url=$(_redact_url_credentials "$url")
    printf '\nDiscovering streams at %s …\n' "$safe_url"
    if ! discover_frigate_streams "$url"; then
      printf '  (could not auto-discover — open %s in a browser to confirm the server is reachable)\n' "$safe_url"
    fi
  done
}

# Probe each vlc instance's rtsp:// source for real (same probe the
# watchdog runs). An unreachable stream here is exactly the state that
# used to sit undetected with the desktop on screen, so the doctor calls
# it an error, not a warning.
_doctor_check_vlc_rtsp_streams() {
  local id url safe_url lc_u
  for id in "${INSTANCES[@]}"; do
    [ "${INSTANCE_MODE[$id]:-}" = "vlc" ] || continue
    url="${INSTANCE_URL[$id]:-}"
    case "$url" in rtsp://*|rtsps://*) ;; *) continue ;; esac
    safe_url=$(_redact_url_credentials "$url")
    lc_u=$(printf '%s' "$url" | tr '[:upper:]' '[:lower:]')
    case "$lc_u" in
      rtsps://*:7441/*enablesrtp*)
        doctor_warn "instance $id: UniFi Protect URL uses rtsps://...:7441/...?enableSrtp — VLC works reliably with plain rtsp://<host>:7447/<token> (switch scheme to rtsp://, port 7441 -> 7447, and drop '?enableSrtp')"
        ;;
    esac
    if ! vlc_rtsp_health_enabled; then
      if [ "${HEALTH_RTSP:-auto}" = "false" ]; then
        doctor_warn "instance $id: rtsp health probing disabled (HEALTH_RTSP=false)"
      elif [ "${HEALTH_RTSP:-auto}" = "true" ]; then
        doctor_error "instance $id: rtsp health probing unavailable (ffprobe not installed, required by HEALTH_RTSP=true)"
      else
        doctor_warn "instance $id: rtsp health probing unavailable (ffprobe not installed)"
      fi
      continue
    fi
    if wayland_placement_verify_enabled && [ "${VLC_STALL_RETRIES:-20}" -eq 0 ]; then
      doctor_warn "instance $id: VLC_STALL_RETRIES=0 with mapped-window RTSP probe skip active — a frozen VLC holding its window will not trigger RTSP re-probing"
    fi
    if probe_rtsp_url "$url"; then
      doctor_ok "instance $id: rtsp stream answers ($safe_url)"
    else
      doctor_error "instance $id: rtsp stream unreachable or delivers no video ($safe_url) — the watchdog will report source-unreachable"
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
  local val_stderr val_rc=0
  val_stderr=$(validate_runtime_config 2>&1 >/dev/null) || val_rc=$?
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
      if { [ -n "${DISPLAY_OFF_AT:-}" ] && [ -n "${DISPLAY_ON_AT:-}" ]; } \
         || { [ -n "${MQTT_HOST:-}" ] && [ "${MQTT_ALLOW_COMMANDS:-true}" = "true" ]; }; then
        if command -v wlopm >/dev/null 2>&1; then
          doctor_ok "found command: wlopm (display power control)"
        else
          doctor_warn "missing command: wlopm (needed for DISPLAY_OFF_AT/DISPLAY_ON_AT and MQTT display power on Wayland)"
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
      if [ "${#INSTANCES[@]}" -ge 2 ]; then
        if command -v wmctrl >/dev/null 2>&1; then
          doctor_ok "found command: wmctrl (X11 dual-output routing)"
        else
          doctor_warn "missing command: wmctrl (X11 dual-output window routing disabled; install wmctrl)"
        fi
        if command -v import >/dev/null 2>&1 || command -v maim >/dev/null 2>&1; then
          doctor_ok "found X11 crop helper (import/maim) for per-output freeze detection"
        else
          doctor_warn "missing import/maim (X11 multi-output freeze detection falls back to full-root xwd)"
        fi
      fi
      ;;
  esac
}

_doctor_check_chromium_binary() {
  if [ "$MODE" = "chrome" ] || { [ -n "${MODE2:-}" ] && [ "${MODE2:-}" = "chrome" ]; }; then
    local chrome
    chrome=$(chromium_binary)
    if [ -x "$chrome" ]; then
      doctor_ok "Chromium binary is executable: $chrome"
      case "$(basename "$chrome")" in
        *google-chrome*)
          doctor_warn "CHROMIUM_BIN points to branded Google Chrome ($chrome) — --load-extension was removed in Chrome 137+; use unbranded Chromium for Frigate helper/JSMpeg extension support"
          ;;
      esac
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
      labwc) ;;
      *) doctor_warn "Wayland compositor is $SESSION_COMPOSITOR; labwc window rules may not apply" ;;
    esac
  elif _detect_x11 "$GUI_UID"; then
    doctor_ok "X11 fallback session reachable: DISPLAY=$DISPLAY ($SESSION_COMPOSITOR)"
  else
    doctor_warn "no reachable Wayland or X11 graphical session detected"
  fi
}

_doctor_check_labwc_rc_xml() {
  local rc="${KIOSK_LABWC_RC_XML:-}"
  if [ -z "$rc" ]; then
    [ -n "${GUI_USER:-}" ] && [ "$GUI_USER" != "root" ] || return 0
    rc="$(gui_user_home "$GUI_USER")/.config/labwc/rc.xml"
  fi
  [ -f "$rc" ] || return 0
  if _validate_xml_file "$rc"; then
    doctor_ok "labwc rc.xml is valid XML: $rc"
  else
    doctor_error "labwc rc.xml failed XML parse: $rc (restart kiosk-monitor or run --update to heal)"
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
      [ "${INSTANCE_MODE[$id]:-}" = "vlc" ] || continue
      if [ "${INSTANCE_WINDOW_ABSENT[$id]:-}" = "yes" ]; then
        doctor_warn "instance $id (vlc) has no mapped window on any output (output '${INSTANCE_OUTPUT[$id]:-auto}' may be showing bare desktop)"
        continue
      fi
      [ -n "${INSTANCE_OUTPUT[$id]:-}" ] || continue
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
  local cfg_mode="${CHROME_VIA_JSMPEG:-auto}"
  CHROME_VIA_JSMPEG_CONFIG="$cfg_mode"
  local id mode url u host_url restream="" mp
  local chrome_count=0
  for id in "${INSTANCES[@]}"; do
    [ "${INSTANCE_MODE[$id]:-}" = "chrome" ] && chrome_count=$((chrome_count + 1))
  done
  # Classify each Chrome instance (and scan all playlist slides) for Frigate
  # origins so dual-chrome and mixed playlists scope Frigate CSS/JS strictly
  # to verified Frigate origins only.
  for id in "${INSTANCES[@]}"; do
    mode="${INSTANCE_MODE[$id]:-}"
    INSTANCE_JSMPEG[$id]="false"
    INSTANCE_JSMPEG_REASON[$id]=""
    if declare -p INSTANCE_FRIGATE_MATCHES >/dev/null 2>&1; then
      INSTANCE_FRIGATE_MATCHES[$id]=""
    fi
    if [ "$mode" != "chrome" ]; then
      INSTANCE_IS_FRIGATE[$id]="no"
      continue
    fi
    local -a _urls=()
    if declare -F _instance_playlist_urls >/dev/null 2>&1; then
      mapfile -t _urls < <(_instance_playlist_urls "$id")
    elif [ -n "${INSTANCE_URL[$id]:-}" ]; then
      _urls=( "${INSTANCE_URL[$id]}" )
    fi
    local found_frigate="no" matches_acc=""
    local -A _seen_m=()
    if [ -n "${FRIGATE_BIRDSEYE_MATCH_PATTERN:-}" ]; then
      found_frigate="yes"
      matches_acc="$FRIGATE_BIRDSEYE_MATCH_PATTERN"
    else
      for u in "${_urls[@]}"; do
        [ -n "$u" ] || continue
        local u_is_frig="no"
        if is_frigate_url "$u"; then
          u_is_frig="yes"
        elif [ "$chrome_count" -ge 2 ] || [ "${#_urls[@]}" -ge 2 ] \
             || [ "${FRIGATE_HIDE_CHROME:-false}" = "true" ] \
             || [ -n "${FRIGATE_USER:-}" ] || [ -n "${FRIGATE_DARK_MODE:-}" ] || [ -n "${FRIGATE_THEME:-}" ]; then
          host_url=$(_frigate_extract_origin "$u" || true)
          if [ -n "$host_url" ]; then
            if declare -F _frigate_verify_origin >/dev/null 2>&1; then
              _frigate_verify_origin "$host_url" && u_is_frig="yes"
            elif _frigate_api_get "$host_url" "/api/auth/first_time_login" 2 "" "" "${IGNORE_TLS_ERRORS:-false}" \
                 && [[ "$_FRIGATE_API_BODY" == *admin_first_time_login* ]]; then
              u_is_frig="yes"
            fi
          fi
        fi
        if [ "$u_is_frig" = "yes" ]; then
          found_frigate="yes"
          mp=$(derive_match_pattern "$u")
          if [ -z "${_seen_m[$mp]:-}" ]; then
            _seen_m[$mp]=1
            matches_acc+="${matches_acc:+$'\n'}${mp}"
          fi
        fi
      done
    fi
    INSTANCE_IS_FRIGATE[$id]="$found_frigate"
    if declare -p INSTANCE_FRIGATE_MATCHES >/dev/null 2>&1; then
      INSTANCE_FRIGATE_MATCHES[$id]="$matches_acc"
    fi
  done

  case "$cfg_mode" in
    true)
      CHROME_VIA_JSMPEG="true"
      CHROME_VIA_JSMPEG_RESOLVED_REASON="operator-set-true"
      for id in "${INSTANCES[@]}"; do
        if [ "${INSTANCE_MODE[$id]:-}" = "chrome" ] && [ "${INSTANCE_IS_FRIGATE[$id]:-no}" = "yes" ]; then
          INSTANCE_JSMPEG[$id]="true"
          INSTANCE_JSMPEG_REASON[$id]="operator-set-true"
        fi
      done
      log "CHROME_VIA_JSMPEG=true (operator-set) — extension will inject force-jsmpeg.js"
      return 0 ;;
    false)
      CHROME_VIA_JSMPEG="false"
      CHROME_VIA_JSMPEG_RESOLVED_REASON="operator-set-false"
      for id in "${INSTANCES[@]}"; do
        if [ "${INSTANCE_MODE[$id]:-}" = "chrome" ]; then
          INSTANCE_JSMPEG[$id]="false"
          INSTANCE_JSMPEG_REASON[$id]="operator-set-false"
        fi
      done
      log "CHROME_VIA_JSMPEG=false (operator-set) — extension MSE-bypass shim disabled"
      return 0 ;;
    auto) ;;
    *)
      CHROME_VIA_JSMPEG="false"
      CHROME_VIA_JSMPEG_RESOLVED_REASON="invalid-collapsed-to-false"
      return 0 ;;
  esac

  local target_count=0 restream_true_count=0 restream_false_count=0 probe_fail_count=0
  local -A _origin_restream=()
  for id in "${INSTANCES[@]}"; do
    mode="${INSTANCE_MODE[$id]:-}"
    [ "$mode" = "chrome" ] || continue
    local -a _urls=()
    if declare -F _instance_playlist_urls >/dev/null 2>&1; then
      mapfile -t _urls < <(_instance_playlist_urls "$id")
    elif [ -n "${INSTANCE_URL[$id]:-}" ]; then
      _urls=( "${INSTANCE_URL[$id]}" )
    fi
    local inst_targets=0 inst_true=0 inst_false=0 inst_fail=0
    local -A _seen_o=()
    for url in "${_urls[@]}"; do
      is_frigate_birdseye_url "$url" || continue
      host_url=$(_frigate_extract_origin "$url" || true)
      if [ -z "$host_url" ]; then
        inst_targets=$((inst_targets + 1))
        inst_fail=$((inst_fail + 1))
        log_instance "$id" "CHROME_VIA_JSMPEG=auto: could not parse Frigate host from URL"
        continue
      fi
      [ -n "${_seen_o[$host_url]:-}" ] && continue
      _seen_o[$host_url]=1
      inst_targets=$((inst_targets + 1))
      if [ -n "${_origin_restream[$host_url]:-}" ]; then
        restream="${_origin_restream[$host_url]}"
      elif _frigate_api_get "$host_url" "/api/config" 5; then
        restream=$(printf '%s' "$_FRIGATE_API_BODY" | _frigate_parse_birdseye_restream)
        _origin_restream[$host_url]="$restream"
      else
        log_instance "$id" "CHROME_VIA_JSMPEG=auto: /api/config probe failed for $host_url (rc=${_FRIGATE_API_CURL_RC}, http=${_FRIGATE_API_HTTP_CODE:-none})"
        restream="failed"
        _origin_restream[$host_url]="failed"
      fi
      case "$restream" in
        true)
          inst_true=$((inst_true + 1))
          log_instance "$id" "CHROME_VIA_JSMPEG=auto: Frigate at $host_url has birdseye.restream:true — enabling JSMpeg shim"
          ;;
        false)
          inst_false=$((inst_false + 1))
          log_instance "$id" "CHROME_VIA_JSMPEG=auto: Frigate at $host_url has birdseye.restream:false (no freeze risk; shim not needed)"
          ;;
        failed)
          inst_fail=$((inst_fail + 1))
          ;;
        *)
          inst_fail=$((inst_fail + 1))
          log_instance "$id" "CHROME_VIA_JSMPEG=auto: could not read birdseye.restream from $host_url/api/config"
          ;;
      esac
    done
    [ "$inst_targets" -gt 0 ] || continue
    target_count=$((target_count + inst_targets))
    restream_true_count=$((restream_true_count + inst_true))
    restream_false_count=$((restream_false_count + inst_false))
    probe_fail_count=$((probe_fail_count + inst_fail))
    if [ "$inst_true" -gt 0 ]; then
      INSTANCE_JSMPEG[$id]="true"
      INSTANCE_JSMPEG_REASON[$id]="frigate-restream-true"
    elif [ "$inst_false" -gt 0 ] && [ "$inst_fail" -eq 0 ]; then
      INSTANCE_JSMPEG[$id]="false"
      INSTANCE_JSMPEG_REASON[$id]="frigate-restream-false"
    else
      INSTANCE_JSMPEG[$id]="false"
      INSTANCE_JSMPEG_REASON[$id]="frigate-probe-failed"
    fi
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
    log "CHROME_VIA_JSMPEG=auto → false ($probe_fail_count Frigate probe(s) failed; will re-probe once reachable)"
  fi
}

# _maybe_reprobe_jsmpeg_on_reachable: closes the cold-boot CHROME_VIA_JSMPEG=auto
# race where the startup /api/config probe ran before networking came up.
# Returns 1 when the instance needs an immediate relaunch to pick up force-jsmpeg.js.
_maybe_reprobe_jsmpeg_on_reachable() {
  local id=$1
  [ "${INSTANCE_MODE[$id]:-}" = "chrome" ] || return 0
  local url="${INSTANCE_URL[$id]:-}"
  if declare -p INSTANCE_ACTIVE_URL >/dev/null 2>&1 && [ -n "${INSTANCE_ACTIVE_URL[$id]:-}" ]; then
    url="${INSTANCE_ACTIVE_URL[$id]}"
  fi
  is_frigate_birdseye_url "$url" || return 0
  [ "${INSTANCE_JSMPEG[$id]:-false}" = "true" ] && return 0
  [ "${CHROME_VIA_JSMPEG_CONFIG:-auto}" = "false" ] && return 0
  local reason="${INSTANCE_JSMPEG_REASON[$id]:-${CHROME_VIA_JSMPEG_RESOLVED_REASON:-}}"
  [ "$reason" = "frigate-probe-failed" ] || return 0
  local host_url
  host_url=$(_frigate_extract_origin "$url" || true)
  [ -n "$host_url" ] || return 0
  _frigate_api_get "$host_url" "/api/config" 5 || return 0
  local restream
  restream=$(printf '%s' "$_FRIGATE_API_BODY" | _frigate_parse_birdseye_restream)
  case "$restream" in
    true)
      INSTANCE_JSMPEG[$id]="true"
      INSTANCE_JSMPEG_REASON[$id]="frigate-restream-true"
      CHROME_VIA_JSMPEG="true"
      CHROME_VIA_JSMPEG_RESOLVED_REASON="frigate-restream-true"
      log_instance "$id" "Frigate now reachable with birdseye.restream:true — enabling JSMpeg shim and relaunching"
      return 1
      ;;
    false)
      INSTANCE_JSMPEG[$id]="false"
      INSTANCE_JSMPEG_REASON[$id]="frigate-restream-false"
      [ "${CHROME_VIA_JSMPEG_RESOLVED_REASON:-}" = "frigate-probe-failed" ] && CHROME_VIA_JSMPEG_RESOLVED_REASON="frigate-restream-false"
      log_instance "$id" "Frigate now reachable with birdseye.restream:false — JSMpeg shim not needed"
      return 0
      ;;
  esac
  return 0
}

_maybe_auto_flip_chrome_via_jsmpeg_on_freeze() {
  local id=$1
  local mode="${INSTANCE_MODE[$id]:-}"
  local url="${INSTANCE_URL[$id]:-}"
  if declare -p INSTANCE_ACTIVE_URL >/dev/null 2>&1 && [ -n "${INSTANCE_ACTIVE_URL[$id]:-}" ]; then
    url="${INSTANCE_ACTIVE_URL[$id]}"
  fi
  [ "$mode" = "chrome" ] || return 0
  is_frigate_birdseye_url "$url" || return 0
  local cur_jsmpeg="${INSTANCE_JSMPEG[$id]:-${CHROME_VIA_JSMPEG:-false}}"
  [ "$cur_jsmpeg" = "true" ] && return 0
  local cur_reason="${INSTANCE_JSMPEG_REASON[$id]:-${CHROME_VIA_JSMPEG_RESOLVED_REASON:-}}"
  if [ "$cur_reason" = "operator-set-false" ]; then
    log_instance "$id" "screen freeze on chrome+birdseye, but operator set CHROME_VIA_JSMPEG=false — skipping auto-recover"
    return 0
  fi
  local host_url
  host_url=$(_frigate_extract_origin "$url" || true)
  [ -n "$host_url" ] || return 0
  if ! _frigate_api_get "$host_url" "/api/config" 5; then
    log_instance "$id" "screen freeze on chrome+birdseye; re-probe of $host_url failed — can't auto-recover"
    return 0
  fi
  local restream
  restream=$(printf '%s' "$_FRIGATE_API_BODY" | _frigate_parse_birdseye_restream)
  if [ "$restream" = "true" ]; then
    log_instance "$id" "screen freeze on chrome+birdseye + Frigate now reports restream:true → enabling CHROME_VIA_JSMPEG; the relaunch will pick up the JSMpeg shim"
    INSTANCE_JSMPEG[$id]="true"
    INSTANCE_JSMPEG_REASON[$id]="freeze-auto-recover"
    CHROME_VIA_JSMPEG="true"
    CHROME_VIA_JSMPEG_RESOLVED_REASON="freeze-auto-recover"
  else
    log_instance "$id" "screen freeze on chrome+birdseye, but Frigate reports restream:$restream — the MSE shim wouldn't help here"
  fi
}

_doctor_check_frigate() {
  # Check config permissions when FRIGATE_PASSWORD is stored directly in CONFIG_FILE.
  if [ -n "${FRIGATE_PASSWORD:-}" ] && [ -f "$CONFIG_FILE" ] \
     && grep -q '^FRIGATE_PASSWORD=' "$CONFIG_FILE" 2>/dev/null; then
    local perms
    perms=$(stat -c %a "$CONFIG_FILE" 2>/dev/null || echo "")
    if [[ "$perms" =~ ^[0-9]+$ ]] && [ $(( 8#$perms & 8#007 )) -ne 0 ]; then
      doctor_warn "config file $CONFIG_FILE contains FRIGATE_PASSWORD and is world-readable (mode $perms) — run chmod 0640 or move credentials to a 0600 FRIGATE_CREDENTIALS_FILE"
    fi
  fi

  local id mode url origin has_vlc_birdseye="no"
  for id in "${INSTANCES[@]}"; do
    if [ "${INSTANCE_MODE[$id]:-}" = "vlc" ]; then
      case "$(printf '%s' "${INSTANCE_URL[$id]:-}" | tr '[:upper:]' '[:lower:]')" in
        rtsp*/*/birdseye|rtsp*/*/birdseye\?*) has_vlc_birdseye="yes" ;;
      esac
    fi
  done

  local -A probed_origins=()
  local -A origin_groups=()
  for id in "${INSTANCES[@]}"; do
    mode="${INSTANCE_MODE[$id]:-}"
    url="${INSTANCE_URL[$id]:-}"
    [ "$mode" = "chrome" ] || continue
    local lc_url
    lc_url=$(printf '%s' "$url" | tr '[:upper:]' '[:lower:]')
    local is_frig="no"
    if [ "${INSTANCE_IS_FRIGATE[$id]:-}" = "yes" ] || is_frigate_url "$url"; then
      is_frig="yes"
    else
      case "$lc_url" in */birdseye|*/birdseye\?*|*/birdseye/*) is_frig="yes" ;; esac
    fi
    [ "$is_frig" = "yes" ] || continue

    origin=$(_frigate_extract_origin "$url" || true)
    if [ -n "$origin" ] && [ -z "${probed_origins[$origin]:-}" ]; then
      probed_origins[$origin]="done"
      if _frigate_api_get "$origin" "/api/config" 5; then
        local cfg_json="$_FRIGATE_API_BODY" auth_used="$_FRIGATE_API_AUTH_USED"
        local ver_str=""
        if _frigate_api_get "$origin" "/api/version" 3; then
          ver_str=$(printf '%s' "$_FRIGATE_API_BODY" | tr -d '\r\n' | head -c 64)
        fi
        local prof_json=""
        if [ "$auth_used" = "yes" ] && _frigate_api_get "$origin" "/api/profile" 3; then
          prof_json="$_FRIGATE_API_BODY"
        fi
        local cfg_tmp prof_tmp=""
        cfg_tmp=$(mktemp)
        printf '%s' "$cfg_json" > "$cfg_tmp"
        if [ -n "$prof_json" ]; then
          prof_tmp=$(mktemp)
          printf '%s' "$prof_json" > "$prof_tmp"
        fi
        local summary_out
        summary_out=$(KM_VER="$ver_str" KM_CFG="$cfg_tmp" KM_PROF="$prof_tmp" python3 - <<'PY' 2>/dev/null
import json, os

try:
    with open(os.environ["KM_CFG"], "r", encoding="utf-8", errors="replace") as fh:
        cfg = json.load(fh)
except Exception:
    raise SystemExit(1)

if not isinstance(cfg, dict):
    raise SystemExit(1)

ver = (os.environ.get("KM_VER") or cfg.get("version") or "unknown").strip()
auth = cfg.get("auth") if isinstance(cfg.get("auth"), dict) else {}
bs = cfg.get("birdseye") if isinstance(cfg.get("birdseye"), dict) else {}
cams = cfg.get("cameras") if isinstance(cfg.get("cameras"), dict) else {}
groups = cfg.get("camera_groups") if isinstance(cfg.get("camera_groups"), dict) else {}
group_names = sorted(groups.keys())

auth_str = "on" if auth.get("enabled") else "off"
bs_en = "on" if bs.get("enabled") else "off"
bs_mode = bs.get("mode", "?")
bs_restream = "true" if bs.get("restream") else "false"
bs_w = bs.get("width", "?")
bs_h = bs.get("height", "?")
hb = bs.get("idle_heartbeat_fps")
hb_str = str(hb) if hb is not None else "n/a"

restricted = "no"
prof_path = os.environ.get("KM_PROF", "")
if prof_path:
    try:
        with open(prof_path, "r", encoding="utf-8", errors="replace") as fh:
            prof = json.load(fh)
        if isinstance(prof, dict):
            role = prof.get("role", "")
            allowed = prof.get("allowed_cameras")
            if role != "admin" and isinstance(allowed, list) and len(allowed) < len(cams):
                restricted = "yes"
    except Exception:
        pass

print(f"OK\tv{ver} (auth={auth_str}, birdseye={bs_en}/{bs_mode} {bs_w}x{bs_h} restream={bs_restream} idle_heartbeat_fps={hb_str}, {len(cams)} cameras, {len(group_names)} groups)")
print("GROUPS\t" + ",".join(group_names))
print("RESTREAM\t" + bs_restream)
print("HEARTBEAT\t" + hb_str)
print("RESTRICTED\t" + restricted)
PY
        ) || summary_out=""
        rm -f "$cfg_tmp" ${prof_tmp:+"$prof_tmp"}
        if [ -n "$summary_out" ]; then
          local s_ok s_groups s_restream s_hb s_restricted
          s_ok=$(awk -F'\t' '$1=="OK"{print $2; exit}' <<<"$summary_out")
          s_groups=$(awk -F'\t' '$1=="GROUPS"{print $2; exit}' <<<"$summary_out")
          s_restream=$(awk -F'\t' '$1=="RESTREAM"{print $2; exit}' <<<"$summary_out")
          s_hb=$(awk -F'\t' '$1=="HEARTBEAT"{print $2; exit}' <<<"$summary_out")
          s_restricted=$(awk -F'\t' '$1=="RESTRICTED"{print $2; exit}' <<<"$summary_out")
          origin_groups[$origin]="$s_groups"
          [ -n "$s_ok" ] && doctor_ok "Frigate $s_ok reachable at $origin"
          if [ "$s_restricted" = "yes" ] && is_frigate_birdseye_url "$url"; then
            doctor_warn "Frigate user '$FRIGATE_USER' has a camera-restricted role — Frigate 0.17+ hides Birdseye unless the role has access to all cameras (use viewer or admin role)"
          fi
          if [ "$has_vlc_birdseye" = "yes" ] && [ "$s_restream" = "true" ] && { [ "$s_hb" = "0" ] || [ "$s_hb" = "0.0" ]; }; then
            doctor_warn "Frigate at $origin has birdseye.idle_heartbeat_fps=$s_hb with VLC on RTSP birdseye — set idle_heartbeat_fps: 1.0 (Frigate 0.17+) to avoid idle cadence stalls"
          fi
        fi
      else
        if [ "$_FRIGATE_API_CURL_RC" -eq 60 ]; then
          doctor_warn "Frigate at $origin failed TLS verification (self-signed cert on :8971?) — set IGNORE_TLS_ERRORS=true or install the Frigate CA cert"
        elif [ "$_FRIGATE_API_HTTP_CODE" = "401" ]; then
          doctor_warn "Frigate at $origin returned HTTP 401 (auth required) — set FRIGATE_USER/FRIGATE_PASSWORD (or FRIGATE_CREDENTIALS_FILE), or use internal port 5000"
        fi
      fi
    fi

    # URL syntax trap warnings
    local group_hint=""
    if [ -n "$origin" ] && [ -n "${origin_groups[$origin]:-}" ]; then
      group_hint=" (available groups: ${origin_groups[$origin]})"
    fi
    case "$url" in
      *\#Birdseye*|*\#BIRDSEYE*)
        doctor_warn "instance $id: URL uses uppercase '#Birdseye' — Frigate's Live.tsx route check is case-sensitive; use lowercase '/#birdseye'"
        ;;
    esac
    case "$lc_url" in
      *\?birdseye|*\?birdseye=*|*\?birdseye\&*|*\&birdseye|*\&birdseye=*|*\&birdseye\&*)
        doctor_warn "instance $id: URL uses '?birdseye' which Frigate 0.14–0.18 ignores — use '${origin:-http://<host>}/#birdseye' (dedicated Birdseye) or '${origin:-http://<host>}/?group=<Name>'${group_hint}"
        ;;
      */birdseye|*/birdseye\?*|*/birdseye/*)
        doctor_warn "instance $id: URL path '/birdseye' is not a Frigate route (redirects to All Cameras) — use '${origin:-http://<host>}/#birdseye' instead${group_hint}"
        ;;
    esac

    # Check on-disk extension manifest drift vs resolved CHROME_VIA_JSMPEG.
    if is_frigate_birdseye_url "$url"; then
      local ext_manifest="${INSTANCE_PROFILE_DIR[$id]:-}/frigate-helper/manifest.json"
      if [ -f "$ext_manifest" ]; then
        local resolved_jsmpeg="${INSTANCE_JSMPEG[$id]:-${CHROME_VIA_JSMPEG:-false}}"
        local on_disk_jsmpeg="false"
        grep -q 'force-jsmpeg.js' "$ext_manifest" 2>/dev/null && on_disk_jsmpeg="true"
        if [ "$resolved_jsmpeg" = "true" ] && [ "$on_disk_jsmpeg" != "true" ]; then
          doctor_warn "instance $id: on-disk extension manifest.json lacks force-jsmpeg.js even though CHROME_VIA_JSMPEG resolved to true (cold-boot race?) — restart kiosk-monitor to regenerate"
        fi
      fi
    fi
  done

  # VLC-only Birdseye rigs also benefit from Frigate /api/config checks
  # (version + idle_heartbeat_fps + multi-viewport FIFO desync advice).
  for id in "${INSTANCES[@]}"; do
    [ "${INSTANCE_MODE[$id]:-}" = "vlc" ] || continue
    url="${INSTANCE_URL[$id]:-}"
    case "$(printf '%s' "$url" | tr '[:upper:]' '[:lower:]')" in
      rtsp*/*/birdseye|rtsp*/*/birdseye\?*) ;;
      *) continue ;;
    esac
    local vlc_host="" cand_origin="" probed_vlc="no"
    vlc_host=$(python3 - "$url" <<'PY_HOST' 2>/dev/null || true
import sys
from urllib.parse import urlsplit
p = urlsplit(sys.argv[1])
h = p.hostname or ""
if ":" in h and not h.startswith("["):
    h = f"[{h}]"
print(h)
PY_HOST
    )
    [ -n "$vlc_host" ] || continue
    local already_seen="no" _po
    for _po in "${!probed_origins[@]}"; do
      case "$_po" in
        "http://${vlc_host}"|"http://${vlc_host}:"*|"https://${vlc_host}"|"https://${vlc_host}:"*)
          already_seen="yes"; break ;;
      esac
    done
    [ "$already_seen" = "yes" ] && continue
    local -a vlc_origins=( "http://${vlc_host}:5000" )
    if [ "${IGNORE_TLS_ERRORS:-false}" = "true" ] || [ -n "${FRIGATE_USER:-}" ]; then
      vlc_origins+=( "https://${vlc_host}:8971" )
    fi
    for cand_origin in "${vlc_origins[@]}"; do
      [ -z "${probed_origins[$cand_origin]:-}" ] || continue
      if _frigate_api_get "$cand_origin" "/api/config" 5; then
        probed_origins[$cand_origin]="done"
        probed_vlc="yes"
        local vcfg_tmp vver="" vs_out="" vs_ok="" vs_restream="" vs_hb=""
        vcfg_tmp=$(mktemp)
        printf '%s' "$_FRIGATE_API_BODY" > "$vcfg_tmp"
        if _frigate_api_get "$cand_origin" "/api/version" 3; then
          vver=$(printf '%s' "$_FRIGATE_API_BODY" | tr -d '\r\n' | head -c 64)
        fi
        vs_out=$(KM_VER="$vver" KM_CFG="$vcfg_tmp" python3 - <<'PY_VFRIG' 2>/dev/null
import json, os
with open(os.environ["KM_CFG"], "r", encoding="utf-8", errors="replace") as fh:
    cfg = json.load(fh)
if not isinstance(cfg, dict):
    raise SystemExit(1)
ver = (os.environ.get("KM_VER") or cfg.get("version") or "unknown").strip()
bs = cfg.get("birdseye") if isinstance(cfg.get("birdseye"), dict) else {}
hb = bs.get("idle_heartbeat_fps")
hb_str = str(hb) if hb is not None else "n/a"
bs_restream = "true" if bs.get("restream") else "false"
print(f"OK\tv{ver} (birdseye={bs.get('mode','?')} {bs.get('width','?')}x{bs.get('height','?')} restream={bs_restream} idle_heartbeat_fps={hb_str})")
print("RESTREAM\t" + bs_restream)
print("HEARTBEAT\t" + hb_str)
PY_VFRIG
        ) || vs_out=""
        rm -f "$vcfg_tmp"
        if [ -n "$vs_out" ]; then
          vs_ok=$(awk -F'\t' '$1=="OK"{print $2; exit}' <<<"$vs_out")
          vs_restream=$(awk -F'\t' '$1=="RESTREAM"{print $2; exit}' <<<"$vs_out")
          vs_hb=$(awk -F'\t' '$1=="HEARTBEAT"{print $2; exit}' <<<"$vs_out")
          [ -n "$vs_ok" ] && doctor_ok "Frigate $vs_ok reachable at $cand_origin"
          if [ "$vs_restream" = "true" ] && { [ "$vs_hb" = "0" ] || [ "$vs_hb" = "0.0" ]; }; then
            doctor_warn "Frigate at $cand_origin has birdseye.idle_heartbeat_fps=$vs_hb with VLC on RTSP birdseye — set idle_heartbeat_fps: 1.0 (Frigate 0.17+) to avoid idle cadence stalls"
          fi
          if [ "$vs_restream" = "true" ]; then
            doctor_ok "instance $id: multi-viewport tip — if multiple displays share /birdseye RTSP and turn green/pink, deploy contrib/frigate-birdseye-watchdog.sh on the Frigate host"
          fi
        fi
        break
      fi
    done
    [ "$probed_vlc" = "yes" ] || debug "doctor: could not reach Frigate HTTP API for VLC birdseye host $vlc_host"
  done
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
    [ "$mode" = "chrome" ] || continue
    while IFS= read -r url; do
      if is_frigate_birdseye_url "$url"; then
        is_birdseye_chrome="yes"
        break 2
      fi
    done < <(_instance_playlist_urls "$id")
  done
  [ "$is_birdseye_chrome" = "yes" ] || return 0
  case "${CHROME_VIA_JSMPEG_RESOLVED_REASON:-}" in
    operator-set-true|frigate-restream-true)
      doctor_ok "Chromium + Frigate Birdseye: extension JSMpeg shim active (CHROME_VIA_JSMPEG=true) — MSE chunk-demuxer freeze bypassed"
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

# ======================================================================
# Safe pull-based remote config sync (zero source/eval, strict allowlist)
# ======================================================================
_expand_remote_config_url() {
  local raw="${1:-${REMOTE_CONFIG_URL:-}}"
  [ -n "$raw" ] || return 1
  local allow_http
  allow_http=$(printf '%s' "${REMOTE_CONFIG_ALLOW_INSECURE_HTTP:-false}" | tr '[:upper:]' '[:lower:]')
  local eff="$raw"
  if [[ "$eff" == *"{hostname}"* ]]; then
    local host=""
    host=$(hostname -s 2>/dev/null || hostname 2>/dev/null || echo "")
    host=$(printf '%s' "$host" | tr -cd 'A-Za-z0-9._-')
    host="${host#-}"
    if [ -z "$host" ] || ! [[ "$host" =~ ^[A-Za-z0-9._-]+$ ]]; then
      echo "remote-config: unable to sanitize hostname for {hostname} expansion" >&2
      return 1
    fi
    eff="${eff//\{hostname\}/$host}"
  fi
  if ! _url_is_safe_arg "$eff"; then
    echo "remote-config: URL contains unsafe characters or leading '-'" >&2
    return 1
  fi
  case "$eff" in
    https://*) ;;
    http://*)
      if [ "$allow_http" != "true" ]; then
        echo "remote-config: rejecting plain http:// URL (HTTPS required unless REMOTE_CONFIG_ALLOW_INSECURE_HTTP=true)" >&2
        return 1
      fi
      ;;
    *)
      echo "remote-config: unsupported URL scheme (only https:// allowed by default)" >&2
      return 1
      ;;
  esac
  printf '%s\n' "$eff"
}

# _parse_remote_config: strict Python 3 stdlib parser for remote config payloads
# (flat KEY=VALUE literal subset OR flat JSON object). Enforces an explicit
# allowlist ONLY, rejects shell metacharacters / disallowed URL schemes, and
# emits sorted NUL-delimited key\0val\0 pairs to stdout.
_parse_remote_config() {
  local payload_file=$1
  [ -r "$payload_file" ] || return 1
  local base_m1="${LOCAL_BASE_MODE:-${MODE:-chrome}}"
  local base_m2="${LOCAL_BASE_MODE2:-${MODE2:-}}"
  KM_LOCAL_MODE="$base_m1" KM_LOCAL_MODE2="$base_m2" \
  python3 - "$payload_file" <<'PY'
import json, os, re, sys

ALLOWLIST = {
    "MODE", "URL", "OUTPUT", "FORCE_RESOLUTION", "FORCE_ROTATION",
    "MODE2", "URL2", "OUTPUT2", "FORCE_RESOLUTION_2", "FORCE_ROTATION_2",
    "URL_LIST", "URL_LIST_2", "URL_ROTATE_INTERVAL", "URL_ROTATE_INTERVAL_2",
    "CHROME_SCALE", "CHROME_VIA_JSMPEG",
    "FRIGATE_BIRDSEYE_AUTO_FILL", "FRIGATE_HIDE_CHROME",
    "FRIGATE_BIRDSEYE_WIDTH", "FRIGATE_BIRDSEYE_HEIGHT", "FRIGATE_BIRDSEYE_MARGIN",
    "FRIGATE_DARK_MODE", "FRIGATE_THEME",
    "VLC_LOOP", "VLC_NO_AUDIO", "VLC_NETWORK_CACHING", "VLC_RTSP_HARDENING",
    "VLC_CLOCK_JITTER", "VLC_CLOCK_SYNCHRO",
    "HEALTH_INTERVAL", "HEALTH_ACCEPT_AUTH_REQUIRED",
    "STALL_RETRIES", "VLC_STALL_RETRIES", "CORRUPT_DETECT", "CORRUPT_RETRIES", "HEALTH_RETRIES", "SCREEN_DELAY",
    "INSTANCE_MAX_MEM_MB", "RESTART_SCHEDULE", "DISPLAY_OFF_AT", "DISPLAY_ON_AT",
}

MAX_BYTES = 65536
CTRL_RE = re.compile(r"[\x00-\x1f\x7f]")
SHELL_DANGER_RE = re.compile(r"\$\(|\$\{|`")
UNQUOTED_META_RE = re.compile(r"[;|&><]")
KEY_RE = re.compile(r"^[A-Z][A-Z0-9_]*$")
OUTPUT_RE = re.compile(r"^[A-Za-z0-9._-]+$")
RES_RE = re.compile(r"^[0-9]{2,5}x[0-9]{2,5}(@[0-9]+(\.[0-9]+)?)?$")
HHMM_RE = re.compile(r"^([01][0-9]|2[0-3]):[0-5][0-9]$")
THEME_RE = re.compile(r"^[A-Za-z0-9 _-]{0,32}$")
CHROME_URL_RE = re.compile(r"^https?://[^\s]+$", re.I)
VLC_URL_RE = re.compile(r"^(rtsp|rtsps|rtmp|rtmps|http|https|udp)://[^\s]+$", re.I)

VALID_ROTATIONS = {
    "", "normal", "90", "180", "270",
    "flipped", "flipped-90", "flipped-180", "flipped-270",
}

def fail(msg):
    print(f"remote-config: {msg}", file=sys.stderr)
    sys.exit(1)

with open(sys.argv[1], "rb") as fh:
    raw_bytes = fh.read(MAX_BYTES + 1)

if len(raw_bytes) > MAX_BYTES:
    fail(f"payload exceeds maximum size of {MAX_BYTES} bytes")
if b"\x00" in raw_bytes:
    fail("payload contains NUL byte")

try:
    text = raw_bytes.decode("utf-8")
except UnicodeDecodeError:
    fail("payload is not valid UTF-8")

stripped_all = text.lstrip()
raw_pairs = {}

if stripped_all.startswith("{"):
    try:
        obj = json.loads(text)
    except json.JSONDecodeError as exc:
        fail(f"invalid JSON payload: {exc}")
    if not isinstance(obj, dict):
        fail("JSON payload must be a flat object")
    for k, v in obj.items():
        if not isinstance(k, str) or not KEY_RE.match(k):
            fail(f"invalid key name {k!r}")
        if v is None:
            sv = ""
        elif isinstance(v, bool):
            sv = "true" if v else "false"
        elif isinstance(v, (int, float)):
            sv = str(v)
        elif isinstance(v, str):
            sv = v
        else:
            fail(f"nested or unsupported JSON value for key {k}")
        if CTRL_RE.search(sv) or SHELL_DANGER_RE.search(sv):
            fail(f"forbidden control character or shell expansion in key {k}")
        raw_pairs[k] = sv
else:
    for lineno, raw_line in enumerate(text.splitlines(), 1):
        line = raw_line.strip()
        if not line or line.startswith("#"):
            continue
        if "=" not in line:
            fail(f"syntax error at line {lineno}: expected KEY=VALUE")
        k, rhs = line.split("=", 1)
        k = k.strip()
        if not KEY_RE.match(k):
            fail(f"invalid key name at line {lineno}: {k!r}")
        rhs = rhs.lstrip(" \t")
        if rhs.startswith("'"):
            end = rhs.find("'", 1)
            if end == -1:
                fail(f"unterminated single-quoted string for {k} at line {lineno}")
            val = rhs[1:end]
            tail = rhs[end + 1:].strip()
            if tail and not tail.startswith("#"):
                fail(f"unexpected trailing tokens for {k} at line {lineno}")
        elif rhs.startswith('"'):
            out_chars = []
            i = 1
            closed = False
            while i < len(rhs):
                ch = rhs[i]
                if ch == "\\" and i + 1 < len(rhs) and rhs[i + 1] in ('"', "\\"):
                    out_chars.append(rhs[i + 1])
                    i += 2
                    continue
                if ch == '"':
                    closed = True
                    i += 1
                    break
                out_chars.append(ch)
                i += 1
            if not closed:
                fail(f"unterminated double-quoted string for {k} at line {lineno}")
            tail = rhs[i:].strip()
            if tail and not tail.startswith("#"):
                fail(f"unexpected trailing tokens for {k} at line {lineno}")
            val = "".join(out_chars)
        else:
            val = rhs.rstrip(" \t")
            if UNQUOTED_META_RE.search(val):
                fail(f"disallowed unquoted shell metacharacter in {k} at line {lineno}")
        if CTRL_RE.search(val) or SHELL_DANGER_RE.search(val):
            fail(f"forbidden control character or shell expansion in {k} at line {lineno}")
        raw_pairs[k] = val

accepted = {}
for k, v in raw_pairs.items():
    if k not in ALLOWLIST:
        print(f"remote-config: rejected disallowed key '{k}'", file=sys.stderr)
        continue
    accepted[k] = v

def check_url(key_name, u, mode):
    if not u:
        return ""
    if u.startswith("-") or re.search(r"\s", u) or CTRL_RE.search(u):
        fail(f"unsafe URL in {key_name}")
    pat = VLC_URL_RE if mode == "vlc" else CHROME_URL_RE
    if not pat.match(u):
        fail(f"disallowed URL scheme in {key_name} for mode={mode}")
    scheme, sep, rest = u.partition("://")
    return scheme.lower() + sep + rest

def check_uint(key_name, val, lo, hi, allow_empty=False):
    if allow_empty and val == "":
        return
    if not re.fullmatch(r"[0-9]+", val):
        fail(f"invalid integer for {key_name}: {val!r}")
    iv = int(val)
    if iv < lo or iv > hi:
        fail(f"value out of range for {key_name}: {iv} (expected {lo}..{hi})")

eff_mode1 = accepted.get("MODE", os.environ.get("KM_LOCAL_MODE", "chrome")).lower()
if eff_mode1 == "chromium":
    eff_mode1 = "chrome"
eff_mode2 = accepted.get("MODE2", os.environ.get("KM_LOCAL_MODE2", "")).lower()
if eff_mode2 == "chromium":
    eff_mode2 = "chrome"

for k, v in accepted.items():
    vl = v.lower()
    if k == "MODE":
        if vl not in ("chrome", "chromium", "vlc"):
            fail(f"invalid MODE: {v!r}")
    elif k == "MODE2":
        if vl not in ("", "chrome", "chromium", "vlc"):
            fail(f"invalid MODE2: {v!r}")
    elif k == "URL":
        if not v:
            fail("URL cannot be empty")
        accepted[k] = check_url(k, v, eff_mode1)
    elif k == "URL2":
        if v:
            accepted[k] = check_url(k, v, eff_mode2 or "chrome")
    elif k in ("URL_LIST", "URL_LIST_2"):
        if v:
            m = eff_mode1 if k == "URL_LIST" else (eff_mode2 or "chrome")
            entries = [p.strip() for p in v.split("|") if p.strip()]
            if not entries:
                fail(f"{k} contains no URLs")
            accepted[k] = "|".join(check_url(k, entry, m) for entry in entries)
    elif k in ("OUTPUT", "OUTPUT2"):
        if v and not OUTPUT_RE.match(v):
            fail(f"invalid output name for {k}: {v!r}")
    elif k in ("FORCE_RESOLUTION", "FORCE_RESOLUTION_2"):
        if v and not RES_RE.match(v):
            fail(f"invalid resolution for {k}: {v!r}")
    elif k in ("FORCE_ROTATION", "FORCE_ROTATION_2"):
        if v not in VALID_ROTATIONS:
            fail(f"invalid rotation for {k}: {v!r}")
    elif k == "CHROME_SCALE":
        if v:
            if not re.fullmatch(r"[0-9]+(\.[0-9]+)?", v):
                fail(f"invalid CHROME_SCALE: {v!r}")
            fv = float(v)
            if fv <= 0.0 or fv > 10.0:
                fail(f"CHROME_SCALE out of range: {v!r}")
    elif k in ("CHROME_VIA_JSMPEG", "VLC_RTSP_HARDENING", "CORRUPT_DETECT"):
        if vl not in ("auto", "true", "false"):
            fail(f"invalid tristate for {k}: {v!r}")
        accepted[k] = vl
    elif k == "FRIGATE_BIRDSEYE_AUTO_FILL":
        if vl not in ("", "true", "false"):
            fail(f"invalid FRIGATE_BIRDSEYE_AUTO_FILL: {v!r}")
    elif k in ("FRIGATE_HIDE_CHROME", "VLC_LOOP", "VLC_NO_AUDIO", "HEALTH_ACCEPT_AUTH_REQUIRED"):
        if vl not in ("true", "false"):
            fail(f"invalid boolean for {k}: {v!r}")
    elif k == "FRIGATE_DARK_MODE":
        if vl not in ("", "none", "light", "dark", "system"):
            fail(f"invalid FRIGATE_DARK_MODE: {v!r}")
    elif k == "FRIGATE_THEME":
        if not THEME_RE.match(v):
            fail(f"invalid FRIGATE_THEME: {v!r}")
    elif k == "VLC_CLOCK_SYNCHRO":
        if v not in ("-1", "0", "1"):
            fail(f"invalid VLC_CLOCK_SYNCHRO: {v!r}")
    elif k in ("RESTART_SCHEDULE", "DISPLAY_OFF_AT", "DISPLAY_ON_AT"):
        if v and not HHMM_RE.match(v):
            fail(f"invalid HH:MM for {k}: {v!r}")
    elif k in ("URL_ROTATE_INTERVAL", "URL_ROTATE_INTERVAL_2"):
        check_uint(k, v, 0, 86400)
    elif k in ("FRIGATE_BIRDSEYE_WIDTH", "FRIGATE_BIRDSEYE_HEIGHT"):
        check_uint(k, v, 320, 16384, allow_empty=True)
    elif k == "FRIGATE_BIRDSEYE_MARGIN":
        check_uint(k, v, 0, 2000)
    elif k == "VLC_NETWORK_CACHING":
        check_uint(k, v, 0, 60000, allow_empty=True)
    elif k == "VLC_CLOCK_JITTER":
        check_uint(k, v, 0, 60000)
    elif k == "HEALTH_INTERVAL":
        check_uint(k, v, 5, 3600)
    elif k in ("STALL_RETRIES", "VLC_STALL_RETRIES", "CORRUPT_RETRIES"):
        check_uint(k, v, 0, 10000)
    elif k == "HEALTH_RETRIES":
        check_uint(k, v, 1, 1000)
    elif k == "SCREEN_DELAY":
        check_uint(k, v, 0, 86400)
    elif k == "INSTANCE_MAX_MEM_MB":
        check_uint(k, v, 0, 131072)

out = sys.stdout.buffer
for k in sorted(accepted.keys()):
    out.write(k.encode("utf-8") + b"\x00" + accepted[k].encode("utf-8") + b"\x00")
PY
}

_apply_remote_parsed_file() {
  local parsed_file=$1
  [ -r "$parsed_file" ] || return 1
  local _rk _rv
  while IFS= read -r -d '' _rk && IFS= read -r -d '' _rv; do
    case "$_rk" in
      MODE)                         MODE="$_rv" ;;
      URL)                          URL="$_rv" ;;
      OUTPUT)                       OUTPUT="$_rv" ;;
      FORCE_RESOLUTION)             FORCE_RESOLUTION="$_rv" ;;
      FORCE_ROTATION)               FORCE_ROTATION="$_rv" ;;
      MODE2)                        MODE2="$_rv" ;;
      URL2)                         URL2="$_rv" ;;
      OUTPUT2)                      OUTPUT2="$_rv" ;;
      FORCE_RESOLUTION_2)           FORCE_RESOLUTION_2="$_rv" ;;
      FORCE_ROTATION_2)             FORCE_ROTATION_2="$_rv" ;;
      URL_LIST)                     URL_LIST="$_rv" ;;
      URL_LIST_2)                   URL_LIST_2="$_rv" ;;
      URL_ROTATE_INTERVAL)          URL_ROTATE_INTERVAL="$_rv" ;;
      URL_ROTATE_INTERVAL_2)        URL_ROTATE_INTERVAL_2="$_rv" ;;
      CHROME_SCALE)                 CHROME_SCALE="$_rv" ;;
      CHROME_VIA_JSMPEG)            CHROME_VIA_JSMPEG="$_rv" ;;
      FRIGATE_BIRDSEYE_AUTO_FILL)   FRIGATE_BIRDSEYE_AUTO_FILL="$_rv" ;;
      FRIGATE_HIDE_CHROME)          FRIGATE_HIDE_CHROME="$_rv" ;;
      FRIGATE_BIRDSEYE_WIDTH)       FRIGATE_BIRDSEYE_WIDTH="$_rv" ;;
      FRIGATE_BIRDSEYE_HEIGHT)      FRIGATE_BIRDSEYE_HEIGHT="$_rv" ;;
      FRIGATE_BIRDSEYE_MARGIN)      FRIGATE_BIRDSEYE_MARGIN="$_rv" ;;
      FRIGATE_DARK_MODE)            FRIGATE_DARK_MODE="$_rv" ;;
      FRIGATE_THEME)                FRIGATE_THEME="$_rv" ;;
      VLC_LOOP)                     VLC_LOOP="$_rv" ;;
      VLC_NO_AUDIO)                 VLC_NO_AUDIO="$_rv" ;;
      VLC_NETWORK_CACHING)          VLC_NETWORK_CACHING="$_rv" ;;
      VLC_RTSP_HARDENING)           VLC_RTSP_HARDENING="$_rv" ;;
      VLC_CLOCK_JITTER)             VLC_CLOCK_JITTER="$_rv" ;;
      VLC_CLOCK_SYNCHRO)            VLC_CLOCK_SYNCHRO="$_rv" ;;
      HEALTH_INTERVAL)              HEALTH_INTERVAL="$_rv" ;;
      HEALTH_ACCEPT_AUTH_REQUIRED)  HEALTH_ACCEPT_AUTH_REQUIRED="$_rv" ;;
      STALL_RETRIES)                STALL_RETRIES="$_rv" ;;
      VLC_STALL_RETRIES)            VLC_STALL_RETRIES="$_rv" ;;
      CORRUPT_DETECT)               CORRUPT_DETECT="$_rv" ;;
      CORRUPT_RETRIES)              CORRUPT_RETRIES="$_rv" ;;
      HEALTH_RETRIES)               HEALTH_RETRIES="$_rv" ;;
      SCREEN_DELAY)                 SCREEN_DELAY="$_rv" ;;
      INSTANCE_MAX_MEM_MB)          INSTANCE_MAX_MEM_MB="$_rv" ;;
      RESTART_SCHEDULE)             RESTART_SCHEDULE="$_rv" ;;
      DISPLAY_OFF_AT)               DISPLAY_OFF_AT="$_rv" ;;
      DISPLAY_ON_AT)                DISPLAY_ON_AT="$_rv" ;;
    esac
  done < "$parsed_file"
  return 0
}

_remote_config_cache_dir() {
  if [ -n "${PROFILE_PERSIST_ROOT:-}" ]; then
    printf '%s\n' "${PROFILE_PERSIST_ROOT%/}"
  elif [ -n "${PROFILE_ROOT:-}" ]; then
    printf '%s\n' "${PROFILE_ROOT%/}"
  else
    printf '%s/.local/share/kiosk-monitor\n' "$(gui_user_home "${GUI_USER:-${USER:-}}")"
  fi
}

_remote_config_atomic_write() {
  local target=$1 content_file=$2
  local dir tmp
  dir=$(dirname "$target")
  mkdir -p "$dir" 2>/dev/null || return 1
  tmp=$(mktemp "${dir}/.km-rc.XXXXXX" 2>/dev/null) || return 1
  cp "$content_file" "$tmp" 2>/dev/null || { rm -f "$tmp"; return 1; }
  chmod 0600 "$tmp" 2>/dev/null || true
  if [ "${EUID:-$(id -u)}" -eq 0 ] && [ -n "${GUI_USER:-}" ] && [ "$GUI_USER" != "root" ]; then
    chown "$GUI_USER":"$GUI_USER" "$tmp" 2>/dev/null || true
  fi
  mv -f "$tmp" "$target" 2>/dev/null || { rm -f "$tmp"; return 1; }
  return 0
}

_remote_config_write_meta() {
  local cache_dir=$1 status=$2 source=$3 last_sync=$4 hash=$5 red_url=$6
  local tmp
  tmp=$(mktemp) || return 1
  {
    printf 'STATUS=%s\n' "$status"
    printf 'SOURCE=%s\n' "$source"
    printf 'LAST_SYNC=%s\n' "$last_sync"
    printf 'HASH=%s\n' "$hash"
    printf 'URL=%s\n' "$red_url"
  } > "$tmp"
  _remote_config_atomic_write "${cache_dir%/}/remote-config.meta" "$tmp" || true
  rm -f "$tmp"
}

_REMOTE_NEW_ETAG=""
_REMOTE_NEW_LM=""
_REMOTE_LAST_EFF_URL=""

_remote_config_verify_sha256() {
  local file=$1
  local expected
  expected=$(printf '%s' "${REMOTE_CONFIG_SHA256:-}" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]')
  [ -n "$expected" ] || return 0
  if ! [[ "$expected" =~ ^[0-9a-f]{64}$ ]]; then
    log "Remote config error: REMOTE_CONFIG_SHA256 is not a valid 64-char hex digest."
    return 1
  fi
  local actual
  actual=$(sha256sum "$file" 2>/dev/null | awk '{print $1}' | tr '[:upper:]' '[:lower:]')
  if [ "$actual" != "$expected" ]; then
    log "Remote config error: SHA256 mismatch (expected ${expected:0:12}…, got ${actual:0:12}…)."
    return 1
  fi
  return 0
}

# _remote_config_fetch_and_validate:
#   Returns: 0 = fetched + verified + parsed + subshell-validated
#            3 = HTTP 304 Not Modified
#            1 = transport / integrity / parse / validation failure
_remote_config_fetch_and_validate() {
  local cache_dir=$1 parsed_out=$2 raw_out=$3
  _REMOTE_NEW_ETAG=""
  _REMOTE_NEW_LM=""
  local eff_url
  if ! eff_url=$(_expand_remote_config_url "${REMOTE_CONFIG_URL:-}" 2>&1); then
    log "Remote config rejected: $eff_url"
    return 1
  fi
  _REMOTE_LAST_EFF_URL="$eff_url"
  REMOTE_CONFIG_LAST_URL=$(_redact_url_credentials "$eff_url")

  local allow_http proto_spec
  allow_http=$(printf '%s' "${REMOTE_CONFIG_ALLOW_INSECURE_HTTP:-false}" | tr '[:upper:]' '[:lower:]')
  if [ "$allow_http" = "true" ]; then
    proto_spec="=http,https"
  else
    proto_spec="=https"
  fi

  local etag_file="${cache_dir%/}/remote-config.etag"
  local prev_etag="" prev_lm=""
  if [ -r "$etag_file" ]; then
    prev_etag=$(awk -F= '$1=="ETAG"{sub(/^[^=]*=/,""); print; exit}' "$etag_file" 2>/dev/null || true)
    prev_lm=$(awk -F= '$1=="LAST_MODIFIED"{sub(/^[^=]*=/,""); print; exit}' "$etag_file" 2>/dev/null || true)
  fi

  local cfg_stdin=""
  if [ -n "$prev_etag" ]; then
    cfg_stdin+="header = \"If-None-Match: $(_curl_cfg_escape "$prev_etag")\""$'\n'
  fi
  if [ -n "$prev_lm" ]; then
    cfg_stdin+="header = \"If-Modified-Since: $(_curl_cfg_escape "$prev_lm")\""$'\n'
  fi
  if [ -n "${REMOTE_CONFIG_AUTH_FILE:-}" ]; then
    if [ ! -r "$REMOTE_CONFIG_AUTH_FILE" ]; then
      log "Remote config error: REMOTE_CONFIG_AUTH_FILE '$REMOTE_CONFIG_AUTH_FILE' is not readable."
      return 1
    fi
    local auth_line
    while IFS= read -r auth_line || [ -n "$auth_line" ]; do
      auth_line="${auth_line#"${auth_line%%[![:space:]]*}"}"
      auth_line="${auth_line%"${auth_line##*[![:space:]]}"}"
      case "$auth_line" in ""|\#*) continue ;; esac
      cfg_stdin+="header = \"$(_curl_cfg_escape "$auth_line")\""$'\n'
    done < "$REMOTE_CONFIG_AUTH_FILE"
  fi

  local hdr_tmp
  hdr_tmp=$(mktemp) || return 1
  chmod 0600 "$hdr_tmp" 2>/dev/null || true
  local http_code="" curl_rc=0
  # Never follow redirects when custom auth headers are supplied via
  # REMOTE_CONFIG_AUTH_FILE (curl forwards non-Authorization headers cross-host).
  local -a redir_args=( -L --max-redirs 5 )
  if [ -n "${REMOTE_CONFIG_AUTH_FILE:-}" ]; then
    redir_args=( --max-redirs 0 )
  fi
  # Deliberately NEVER pass -k / --insecure here (do not inherit IGNORE_TLS_ERRORS).
  if [ -n "$cfg_stdin" ]; then
    http_code=$(printf '%s' "$cfg_stdin" | curl -sS \
      "${redir_args[@]}" \
      --proto "$proto_spec" --proto-redir "$proto_spec" \
      --max-filesize 65536 \
      --connect-timeout 5 --max-time 15 \
      -D "$hdr_tmp" -o "$raw_out" -w "%{http_code}" \
      --config - -- "$eff_url" 2>/dev/null) || curl_rc=$?
  else
    http_code=$(curl -sS \
      "${redir_args[@]}" \
      --proto "$proto_spec" --proto-redir "$proto_spec" \
      --max-filesize 65536 \
      --connect-timeout 5 --max-time 15 \
      -D "$hdr_tmp" -o "$raw_out" -w "%{http_code}" \
      -- "$eff_url" 2>/dev/null) || curl_rc=$?
  fi

  if [ "$curl_rc" -ne 0 ]; then
    rm -f "$hdr_tmp"
    log "Remote config fetch failed for $REMOTE_CONFIG_LAST_URL (curl rc=$curl_rc)"
    return 1
  fi
  if [ "$http_code" = "304" ]; then
    rm -f "$hdr_tmp"
    return 3
  fi
  if [ "$http_code" != "200" ]; then
    rm -f "$hdr_tmp"
    log "Remote config fetch returned HTTP ${http_code:-000} for $REMOTE_CONFIG_LAST_URL"
    return 1
  fi

  local sz
  sz=$(wc -c < "$raw_out" 2>/dev/null | tr -d '[:space:]' || echo 0)
  if ! [[ "$sz" =~ ^[0-9]+$ ]] || [ "$sz" -eq 0 ] || [ "$sz" -gt 65536 ]; then
    rm -f "$hdr_tmp"
    log "Remote config rejected: invalid payload size (${sz} bytes)"
    return 1
  fi

  _REMOTE_NEW_ETAG=$(awk -F: 'tolower($1)=="etag"{sub(/^[^:]*:[[:space:]]*/,""); gsub(/\r$/,""); v=$0} END{print v}' "$hdr_tmp" 2>/dev/null || true)
  _REMOTE_NEW_LM=$(awk -F: 'tolower($1)=="last-modified"{sub(/^[^:]*:[[:space:]]*/,""); gsub(/\r$/,""); v=$0} END{print v}' "$hdr_tmp" 2>/dev/null || true)
  rm -f "$hdr_tmp"

  if ! _remote_config_verify_sha256 "$raw_out"; then
    return 1
  fi

  local err_tmp parse_err=""
  err_tmp=$(mktemp) || return 1
  if ! _parse_remote_config "$raw_out" > "$parsed_out" 2> "$err_tmp"; then
    parse_err=$(cat "$err_tmp" 2>/dev/null || true)
    rm -f "$err_tmp"
    log "Remote config parse/validation failed: $parse_err"
    return 1
  fi
  parse_err=$(cat "$err_tmp" 2>/dev/null || true)
  rm -f "$err_tmp"
  if [ -n "$parse_err" ]; then
    local _pl
    while IFS= read -r _pl; do
      [ -n "$_pl" ] && log "$_pl"
    done <<< "$parse_err"
  fi

  # Subshell pre-validation of the full merged config before committing cache.
  if ! (
    if [ -n "${CONFIG_FILE:-}" ] && [ -f "$CONFIG_FILE" ]; then
      reset_config_defaults
      # shellcheck disable=SC1090
      . "$CONFIG_FILE"
    fi
    _apply_remote_parsed_file "$parsed_out"
    main_init
    validate_runtime_config
  ) >/dev/null 2>&1; then
    log "Remote config failed merged validate_runtime_config check — keeping existing config."
    return 1
  fi
  return 0
}

_remote_config_save_cache() {
  local cache_dir=$1 raw_file=$2
  _remote_config_atomic_write "${cache_dir%/}/remote-config.cache" "$raw_file" || return 1
  local etag_tmp
  etag_tmp=$(mktemp) || return 0
  {
    [ -n "${_REMOTE_NEW_ETAG:-}" ] && printf 'ETAG=%s\n' "$_REMOTE_NEW_ETAG"
    [ -n "${_REMOTE_NEW_LM:-}" ]   && printf 'LAST_MODIFIED=%s\n' "$_REMOTE_NEW_LM"
  } > "$etag_tmp"
  _remote_config_atomic_write "${cache_dir%/}/remote-config.etag" "$etag_tmp" || true
  rm -f "$etag_tmp"
  return 0
}

# _apply_remote_config_overlay <mode>
#   mode="startup" : live fetch + cache fallback; overlays allowlisted vars in-place.
#   mode="cache"   : apply already-cached validated remote-config.cache in-place.
#   mode="poll"    : live conditional fetch; returns 10 ONLY if effective config changed.
_apply_remote_config_overlay() {
  local mode=${1:-startup}
  if [ -z "${REMOTE_CONFIG_URL:-}" ]; then
    REMOTE_CONFIG_STATUS="disabled"
    REMOTE_CONFIG_SOURCE="local"
    REMOTE_CONFIG_APPLIED_HASH=""
    REMOTE_CONFIG_LAST_URL=""
    return 0
  fi
  if [ -z "${LOCAL_BASE_MODE:-}" ]; then
    LOCAL_BASE_MODE="${MODE:-chrome}"
    LOCAL_BASE_MODE2="${MODE2:-}"
  fi
  local cache_dir cache_file parsed_tmp raw_tmp now rc=0 new_hash=""
  cache_dir=$(_remote_config_cache_dir)
  cache_file="${cache_dir%/}/remote-config.cache"
  now=$(date +%s)

  if [ "$mode" = "cache" ]; then
    [ -r "$cache_file" ] || return 0
    parsed_tmp=$(mktemp) || return 0
    chmod 0600 "$parsed_tmp" 2>/dev/null || true
    if _remote_config_verify_sha256 "$cache_file" && _parse_remote_config "$cache_file" > "$parsed_tmp" 2>/dev/null; then
      if ( _apply_remote_parsed_file "$parsed_tmp"; main_init; validate_runtime_config ) >/dev/null 2>&1; then
        _apply_remote_parsed_file "$parsed_tmp"
        new_hash=$(sha256sum "$parsed_tmp" 2>/dev/null | awk '{print $1}')
        REMOTE_CONFIG_APPLIED_HASH="$new_hash"
        [ -z "$REMOTE_CONFIG_LAST_URL" ] && REMOTE_CONFIG_LAST_URL=$(_redact_url_credentials "$REMOTE_CONFIG_URL")
      fi
    fi
    rm -f "$parsed_tmp"
    return 0
  fi

  parsed_tmp=$(mktemp) || return 0
  raw_tmp=$(mktemp) || { rm -f "$parsed_tmp"; return 0; }
  chmod 0600 "$parsed_tmp" "$raw_tmp" 2>/dev/null || true

  _remote_config_fetch_and_validate "$cache_dir" "$parsed_tmp" "$raw_tmp" || rc=$?

  if [ "$mode" = "poll" ]; then
    if [ "$rc" -eq 3 ]; then
      REMOTE_CONFIG_STATUS="not-modified"
      REMOTE_CONFIG_LAST_SYNC="$now"
      _remote_config_write_meta "$cache_dir" "$REMOTE_CONFIG_STATUS" "${REMOTE_CONFIG_SOURCE:-local}" "$now" "${REMOTE_CONFIG_APPLIED_HASH:-}" "${REMOTE_CONFIG_LAST_URL:-}"
      rm -f "$parsed_tmp" "$raw_tmp"
      return 0
    elif [ "$rc" -eq 0 ]; then
      new_hash=$(sha256sum "$parsed_tmp" 2>/dev/null | awk '{print $1}')
      _remote_config_save_cache "$cache_dir" "$raw_tmp" || true
      REMOTE_CONFIG_LAST_SYNC="$now"
      if [ "$new_hash" = "${REMOTE_CONFIG_APPLIED_HASH:-}" ]; then
        REMOTE_CONFIG_STATUS="ok"
        _remote_config_write_meta "$cache_dir" "$REMOTE_CONFIG_STATUS" "${REMOTE_CONFIG_SOURCE:-local}" "$now" "${REMOTE_CONFIG_APPLIED_HASH:-}" "${REMOTE_CONFIG_LAST_URL:-}"
        rm -f "$parsed_tmp" "$raw_tmp"
        return 0
      fi
      REMOTE_CONFIG_STATUS="ok"
      REMOTE_CONFIG_SOURCE="remote"
      REMOTE_CONFIG_APPLIED_HASH="$new_hash"
      _remote_config_write_meta "$cache_dir" "$REMOTE_CONFIG_STATUS" "$REMOTE_CONFIG_SOURCE" "$now" "$new_hash" "${REMOTE_CONFIG_LAST_URL:-}"
      log "Remote config updated (${new_hash:0:12}) from ${REMOTE_CONFIG_LAST_URL:-} — reloading instances."
      rm -f "$parsed_tmp" "$raw_tmp"
      return 10
    else
      REMOTE_CONFIG_STATUS="error"
      _remote_config_write_meta "$cache_dir" "$REMOTE_CONFIG_STATUS" "${REMOTE_CONFIG_SOURCE:-local}" "${REMOTE_CONFIG_LAST_SYNC:-0}" "${REMOTE_CONFIG_APPLIED_HASH:-}" "${REMOTE_CONFIG_LAST_URL:-}"
      rm -f "$parsed_tmp" "$raw_tmp"
      return 0
    fi
  fi

  # startup / SIGHUP mode
  if [ "$rc" -eq 0 ]; then
    new_hash=$(sha256sum "$parsed_tmp" 2>/dev/null | awk '{print $1}')
    _remote_config_save_cache "$cache_dir" "$raw_tmp" || true
    _apply_remote_parsed_file "$parsed_tmp"
    REMOTE_CONFIG_STATUS="ok"
    REMOTE_CONFIG_SOURCE="remote"
    REMOTE_CONFIG_LAST_SYNC="$now"
    REMOTE_CONFIG_APPLIED_HASH="$new_hash"
    _remote_config_write_meta "$cache_dir" "$REMOTE_CONFIG_STATUS" "$REMOTE_CONFIG_SOURCE" "$now" "$new_hash" "${REMOTE_CONFIG_LAST_URL:-}"
    log "Loaded remote config (${new_hash:0:12}) from ${REMOTE_CONFIG_LAST_URL:-}"
  elif [ -r "$cache_file" ] && _remote_config_verify_sha256 "$cache_file" && _parse_remote_config "$cache_file" > "$parsed_tmp" 2>/dev/null \
       && ( _apply_remote_parsed_file "$parsed_tmp"; main_init; validate_runtime_config ) >/dev/null 2>&1; then
    new_hash=$(sha256sum "$parsed_tmp" 2>/dev/null | awk '{print $1}')
    _apply_remote_parsed_file "$parsed_tmp"
    REMOTE_CONFIG_APPLIED_HASH="$new_hash"
    if [ "$rc" -eq 3 ]; then
      REMOTE_CONFIG_STATUS="not-modified"
      REMOTE_CONFIG_SOURCE="cache"
      REMOTE_CONFIG_LAST_SYNC="$now"
      log "Remote config unchanged (HTTP 304) — applied cached snapshot (${new_hash:0:12})."
    else
      REMOTE_CONFIG_STATUS="cached-fallback"
      REMOTE_CONFIG_SOURCE="cache"
      log "Remote config unreachable — falling back to cached snapshot (${new_hash:0:12})."
    fi
    _remote_config_write_meta "$cache_dir" "$REMOTE_CONFIG_STATUS" "$REMOTE_CONFIG_SOURCE" "${REMOTE_CONFIG_LAST_SYNC:-0}" "$new_hash" "${REMOTE_CONFIG_LAST_URL:-}"
  else
    REMOTE_CONFIG_STATUS="error"
    REMOTE_CONFIG_SOURCE="local"
    _remote_config_write_meta "$cache_dir" "$REMOTE_CONFIG_STATUS" "$REMOTE_CONFIG_SOURCE" "${REMOTE_CONFIG_LAST_SYNC:-0}" "" "${REMOTE_CONFIG_LAST_URL:-}"
    log "Remote config unavailable and no valid cache present — continuing with local config."
  fi
  rm -f "$parsed_tmp" "$raw_tmp"
  return 0
}

# ======================================================================
# Home Assistant MQTT Auto-Discovery & Remote Control
# ======================================================================
_stop_mqtt_bridge() {
  local -a pids=()
  local p waited fp=""
  if [ -n "${MQTT_BRIDGE_PID_FILE:-}" ] && [ -r "$MQTT_BRIDGE_PID_FILE" ]; then
    IFS= read -r fp < "$MQTT_BRIDGE_PID_FILE" || true
    fp=$(printf '%s' "$fp" | tr -d '\r\n[:space:]')
    [[ "$fp" =~ ^[0-9]+$ ]] && pids+=( "$fp" )
  fi
  if [ -n "${MQTT_BRIDGE_PID:-}" ] && [[ "$MQTT_BRIDGE_PID" =~ ^[0-9]+$ ]]; then
    if [ "${#pids[@]}" -eq 0 ] || [ "${pids[0]}" != "$MQTT_BRIDGE_PID" ]; then
      pids+=( "$MQTT_BRIDGE_PID" )
    fi
  fi
  for p in "${pids[@]}"; do
    if kill -0 "$p" 2>/dev/null; then
      kill "$p" 2>/dev/null || true
    fi
  done
  for p in "${pids[@]}"; do
    waited=0
    while kill -0 "$p" 2>/dev/null; do
      sleep 0.2 2>/dev/null || sleep 1
      waited=$((waited + 1))
      if [ "$waited" -ge 15 ]; then
        kill -9 "$p" 2>/dev/null || true
        break
      fi
    done
  done
  if [ -n "${MQTT_BRIDGE_PID:-}" ]; then
    wait "$MQTT_BRIDGE_PID" 2>/dev/null || true
  fi
  MQTT_BRIDGE_PID=""
  [ -n "${MQTT_BRIDGE_PID_FILE:-}" ] && rm -f "$MQTT_BRIDGE_PID_FILE" 2>/dev/null || true
  [ -n "${MQTT_BRIDGE_CFG:-}" ] && rm -f "$MQTT_BRIDGE_CFG" 2>/dev/null || true
  return 0
}

_start_mqtt_bridge() {
  [ -n "${MQTT_HOST:-}" ] || return 0
  command -v python3 >/dev/null 2>&1 || { log "Warning: python3 not found — MQTT bridge disabled."; return 1; }
  _stop_mqtt_bridge

  local parent_pid="${1:-$$}"
  local mqtt_dir
  if declare -F _remote_config_cache_dir >/dev/null 2>&1; then
    mqtt_dir=$(_remote_config_cache_dir)
  else
    mqtt_dir="${PROFILE_PERSIST_ROOT:-/tmp}"
  fi
  mkdir -p "$mqtt_dir" 2>/dev/null || { log "Warning: cannot create MQTT runtime dir $mqtt_dir"; return 1; }
  if [ "${EUID:-$(id -u)}" -eq 0 ] && [ -n "${GUI_USER:-}" ] && [ "$GUI_USER" != "root" ]; then
    chown "$GUI_USER":"$GUI_USER" "$mqtt_dir" 2>/dev/null || true
  fi

  local node_id
  node_id=$(_mqtt_effective_node_id)
  MQTT_CMD_FILE="${MQTT_CMD_FILE:-${mqtt_dir%/}/kiosk-monitor-mqtt.cmd}"
  MQTT_BRIDGE_PID_FILE="${mqtt_dir%/}/kiosk-monitor-mqtt.pid"

  local cfg_file
  cfg_file=$(mktemp "${mqtt_dir%/}/.kiosk-monitor-mqtt.cfg.XXXXXX" 2>/dev/null) || {
    log "Warning: cannot create MQTT bridge config file in $mqtt_dir"
    return 1
  }
  chmod 0600 "$cfg_file" 2>/dev/null || true

  local m1="${INSTANCE_MODE[1]:-${MODE:-chrome}}"
  local m2="${INSTANCE_MODE[2]:-${MODE2:-}}"
  local ul1="${INSTANCE_URL_LIST[1]:-${URL_LIST:-}}"
  local ul2="${INSTANCE_URL_LIST[2]:-${URL_LIST_2:-}}"

  # Pass secrets via 0600 JSON file (unlinked on bridge startup) rather than argv
  # so MQTT_PASSWORD never appears in process listings and survives sudo env reset.
  KM_MQTT_HOST="$MQTT_HOST" \
  KM_MQTT_PORT="${MQTT_PORT:-1883}" \
  KM_MQTT_TLS="${MQTT_TLS:-false}" \
  KM_MQTT_TLS_INSECURE="${MQTT_TLS_INSECURE:-false}" \
  KM_MQTT_USER="${MQTT_USER:-}" \
  KM_MQTT_PASSWORD="${MQTT_PASSWORD:-}" \
  KM_MQTT_TOPIC_PREFIX="${MQTT_TOPIC_PREFIX:-kiosk-monitor}" \
  KM_MQTT_DISCOVERY_PREFIX="${MQTT_DISCOVERY_PREFIX-homeassistant}" \
  KM_MQTT_NODE_ID="$node_id" \
  KM_MQTT_ALLOW_COMMANDS="${MQTT_ALLOW_COMMANDS:-true}" \
  KM_MQTT_ALLOW_NAVIGATE="${MQTT_ALLOW_NAVIGATE:-true}" \
  KM_MQTT_ALLOWED_HOSTS="${MQTT_NAVIGATE_ALLOWED_HOSTS:-}" \
  KM_MQTT_STATE_FILE="${STATE_FILE:-/dev/shm/kiosk-monitor.state}" \
  KM_MQTT_CMD_FILE="$MQTT_CMD_FILE" \
  KM_MQTT_PID_FILE="$MQTT_BRIDGE_PID_FILE" \
  KM_MQTT_PARENT_PID="$parent_pid" \
  KM_MQTT_VERSION="${SCRIPT_VERSION:-6.17.0}" \
  KM_MQTT_M1="$m1" \
  KM_MQTT_M2="$m2" \
  KM_MQTT_UL1="$ul1" \
  KM_MQTT_UL2="$ul2" \
  python3 - "$cfg_file" <<'PY_MQTT_CFG'
import json, os, sys

e = os.environ
instances = [
    {
        "id": 1,
        "mode": e.get("KM_MQTT_M1", "chrome") or "chrome",
        "has_playlist": (e.get("KM_MQTT_M1", "chrome") == "chrome") and bool(e.get("KM_MQTT_UL1", "").strip()),
    }
]
m2 = e.get("KM_MQTT_M2", "").strip()
if m2:
    instances.append(
        {
            "id": 2,
            "mode": m2,
            "has_playlist": (m2 == "chrome") and bool(e.get("KM_MQTT_UL2", "").strip()),
        }
    )

allowed_hosts = [
    h.strip().strip("[]").lower()
    for h in e.get("KM_MQTT_ALLOWED_HOSTS", "").split(",")
    if h.strip()
]

cfg = {
    "host": e.get("KM_MQTT_HOST", ""),
    "port": int(e.get("KM_MQTT_PORT", "1883") or "1883"),
    "tls": e.get("KM_MQTT_TLS", "false") == "true",
    "tls_insecure": e.get("KM_MQTT_TLS_INSECURE", "false") == "true",
    "user": e.get("KM_MQTT_USER", ""),
    "password": e.get("KM_MQTT_PASSWORD", ""),
    "topic_prefix": e.get("KM_MQTT_TOPIC_PREFIX", "kiosk-monitor") or "kiosk-monitor",
    "discovery_prefix": e.get("KM_MQTT_DISCOVERY_PREFIX", ""),
    "node_id": e.get("KM_MQTT_NODE_ID", "kiosk") or "kiosk",
    "allow_commands": e.get("KM_MQTT_ALLOW_COMMANDS", "true") == "true",
    "allow_navigate": e.get("KM_MQTT_ALLOW_NAVIGATE", "true") == "true",
    "allowed_hosts": allowed_hosts,
    "state_file": e.get("KM_MQTT_STATE_FILE", ""),
    "cmd_file": e.get("KM_MQTT_CMD_FILE", ""),
    "pid_file": e.get("KM_MQTT_PID_FILE", ""),
    "parent_pid": int(e.get("KM_MQTT_PARENT_PID", "0") or "0"),
    "version": e.get("KM_MQTT_VERSION", "6.17.0"),
    "instances": instances,
}

fd = os.open(sys.argv[1], os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
try:
    os.fchmod(fd, 0o600)
    os.write(fd, json.dumps(cfg).encode("utf-8"))
finally:
    os.close(fd)
PY_MQTT_CFG

  if [ "${EUID:-$(id -u)}" -eq 0 ] && [ -n "${GUI_USER:-}" ] && [ "$GUI_USER" != "root" ]; then
    chown "$GUI_USER":"$GUI_USER" "$cfg_file" 2>/dev/null || true
  fi
  MQTT_BRIDGE_CFG="$cfg_file"

  local -a _mqtt_exec=()
  if [ "${EUID:-$(id -u)}" -eq 0 ] && [ -n "${GUI_USER:-}" ] && [ "$GUI_USER" != "root" ] \
     && [ "${EUID:-$(id -u)}" -ne "${GUI_UID:-999999}" ] 2>/dev/null; then
    if declare -F as_gui >/dev/null 2>&1; then
      _mqtt_exec=( as_gui )
    else
      _mqtt_exec=( sudo -n -u "$GUI_USER" )
    fi
  fi

  # Close FD 200 (flock) so the MQTT bridge never holds the watchdog daemon lock.
  ${_mqtt_exec[@]+"${_mqtt_exec[@]}"} python3 - "$cfg_file" <<'PY_MQTT_BRIDGE' 200>&- &
import fcntl, json, os, re, select, signal, socket, ssl, struct, sys, time
from urllib.parse import urlparse

def log_msg(msg):
    ts = time.strftime("%Y-%m-%d %H:%M:%S")
    try:
        sys.stdout.write(f"{ts} [mqtt] {msg}\n")
        sys.stdout.flush()
    except OSError:
        pass

def redact_url(u):
    try:
        p = urlparse(u)
        if p.username or p.password:
            host = p.hostname or ""
            if ":" in host:
                host = f"[{host}]"
            netloc = f"***@{host}" + (f":{p.port}" if p.port else "")
            u = p._replace(netloc=netloc).geturl()
    except Exception:
        pass
    return re.sub(
        r"([?&](?:api_key|apikey|token|access_token|auth_token|password|passwd|pass|secret)=)[^&#]*",
        r"\1***",
        u,
        flags=re.I,
    )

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

def build_connect(client_id, will_topic, will_msg, user, password, keepalive):
    flags = 0x02 | 0x04 | 0x20  # CleanSession, WillFlag, WillQoS=0, WillRetain
    has_user = bool(user) or bool(password)
    has_pass = bool(password)
    if has_user:
        flags |= 0x80
    if has_pass:
        flags |= 0x40
    var_hdr = encode_str("MQTT") + bytes([4, flags]) + struct.pack("!H", keepalive)
    payload = encode_str(client_id) + encode_str(will_topic) + encode_str(will_msg)
    if has_user:
        payload += encode_str(user)
    if has_pass:
        payload += encode_str(password)
    body = var_hdr + payload
    return bytes([0x10]) + encode_rem_len(len(body)) + body

def build_publish(topic, payload, retain=False):
    b_payload = payload.encode("utf-8") if isinstance(payload, str) else payload
    body = encode_str(topic) + b_payload
    hdr = 0x30 | (0x01 if retain else 0x00)
    return bytes([hdr]) + encode_rem_len(len(body)) + body

def build_subscribe(packet_id, topic_filter):
    body = struct.pack("!H", packet_id) + encode_str(topic_filter) + bytes([0])
    return bytes([0x82]) + encode_rem_len(len(body)) + body

def build_puback(packet_id):
    return b"\x40\x02" + struct.pack("!H", packet_id)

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
        if idx > 5:
            raise ValueError("malformed MQTT remaining length")
    if rem_len > 2 * 1024 * 1024:
        raise ValueError("MQTT packet exceeds safety limit")
    total = idx + rem_len
    if len(buf) < total:
        return None
    body = bytes(buf[idx:total])
    del buf[:total]
    return hdr, body

def parse_publish_body(hdr, body):
    if len(body) < 2:
        return None, None, None
    tlen = struct.unpack("!H", body[:2])[0]
    pos = 2 + tlen
    if pos > len(body):
        return None, None, None
    topic = body[2:pos].decode("utf-8", "replace")
    qos = (hdr >> 1) & 0x03
    pkt_id = None
    if qos > 0:
        if pos + 2 > len(body):
            return None, None, None
        pkt_id = struct.unpack("!H", body[pos:pos + 2])[0]
        pos += 2
    return topic, body[pos:], (qos, pkt_id)

def to_int(val, default=0):
    if isinstance(val, str) and val.isdigit():
        return int(val)
    return default

def main():
    if len(sys.argv) < 2:
        sys.exit(1)
    cfg_path = sys.argv[1]
    try:
        with open(cfg_path, "r", encoding="utf-8") as fh:
            cfg = json.load(fh)
    finally:
        try:
            os.unlink(cfg_path)
        except OSError:
            pass

    pid_file = cfg.get("pid_file") or ""
    if pid_file:
        try:
            pfd = os.open(pid_file, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
            try:
                os.fchmod(pfd, 0o600)
                os.write(pfd, f"{os.getpid()}\n".encode("ascii"))
            finally:
                os.close(pfd)
        except OSError:
            pass

    stop_flag = False

    def _on_stop(_signum, _frame):
        nonlocal stop_flag
        stop_flag = True

    signal.signal(signal.SIGTERM, _on_stop)
    signal.signal(signal.SIGINT, _on_stop)

    host = cfg["host"]
    port = int(cfg["port"])
    use_tls = bool(cfg["tls"])
    tls_insecure = bool(cfg["tls_insecure"])
    user = cfg.get("user") or ""
    password = cfg.get("password") or ""
    topic_prefix = cfg.get("topic_prefix") or "kiosk-monitor"
    discovery_prefix = cfg.get("discovery_prefix") or ""
    node_id = cfg.get("node_id") or "kiosk"
    allow_commands = bool(cfg.get("allow_commands", True))
    allow_navigate = bool(cfg.get("allow_navigate", True))
    allowed_hosts = set(cfg.get("allowed_hosts") or [])
    state_file = cfg.get("state_file") or ""
    cmd_file = cfg.get("cmd_file") or ""
    parent_pid = int(cfg.get("parent_pid") or 0)
    version = cfg.get("version") or "6.17.0"
    instances = cfg.get("instances") or [{"id": 1, "mode": "chrome", "has_playlist": False}]

    base_topic = f"{topic_prefix}/{node_id}"
    avail_topic = f"{base_topic}/availability"
    cmd_prefix = f"{base_topic}/cmd/"
    client_id = f"kiosk-monitor-{node_id}"
    keepalive = 60

    device = {
        "identifiers": [f"kiosk_monitor_{node_id}"],
        "name": f"kiosk-monitor ({node_id})",
        "manufacturer": "kiosk-monitor",
        "model": "Raspberry Pi Kiosk",
        "sw_version": version,
    }

    def enqueue_cmd(line):
        if not cmd_file:
            return
        lock_path = cmd_file + ".lock"
        lfd = os.open(lock_path, os.O_WRONLY | os.O_CREAT, 0o600)
        try:
            try:
                os.fchmod(lfd, 0o600)
            except OSError:
                pass
            fcntl.flock(lfd, fcntl.LOCK_EX)
            cfd = os.open(cmd_file, os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o600)
            try:
                os.fchmod(cfd, 0o600)
                os.write(cfd, (line + "\n").encode("utf-8"))
            finally:
                os.close(cfd)
        finally:
            try:
                fcntl.flock(lfd, fcntl.LOCK_UN)
            except OSError:
                pass
            os.close(lfd)
        if parent_pid > 1:
            try:
                os.kill(parent_pid, signal.SIGUSR1)
            except OSError:
                pass

    def validate_navigate_url(raw_url):
        if not isinstance(raw_url, str):
            return None
        u = raw_url.strip()
        if not u or len(u) > 4096 or u.startswith("-"):
            return None
        if re.search(r"[\s\x00-\x1f\x7f]", u):
            return None
        if not re.match(r"^https?://", u, re.I):
            return None
        scheme, sep, rest = u.partition("://")
        u = scheme.lower() + sep + rest
        p = urlparse(u)
        if p.scheme not in ("http", "https") or not p.hostname:
            return None
        if allowed_hosts and p.hostname.lower() not in allowed_hosts:
            return None
        return u

    def handle_command(topic, payload_bytes):
        if not allow_commands or not topic.startswith(cmd_prefix):
            return
        sub = topic[len(cmd_prefix):]
        raw = payload_bytes.decode("utf-8", "replace").strip()

        if sub == "display":
            val = raw.lower()
            if val == "on":
                log_msg("command received: display ON")
                enqueue_cmd("display_on")
            elif val == "off":
                log_msg("command received: display OFF")
                enqueue_cmd("display_off")
            else:
                log_msg(f"ignoring invalid cmd/display payload: {raw[:32]!r}")
        elif sub == "restart":
            val = raw.lower()
            if val in ("", "all"):
                log_msg("command received: restart all")
                enqueue_cmd("restart all")
            elif val in ("1", "2"):
                log_msg(f"command received: restart {val}")
                enqueue_cmd(f"restart {val}")
            else:
                log_msg(f"ignoring invalid cmd/restart payload: {raw[:32]!r}")
        elif sub == "next":
            val = raw.lower()
            if val == "":
                log_msg("command received: next 1")
                enqueue_cmd("next 1")
            elif val in ("1", "2", "all"):
                log_msg(f"command received: next {val}")
                enqueue_cmd(f"next {val}")
            else:
                log_msg(f"ignoring invalid cmd/next payload: {raw[:32]!r}")
        elif sub == "navigate":
            if not allow_navigate:
                log_msg("ignoring cmd/navigate (MQTT_ALLOW_NAVIGATE=false)")
                return
            inst_id = "1"
            duration = 0
            raw_url = raw
            if raw.startswith("{"):
                try:
                    obj = json.loads(raw)
                except ValueError:
                    log_msg("ignoring malformed JSON on cmd/navigate")
                    return
                if not isinstance(obj, dict):
                    log_msg("ignoring non-object JSON on cmd/navigate")
                    return
                inst_val = obj.get("instance", 1)
                if isinstance(inst_val, bool):
                    log_msg("ignoring invalid instance in cmd/navigate")
                    return
                inst_str = str(inst_val).strip()
                if inst_str not in ("1", "2"):
                    log_msg(f"ignoring invalid instance {inst_str!r} in cmd/navigate")
                    return
                inst_id = inst_str
                dur_val = obj.get("duration", 0)
                if isinstance(dur_val, bool):
                    log_msg("ignoring invalid duration in cmd/navigate")
                    return
                try:
                    if isinstance(dur_val, int):
                        dur_i = dur_val
                    elif isinstance(dur_val, str) and re.fullmatch(r"-?[0-9]+", dur_val.strip()):
                        dur_i = int(dur_val.strip())
                    else:
                        raise ValueError("bad duration")
                except ValueError:
                    log_msg("ignoring non-integer duration in cmd/navigate")
                    return
                duration = max(0, min(86400, dur_i))
                raw_url = obj.get("url", "")
            safe_nav = validate_navigate_url(raw_url)
            if not safe_nav:
                log_msg(f"rejected cmd/navigate URL: {redact_url(str(raw_url))[:120]}")
                return
            log_msg(f"command received: navigate instance={inst_id} duration={duration}s url={redact_url(safe_nav)}")
            enqueue_cmd(f"navigate {inst_id} {duration} {safe_nav}")

    def build_discovery_messages():
        if not discovery_prefix:
            return []
        msgs = []
        avail_fields = {
            "availability_topic": avail_topic,
            "payload_available": "online",
            "payload_not_available": "offline",
            "device": device,
        }
        for inst in instances:
            iid = inst["id"]
            st_topic = f"{base_topic}/state/{iid}"
            msgs.append((
                f"{discovery_prefix}/sensor/kiosk_monitor_{node_id}/status_{iid}/config",
                json.dumps({
                    "name": f"Display {iid} Status",
                    "unique_id": f"kiosk_monitor_{node_id}_status_{iid}",
                    "state_topic": st_topic,
                    "value_template": "{{ value_json.verdict }}",
                    "json_attributes_topic": st_topic,
                    "icon": "mdi:monitor-eye",
                    **avail_fields,
                }, sort_keys=True),
            ))
            msgs.append((
                f"{discovery_prefix}/sensor/kiosk_monitor_{node_id}/memory_{iid}/config",
                json.dumps({
                    "name": f"Display {iid} Memory",
                    "unique_id": f"kiosk_monitor_{node_id}_memory_{iid}",
                    "state_topic": st_topic,
                    "value_template": "{{ value_json.rss_mb }}",
                    "unit_of_measurement": "MiB",
                    "device_class": "data_size",
                    "state_class": "measurement",
                    "icon": "mdi:memory",
                    **avail_fields,
                }, sort_keys=True),
            ))
        if allow_commands:
            msgs.append((
                f"{discovery_prefix}/switch/kiosk_monitor_{node_id}/display/config",
                json.dumps({
                    "name": "Display Power",
                    "unique_id": f"kiosk_monitor_{node_id}_display",
                    "command_topic": f"{base_topic}/cmd/display",
                    "state_topic": f"{base_topic}/state/display",
                    "payload_on": "ON",
                    "payload_off": "OFF",
                    "state_on": "ON",
                    "state_off": "OFF",
                    "icon": "mdi:monitor",
                    **avail_fields,
                }, sort_keys=True),
            ))
            for inst in instances:
                iid = inst["id"]
                msgs.append((
                    f"{discovery_prefix}/button/kiosk_monitor_{node_id}/restart_{iid}/config",
                    json.dumps({
                        "name": f"Restart Display {iid}",
                        "unique_id": f"kiosk_monitor_{node_id}_restart_{iid}",
                        "command_topic": f"{base_topic}/cmd/restart",
                        "payload_press": str(iid),
                        "icon": "mdi:restart",
                        **avail_fields,
                    }, sort_keys=True),
                ))
                if inst.get("has_playlist"):
                    msgs.append((
                        f"{discovery_prefix}/button/kiosk_monitor_{node_id}/next_{iid}/config",
                        json.dumps({
                            "name": f"Next Slide {iid}",
                            "unique_id": f"kiosk_monitor_{node_id}_next_{iid}",
                            "command_topic": f"{base_topic}/cmd/next",
                            "payload_press": str(iid),
                            "icon": "mdi:skip-next",
                            **avail_fields,
                        }, sort_keys=True),
                    ))
        return msgs

    def read_state_payloads():
        if not state_file or not os.path.isfile(state_file):
            return []
        st = {}
        try:
            with open(state_file, "r", encoding="utf-8", errors="replace") as fh:
                for line in fh:
                    line = line.rstrip("\r\n")
                    if "=" in line:
                        k, v = line.split("=", 1)
                        st[k] = v
        except OSError:
            return []
        if not st:
            return []
        ids_raw = st.get("STATE_IDS", "").split()
        ids = [i for i in ids_raw if i.isdigit()] or [str(inst["id"]) for inst in instances]
        all_insts = {}
        out = []
        all_off = True
        for iid in ids:
            pfx = f"STATE_{iid}_"
            verdict = st.get(pfx + "VERDICT", "unknown")
            if verdict != "display-off":
                all_off = False
            inst_obj = {
                "verdict": verdict,
                "active_url": st.get(pfx + "ACTIVE_URL", ""),
                "mode": st.get(pfx + "MODE", ""),
                "target_output": st.get(pfx + "TARGET", ""),
                "actual_output": st.get(pfx + "ACTUAL", "unknown"),
                "window": st.get(pfx + "WINDOW", "unknown"),
                "health_fails": to_int(st.get(pfx + "HEALTH_FAILS", "0")),
                "stall_count": to_int(st.get(pfx + "STALL", "0")),
                "corrupt_count": to_int(st.get(pfx + "CORRUPT", "0")),
                "rss_mb": to_int(st.get(pfx + "RSS_MB", "0")),
                "playlist_index": to_int(st.get(pfx + "PLAYLIST_INDEX", "1"), 1),
                "playlist_total": to_int(st.get(pfx + "PLAYLIST_TOTAL", "1"), 1),
            }
            all_insts[iid] = inst_obj
            out.append((f"{base_topic}/state/{iid}", json.dumps(inst_obj, sort_keys=True)))
        disp = st.get("STATE_DISPLAY_POWER", "")
        if disp not in ("ON", "OFF"):
            disp = "OFF" if (ids and all_off) else "ON"
        out.append((f"{base_topic}/state/display", disp))
        summary = {
            "node_id": node_id,
            "version": version,
            "display_power": disp,
            "instances": all_insts,
        }
        out.append((f"{base_topic}/state", json.dumps(summary, sort_keys=True)))
        return out

    def open_connection():
        raw_sock = socket.create_connection((host, port), timeout=10.0)
        if use_tls:
            ctx = ssl.create_default_context()
            if tls_insecure:
                ctx.check_hostname = False
                ctx.verify_mode = ssl.CERT_NONE
            sock = ctx.wrap_socket(raw_sock, server_hostname=host)
        else:
            sock = raw_sock
        sock.settimeout(10.0)
        sock.sendall(build_connect(client_id, avail_topic, "offline", user, password, keepalive))
        buf = bytearray()
        deadline = time.monotonic() + 10.0
        while True:
            pkt = pop_packet(buf)
            if pkt is not None:
                hdr, body = pkt
                if (hdr >> 4) != 2 or len(body) != 2:
                    raise ValueError("unexpected packet instead of CONNACK")
                rc = body[1]
                if rc != 0:
                    reasons = {
                        1: "unacceptable protocol version",
                        2: "identifier rejected",
                        3: "broker unavailable",
                        4: "bad username or password",
                        5: "not authorized",
                    }
                    raise ConnectionError(f"CONNACK rejected (code {rc}: {reasons.get(rc, 'unknown')})")
                return sock, buf
            rem = deadline - time.monotonic()
            if rem <= 0:
                raise TimeoutError("timed out waiting for CONNACK")
            sock.settimeout(rem)
            chunk = sock.recv(4096)
            if not chunk:
                raise EOFError("broker closed connection during handshake")
            buf.extend(chunk)

    backoff = 2
    pkt_counter = 1
    try:
        while not stop_flag:
            sock = None
            try:
                sock, buf = open_connection()
                backoff = 2
                log_msg(f"connected to {host}:{port} ({'TLS' if use_tls else 'plain'}, node={node_id})")
                sock.settimeout(5.0)
                sock.sendall(build_publish(avail_topic, "online", retain=True))
                for d_topic, d_payload in build_discovery_messages():
                    sock.sendall(build_publish(d_topic, d_payload, retain=True))
                if allow_commands:
                    sock.sendall(build_subscribe(pkt_counter, f"{base_topic}/cmd/#"))
                    pkt_counter = (pkt_counter % 65535) + 1

                last_published = {}
                last_mtime = None
                last_state_poll = 0.0
                last_tx = time.monotonic()
                ping_pending = False
                ping_sent_at = 0.0

                def publish_state_if_needed(force=False):
                    nonlocal last_mtime, last_state_poll, last_tx
                    now_m = time.monotonic()
                    cur_mtime = None
                    if state_file:
                        try:
                            cur_mtime = os.stat(state_file).st_mtime_ns
                        except OSError:
                            cur_mtime = None
                    if not force and cur_mtime == last_mtime and (now_m - last_state_poll) < 5.0:
                        return
                    last_mtime = cur_mtime
                    last_state_poll = now_m
                    for s_topic, s_payload in read_state_payloads():
                        if last_published.get(s_topic) != s_payload:
                            sock.settimeout(5.0)
                            sock.sendall(build_publish(s_topic, s_payload, retain=True))
                            last_published[s_topic] = s_payload
                            last_tx = time.monotonic()

                publish_state_if_needed(force=True)

                while not stop_flag:
                    # Drain any complete packets already buffered before blocking in select.
                    while True:
                        pkt = pop_packet(buf)
                        if pkt is None:
                            break
                        hdr, body = pkt
                        ptype = hdr >> 4
                        if ptype == 3:  # PUBLISH
                            p_topic, p_payload, qos_info = parse_publish_body(hdr, body)
                            if p_topic is not None:
                                qos, pid = qos_info
                                if qos == 1 and pid is not None:
                                    sock.settimeout(5.0)
                                    sock.sendall(build_puback(pid))
                                    last_tx = time.monotonic()
                                handle_command(p_topic, p_payload)
                        elif ptype == 13:  # PINGRESP
                            ping_pending = False

                    now_m = time.monotonic()
                    if ping_pending and (now_m - ping_sent_at) > 20.0:
                        raise TimeoutError("MQTT keepalive PINGRESP timeout")
                    if not ping_pending and (now_m - last_tx) >= (keepalive // 2):
                        sock.settimeout(5.0)
                        sock.sendall(b"\xC0\x00")
                        last_tx = now_m
                        ping_sent_at = now_m
                        ping_pending = True

                    publish_state_if_needed(force=False)

                    # Always drain buffered SSL plaintext before select() so TLS never stalls.
                    has_ssl_pending = hasattr(sock, "pending") and sock.pending() > 0
                    if has_ssl_pending:
                        readable = True
                    else:
                        rlist, _, _ = select.select([sock], [], [], 1.0)
                        readable = bool(rlist)
                    if readable:
                        sock.settimeout(2.0)
                        try:
                            chunk = sock.recv(65536)
                        except (socket.timeout, ssl.SSLWantReadError, BlockingIOError):
                            continue
                        if not chunk:
                            raise EOFError("broker closed connection")
                        buf.extend(chunk)

                # Clean shutdown: publish offline explicitly because brokers skip LWT on DISCONNECT.
                try:
                    sock.settimeout(2.0)
                    sock.sendall(build_publish(avail_topic, "offline", retain=True))
                    sock.sendall(b"\xE0\x00")
                except OSError:
                    pass
            except Exception as exc:
                if not stop_flag:
                    log_msg(f"broker {host}:{port} error ({exc}) — retrying in {backoff}s")
            finally:
                if sock is not None:
                    try:
                        sock.close()
                    except OSError:
                        pass

            if stop_flag:
                break
            sleep_end = time.monotonic() + backoff
            backoff = min(backoff * 2, 60)
            while not stop_flag and time.monotonic() < sleep_end:
                time.sleep(min(0.25, max(0.0, sleep_end - time.monotonic())))
    finally:
        if pid_file:
            try:
                os.unlink(pid_file)
            except OSError:
                pass

if __name__ == "__main__":
    main()
PY_MQTT_BRIDGE
  MQTT_BRIDGE_PID=$!
  log "MQTT bridge started (PID=$MQTT_BRIDGE_PID, broker=${MQTT_HOST}:${MQTT_PORT}, node=${node_id})"
  return 0
}

_MQTT_DRAINED_COUNT=0
_MQTT_NAV_RETURNED=0

_mqtt_navigate_instance() {
  local id=$1 duration=${2:-0} url=${3:-} now=${4:-$(date +%s)}
  [ "${MQTT_ALLOW_COMMANDS:-true}" = "true" ] && [ "${MQTT_ALLOW_NAVIGATE:-true}" = "true" ] || return 1
  [[ "$id" =~ ^[12]$ ]] || return 1
  [ "${INSTANCE_MODE[$id]:-}" = "chrome" ] || {
    log_instance "$id" "MQTT navigate skipped — instance is not Chrome (mode=${INSTANCE_MODE[$id]:-unset})"
    return 1
  }
  if declare -F _url_is_safe_arg >/dev/null 2>&1 && ! _url_is_safe_arg "$url"; then
    log_instance "$id" "MQTT navigate rejected — unsafe URL"
    return 1
  fi
  local scheme_lc
  scheme_lc=$(printf '%s' "${url%%://*}" | tr '[:upper:]' '[:lower:]')
  case "$scheme_lc" in
    http|https)
      [[ "$url" == *"://"* ]] || return 1
      url="${scheme_lc}://${url#*://}"
      ;;
    *)
      log_instance "$id" "MQTT navigate rejected — disallowed URL scheme"
      return 1
      ;;
  esac
  if declare -F _mqtt_host_allowed >/dev/null 2>&1 && ! _mqtt_host_allowed "$url"; then
    log_instance "$id" "MQTT navigate rejected — host not in MQTT_NAVIGATE_ALLOWED_HOSTS"
    return 1
  fi
  if ! [[ "$duration" =~ ^[0-9]+$ ]]; then
    duration=0
  fi
  [ "$duration" -gt 86400 ] && duration=86400

  local explicit_port=""
  if [ -n "${DEVTOOLS_REMOTE_PORT:-}" ] && [[ "$DEVTOOLS_REMOTE_PORT" =~ ^[0-9]+$ ]]; then
    explicit_port="$DEVTOOLS_REMOTE_PORT"
    if [ "$id" -gt 1 ]; then
      explicit_port=$((explicit_port + id - 1))
    fi
  fi

  local safe_url="$url"
  declare -F _redact_url_credentials >/dev/null 2>&1 && safe_url=$(_redact_url_credentials "$url")

  if _chrome_cdp_navigate "${INSTANCE_PROFILE_DIR[$id]}" "$url" "$explicit_port"; then
    if [ "$duration" -gt 0 ]; then
      # Keep the original pre-popup URL when back-to-back timed popups overlap.
      if [ -z "${INSTANCE_NAV_RETURN_URL[$id]:-}" ]; then
        INSTANCE_NAV_RETURN_URL[$id]="${INSTANCE_ACTIVE_URL[$id]:-${INSTANCE_URL[$id]:-}}"
      fi
      INSTANCE_NAV_RETURN_AT[$id]=$((now + duration))
      log_instance "$id" "MQTT navigated to $safe_url (auto-return in ${duration}s)"
    else
      INSTANCE_NAV_RETURN_AT[$id]=0
      INSTANCE_NAV_RETURN_URL[$id]=""
      log_instance "$id" "MQTT navigated to $safe_url"
    fi
    INSTANCE_ACTIVE_URL[$id]="$url"
    INSTANCE_ON_WAITING_PAGE[$id]="no"
    INSTANCE_LAST_HASH[$id]=""
    INSTANCE_STALL_COUNT[$id]=0
    INSTANCE_CORRUPT_COUNT[$id]=0
    INSTANCE_CORRUPT_STREAK[$id]=0
    INSTANCE_CORRUPT_COOLDOWN_UNTIL[$id]=0
    INSTANCE_RELAUNCH_AT[$id]=0
    INSTANCE_FAIL_COUNT[$id]=0
    INSTANCE_FIRST_FRAME_SEEN[$id]="no"
    return 0
  fi
  log_instance "$id" "MQTT CDP navigation failed for $safe_url"
  return 1
}

_mqtt_check_nav_returns() {
  local now=${1:-$(date +%s)} id ret_url explicit_port safe_ret
  _MQTT_NAV_RETURNED=0
  for id in "${INSTANCES[@]}"; do
    [ "${INSTANCE_MODE[$id]:-}" = "chrome" ] || continue
    [ "${INSTANCE_NAV_RETURN_AT[$id]:-0}" -gt 0 ] || continue
    [ "$now" -ge "${INSTANCE_NAV_RETURN_AT[$id]}" ] || continue
    ret_url="${INSTANCE_NAV_RETURN_URL[$id]:-${INSTANCE_URL[$id]:-}}"
    INSTANCE_NAV_RETURN_AT[$id]=0
    INSTANCE_NAV_RETURN_URL[$id]=""
    [ -n "$ret_url" ] || continue
    explicit_port=""
    if [ -n "${DEVTOOLS_REMOTE_PORT:-}" ] && [[ "$DEVTOOLS_REMOTE_PORT" =~ ^[0-9]+$ ]]; then
      explicit_port="$DEVTOOLS_REMOTE_PORT"
      if [[ "$id" =~ ^[0-9]+$ ]] && [ "$id" -gt 1 ]; then
        explicit_port=$((explicit_port + id - 1))
      fi
    fi
    safe_ret="$ret_url"
    declare -F _redact_url_credentials >/dev/null 2>&1 && safe_ret=$(_redact_url_credentials "$ret_url")
    if _chrome_cdp_navigate "${INSTANCE_PROFILE_DIR[$id]}" "$ret_url" "$explicit_port"; then
      INSTANCE_ACTIVE_URL[$id]="$ret_url"
      INSTANCE_ON_WAITING_PAGE[$id]="no"
      INSTANCE_LAST_HASH[$id]=""
      INSTANCE_STALL_COUNT[$id]=0
      INSTANCE_CORRUPT_COUNT[$id]=0
      INSTANCE_CORRUPT_STREAK[$id]=0
      INSTANCE_CORRUPT_COOLDOWN_UNTIL[$id]=0
      INSTANCE_RELAUNCH_AT[$id]=0
      INSTANCE_FAIL_COUNT[$id]=0
      INSTANCE_FIRST_FRAME_SEEN[$id]="no"
      log_instance "$id" "MQTT popup timer expired — returned to $safe_ret"
      _MQTT_NAV_RETURNED=$((_MQTT_NAV_RETURNED + 1))
    else
      log_instance "$id" "MQTT popup auto-return CDP navigation failed for $safe_ret"
    fi
  done
  return 0
}

_drain_mqtt_commands() {
  local override_file="${1:-}"
  local source="${2:-mqtt}"
  local src_label="MQTT"
  if [ "$source" = "cli" ]; then
    _CLI_DRAINED_COUNT=0
    src_label="CLI"
  else
    _MQTT_DRAINED_COUNT=0
  fi
  local cmd_file="${override_file:-${MQTT_CMD_FILE:-${PROFILE_PERSIST_ROOT%/}/kiosk-monitor-mqtt.cmd}}"
  [ -s "$cmd_file" ] || return 0
  if [ "$source" != "cli" ] && [ "${MQTT_ALLOW_COMMANDS:-true}" != "true" ]; then
    rm -f "$cmd_file" 2>/dev/null || true
    return 0
  fi
  local lock_file="${cmd_file}.lock"
  local drain_tmp="${cmd_file}.drain.$$"
  local moved="no"
  if command -v flock >/dev/null 2>&1; then
    (
      umask 077
      exec 201>"$lock_file"
      flock -x 201 2>/dev/null || true
      if [ -f "$cmd_file" ]; then
        mv -f "$cmd_file" "$drain_tmp" 2>/dev/null
      fi
    ) && [ -f "$drain_tmp" ] && moved="yes"
  fi
  if [ "$moved" != "yes" ] && [ -f "$cmd_file" ]; then
    mv -f "$cmd_file" "$drain_tmp" 2>/dev/null && moved="yes" || true
  fi
  [ "$moved" = "yes" ] && [ -f "$drain_tmp" ] || return 0

  local line verb arg1 arg2 arg3 id now drained=0
  now=$(date +%s)
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line%$'\r'}"
    [ -n "$line" ] || continue
    verb=""; arg1=""; arg2=""; arg3=""
    IFS=' ' read -r verb arg1 arg2 arg3 <<< "$line"
    case "$verb" in
      display_off)
        _DISPLAY_MANUAL_STATE="off"
        if [ -n "${DISPLAY_OFF_AT:-}" ] && [ -n "${DISPLAY_ON_AT:-}" ] && [ -z "${_DISPLAY_SCHED_PREV:-}" ]; then
          if _is_in_display_off_window "$DISPLAY_OFF_AT" "$DISPLAY_ON_AT"; then
            _DISPLAY_SCHED_PREV="off"
          else
            _DISPLAY_SCHED_PREV="on"
          fi
        fi
        for id in "${INSTANCES[@]}"; do
          if _set_display_power "$id" off; then
            INSTANCE_DISPLAY_OFF[$id]="yes"
            INSTANCE_OUTPUT_MISS[$id]=0
            INSTANCE_STALL_COUNT[$id]=0
            INSTANCE_CORRUPT_COUNT[$id]=0
            INSTANCE_CORRUPT_STREAK[$id]=0
            INSTANCE_CORRUPT_COOLDOWN_UNTIL[$id]=0
            INSTANCE_RELAUNCH_AT[$id]=0
            INSTANCE_NO_WINDOW_COUNT[$id]=0
            log_instance "$id" "display turned off via ${src_label}"
          else
            log_instance "$id" "${src_label} display_off failed (wlopm/xset unavailable or failed)"
          fi
        done
        drained=$((drained + 1))
        ;;
      display_on)
        _DISPLAY_MANUAL_STATE="on"
        if [ -n "${DISPLAY_OFF_AT:-}" ] && [ -n "${DISPLAY_ON_AT:-}" ] && [ -z "${_DISPLAY_SCHED_PREV:-}" ]; then
          if _is_in_display_off_window "$DISPLAY_OFF_AT" "$DISPLAY_ON_AT"; then
            _DISPLAY_SCHED_PREV="off"
          else
            _DISPLAY_SCHED_PREV="on"
          fi
        fi
        for id in "${INSTANCES[@]}"; do
          _set_display_power "$id" on || true
          INSTANCE_DISPLAY_OFF[$id]="no"
          INSTANCE_LAST_HASH[$id]=""
          INSTANCE_STALL_COUNT[$id]=0
          INSTANCE_CORRUPT_COUNT[$id]=0
          INSTANCE_CORRUPT_STREAK[$id]=0
          INSTANCE_CORRUPT_COOLDOWN_UNTIL[$id]=0
          INSTANCE_RELAUNCH_AT[$id]=0
          INSTANCE_FIRST_FRAME_SEEN[$id]="no"
          log_instance "$id" "display turned on via ${src_label}"
        done
        drained=$((drained + 1))
        ;;
      restart)
        case "${arg1:-all}" in
          all)
            for id in "${INSTANCES[@]}"; do
              restart_instance "$id" || true
            done
            drained=$((drained + 1))
            ;;
          1|2)
            if [ -n "${INSTANCE_MODE[$arg1]:-}" ]; then
              restart_instance "$arg1" || true
              drained=$((drained + 1))
            fi
            ;;
        esac
        ;;
      next)
        case "${arg1:-1}" in
          all)
            for id in "${INSTANCES[@]}"; do
              if _instance_playlist_active "$id"; then
                INSTANCE_NAV_RETURN_AT[$id]=0
                INSTANCE_NAV_RETURN_URL[$id]=""
                _rotate_playlist_instance "$id" "$now" || true
                drained=$((drained + 1))
              fi
            done
            ;;
          1|2)
            if [ -n "${INSTANCE_MODE[$arg1]:-}" ] && _instance_playlist_active "$arg1"; then
              INSTANCE_NAV_RETURN_AT[$arg1]=0
              INSTANCE_NAV_RETURN_URL[$arg1]=""
              _rotate_playlist_instance "$arg1" "$now" || true
              drained=$((drained + 1))
            fi
            ;;
        esac
        ;;
      navigate)
        if [ "$source" = "cli" ]; then
          if _cli_navigate_instance "$arg1" "$arg2" "$arg3" "$now"; then
            drained=$((drained + 1))
          fi
        else
          if _mqtt_navigate_instance "$arg1" "$arg2" "$arg3" "$now"; then
            drained=$((drained + 1))
          fi
        fi
        ;;
    esac
  done < "$drain_tmp"
  rm -f "$drain_tmp" 2>/dev/null || true
  if [ "$source" = "cli" ]; then
    _CLI_DRAINED_COUNT="$drained"
  else
    _MQTT_DRAINED_COUNT="$drained"
  fi
  return 0
}

_cli_navigate_instance() {
  local id=$1 duration=${2:-0} url=${3:-} now=${4:-$(date +%s)}
  [[ "$id" =~ ^[12]$ ]] || return 1
  [ "${INSTANCE_MODE[$id]:-}" = "chrome" ] || {
    log_instance "$id" "CLI navigate skipped — instance is not Chrome (mode=${INSTANCE_MODE[$id]:-unset})"
    return 1
  }
  if declare -F _url_is_safe_arg >/dev/null 2>&1 && ! _url_is_safe_arg "$url"; then
    log_instance "$id" "CLI navigate rejected — unsafe URL"
    return 1
  fi
  local scheme_lc=""
  [[ "$url" == *"://"* ]] && scheme_lc=$(printf '%s' "${url%%://*}" | tr '[:upper:]' '[:lower:]')
  case "$scheme_lc" in
    http|https)
      url="${scheme_lc}://${url#*://}"
      ;;
    *)
      log_instance "$id" "CLI navigate rejected — disallowed URL scheme"
      return 1
      ;;
  esac
  local rest="${url#*://}"
  if [ -z "$rest" ] || [[ "$rest" == /* ]]; then
    log_instance "$id" "CLI navigate rejected — URL missing host"
    return 1
  fi
  if ! [[ "$duration" =~ ^[0-9]+$ ]]; then
    duration=0
  fi
  [ "$duration" -gt 86400 ] && duration=86400

  local explicit_port=""
  if [ -n "${DEVTOOLS_REMOTE_PORT:-}" ] && [[ "$DEVTOOLS_REMOTE_PORT" =~ ^[0-9]+$ ]]; then
    explicit_port="$DEVTOOLS_REMOTE_PORT"
    if [ "$id" -gt 1 ]; then
      explicit_port=$((explicit_port + id - 1))
    fi
  fi

  local safe_url="$url"
  declare -F _redact_url_credentials >/dev/null 2>&1 && safe_url=$(_redact_url_credentials "$url")

  if _chrome_cdp_navigate "${INSTANCE_PROFILE_DIR[$id]}" "$url" "$explicit_port"; then
    if [ "$duration" -gt 0 ]; then
      if [ -z "${INSTANCE_NAV_RETURN_URL[$id]:-}" ]; then
        INSTANCE_NAV_RETURN_URL[$id]="${INSTANCE_ACTIVE_URL[$id]:-${INSTANCE_URL[$id]:-}}"
      fi
      INSTANCE_NAV_RETURN_AT[$id]=$((now + duration))
      log_instance "$id" "CLI navigated to $safe_url (auto-return in ${duration}s)"
    else
      INSTANCE_NAV_RETURN_AT[$id]=0
      INSTANCE_NAV_RETURN_URL[$id]=""
      log_instance "$id" "CLI navigated to $safe_url"
    fi
    INSTANCE_ACTIVE_URL[$id]="$url"
    INSTANCE_ON_WAITING_PAGE[$id]="no"
    INSTANCE_LAST_HASH[$id]=""
    INSTANCE_STALL_COUNT[$id]=0
    INSTANCE_CORRUPT_COUNT[$id]=0
    INSTANCE_CORRUPT_STREAK[$id]=0
    INSTANCE_CORRUPT_COOLDOWN_UNTIL[$id]=0
    INSTANCE_RELAUNCH_AT[$id]=0
    INSTANCE_FAIL_COUNT[$id]=0
    INSTANCE_FIRST_FRAME_SEEN[$id]="no"
    return 0
  fi

  # Single-URL kiosks start without CDP until first CLI navigate; enable
  # loopback-only CDP on demand and relaunch once so subsequent navigations
  # and popup auto-returns run in-place with zero flicker.
  local port_file="${INSTANCE_PROFILE_DIR[$id]%/}/DevToolsActivePort"
  if [ -z "$explicit_port" ] && [ ! -r "$port_file" ] \
     && declare -F process_alive >/dev/null 2>&1 && process_alive "${INSTANCE_PID[$id]:-}"; then
    declare -p _INSTANCE_CLI_CDP >/dev/null 2>&1 || declare -gA _INSTANCE_CLI_CDP=()
    if [ "${_INSTANCE_CLI_CDP[$id]:-no}" != "yes" ]; then
      _INSTANCE_CLI_CDP[$id]="yes"
      if [ "$duration" -gt 0 ]; then
        if [ -z "${INSTANCE_NAV_RETURN_URL[$id]:-}" ]; then
          INSTANCE_NAV_RETURN_URL[$id]="${INSTANCE_ACTIVE_URL[$id]:-${INSTANCE_URL[$id]:-}}"
        fi
        INSTANCE_NAV_RETURN_AT[$id]=$((now + duration))
      else
        INSTANCE_NAV_RETURN_AT[$id]=0
        INSTANCE_NAV_RETURN_URL[$id]=""
      fi
      INSTANCE_ACTIVE_URL[$id]="$url"
      INSTANCE_ON_WAITING_PAGE[$id]="no"
      INSTANCE_LAST_HASH[$id]=""
      INSTANCE_STALL_COUNT[$id]=0
      INSTANCE_CORRUPT_COUNT[$id]=0
      INSTANCE_CORRUPT_STREAK[$id]=0
      INSTANCE_CORRUPT_COOLDOWN_UNTIL[$id]=0
      INSTANCE_RELAUNCH_AT[$id]=0
      INSTANCE_FAIL_COUNT[$id]=0
      INSTANCE_FIRST_FRAME_SEEN[$id]="no"
      log_instance "$id" "CLI navigate: enabling loopback CDP and relaunching to $safe_url"
      stop_instance "$id"
      refresh_outputs || true
      launch_instance "$id" || { log_instance "$id" "CLI navigate relaunch failed"; return 1; }
      return 0
    fi
  fi

  log_instance "$id" "CLI CDP navigation failed for $safe_url"
  return 1
}

_drain_cli_commands() {
  _CLI_DRAINED_COUNT=0
  local cmd_file="${CLI_CMD_FILE:-${PROFILE_PERSIST_ROOT%/}/kiosk-monitor-cli.cmd}"
  _drain_mqtt_commands "$cmd_file" cli
}

# ======================================================================
# Direct CLI remote control & live screenshot subcommands
# ======================================================================
_find_watchdog_pid() {
  local sf="${STATE_FILE:-/dev/shm/kiosk-monitor.state}"
  local pid="" p_uid="" sf_uid="" gui_uid=""
  if [ -n "${GUI_USER:-}" ] && id -u "$GUI_USER" >/dev/null 2>&1; then
    gui_uid=$(id -u "$GUI_USER" 2>/dev/null || echo "")
  fi
  if [ -r "$sf" ] && [ ! -L "$sf" ]; then
    pid=$(_state_get "STATE_PID" "$sf")
    if [[ "$pid" =~ ^[0-9]+$ ]] && [ "$pid" -gt 1 ] && [ "$pid" -ne "$$" ] && kill -0 "$pid" 2>/dev/null; then
      if [ "${EUID:-$(id -u)}" -eq 0 ]; then
        # Verify state file and target PID ownership before root sends SIGUSR1.
        sf_uid=$(stat -c %u "$sf" 2>/dev/null || stat -f %u "$sf" 2>/dev/null || echo "")
        p_uid=$(ps -p "$pid" -o uid= 2>/dev/null | tr -d '[:space:]' || echo "")
        if { [ "$sf_uid" = "0" ] || { [ -n "$gui_uid" ] && [ "$sf_uid" = "$gui_uid" ]; }; } \
           && { [ "$p_uid" = "0" ] || { [ -n "$gui_uid" ] && [ "$p_uid" = "$gui_uid" ]; }; }; then
          printf '%s\n' "$pid"
          return 0
        fi
      else
        printf '%s\n' "$pid"
        return 0
      fi
    fi
  fi
  # Only consult system-wide systemd/pgrep when using the default STATE_FILE
  # so isolated --config instances never signal an unrelated watchdog.
  if [ "$sf" = "/dev/shm/kiosk-monitor.state" ]; then
    if command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet kiosk-monitor.service 2>/dev/null; then
      pid=$(systemctl show --value -p MainPID kiosk-monitor.service 2>/dev/null || true)
      if [[ "$pid" =~ ^[0-9]+$ ]] && [ "$pid" -gt 1 ] && [ "$pid" -ne "$$" ] && kill -0 "$pid" 2>/dev/null; then
        printf '%s\n' "$pid"
        return 0
      fi
    fi
    if command -v pgrep >/dev/null 2>&1; then
      local cand
      while IFS= read -r cand; do
        [[ "$cand" =~ ^[0-9]+$ ]] || continue
        [ "$cand" -gt 1 ] && [ "$cand" -ne "$$" ] || continue
        if kill -0 "$cand" 2>/dev/null; then
          printf '%s\n' "$cand"
          return 0
        fi
      done < <(pgrep -f 'kiosk-monitor(\.sh)?[[:space:]].*--run' 2>/dev/null || true)
    fi
  fi
  return 1
}

_cli_cmd_file_path() {
  if [ -n "${CLI_CMD_FILE:-}" ]; then
    printf '%s\n' "$CLI_CMD_FILE"
  else
    printf '%s/kiosk-monitor-cli.cmd\n' "$(_remote_config_cache_dir)"
  fi
}

_queue_runtime_command() {
  local wd_pid=$1 cmd_line=$2
  local cmd_file cmd_dir lock_file
  cmd_file=$(_cli_cmd_file_path)
  cmd_dir=$(dirname "$cmd_file")
  lock_file="${cmd_file}.lock"
  if [ -L "$cmd_file" ] || [ -L "$lock_file" ]; then
    printf 'Error: refusing to write to symlinked command queue %s\n' "$cmd_file" >&2
    return 1
  fi
  if [ ! -d "$cmd_dir" ]; then
    mkdir -p "$cmd_dir" 2>/dev/null || { printf 'Error: cannot create runtime dir %s\n' "$cmd_dir" >&2; return 1; }
    if [ "${EUID:-$(id -u)}" -eq 0 ] && [ -n "${GUI_USER:-}" ] && [ "$GUI_USER" != "root" ] && id -u "$GUI_USER" >/dev/null 2>&1; then
      chown "$GUI_USER":"$GUI_USER" "$cmd_dir" 2>/dev/null || true
    fi
  fi
  if command -v flock >/dev/null 2>&1; then
    (
      umask 077
      exec 201>"$lock_file"
      flock -x 201 2>/dev/null || true
      printf '%s\n' "$cmd_line" >> "$cmd_file"
      chmod 0600 "$cmd_file" "$lock_file" 2>/dev/null || true
    ) || { printf 'Error: cannot write command queue %s\n' "$cmd_file" >&2; return 1; }
  else
    (
      umask 077
      printf '%s\n' "$cmd_line" >> "$cmd_file"
      chmod 0600 "$cmd_file" 2>/dev/null || true
    ) || { printf 'Error: cannot write command queue %s\n' "$cmd_file" >&2; return 1; }
  fi
  if [ "${EUID:-$(id -u)}" -eq 0 ] && [ -n "${GUI_USER:-}" ] && [ "$GUI_USER" != "root" ] && id -u "$GUI_USER" >/dev/null 2>&1; then
    chown "$GUI_USER":"$GUI_USER" "$cmd_file" 2>/dev/null || true
    [ -e "$lock_file" ] && chown "$GUI_USER":"$GUI_USER" "$lock_file" 2>/dev/null || true
  fi
  if ! kill -USR1 "$wd_pid" 2>/dev/null; then
    printf 'Error: failed to signal SIGUSR1 to watchdog PID %s\n' "$wd_pid" >&2
    return 1
  fi
  return 0
}

_cli_prepare_gui_session() {
  if [ -z "${GUI_USER:-}" ] || [ "$GUI_USER" = "root" ]; then
    auto_detect_gui_user 2>/dev/null || true
  fi
  if [ -z "${GUI_USER:-}" ]; then
    GUI_USER=$(id -un 2>/dev/null || echo "")
  fi
  GUI_UID=$(id -u "$GUI_USER" 2>/dev/null || true)
  [ -n "${GUI_UID:-}" ] || { printf 'Error: unable to resolve desktop user GUI_USER.\n' >&2; return 1; }
  export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/${GUI_UID}}"
  case "${SESSION_TYPE:-}" in
    wayland|x11) return 0 ;;
  esac
  if _detect_wayland "$GUI_UID" 2>/dev/null; then
    return 0
  fi
  if _detect_x11 "$GUI_UID" 2>/dev/null; then
    return 0
  fi
  printf 'Error: no reachable Wayland or X11 display session detected for user %s.\n' "$GUI_USER" >&2
  return 1
}

cli_display_self() {
  if [ "$#" -ne 1 ]; then
    printf 'Error: --display requires exactly one argument: on or off\n' >&2
    return 2
  fi
  local state=$1
  case "$state" in
    on|off) ;;
    *)
      printf 'Error: --display expects strictly "on" or "off" (got "%s")\n' "$state" >&2
      return 2
      ;;
  esac
  main_init
  if [ -z "${GUI_USER:-}" ] || [ "$GUI_USER" = "root" ]; then
    auto_detect_gui_user 2>/dev/null || true
  fi
  local wd_pid=""
  wd_pid=$(_find_watchdog_pid 2>/dev/null || true)
  if [ -n "$wd_pid" ]; then
    _queue_runtime_command "$wd_pid" "display_${state}" || return 1
    printf 'Queued display_%s for watchdog PID %s.\n' "$state" "$wd_pid"
    return 0
  fi

  # Watchdog not running: fall back directly to wlopm (Wayland) or xset dpms (X11).
  _cli_prepare_gui_session || return 1
  PROFILE_RUNTIME_ROOT="${PROFILE_ROOT:-$(gui_user_home "${GUI_USER:-${USER:-}}")/.local/share/kiosk-monitor}"
  setup_instances
  refresh_outputs >/dev/null 2>&1 || true

  if [ "${SESSION_TYPE:-}" = "x11" ]; then
    if _set_display_power 1 "$state"; then
      printf 'Display turned %s (X11 DPMS).\n' "$state"
      return 0
    fi
    printf 'Error: failed to toggle X11 DPMS display power (xset unavailable or failed).\n' >&2
    return 1
  fi

  if ! command -v wlopm >/dev/null 2>&1; then
    printf 'Error: wlopm not found in PATH (required to control Wayland display power).\n' >&2
    return 1
  fi
  local -a targets=()
  local -A seen_out=()
  local id out
  for id in "${INSTANCES[@]}"; do
    resolve_output_geometry "$id" >/dev/null 2>&1 || true
    out="${INSTANCE_OUTPUT[$id]:-}"
    if [ -n "$out" ] && [ -z "${seen_out[$out]:-}" ]; then
      seen_out["$out"]=1
      targets+=( "$out" )
    fi
  done
  if [ "${#targets[@]}" -eq 0 ]; then
    for out in "${OUTPUTS_NAMES[@]}"; do
      if [ -n "$out" ] && [ -z "${seen_out[$out]:-}" ]; then
        seen_out["$out"]=1
        targets+=( "$out" )
      fi
    done
  fi
  if [ "${#targets[@]}" -eq 0 ]; then
    printf 'Error: no connected Wayland outputs found.\n' >&2
    return 1
  fi
  local ok=0 fail=0
  for out in "${targets[@]}"; do
    if as_gui wlopm "--${state}" "$out" >/dev/null 2>&1; then
      ok=$((ok + 1))
    else
      printf 'Error: wlopm --%s %s failed.\n' "$state" "$out" >&2
      fail=$((fail + 1))
    fi
  done
  [ "$ok" -gt 0 ] && [ "$fail" -eq 0 ] || return 1
  printf 'Display turned %s (%s).\n' "$state" "${targets[*]}"
  return 0
}

cli_next_self() {
  if [ "$#" -gt 1 ]; then
    printf 'Error: --next accepts at most one argument: 1, 2, or all\n' >&2
    return 2
  fi
  local target="${1:-1}"
  case "$target" in
    1|2|all) ;;
    *)
      printf 'Error: --next target must be 1, 2, or all (got "%s")\n' "$target" >&2
      return 2
      ;;
  esac
  main_init
  if [ -z "${GUI_USER:-}" ] || [ "$GUI_USER" = "root" ]; then
    auto_detect_gui_user 2>/dev/null || true
  fi
  local wd_pid=""
  wd_pid=$(_find_watchdog_pid 2>/dev/null || true)
  if [ -z "$wd_pid" ]; then
    printf 'Error: kiosk-monitor watchdog is not running (cannot advance playlist).\n' >&2
    return 1
  fi
  _queue_runtime_command "$wd_pid" "next ${target}" || return 1
  printf 'Queued playlist advance (next %s) for watchdog PID %s.\n' "$target" "$wd_pid"
  return 0
}

cli_navigate_self() {
  local target="1" url="" duration="0"
  local -a pos=()
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --duration)
        shift
        [ "$#" -gt 0 ] || { printf 'Error: --duration requires seconds (0..86400)\n' >&2; return 2; }
        duration="$1"
        ;;
      --duration=*)
        duration="${1#--duration=}"
        ;;
      --)
        shift
        while [ "$#" -gt 0 ]; do
          pos+=( "$1" )
          shift
        done
        break
        ;;
      -*)
        printf 'Error: unknown --navigate option: %s\n' "$1" >&2
        return 2
        ;;
      *)
        pos+=( "$1" )
        ;;
    esac
    shift
  done

  if [ "${#pos[@]}" -eq 1 ]; then
    target="1"
    url="${pos[0]}"
  elif [ "${#pos[@]}" -eq 2 ]; then
    target="${pos[0]}"
    url="${pos[1]}"
  else
    printf 'Error: usage: kiosk-monitor --navigate [1|2] URL [--duration SEC]\n' >&2
    return 2
  fi

  case "$target" in
    1|2) ;;
    *)
      printf 'Error: --navigate instance must be 1 or 2 (got "%s")\n' "$target" >&2
      return 2
      ;;
  esac
  if ! [[ "$duration" =~ ^[0-9]+$ ]] || [ "$duration" -gt 86400 ]; then
    printf 'Error: --duration must be an integer between 0 and 86400 (got "%s")\n' "$duration" >&2
    return 2
  fi
  if ! _url_is_safe_arg "$url"; then
    printf 'Error: --navigate rejected unsafe URL\n' >&2
    return 2
  fi
  local scheme_lc=""
  [[ "$url" == *"://"* ]] && scheme_lc=$(printf '%s' "${url%%://*}" | tr '[:upper:]' '[:lower:]')
  case "$scheme_lc" in
    http|https)
      url="${scheme_lc}://${url#*://}"
      ;;
    *)
      printf 'Error: --navigate only allows http:// or https:// URLs\n' >&2
      return 2
      ;;
  esac
  local rest="${url#*://}"
  if [ -z "$rest" ] || [[ "$rest" == /* ]]; then
    printf 'Error: --navigate URL is missing host\n' >&2
    return 2
  fi

  main_init
  if [ -z "${GUI_USER:-}" ] || [ "$GUI_USER" = "root" ]; then
    auto_detect_gui_user 2>/dev/null || true
  fi
  local wd_pid=""
  wd_pid=$(_find_watchdog_pid 2>/dev/null || true)
  if [ -z "$wd_pid" ]; then
    printf 'Error: kiosk-monitor watchdog is not running (cannot navigate).\n' >&2
    return 1
  fi
  _queue_runtime_command "$wd_pid" "navigate ${target} ${duration} ${url}" || return 1
  local safe_url
  safe_url=$(_redact_url_credentials "$url")
  if [ "$duration" -gt 0 ]; then
    printf 'Queued navigate for instance %s -> %s (duration %ss, watchdog PID %s).\n' "$target" "$safe_url" "$duration" "$wd_pid"
  else
    printf 'Queued navigate for instance %s -> %s (watchdog PID %s).\n' "$target" "$safe_url" "$wd_pid"
  fi
  return 0
}

cli_screenshot_self() {
  local id="1" out_path=""
  local -a pos=()
  while [ "$#" -gt 0 ]; do
    case "$1" in
      -o|--output)
        shift
        [ "$#" -gt 0 ] || { printf 'Error: %s requires a file path\n' "--output" >&2; return 2; }
        out_path="$1"
        ;;
      --output=*)
        out_path="${1#--output=}"
        ;;
      -*)
        printf 'Error: unknown --screenshot option: %s\n' "$1" >&2
        return 2
        ;;
      *)
        pos+=( "$1" )
        ;;
    esac
    shift
  done

  if [ "${#pos[@]}" -gt 1 ]; then
    printf 'Error: usage: kiosk-monitor --screenshot [1|2] [-o PATH | --output PATH]\n' >&2
    return 2
  fi
  if [ "${#pos[@]}" -eq 1 ]; then
    id="${pos[0]}"
  fi
  case "$id" in
    1|2) ;;
    *)
      printf 'Error: --screenshot instance must be 1 or 2 (got "%s")\n' "$id" >&2
      return 2
      ;;
  esac
  if [ -z "$out_path" ]; then
    out_path="/tmp/kiosk-monitor-screen-${id}.png"
  fi
  if [ -d "$out_path" ] || [[ "$out_path" == */ ]]; then
    printf 'Error: screenshot output path is a directory: %s\n' "$out_path" >&2
    return 1
  fi
  if [ -L "$out_path" ]; then
    printf 'Error: refusing to overwrite symlinked output path: %s\n' "$out_path" >&2
    return 1
  fi

  main_init
  local sf="${STATE_FILE:-/dev/shm/kiosk-monitor.state}"
  local state_target=""
  if [ -r "$sf" ] && [ ! -L "$sf" ]; then
    state_target=$(_state_get "STATE_${id}_TARGET" "$sf")
  fi
  if [ "$id" = "2" ] && [ -z "${MODE2:-}" ] && [ -z "$state_target" ]; then
    printf 'Error: instance 2 is not configured.\n' >&2
    return 1
  fi

  _cli_prepare_gui_session || return 1
  PROFILE_RUNTIME_ROOT="${PROFILE_ROOT:-$(gui_user_home "${GUI_USER:-${USER:-}}")/.local/share/kiosk-monitor}"
  setup_instances
  if ! refresh_outputs >/dev/null 2>&1 || [ "${#OUTPUTS_NAMES[@]}" -eq 0 ]; then
    printf 'Error: no connected display outputs found (backend=%s).\n' "${SESSION_TYPE:-unknown}" >&2
    return 1
  fi

  local out_name=""
  if [ -n "$state_target" ] && [ -n "${OUTPUT_GEOMETRY[$state_target]:-}" ]; then
    out_name="$state_target"
  elif [ -n "${INSTANCE_MODE[$id]:-}" ]; then
    resolve_output_geometry "$id" >/dev/null 2>&1 || true
    out_name="${INSTANCE_OUTPUT[$id]:-}"
  fi
  if [ -z "$out_name" ] || [ -z "${OUTPUT_GEOMETRY[$out_name]:-}" ]; then
    printf 'Error: output "%s" for instance %s is not connected.\n' "${out_name:-auto}" "$id" >&2
    return 1
  fi

  local out_dir tmp
  out_dir=$(dirname "$out_path")
  mkdir -p "$out_dir" 2>/dev/null || { printf 'Error: cannot create output directory %s\n' "$out_dir" >&2; return 1; }
  tmp=$(umask 077 && mktemp "${out_dir%/}/.kiosk-monitor-screen.XXXXXX" 2>/dev/null) || {
    printf 'Error: cannot create temporary screenshot file in %s\n' "$out_dir" >&2
    return 1
  }
  chmod 0600 "$tmp" 2>/dev/null || true

  local captured="no"
  if [ "${SESSION_TYPE:-}" = "x11" ]; then
    local geo="${OUTPUT_GEOMETRY[$out_name]:-}" gx gy gw gh
    # shellcheck disable=SC2086
    set -- $geo
    gx=$1; gy=$2; gw=$3; gh=$4
    if command -v import >/dev/null 2>&1; then
      if as_gui import -silent -window root -crop "${gw}x${gh}+${gx}+${gy}" \
            -display "${DISPLAY:-:0}" png:- >"$tmp" 2>/dev/null && [ -s "$tmp" ]; then
        captured="yes"
      fi
    fi
    if [ "$captured" = "no" ] && command -v maim >/dev/null 2>&1; then
      if as_gui maim -g "${gw}x${gh}+${gx}+${gy}" -f png >"$tmp" 2>/dev/null && [ -s "$tmp" ]; then
        captured="yes"
      fi
    fi
    if [ "$captured" = "no" ]; then
      rm -f "$tmp"
      printf 'Error: X11 screenshot capture failed for output %s (install imagemagick or maim).\n' "$out_name" >&2
      return 1
    fi
  else
    if ! command -v grim >/dev/null 2>&1; then
      rm -f "$tmp"
      printf 'Error: grim not found in PATH (required for Wayland screenshots).\n' >&2
      return 1
    fi
    if as_gui grim -o "$out_name" -t png - >"$tmp" 2>/dev/null && [ -s "$tmp" ]; then
      captured="yes"
    else
      rm -f "$tmp"
      printf 'Error: grim capture failed for output %s.\n' "$out_name" >&2
      return 1
    fi
  fi

  chmod 0600 "$tmp" 2>/dev/null || true
  if ! mv -f "$tmp" "$out_path" 2>/dev/null; then
    rm -f "$tmp"
    printf 'Error: failed to save screenshot to %s\n' "$out_path" >&2
    return 1
  fi
  printf '%s\n' "$out_path"
  return 0
}

# ======================================================================
# Alert Webhooks (local-only; async fire-and-forget with per-key cooldown)
# ======================================================================
_validate_alert_webhook_url() {
  local raw="${1:-${ALERT_WEBHOOK_URL:-}}"
  [ -n "$raw" ] || return 1
  local allow_http
  allow_http=$(printf '%s' "${ALERT_WEBHOOK_ALLOW_INSECURE_HTTP:-false}" | tr '[:upper:]' '[:lower:]')
  if ! _url_is_safe_arg "$raw"; then
    echo "alert-webhook: URL contains unsafe characters or leading '-'" >&2
    return 1
  fi
  local scheme_lc=""
  [[ "$raw" == *"://"* ]] && scheme_lc=$(printf '%s' "${raw%%://*}" | tr '[:upper:]' '[:lower:]')
  case "$scheme_lc" in
    https)
      raw="https://${raw#*://}"
      ;;
    http)
      if [ "$allow_http" != "true" ]; then
        echo "alert-webhook: rejecting plain http:// URL (HTTPS required unless ALERT_WEBHOOK_ALLOW_INSECURE_HTTP=true)" >&2
        return 1
      fi
      raw="http://${raw#*://}"
      ;;
    *)
      echo "alert-webhook: unsupported URL scheme (only https:// allowed by default)" >&2
      return 1
      ;;
  esac
  local rest="${raw#*://}"
  if [ -z "$rest" ] || [[ "$rest" == /* ]]; then
    echo "alert-webhook: URL is missing host" >&2
    return 1
  fi
  printf '%s\n' "$raw"
}

_detect_alert_webhook_format() {
  local url=${1:-} fmt
  fmt=$(printf '%s' "${2:-${ALERT_WEBHOOK_FORMAT:-auto}}" | tr '[:upper:]' '[:lower:]')
  case "$fmt" in
    json|ntfy|discord|slack)
      printf '%s\n' "$fmt"
      return 0
      ;;
  esac
  local url_lc hostpath host path
  url_lc=$(printf '%s' "$url" | tr '[:upper:]' '[:lower:]')
  hostpath="${url_lc#*://}"
  host="${hostpath%%[/?#]*}"
  host="${host##*@}"
  host="${host%:*}"
  if [ "$hostpath" = "${hostpath#*/}" ]; then
    path="/"
  else
    path="/${hostpath#*/}"
  fi
  path="${path%%[?#]*}"
  case "$host" in
    ntfy.sh|*.ntfy.sh)
      printf 'ntfy\n'; return 0 ;;
    hooks.slack.com)
      printf 'slack\n'; return 0 ;;
    discord.com|*.discord.com|discordapp.com|*.discordapp.com)
      case "$path" in
        /api/webhooks|/api/webhooks/*)
          printf 'discord\n'; return 0 ;;
      esac
      ;;
  esac
  case "$path" in
    /ntfy|/ntfy/*|*/ntfy|*/ntfy/*)
      printf 'ntfy\n'; return 0 ;;
  esac
  printf 'json\n'
}

_send_alert_webhook() {
  local id=$1 event=$2 msg=$3
  local now="${4:-$(date +%s)}"
  _ALERT_LAST_PID=""
  [ -n "${ALERT_WEBHOOK_URL:-}" ] || return 0
  command -v curl >/dev/null 2>&1 || return 0
  event=$(printf '%s' "$event" | tr -cd 'A-Za-z0-9_.-')
  [ -n "$event" ] || event="alert"
  msg=$(printf '%s' "$msg" | tr '\t' ' ' | tr -d '\000-\037\177')

  local eff_url
  if ! eff_url=$(_validate_alert_webhook_url "$ALERT_WEBHOOK_URL" 2>/dev/null); then
    log "Alert webhook skipped: invalid ALERT_WEBHOOK_URL"
    return 1
  fi
  if [ -n "${ALERT_WEBHOOK_AUTH_FILE:-}" ] && [ ! -r "$ALERT_WEBHOOK_AUTH_FILE" ]; then
    log "Alert webhook skipped: ALERT_WEBHOOK_AUTH_FILE '$ALERT_WEBHOOK_AUTH_FILE' is not readable"
    return 1
  fi

  # Ensure associative array exists even when loaded standalone in unit tests.
  declare -p ALERT_LAST_SENT >/dev/null 2>&1 || declare -gA ALERT_LAST_SENT=()
  local cooldown="${ALERT_COOLDOWN:-900}"
  [[ "$cooldown" =~ ^[0-9]+$ ]] || cooldown=900
  local key="${id}:${event}"
  local last="${ALERT_LAST_SENT[$key]:-0}"
  [[ "$last" =~ ^[0-9]+$ ]] || last=0
  if [ "$cooldown" -gt 0 ] && [ "$last" -gt 0 ] && [ $((now - last)) -lt "$cooldown" ]; then
    debug "Alert webhook suppressed by cooldown for ${key} ($((cooldown - (now - last)))s remaining)"
    return 0
  fi
  ALERT_LAST_SENT[$key]="$now"

  local fmt allow_http proto_spec
  fmt=$(_detect_alert_webhook_format "$eff_url" "${ALERT_WEBHOOK_FORMAT:-auto}")
  allow_http=$(printf '%s' "${ALERT_WEBHOOK_ALLOW_INSECURE_HTTP:-false}" | tr '[:upper:]' '[:lower:]')
  if [ "$allow_http" = "true" ]; then
    proto_spec="=http,https"
  else
    proto_spec="=https"
  fi

  local host mode output ts_iso
  host=$(hostname -s 2>/dev/null || hostname 2>/dev/null || echo "kiosk")
  mode="${INSTANCE_MODE[$id]:-unknown}"
  output="${INSTANCE_OUTPUT[$id]:-auto}"
  ts_iso=$(date -u '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null || printf '%s' "$now")

  local cfg_stdin=""
  # Pass webhook URL and headers via curl -K - stdin so path tokens and auth
  # secrets never appear in argv process listings.
  cfg_stdin+="url = \"$(_curl_cfg_escape "$eff_url")\""$'\n'
  if [ "$fmt" = "ntfy" ]; then
    local prio="default" tags="warning,tv"
    case "$event" in
      backoff|oom|output_disconnected) prio="high"; tags="rotating_light,tv" ;;
    esac
    cfg_stdin+="header = \"Title: $(_curl_cfg_escape "kiosk-monitor (${host}): ${event}")\""$'\n'
    cfg_stdin+="header = \"Priority: ${prio}\""$'\n'
    cfg_stdin+="header = \"Tags: ${tags}\""$'\n'
    cfg_stdin+="header = \"Content-Type: text/plain; charset=utf-8\""$'\n'
  else
    cfg_stdin+="header = \"Content-Type: application/json\""$'\n'
  fi

  local -a redir_args=( -L --max-redirs 3 )
  if [ -n "${ALERT_WEBHOOK_AUTH_FILE:-}" ]; then
    # Never follow redirects when custom auth headers are attached.
    redir_args=( --max-redirs 0 )
    local auth_line
    while IFS= read -r auth_line || [ -n "$auth_line" ]; do
      auth_line="${auth_line%$'\r'}"
      auth_line="${auth_line#"${auth_line%%[![:space:]]*}"}"
      auth_line="${auth_line%"${auth_line##*[![:space:]]}"}"
      case "$auth_line" in ""|\#*) continue ;; esac
      cfg_stdin+="header = \"$(_curl_cfg_escape "$auth_line")\""$'\n'
    done < "$ALERT_WEBHOOK_AUTH_FILE"
  fi

  local ver="${SCRIPT_VERSION:-}"
  (
    payload_tmp=$(mktemp 2>/dev/null) || exit 0
    chmod 0600 "$payload_tmp" 2>/dev/null || true
    trap 'rm -f "$payload_tmp"' EXIT
    if [ "$fmt" = "ntfy" ]; then
      printf '[%s %s@%s] %s\n' "$id" "$mode" "$output" "$msg" > "$payload_tmp"
    else
      command -v python3 >/dev/null 2>&1 || exit 0
      KM_ALERT_FMT="$fmt" \
      KM_ALERT_VERSION="$ver" \
      KM_ALERT_HOST="$host" \
      KM_ALERT_TS="$ts_iso" \
      KM_ALERT_INSTANCE="$id" \
      KM_ALERT_MODE="$mode" \
      KM_ALERT_OUTPUT="$output" \
      KM_ALERT_EVENT="$event" \
      KM_ALERT_MSG="$msg" \
      python3 - <<'PY_ALERT' > "$payload_tmp" 2>/dev/null || exit 0
import json, os, sys

fmt = os.environ.get("KM_ALERT_FMT", "json")
host = os.environ.get("KM_ALERT_HOST", "")
inst = os.environ.get("KM_ALERT_INSTANCE", "")
mode = os.environ.get("KM_ALERT_MODE", "")
output = os.environ.get("KM_ALERT_OUTPUT", "")
event = os.environ.get("KM_ALERT_EVENT", "")
msg = os.environ.get("KM_ALERT_MSG", "")
summary = f"[kiosk-monitor] {host} [{inst} {mode}@{output}] {event}: {msg}"

if fmt == "discord":
    body = {"content": summary}
elif fmt == "slack":
    body = {"text": summary}
else:
    body = {
        "source": "kiosk-monitor",
        "version": os.environ.get("KM_ALERT_VERSION", ""),
        "host": host,
        "timestamp": os.environ.get("KM_ALERT_TS", ""),
        "instance": int(inst) if inst.isdigit() else inst,
        "mode": mode,
        "output": output,
        "event": event,
        "message": msg,
    }

sys.stdout.write(json.dumps(body))
PY_ALERT
    fi
    # Deliberately never inherit IGNORE_TLS_ERRORS (-k / --insecure).
    printf '%s' "$cfg_stdin" | curl -sS \
      "${redir_args[@]}" \
      --proto "$proto_spec" --proto-redir "$proto_spec" \
      --connect-timeout 3 --max-time 6 \
      -X POST --data-binary "@${payload_tmp}" \
      -o /dev/null \
      -K - >/dev/null 2>&1 || true
  ) 200>&- &
  _ALERT_LAST_PID=$!
  return 0
}

_doctor_check_remote_config() {
  [ -n "${REMOTE_CONFIG_URL:-}" ] || return 0
  local eff_url err_msg
  if eff_url=$(_expand_remote_config_url "$REMOTE_CONFIG_URL" 2>&1); then
    local red_u
    red_u=$(_redact_url_credentials "$eff_url")
    case "$eff_url" in
      http://*)
        doctor_warn "REMOTE_CONFIG_URL uses plain HTTP ($red_u) via REMOTE_CONFIG_ALLOW_INSECURE_HTTP=true — prefer HTTPS"
        ;;
      https://*)
        doctor_ok "REMOTE_CONFIG_URL is HTTPS: $red_u (interval=${REMOTE_CONFIG_INTERVAL:-300}s)"
        ;;
    esac
  else
    err_msg="$eff_url"
    doctor_error "REMOTE_CONFIG_URL invalid: $err_msg"
  fi
  if [ -n "${REMOTE_CONFIG_AUTH_FILE:-}" ]; then
    if [ ! -r "$REMOTE_CONFIG_AUTH_FILE" ]; then
      doctor_error "REMOTE_CONFIG_AUTH_FILE is not readable: $REMOTE_CONFIG_AUTH_FILE"
    else
      local perms
      perms=$(stat -c %a "$REMOTE_CONFIG_AUTH_FILE" 2>/dev/null || echo "")
      if [[ "$perms" =~ ^[0-9]+$ ]] && [ $(( 8#$perms & 8#077 )) -ne 0 ]; then
        doctor_warn "REMOTE_CONFIG_AUTH_FILE $REMOTE_CONFIG_AUTH_FILE has permissive mode $perms — run chmod 0600"
      else
        doctor_ok "REMOTE_CONFIG_AUTH_FILE readable with restricted permissions: $REMOTE_CONFIG_AUTH_FILE"
      fi
    fi
  fi
  if [ -n "${REMOTE_CONFIG_SHA256:-}" ]; then
    if [[ "${REMOTE_CONFIG_SHA256,,}" =~ ^[0-9a-f]{64}$ ]]; then
      doctor_ok "REMOTE_CONFIG_SHA256 digest format valid"
    else
      doctor_error "REMOTE_CONFIG_SHA256 must be a 64-character hex SHA256 digest"
    fi
  fi
  local cache_dir meta_file cache_file
  cache_dir=$(_remote_config_cache_dir)
  cache_file="${cache_dir%/}/remote-config.cache"
  meta_file="${cache_dir%/}/remote-config.meta"
  if [ -f "$cache_file" ]; then
    local st="" src="" ts=""
    if [ -r "$meta_file" ]; then
      st=$(awk -F= '$1=="STATUS"{print $2; exit}' "$meta_file" 2>/dev/null || true)
      src=$(awk -F= '$1=="SOURCE"{print $2; exit}' "$meta_file" 2>/dev/null || true)
      ts=$(awk -F= '$1=="LAST_SYNC"{print $2; exit}' "$meta_file" 2>/dev/null || true)
    fi
    doctor_ok "remote config cache present at $cache_file (status=${st:-cached}, source=${src:-cache}, last_sync=${ts:-0})"
  else
    doctor_warn "no remote config cache yet at $cache_file (will populate on first --run sync)"
  fi
}

_doctor_check_mqtt() {
  [ -n "${MQTT_HOST:-}" ] || return 0
  local node_id proto="plain" perms=""
  node_id=$(_mqtt_effective_node_id)
  if [ "${MQTT_TLS:-false}" = "true" ]; then
    proto="TLS"
    [ "${MQTT_TLS_INSECURE:-false}" = "true" ] && proto="TLS (insecure)"
  fi
  doctor_ok "MQTT configured: ${MQTT_HOST}:${MQTT_PORT:-1883} (${proto}, node=${node_id}, prefix=${MQTT_TOPIC_PREFIX:-kiosk-monitor}, discovery=${MQTT_DISCOVERY_PREFIX:-disabled}, commands=${MQTT_ALLOW_COMMANDS:-true}, navigate=${MQTT_ALLOW_NAVIGATE:-true})"

  if [ -n "${MQTT_PASSWORD_FILE:-}" ]; then
    if [ ! -r "$MQTT_PASSWORD_FILE" ]; then
      doctor_error "MQTT_PASSWORD_FILE is not readable: $MQTT_PASSWORD_FILE"
    else
      perms=$(stat -c %a "$MQTT_PASSWORD_FILE" 2>/dev/null || stat -f %Lp "$MQTT_PASSWORD_FILE" 2>/dev/null || echo "")
      if [[ "$perms" =~ ^[0-9]+$ ]] && [ $(( 8#$perms & 8#077 )) -ne 0 ]; then
        doctor_warn "MQTT_PASSWORD_FILE $MQTT_PASSWORD_FILE has permissive mode $perms — run chmod 0600"
      else
        doctor_ok "MQTT_PASSWORD_FILE readable with restricted permissions: $MQTT_PASSWORD_FILE"
      fi
    fi
  fi

  if [ -n "${MQTT_PASSWORD:-}" ] && [ -f "$CONFIG_FILE" ] \
     && grep -Eq "^MQTT_PASSWORD=([^'\"[:space:]]|'[^']+'|\"[^\"]+\")" "$CONFIG_FILE" 2>/dev/null; then
    perms=$(stat -c %a "$CONFIG_FILE" 2>/dev/null || stat -f %Lp "$CONFIG_FILE" 2>/dev/null || echo "")
    if [[ "$perms" =~ ^[0-9]+$ ]] && [ $(( 8#$perms & 8#007 )) -ne 0 ]; then
      doctor_warn "config file $CONFIG_FILE contains MQTT_PASSWORD and is world-readable (mode $perms) — run chmod 0640 or move password to a 0600 MQTT_PASSWORD_FILE"
    fi
  fi

  if command -v python3 >/dev/null 2>&1; then
    local probe_out="" probe_rc=0
    probe_out=$(KM_MQTT_HOST="$MQTT_HOST" KM_MQTT_PORT="${MQTT_PORT:-1883}" \
      KM_MQTT_TLS="${MQTT_TLS:-false}" KM_MQTT_TLS_INSECURE="${MQTT_TLS_INSECURE:-false}" \
      python3 - <<'PY' 2>&1
import os, socket, ssl, sys

host = os.environ["KM_MQTT_HOST"]
port = int(os.environ.get("KM_MQTT_PORT", "1883") or "1883")
use_tls = os.environ.get("KM_MQTT_TLS", "false") == "true"
insecure = os.environ.get("KM_MQTT_TLS_INSECURE", "false") == "true"

sock = None
try:
    raw = socket.create_connection((host, port), timeout=3.0)
    if use_tls:
        ctx = ssl.create_default_context()
        if insecure:
            ctx.check_hostname = False
            ctx.verify_mode = ssl.CERT_NONE
        sock = ctx.wrap_socket(raw, server_hostname=host)
    else:
        sock = raw
except ssl.SSLCertVerificationError as exc:
    print(f"tls-verify:{exc}")
    sys.exit(2)
except Exception as exc:
    print(str(exc))
    sys.exit(1)
finally:
    if sock is not None:
        try:
            sock.close()
        except OSError:
            pass
PY
    ) || probe_rc=$?
    if [ "$probe_rc" -eq 0 ]; then
      doctor_ok "MQTT broker ${MQTT_HOST}:${MQTT_PORT:-1883} TCP reachable (${proto})"
    elif [ "$probe_rc" -eq 2 ]; then
      doctor_warn "MQTT broker ${MQTT_HOST}:${MQTT_PORT:-1883} TLS certificate verification failed (${probe_out#tls-verify:}) — install CA cert or set MQTT_TLS_INSECURE=true for self-signed LAN brokers"
    else
      doctor_warn "MQTT broker ${MQTT_HOST}:${MQTT_PORT:-1883} unreachable (${probe_out:-connection failed})"
    fi
  fi
}

_doctor_check_alerts() {
  [ -n "${ALERT_WEBHOOK_URL:-}" ] || return 0
  local eff_url err_msg
  if eff_url=$(_validate_alert_webhook_url "$ALERT_WEBHOOK_URL" 2>&1); then
    local red_u fmt_eff fmt_disp
    red_u=$(_redact_url_credentials "$eff_url")
    fmt_eff=$(_detect_alert_webhook_format "$eff_url" "${ALERT_WEBHOOK_FORMAT:-auto}")
    if [ "${ALERT_WEBHOOK_FORMAT:-auto}" = "auto" ]; then
      fmt_disp="auto/${fmt_eff}"
    else
      fmt_disp="${ALERT_WEBHOOK_FORMAT}"
    fi
    case "$eff_url" in
      http://*)
        doctor_warn "ALERT_WEBHOOK_URL uses plain HTTP ($red_u) via ALERT_WEBHOOK_ALLOW_INSECURE_HTTP=true — prefer HTTPS (format=${fmt_disp}, cooldown=${ALERT_COOLDOWN:-900}s)"
        ;;
      https://*)
        doctor_ok "ALERT_WEBHOOK_URL is HTTPS: $red_u (format=${fmt_disp}, cooldown=${ALERT_COOLDOWN:-900}s)"
        ;;
    esac
  else
    err_msg="$eff_url"
    doctor_error "ALERT_WEBHOOK_URL invalid: $err_msg"
  fi
  if [ -n "${ALERT_WEBHOOK_AUTH_FILE:-}" ]; then
    if [ ! -r "$ALERT_WEBHOOK_AUTH_FILE" ]; then
      doctor_error "ALERT_WEBHOOK_AUTH_FILE is not readable: $ALERT_WEBHOOK_AUTH_FILE"
    else
      local perms
      perms=$(stat -c %a "$ALERT_WEBHOOK_AUTH_FILE" 2>/dev/null || stat -f %Lp "$ALERT_WEBHOOK_AUTH_FILE" 2>/dev/null || echo "")
      if [[ "$perms" =~ ^[0-9]+$ ]] && [ $(( 8#$perms & 8#077 )) -ne 0 ]; then
        doctor_warn "ALERT_WEBHOOK_AUTH_FILE $ALERT_WEBHOOK_AUTH_FILE has permissive mode $perms — run chmod 0600"
      else
        doctor_ok "ALERT_WEBHOOK_AUTH_FILE readable with restricted permissions: $ALERT_WEBHOOK_AUTH_FILE"
      fi
    fi
  fi
}

_doctor_check_corrupt_detect() {
  local mode="${CORRUPT_DETECT:-auto}" retries="${CORRUPT_RETRIES:-3}"
  if [ "$mode" = "false" ] || [ "$retries" = "0" ]; then
    doctor_ok "corrupt-video detection disabled (CORRUPT_DETECT=${mode}, CORRUPT_RETRIES=${retries})"
    return 0
  fi
  doctor_ok "corrupt-video detection enabled (CORRUPT_DETECT=${mode}, CORRUPT_RETRIES=${retries})"
  if [ "${SESSION_TYPE:-}" = "x11" ]; then
    local id active_any="no"
    for id in "${INSTANCES[@]}"; do
      if _corrupt_detect_active_for_instance "$id"; then
        active_any="yes"
        break
      fi
    done
    if [ "$active_any" = "yes" ] && ! command -v import >/dev/null 2>&1 && ! command -v maim >/dev/null 2>&1; then
      doctor_warn "X11 corrupt-video detection requires imagemagick (import) or maim; xwd fallback skips pixel analysis"
    fi
  fi
}

_doctor_check_playlist() {
  local id rot_iv len sth stall_window
  for id in "${INSTANCES[@]}"; do
    [ "${INSTANCE_MODE[$id]:-}" = "chrome" ] || continue
    rot_iv="${INSTANCE_ROTATE_INTERVAL[$id]:-0}"
    len="${INSTANCE_PLAYLIST_LEN[$id]:-1}"
    if [ "$len" -gt 1 ] && [ "$rot_iv" -gt 0 ]; then
      doctor_ok "instance $id: playlist active ($len slides, rotate every ${rot_iv}s via localhost CDP)"
      sth="${INSTANCE_STALL_THRESHOLD[$id]:-${STALL_RETRIES:-3}}"
      stall_window=$(( ${HEALTH_INTERVAL:-30} * sth ))
      if [ "$sth" -gt 0 ] && [ "$rot_iv" -gt "$stall_window" ]; then
        doctor_warn "instance $id: URL_ROTATE_INTERVAL (${rot_iv}s) > HEALTH_INTERVAL*STALL_RETRIES (${stall_window}s) — static slides may trigger freeze restarts before rotating; set STALL_RETRIES=0 or raise STALL_RETRIES"
      fi
    elif [ "$len" -gt 1 ] && [ "$rot_iv" -eq 0 ]; then
      doctor_warn "instance $id: URL_LIST has $len slides but rotation interval is 0 (rotation disabled — only slide 1 will display)"
    fi
  done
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

  main_init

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
  _doctor_check_labwc_rc_xml

  # outputs + chrome+birdseye-strategy checks both consult
  # INSTANCES/INSTANCE_*, so populate the instance metadata + output
  # discovery once here.
  PROFILE_RUNTIME_ROOT="${PROFILE_ROOT:-$(gui_user_home "${GUI_USER:-${USER:-}}")/.local/share/kiosk-monitor}"
  setup_instances
  _doctor_check_session_commands
  # If CHROME_VIA_JSMPEG=auto, resolve it now so the doctor check sees
  # the resolved boolean rather than the literal "auto" string. The
  # function emits info log lines about probes inline — useful for the
  # operator running --doctor to see the auto-detect reasoning.
  _resolve_chrome_via_jsmpeg_auto
  refresh_outputs >/dev/null 2>&1 || true
  _doctor_check_outputs_and_mapping
  _doctor_check_playlist
  _doctor_check_remote_config
  _doctor_check_mqtt
  _doctor_check_alerts
  _doctor_check_frigate
  _doctor_check_chrome_birdseye_strategy
  _doctor_check_vlc_rtsp_streams
  _doctor_check_corrupt_detect

  printf '\nDoctor summary: %s error(s), %s warning(s)\n' "$errors" "$warnings"
  [ "$errors" -eq 0 ]
}

usage() {
  cat <<'EOF'
kiosk-monitor — Browser/VLC kiosk watchdog (v6, Wayland/labwc + X11 fallback)

Usage:
  kiosk-monitor                           Open the interactive TUI (terminal-only default)
  kiosk-monitor --run [--debug]           Run the watchdog (used by systemd ExecStart)
  kiosk-monitor --configure               Same TUI, explicit
  kiosk-monitor --install [--url URL] [--mode chrome|vlc] [--output NAME]
                          [--url2 URL] [--mode2 chrome|vlc] [--output2 NAME]
                          [--gui-user USER] [--no-start] [--no-interactive] [--skip-apt]
                          [--base-url URL]
                          [--chrome-via-jsmpeg | --no-chrome-via-jsmpeg | --auto-chrome-via-jsmpeg]
  kiosk-monitor --update  [--check] [--local] [--force] [--base-url URL]
                          [--gui-user USER] [--mode chrome|vlc] [--no-restart] [--skip-apt]
  kiosk-monitor --remove  [--purge]
  kiosk-monitor --reconfig | --reconfigure
  kiosk-monitor --status [--json]
  kiosk-monitor --doctor
  kiosk-monitor --display on|off          Toggle display power via watchdog (or wlopm/DPMS directly)
  kiosk-monitor --next [1|2|all]          Advance active Chrome playlist slide immediately (default: 1)
  kiosk-monitor --navigate [1|2] URL [--duration SEC]
                                          Navigate active Chrome display in-place via loopback CDP
  kiosk-monitor --screenshot [1|2] [-o PATH | --output PATH]
                                          Capture live PNG of display output (default: /tmp/kiosk-monitor-screen-<id>.png)
  kiosk-monitor --discover-streams URL [--rtsp-port N] [--user USER] [--password PASS]
                                       [--api-key KEY | --api-key-file PATH] [--insecure]
                                          Probe Frigate, go2rtc, MediaMTX, Viseron, or
                                          UniFi Protect and print WebUI view and RTSP
                                          stream URLs ready for kiosk-monitor.conf
  kiosk-monitor --logs [--follow | --no-follow] [--lines N|all] [--all]
  kiosk-monitor --help | --version

Global options (accepted before or after any subcommand):
  --config PATH                           Override config file path
  --debug                                 Enable verbose debug tracing for --run

Config (/etc/kiosk-monitor/kiosk-monitor.conf):
  MODE       chrome or vlc                     (instance 1, required)
  URL        target URL/stream                 (instance 1, required)
  URL_LIST   pipe-delimited playlist URLs      (instance 1, optional)
  URL_ROTATE_INTERVAL seconds between slides   (0 = disabled)
  OUTPUT     output name e.g. HDMI-A-1         (optional; auto-detect)
  MODE2      chrome, vlc, or empty             (instance 2, optional)
  URL2       target URL/stream                 (instance 2)
  URL_LIST_2 pipe-delimited playlist URLs      (instance 2, optional)
  URL_ROTATE_INTERVAL_2 seconds between slides (0 = disabled)
  OUTPUT2    output name e.g. HDMI-A-2         (instance 2)
  REMOTE_CONFIG_URL HTTPS pull config overlay  (optional; supports {hostname})
  MQTT_HOST  MQTT broker for HA auto-discovery (optional; blank = disabled)
  ALERT_WEBHOOK_URL HTTPS fault alert webhook  (optional; ntfy/Discord/Slack/JSON)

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
  --display) ACTION="display"; shift ;;
  --next)    ACTION="next";    shift ;;
  --navigate) ACTION="navigate"; shift ;;
  --screenshot) ACTION="screenshot"; shift ;;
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

case "$ACTION" in
  install)   install_self "${ACTION_ARGS[@]}"; exit 0 ;;
  update)    update_self  "${ACTION_ARGS[@]}"; exit 0 ;;
  remove)    remove_self  "${ACTION_ARGS[@]}"; exit 0 ;;
  configure) configure_self;                    exit 0 ;;
  reconfig)  reconfigure_self;                  exit 0 ;;
  status)    status_self  "${ACTION_ARGS[@]}"; exit $? ;;
  doctor)    doctor_self;                       exit $? ;;
  discover-streams) discover_frigate_streams "${ACTION_ARGS[@]}"; exit $? ;;
  logs)      logs_self    "${ACTION_ARGS[@]}"; exit 0 ;;
  display)   cli_display_self    "${ACTION_ARGS[@]}"; exit $? ;;
  next)      cli_next_self       "${ACTION_ARGS[@]}"; exit $? ;;
  navigate)  cli_navigate_self   "${ACTION_ARGS[@]}"; exit $? ;;
  screenshot) cli_screenshot_self "${ACTION_ARGS[@]}"; exit $? ;;
  help)      usage;                             exit 0 ;;
  version)   printf '%s\n' "$SCRIPT_VERSION";   exit 0 ;;
esac

# ======================================================================
# RUNTIME (ACTION=run)
# ======================================================================
set -- "${ACTION_ARGS[@]}"

DEBUG=${DEBUG:-false}
if [ "$CLI_DEBUG_OVERRIDE" = "true" ]; then
  DEBUG=true
fi
for arg in "$@"; do
  if [ "$arg" = "--debug" ]; then DEBUG=true; break; fi
done
DEBUG=$(printf '%s' "$DEBUG" | tr '[:upper:]' '[:lower:]')

# --- logging ---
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
  if [ -n "${_SLEEP_PID:-}" ]; then
    kill "$_SLEEP_PID" 2>/dev/null || true
  fi
}
handle_mqtt_wake_signal() {
  _MQTT_WAKE=1
  if [ -n "${_SLEEP_PID:-}" ]; then
    kill "$_SLEEP_PID" 2>/dev/null || true
  fi
}
stop_all_instances() {
  [ "$INSTANCES_STOPPED" = "true" ] && return 0
  INSTANCES_STOPPED=true
  if [ "${#INSTANCES[@]}" -gt 0 ]; then
    local id
    for id in "${INSTANCES[@]}"; do
      [ -n "$id" ] || continue
      stop_instance "$id" 2>/dev/null || true
    done
  fi
}
handle_shutdown_signal() {
  [ "$SHUTDOWN_REQUESTED" = "true" ] && return
  SHUTDOWN_REQUESTED=true
  if [ -n "${_SLEEP_PID:-}" ]; then
    kill "$_SLEEP_PID" 2>/dev/null || true
  fi
  log "Termination signal received — shutting down kiosk-monitor."
  _stop_mqtt_bridge 2>/dev/null || true
  stop_all_instances
  exit 0
}
trap handle_shutdown_signal INT TERM
trap handle_reload_signal HUP
trap handle_mqtt_wake_signal USR1

# --- wait for labwc + wayland socket (desktop open) ---
wait_for_gui_session
if ! wait_for_display_ready "$GUI_UID"; then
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
PROFILE_PERSIST_ROOT="${PROFILE_ROOT:-$(gui_user_home "$GUI_USER")/.local/share/kiosk-monitor}"
PROFILE_RUNTIME_ROOT="$PROFILE_PERSIST_ROOT"
CLI_CMD_FILE="${CLI_CMD_FILE:-${PROFILE_PERSIST_ROOT%/}/kiosk-monitor-cli.cmd}"
prepare_profile_runtime
start_profile_sync_timer

# --- deprecation notice (legacy BIRDSEYE_* names) ---
if [ -n "${BIRDSEYE_AUTO_FILL:-}${BIRDSEYE_MATCH_PATTERN:-}${BIRDSEYE_EXTENSION_DIR:-}" ]; then
  log "Notice: BIRDSEYE_* config names are deprecated — rename to FRIGATE_BIRDSEYE_*."
fi

# prepare_runtime_state: post-config-load setup shared by initial startup and
# SIGHUP/remote reload. Applies remote allowlisted overlay (if configured),
# aliases/smart defaults, normalizes, validates, builds per-instance metadata,
# refreshes output geometry, applies display overrides, and writes labwc rules.
prepare_runtime_state() {
  local remote_mode=${1:-startup}
  _apply_remote_config_overlay "$remote_mode" || true
  main_init
  validate_runtime_config || return 1
  setup_instances
  _resolve_chrome_via_jsmpeg_auto
  if ! refresh_outputs; then
    # Do not fabricate a fake "HDMI-A-1" output here — pinning auto-pick
    # instances to a nonexistent connector name would pause X11 (HDMI-1) or
    # DisplayPort (DP-1) setups permanently once refresh_outputs recovers.
    log "Warning: output discovery failed; window placement will use defaults until outputs appear"
  fi
  local id
  for id in "${INSTANCES[@]}"; do
    resolve_output_geometry "$id" >/dev/null || true
    log_instance "$id" "resolved output=${INSTANCE_OUTPUT[$id]:-(auto)}"
    apply_display_overrides "$id"
  done
  ensure_labwc_window_rules
}


# relaunch_all_instances: spawn every configured instance and seed its
# watchdog state arrays. Used by the initial launch and by SIGHUP reload.
relaunch_all_instances() {
  INSTANCES_STOPPED=false
  local id now_ts
  now_ts=$(date +%s)
  for id in "${INSTANCES[@]}"; do
    launch_instance "$id" || log_instance "$id" "launch failed; watchdog will retry"
    INSTANCE_HEALTHY_SINCE[$id]=0
    INSTANCE_BACKOFF_UNTIL[$id]=0
    INSTANCE_LAST_HASH[$id]=$(capture_output_hash "$id" || true)
    if _instance_playlist_active "$id"; then
      INSTANCE_NEXT_ROTATE[$id]=$((now_ts + INSTANCE_ROTATE_INTERVAL[$id]))
    else
      INSTANCE_NEXT_ROTATE[$id]=0
    fi
  done
  wayland_settle_reroute
  park_cursor
}

reload_instances() {
  local trigger=${1:-sighup}
  local remote_mode="startup"
  if [ "$trigger" = "remote-cache" ]; then
    remote_mode="cache"
    log "Applying validated remote configuration update."
  else
    log "SIGHUP received — reloading configuration from $CONFIG_FILE."
  fi
  # Validate the updated local (+ cached remote) config in a subshell BEFORE
  # stopping running instances so a syntax/config typo never leaves displays dark.
  if ! (
    reset_config_defaults
    if [ -f "$CONFIG_FILE" ]; then
      # shellcheck disable=SC1090
      . "$CONFIG_FILE"
    fi
    if [ "$remote_mode" = "cache" ]; then
      _apply_remote_config_overlay cache
    fi
    main_init
    validate_runtime_config
  ); then
    log "Reload aborted: config invalid — keeping existing instances running."
    return 1
  fi
  _stop_mqtt_bridge
  local id
  if [ "${#INSTANCES[@]}" -gt 0 ]; then
    for id in "${INSTANCES[@]}"; do stop_instance "$id"; done
  fi
  INSTANCE_MODE=(); INSTANCE_URL=(); INSTANCE_OUTPUT=()
  INSTANCE_URL_LIST=(); INSTANCE_ROTATE_INTERVAL=(); INSTANCE_ACTIVE_URL=()
  INSTANCE_PLAYLIST_IDX=(); INSTANCE_PLAYLIST_LEN=(); INSTANCE_NEXT_ROTATE=()
  INSTANCE_NAV_RETURN_AT=(); INSTANCE_NAV_RETURN_URL=()
  _DISPLAY_MANUAL_STATE=""; _DISPLAY_SCHED_PREV=""
  INSTANCE_FRIGATE_MATCHES=(); _FRIGATE_ORIGIN_CACHE=()
  INSTANCE_PID=(); INSTANCE_LAST_HASH=(); INSTANCE_STALL_COUNT=(); INSTANCE_FAIL_COUNT=()
  INSTANCE_CORRUPT_COUNT=(); INSTANCE_CORRUPT_STREAK=()
  INSTANCE_CORRUPT_COOLDOWN_UNTIL=(); INSTANCE_RELAUNCH_AT=()
  INSTANCE_HEALTHY_SINCE=(); INSTANCE_BACKOFF_UNTIL=()
  INSTANCE_RESTART_LOG=(); INSTANCE_PROFILE_DIR=(); INSTANCE_MATCH=()
  INSTANCE_STALL_THRESHOLD=(); INSTANCE_PAUSED=(); INSTANCE_OUTPUT_MISS=()
  INSTANCE_LAUNCHED_AT=(); INSTANCE_FIRST_FRAME_SEEN=(); INSTANCE_FORCE_RESOLUTION=()
  INSTANCE_FORCE_ROTATION=(); INSTANCE_CLASS=(); INSTANCE_ON_WAITING_PAGE=()
  INSTANCE_ACTUAL_OUTPUT=(); INSTANCE_MISPLACED_COUNT=(); INSTANCE_WINDOW_ABSENT=()
  INSTANCE_NO_WINDOW_COUNT=(); INSTANCE_IS_FRIGATE=(); INSTANCE_JSMPEG=()
  INSTANCE_JSMPEG_REASON=(); INSTANCE_RSS_MB=(); INSTANCE_LAST_RECYCLE_DAY=()
  INSTANCE_DISPLAY_OFF=()
  [ "$remote_mode" = "remote-cache" ] || ALERT_LAST_SENT=()
  _INSTANCE_CLI_CDP=()

  local saved_gui_user="$GUI_USER" saved_log="$LOG" saved_state="$STATE_FILE" saved_lock="$LOCK_FILE"
  reset_config_defaults
  if [ -f "$CONFIG_FILE" ]; then
    # shellcheck disable=SC1090
    . "$CONFIG_FILE"
  fi
  LOCAL_BASE_MODE="${MODE:-chrome}"
  LOCAL_BASE_MODE2="${MODE2:-}"
  [ -z "${GUI_USER:-}" ] && GUI_USER="$saved_gui_user"
  [ "$LOG" = "$LOG_DEFAULT" ] && LOG="$saved_log"
  [ "$STATE_FILE" = "/dev/shm/kiosk-monitor.state" ] && STATE_FILE="$saved_state"
  LOCK_FILE="$saved_lock"

  prepare_runtime_state "$remote_mode" || { log "Reload aborted: runtime state preparation failed."; return 1; }
  relaunch_all_instances
  write_runtime_state || true
  _start_mqtt_bridge || true
  log "Configuration reloaded."
}

# --- config validation + instance setup + output discovery + labwc rules ---
prepare_runtime_state || exit 1

# --- exit cleanup (INT/TERM/HUP traps were installed earlier so they're
#     active during the Wayland / GUI wait) ---
cleanup() {
  local status=$?
  trap - EXIT
  if [ -n "${_SLEEP_PID:-}" ]; then
    kill "$_SLEEP_PID" 2>/dev/null || true
    _SLEEP_PID=""
  fi
  if [ -n "${_CAPTURE_TMP:-}" ]; then
    rm -f "$_CAPTURE_TMP" 2>/dev/null || true
    _CAPTURE_TMP=""
  fi
  _stop_mqtt_bridge 2>/dev/null || true
  if [ -n "${MQTT_CMD_FILE:-}" ]; then
    rm -f "$MQTT_CMD_FILE" "${MQTT_CMD_FILE}.lock" 2>/dev/null || true
  fi
  if [ -n "${CLI_CMD_FILE:-}" ]; then
    rm -f "$CLI_CMD_FILE" "${CLI_CMD_FILE}.lock" 2>/dev/null || true
  fi
  local _did
  for _did in "${INSTANCES[@]:-}"; do
    [ -n "$_did" ] || continue
    if [ "${INSTANCE_DISPLAY_OFF[$_did]:-no}" = "yes" ]; then
      _set_display_power "$_did" on 2>/dev/null || true
      INSTANCE_DISPLAY_OFF[$_did]="no"
    fi
  done
  stop_all_instances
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
      log_instance "$id" "waiting for $(_redact_url_credentials "${INSTANCE_URL[$id]}") …"
      wait_for_url_ready_instance "$id" || true
    fi
  done
fi

# --- initial launch ---
relaunch_all_instances
write_runtime_state || true
_start_mqtt_bridge || true
[ -n "${MQTT_HOST:-}" ] && { write_runtime_state || true; }

# --- main watchdog loop ---
now=$(date +%s)
next_health_due=$((now + HEALTH_INTERVAL))
next_remote_due=0
if [ -n "${REMOTE_CONFIG_URL:-}" ] && [ "${REMOTE_CONFIG_INTERVAL:-0}" -gt 0 ]; then
  next_remote_due=$((now + REMOTE_CONFIG_INTERVAL))
fi

while true; do
  if [ "$RELOAD_REQUESTED" = "true" ]; then
    RELOAD_REQUESTED=false
    reload_instances sighup || true
    now=$(date +%s)
    next_health_due=$((now + HEALTH_INTERVAL))
    next_remote_due=0
    if [ -n "${REMOTE_CONFIG_URL:-}" ] && [ "${REMOTE_CONFIG_INTERVAL:-0}" -gt 0 ]; then
      next_remote_due=$((now + REMOTE_CONFIG_INTERVAL))
    fi
    write_runtime_state || true
    continue
  fi

  now=$(date +%s)
  state_dirty="no"

  # Process any queued MQTT or local CLI commands immediately (woken via SIGUSR1).
  _MQTT_WAKE=0
  _drain_mqtt_commands
  [ "${_MQTT_DRAINED_COUNT:-0}" -gt 0 ] && state_dirty="yes"
  _drain_cli_commands
  [ "${_CLI_DRAINED_COUNT:-0}" -gt 0 ] && state_dirty="yes"
  _mqtt_check_nav_returns "$now"
  [ "${_MQTT_NAV_RETURNED:-0}" -gt 0 ] && state_dirty="yes"

  # Periodic pull-based remote config sync (only reloads when effective config changes).
  if [ -n "${REMOTE_CONFIG_URL:-}" ] && [ "${REMOTE_CONFIG_INTERVAL:-0}" -gt 0 ] \
     && [ "$next_remote_due" -gt 0 ] && [ "$now" -ge "$next_remote_due" ]; then
    next_remote_due=$((now + REMOTE_CONFIG_INTERVAL))
    _rc_poll=0
    _apply_remote_config_overlay poll || _rc_poll=$?
    state_dirty="yes"
    if [ "$_rc_poll" -eq 10 ]; then
      reload_instances remote-cache || true
      now=$(date +%s)
      next_health_due=$((now + HEALTH_INTERVAL))
      if [ -n "${REMOTE_CONFIG_URL:-}" ] && [ "${REMOTE_CONFIG_INTERVAL:-0}" -gt 0 ]; then
        next_remote_due=$((now + REMOTE_CONFIG_INTERVAL))
      else
        next_remote_due=0
      fi
      write_runtime_state || true
      continue
    fi
  fi

  # Per-instance Chrome playlist rotation (decoupled from HEALTH_INTERVAL).
  for id in "${INSTANCES[@]}"; do
    _instance_playlist_active "$id" || continue
    [ "${INSTANCE_NAV_RETURN_AT[$id]:-0}" -gt 0 ] && continue
    [ "${INSTANCE_DISPLAY_OFF[$id]:-no}" = "yes" ] && continue
    [ "${INSTANCE_PAUSED[$id]:-no}" = "yes" ] && continue
    [ "${INSTANCE_BACKOFF_UNTIL[$id]:-0}" -gt 0 ] && continue
    process_alive "${INSTANCE_PID[$id]:-}" || continue
    if [ "${INSTANCE_NEXT_ROTATE[$id]:-0}" -gt 0 ] && [ "$now" -ge "${INSTANCE_NEXT_ROTATE[$id]}" ]; then
      _rotate_playlist_instance "$id" "$now" || true
      state_dirty="yes"
    fi
  done

  # Non-blocking delayed relaunches (e.g. 3s RTSP reader flush after corrupt video).
  for id in "${INSTANCES[@]}"; do
    [ "${INSTANCE_RELAUNCH_AT[$id]:-0}" -gt 0 ] || continue
    if [ "${INSTANCE_DISPLAY_OFF[$id]:-no}" = "yes" ] || [ "${INSTANCE_PAUSED[$id]:-no}" = "yes" ]; then
      INSTANCE_RELAUNCH_AT[$id]=0
      state_dirty="yes"
      continue
    fi
    if [ "$now" -ge "${INSTANCE_RELAUNCH_AT[$id]}" ]; then
      INSTANCE_RELAUNCH_AT[$id]=0
      refresh_outputs || true
      launch_instance "$id" || log_instance "$id" "delayed relaunch failed; will retry"
      INSTANCE_LAST_HASH[$id]=$(capture_output_hash "$id" || true)
      state_dirty="yes"
    fi
  done

  if [ "$now" -ge "$next_health_due" ]; then
  next_health_due=$((now + HEALTH_INTERVAL))
  state_dirty="yes"
  if [ -n "${MQTT_HOST:-}" ]; then
    if [ -z "${MQTT_BRIDGE_PID:-}" ] || ! kill -0 "$MQTT_BRIDGE_PID" 2>/dev/null; then
      log "MQTT bridge not running — restarting"
      _start_mqtt_bridge || true
    fi
  fi
  rotate_log_if_needed
  for _lid in "${INSTANCES[@]}"; do
    if [ "${INSTANCE_MODE[$_lid]:-}" = "vlc" ]; then
      rotate_log_if_needed "/tmp/kiosk-monitor-vlc-${_lid}.log" as_gui
    fi
  done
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
  _display_schedule_boundary_check
  for id in "${INSTANCES[@]}"; do
    pid="${INSTANCE_PID[$id]:-}"

    # -1. Display blanking / wake (manual MQTT override + DISPLAY_OFF_AT/DISPLAY_ON_AT schedule).
    #     While blanked, suppress output-miss, no-window, and freeze restarts.
    if [ -z "${_DISPLAY_MANUAL_STATE:-}" ] && [ -n "${DISPLAY_OFF_AT:-}" ] && [ -n "${DISPLAY_ON_AT:-}" ]; then
      if _is_in_display_off_window "$DISPLAY_OFF_AT" "$DISPLAY_ON_AT"; then
        if [ "${INSTANCE_DISPLAY_OFF[$id]:-no}" != "yes" ]; then
          if _set_display_power "$id" off; then
            INSTANCE_DISPLAY_OFF[$id]="yes"
            log_instance "$id" "display blanked by schedule (${DISPLAY_OFF_AT}-${DISPLAY_ON_AT})"
          else
            debug_instance "$id" "display blanking command unavailable/failed for schedule (${DISPLAY_OFF_AT}-${DISPLAY_ON_AT})"
          fi
        fi
      elif [ "${INSTANCE_DISPLAY_OFF[$id]:-no}" = "yes" ]; then
        _set_display_power "$id" on || true
        INSTANCE_DISPLAY_OFF[$id]="no"
        INSTANCE_LAST_HASH[$id]=""
        INSTANCE_STALL_COUNT[$id]=0
        INSTANCE_CORRUPT_COUNT[$id]=0
        INSTANCE_CORRUPT_STREAK[$id]=0
        INSTANCE_CORRUPT_COOLDOWN_UNTIL[$id]=0
        INSTANCE_RELAUNCH_AT[$id]=0
        INSTANCE_FIRST_FRAME_SEEN[$id]="no"
        log_instance "$id" "display restored by schedule (${DISPLAY_OFF_AT}-${DISPLAY_ON_AT})"
      fi
    fi
    if [ "${INSTANCE_DISPLAY_OFF[$id]:-no}" = "yes" ]; then
      INSTANCE_OUTPUT_MISS[$id]=0
      INSTANCE_STALL_COUNT[$id]=0
      INSTANCE_CORRUPT_COUNT[$id]=0
      INSTANCE_CORRUPT_STREAK[$id]=0
      INSTANCE_CORRUPT_COOLDOWN_UNTIL[$id]=0
      INSTANCE_RELAUNCH_AT[$id]=0
      INSTANCE_NO_WINDOW_COUNT[$id]=0
      continue
    fi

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
        declare -F _send_alert_webhook >/dev/null 2>&1 \
          && _send_alert_webhook "$id" "output_disconnected" "Output '${INSTANCE_OUTPUT[$id]}' not connected (${INSTANCE_OUTPUT_MISS[$id]} consecutive checks) — pausing" || true
        stop_instance "$id"
        INSTANCE_CORRUPT_COUNT[$id]=0
        INSTANCE_CORRUPT_STREAK[$id]=0
        INSTANCE_CORRUPT_COOLDOWN_UNTIL[$id]=0
        INSTANCE_RELAUNCH_AT[$id]=0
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
      INSTANCE_FIRST_FRAME_SEEN[$id]="no"
      INSTANCE_STALL_COUNT[$id]=0
      INSTANCE_CORRUPT_COUNT[$id]=0
      INSTANCE_CORRUPT_STREAK[$id]=0
      INSTANCE_CORRUPT_COOLDOWN_UNTIL[$id]=0
      INSTANCE_RELAUNCH_AT[$id]=0
      INSTANCE_FAIL_COUNT[$id]=0
      INSTANCE_HEALTHY_SINCE[$id]=0
      INSTANCE_BACKOFF_UNTIL[$id]=0
      apply_display_overrides "$id"
      launch_instance "$id" || log_instance "$id" "relaunch after hotplug failed; will retry"
      INSTANCE_LAST_HASH[$id]=$(capture_output_hash "$id" || true)
      continue
    fi

    # 0.5. Non-blocking per-instance restart-storm backoff
    if [ "${INSTANCE_BACKOFF_UNTIL[$id]:-0}" -gt 0 ]; then
      if [ "$now" -lt "${INSTANCE_BACKOFF_UNTIL[$id]}" ]; then
        debug_instance "$id" "in restart backoff ($(( INSTANCE_BACKOFF_UNTIL[$id] - now ))s remaining)"
        continue
      fi
      log_instance "$id" "restart backoff complete — resuming"
      INSTANCE_BACKOFF_UNTIL[$id]=0
      INSTANCE_LAST_HASH[$id]=""
      INSTANCE_STALL_COUNT[$id]=0
      INSTANCE_CORRUPT_COUNT[$id]=0
      INSTANCE_CORRUPT_STREAK[$id]=0
      INSTANCE_CORRUPT_COOLDOWN_UNTIL[$id]=0
      INSTANCE_RELAUNCH_AT[$id]=0
      INSTANCE_FAIL_COUNT[$id]=0
      INSTANCE_FIRST_FRAME_SEEN[$id]="no"
      INSTANCE_HEALTHY_SINCE[$id]=0
      refresh_outputs || true
      launch_instance "$id" || log_instance "$id" "relaunch after backoff failed; will retry"
      INSTANCE_LAST_HASH[$id]=$(capture_output_hash "$id" || true)
      continue
    fi

    # 0.6. Pending delayed relaunch (non-blocking flush window)
    if [ "${INSTANCE_RELAUNCH_AT[$id]:-0}" -gt 0 ]; then
      debug_instance "$id" "waiting for scheduled relaunch ($(( INSTANCE_RELAUNCH_AT[$id] - now ))s remaining)"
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
      INSTANCE_CORRUPT_COUNT[$id]=0
      INSTANCE_HEALTHY_SINCE[$id]=0
      continue
    fi

    # 1.6. No window at all (probe-confirmed) — the "desktop showing
    #      through" state that placement verification's benefit-of-the-
    #      doubt can't call out. Non-zero means the instance was
    #      restarted this tick; skip its remaining checks.
    if ! no_window_watchdog_step "$id" "$now"; then
      INSTANCE_CORRUPT_COUNT[$id]=0
      INSTANCE_HEALTHY_SINCE[$id]=0
      continue
    fi
    if [ "${INSTANCE_WINDOW_ABSENT[$id]:-}" = "yes" ]; then
      INSTANCE_CORRUPT_COUNT[$id]=0
      INSTANCE_HEALTHY_SINCE[$id]=0
    fi

    # 2. for chrome, prune stray browsers and resolve main PID if needed
    actives=()
    if [ "${INSTANCE_MODE[$id]}" = "chrome" ]; then
      mapfile -t actives < <(pgrep -u "$GUI_USER" -f -- "${INSTANCE_MATCH[$id]}" 2>/dev/null || true)
      if [ "${#actives[@]}" -eq 0 ]; then
        log_instance "$id" "no matching processes — restarting"
        record_restart_instance "$id"
        continue
      fi
    fi

    # 2.1. Per-instance memory watchdog (INSTANCE_MAX_MEM_MB)
    if [ "${INSTANCE_MODE[$id]}" = "chrome" ] && [ "${#actives[@]}" -gt 0 ]; then
      INSTANCE_RSS_MB[$id]=$(_instance_tree_rss_mb "$pid" "${actives[@]}")
    else
      INSTANCE_RSS_MB[$id]=$(_instance_tree_rss_mb "$pid")
    fi
    if [ "${INSTANCE_MAX_MEM_MB:-0}" -gt 0 ] \
       && [ "${INSTANCE_RSS_MB[$id]:-0}" -ge "$INSTANCE_MAX_MEM_MB" ]; then
      log_instance "$id" "memory limit exceeded (${INSTANCE_RSS_MB[$id]} MiB >= ${INSTANCE_MAX_MEM_MB} MiB) — restarting"
      declare -F _send_alert_webhook >/dev/null 2>&1 \
        && _send_alert_webhook "$id" "oom" "Memory limit exceeded (${INSTANCE_RSS_MB[$id]} MiB >= ${INSTANCE_MAX_MEM_MB} MiB) — restarting" || true
      record_restart_instance "$id"
      continue
    fi

    # 2.2. Scheduled daily recycle (RESTART_SCHEDULE; clean restart, no storm penalty)
    proc_age=$(ps -p "$pid" -o etimes= --no-headers 2>/dev/null | tr -d ' ' || echo 0)
    [[ "$proc_age" =~ ^[0-9]+$ ]] || proc_age=0
    if _should_scheduled_recycle "$id" "$proc_age"; then
      INSTANCE_LAST_RECYCLE_DAY[$id]=$(date '+%F')
      log_instance "$id" "scheduled daily recycle (${RESTART_SCHEDULE}) — restarting cleanly"
      stop_instance "$id"
      INSTANCE_LAST_HASH[$id]=""
      INSTANCE_STALL_COUNT[$id]=0
      INSTANCE_CORRUPT_COUNT[$id]=0
      INSTANCE_CORRUPT_STREAK[$id]=0
      INSTANCE_CORRUPT_COOLDOWN_UNTIL[$id]=0
      INSTANCE_RELAUNCH_AT[$id]=0
      INSTANCE_FAIL_COUNT[$id]=0
      INSTANCE_FIRST_FRAME_SEEN[$id]="no"
      INSTANCE_HEALTHY_SINCE[$id]=0
      launch_instance "$id" || log_instance "$id" "scheduled recycle relaunch failed; watchdog will retry"
      INSTANCE_LAST_HASH[$id]=$(capture_output_hash "$id" || true)
      continue
    fi

    # 2.5. X11: reassert window placement.
    route_window_to_output_x11 "$id" 1 || true

    # 3. health check (HTTP for chrome, RTSP for vlc)
    if health_check_instance "$id"; then
      if [ "${INSTANCE_ON_WAITING_PAGE[$id]:-no}" = "yes" ]; then
        log_instance "$id" "target $(_redact_url_credentials "${INSTANCE_ACTIVE_URL[$id]:-${INSTANCE_URL[$id]}}") now reachable — waiting page will redirect"
        INSTANCE_ON_WAITING_PAGE[$id]="no"
      fi
      # Cold-boot Frigate verification recovery for non-birdseye URLs.
      if [ "${INSTANCE_MODE[$id]:-}" = "chrome" ] && [ "${INSTANCE_IS_FRIGATE[$id]:-}" = "no" ]; then
        _cb_u="${INSTANCE_ACTIVE_URL[$id]:-${INSTANCE_URL[$id]:-}}"
        _cb_o=$(_frigate_extract_origin "$_cb_u" 2>/dev/null || true)
        if [ -n "$_cb_o" ] && [ -z "${_FRIGATE_ORIGIN_CACHE[$_cb_o]:-}" ] && is_frigate_url "$_cb_u"; then
          INSTANCE_IS_FRIGATE[$id]="yes"
          debug_instance "$id" "origin $_cb_o verified as Frigate after becoming reachable"
        fi
      fi
      # Cold-boot CHROME_VIA_JSMPEG=auto recovery: if the startup probe failed
      # before the network/Frigate came up, re-probe now and relaunch with
      # force-jsmpeg.js immediately rather than waiting for an MSE freeze.
      if ! _maybe_reprobe_jsmpeg_on_reachable "$id"; then
        stop_instance "$id"
        INSTANCE_LAST_HASH[$id]=""
        INSTANCE_STALL_COUNT[$id]=0
        INSTANCE_CORRUPT_COUNT[$id]=0
        INSTANCE_CORRUPT_STREAK[$id]=0
        INSTANCE_CORRUPT_COOLDOWN_UNTIL[$id]=0
        INSTANCE_RELAUNCH_AT[$id]=0
        INSTANCE_FAIL_COUNT[$id]=0
        INSTANCE_FIRST_FRAME_SEEN[$id]="no"
        INSTANCE_HEALTHY_SINCE[$id]=0
        launch_instance "$id" || log_instance "$id" "jsmpeg relaunch failed; watchdog will retry"
        INSTANCE_LAST_HASH[$id]=$(capture_output_hash "$id" || true)
        continue
      fi
      INSTANCE_FAIL_COUNT[$id]=0
      if [ "${INSTANCE_HEALTHY_SINCE[$id]:-0}" -eq 0 ] \
         && [ "${INSTANCE_WINDOW_ABSENT[$id]:-}" != "yes" ] \
         && [ "${INSTANCE_STALL_COUNT[$id]:-0}" -eq 0 ] \
         && [ "${INSTANCE_CORRUPT_COUNT[$id]:-0}" -eq 0 ]; then
        INSTANCE_HEALTHY_SINCE[$id]=$now
      fi
    else
      if [ "${INSTANCE_ON_WAITING_PAGE[$id]:-no}" = "yes" ]; then
        debug_instance "$id" "URL still unreachable; waiting page is in charge"
      else
        case "${INSTANCE_URL[$id]}" in
          rtsp://*|rtsps://*)
            if [ "${INSTANCE_WINDOW_ABSENT[$id]:-}" = "no" ]; then
              debug_instance "$id" "rtsp probe failed but window is mapped — not counting (probe/source transport mismatch?)"
            else
              INSTANCE_FAIL_COUNT[$id]=$((INSTANCE_FAIL_COUNT[$id] + 1))
              INSTANCE_HEALTHY_SINCE[$id]=0
              log_instance "$id" "health failed ${INSTANCE_FAIL_COUNT[$id]}/${HEALTH_RETRIES}"
            fi
            ;;
          http://*|https://*)
            INSTANCE_FAIL_COUNT[$id]=$((INSTANCE_FAIL_COUNT[$id] + 1))
            INSTANCE_HEALTHY_SINCE[$id]=0
            log_instance "$id" "health failed ${INSTANCE_FAIL_COUNT[$id]}/${HEALTH_RETRIES}"
            ;;
        esac
      fi
    fi

    # 4. freeze / stall and corrupt-video detection in a single output capture
    threshold="${INSTANCE_STALL_THRESHOLD[$id]:-$STALL_RETRIES}"
    [[ "$threshold" =~ ^[0-9]+$ ]] || threshold=0
    need_stall=0
    [ "$threshold" -gt 0 ] && need_stall=1
    [ "$need_stall" -eq 0 ] && INSTANCE_STALL_COUNT[$id]=0
    need_corrupt=0
    if [ "${INSTANCE_WINDOW_ABSENT[$id]:-}" != "yes" ] && _corrupt_detect_active_for_instance "$id"; then
      need_corrupt=1
    fi
    [ "$need_corrupt" -eq 0 ] && INSTANCE_CORRUPT_COUNT[$id]=0
    if [ "${INSTANCE_ON_WAITING_PAGE[$id]:-no}" = "yes" ]; then
      INSTANCE_STALL_COUNT[$id]=0
      INSTANCE_CORRUPT_COUNT[$id]=0
      INSTANCE_LAST_HASH[$id]=""
    elif [ "$proc_age" -ge "$SCREEN_DELAY" ] && { [ "$need_stall" -eq 1 ] || [ "$need_corrupt" -eq 1 ]; }; then
      if capture_output_frame "$id" "$need_corrupt"; then
        if [ "$need_stall" -eq 1 ] && [ -n "$CAPTURED_HASH" ]; then
          if [ -n "${INSTANCE_LAST_HASH[$id]}" ] && [ "$CAPTURED_HASH" = "${INSTANCE_LAST_HASH[$id]}" ]; then
            if [ "${INSTANCE_FIRST_FRAME_SEEN[$id]:-no}" = "yes" ]; then
              INSTANCE_STALL_COUNT[$id]=$((INSTANCE_STALL_COUNT[$id] + 1))
              INSTANCE_HEALTHY_SINCE[$id]=0
              log_instance "$id" "screen unchanged ${INSTANCE_STALL_COUNT[$id]}/${threshold}"
            else
              debug_instance "$id" "screen unchanged but no first frame yet — stall counter held at 0"
            fi
          else
            if [ -n "${INSTANCE_LAST_HASH[$id]}" ] && [ "${INSTANCE_FIRST_FRAME_SEEN[$id]:-no}" != "yes" ]; then
              INSTANCE_FIRST_FRAME_SEEN[$id]="yes"
              debug_instance "$id" "first rendered frame observed — stall detection engaged"
            fi
            INSTANCE_STALL_COUNT[$id]=0
            INSTANCE_LAST_HASH[$id]=$CAPTURED_HASH
          fi
        fi
        # Evaluated regardless of INSTANCE_FIRST_FRAME_SEEN so solid BT.601/BT.709
        # zero-buffer green screens from frame 1 are still caught.
        if [ "$need_corrupt" -eq 1 ] && [ "$CAPTURED_CORRUPT" != "skip" ]; then
          if [ "$CAPTURED_CORRUPT" = "yes" ]; then
            INSTANCE_CORRUPT_COUNT[$id]=$(( ${INSTANCE_CORRUPT_COUNT[$id]:-0} + 1 ))
            INSTANCE_HEALTHY_SINCE[$id]=0
            log_instance "$id" "corrupt video colors detected (${CAPTURED_CORRUPT_DETAIL}) ${INSTANCE_CORRUPT_COUNT[$id]}/${CORRUPT_RETRIES}"
          else
            if [ "${INSTANCE_CORRUPT_COUNT[$id]:-0}" -gt 0 ] || [ "${INSTANCE_CORRUPT_STREAK[$id]:-0}" -gt 0 ]; then
              log_instance "$id" "video colors back to normal — clearing corrupt state"
            fi
            INSTANCE_CORRUPT_COUNT[$id]=0
            INSTANCE_CORRUPT_STREAK[$id]=0
            INSTANCE_CORRUPT_COOLDOWN_UNTIL[$id]=0
          fi
        fi
      else
        debug_instance "$id" "frame capture returned empty; skipping"
      fi
    fi

    # 5. cleanup restart history after a continuous healthy stretch
    if [ "${INSTANCE_HEALTHY_SINCE[$id]:-0}" -gt 0 ] \
       && [ $((now - INSTANCE_HEALTHY_SINCE[$id])) -gt "$CLEAN_RESET" ]; then
      INSTANCE_RESTART_LOG[$id]=""
    fi

    # 6. decide whether to restart (corrupt-video before freeze to avoid dual alerts)
    if [ "${CORRUPT_RETRIES:-3}" -gt 0 ] \
       && [ "${INSTANCE_CORRUPT_COUNT[$id]:-0}" -ge "${CORRUPT_RETRIES:-3}" ]; then
      _c_cd="${INSTANCE_CORRUPT_COOLDOWN_UNTIL[$id]:-0}"
      if [ "$_c_cd" -gt "$now" ]; then
        debug_instance "$id" "corrupt video persists; restart held by cooldown ($((_c_cd - now))s remaining)"
        declare -F _send_alert_webhook >/dev/null 2>&1 \
          && _send_alert_webhook "$id" "corrupt_stream" "Corrupt video colors persist (${CAPTURED_CORRUPT_DETAIL:-chroma desync}) — likely upstream server/encoder issue; next local retry in $((_c_cd - now))s" || true
        INSTANCE_STALL_COUNT[$id]=0
      else
        _c_streak=$(( ${INSTANCE_CORRUPT_STREAK[$id]:-0} + 1 ))
        INSTANCE_CORRUPT_STREAK[$id]="$_c_streak"
        _c_wait=$(_corrupt_cooldown_seconds "$_c_streak")
        INSTANCE_CORRUPT_COOLDOWN_UNTIL[$id]=$((now + _c_wait))
        _c_delay=0
        if [ "${INSTANCE_MODE[$id]:-}" = "vlc" ]; then
          case "${INSTANCE_ACTIVE_URL[$id]:-${INSTANCE_URL[$id]:-}}" in
            rtsp://*|rtsps://*) _c_delay=3 ;;
          esac
        fi
        if [ "$_c_streak" -gt 1 ]; then
          log_instance "$id" "corrupt video persists across restarts (streak ${_c_streak}; ${CAPTURED_CORRUPT_DETAIL:-chroma desync}) — restarting (if multi-viewport Frigate Birdseye, check server-side FIFO/go2rtc; next retry cooldown ${_c_wait}s)"
        else
          log_instance "$id" "corrupt video detected (${CAPTURED_CORRUPT_DETAIL:-chroma desync}) — restarting"
        fi
        declare -F _send_alert_webhook >/dev/null 2>&1 \
          && _send_alert_webhook "$id" "corrupt_stream" "Corrupt video colors detected (${INSTANCE_CORRUPT_COUNT[$id]}/${CORRUPT_RETRIES}; ${CAPTURED_CORRUPT_DETAIL:-chroma desync}) — restarting" || true
        _maybe_auto_flip_chrome_via_jsmpeg_on_freeze "$id"
        INSTANCE_CORRUPT_COUNT[$id]=0
        INSTANCE_STALL_COUNT[$id]=0
        record_restart_instance "$id" "$_c_delay"
        continue
      fi
    fi
    threshold="${INSTANCE_STALL_THRESHOLD[$id]:-$STALL_RETRIES}"
    [[ "$threshold" =~ ^[0-9]+$ ]] || threshold=0
    if [ "$threshold" -gt 0 ] && [ "${INSTANCE_STALL_COUNT[$id]}" -ge "$threshold" ]; then
      log_instance "$id" "screen appears frozen — restarting"
      declare -F _send_alert_webhook >/dev/null 2>&1 \
        && _send_alert_webhook "$id" "freeze" "Screen pixel freeze detected (${INSTANCE_STALL_COUNT[$id]}/${threshold} identical frames) — restarting" || true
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
      case "${INSTANCE_ACTIVE_URL[$id]:-${INSTANCE_URL[$id]:-}}" in
        rtsp://*|rtsps://*)
          declare -F _send_alert_webhook >/dev/null 2>&1 \
            && _send_alert_webhook "$id" "dead_rtsp" "RTSP stream health failed ${INSTANCE_FAIL_COUNT[$id]}/${HEALTH_RETRIES} consecutive checks — restarting" || true
          ;;
      esac
      INSTANCE_FAIL_COUNT[$id]=0
      record_restart_instance "$id"
      continue
    fi
  done
  fi
  [ "$state_dirty" = "yes" ] && { write_runtime_state || true; }
  if [ -n "${NOTIFY_SOCKET:-}" ] && command -v systemd-notify >/dev/null 2>&1; then
    systemd-notify WATCHDOG=1 2>/dev/null || true
  fi
  # Decouple sleep to the earliest due timer (health, playlist rotation, MQTT auto-return, remote sync)
  # so rotations and timed popups fire on schedule without accelerating grim/ffprobe health checks.
  now=$(date +%s)
  next_wake=$next_health_due
  for _wid in "${INSTANCES[@]}"; do
    if _instance_playlist_active "$_wid" \
       && [ "${INSTANCE_NAV_RETURN_AT[$_wid]:-0}" -eq 0 ] \
       && [ "${INSTANCE_NEXT_ROTATE[$_wid]:-0}" -gt 0 ] \
       && [ "${INSTANCE_NEXT_ROTATE[$_wid]}" -lt "$next_wake" ]; then
      next_wake="${INSTANCE_NEXT_ROTATE[$_wid]}"
    fi
    if [ "${INSTANCE_NAV_RETURN_AT[$_wid]:-0}" -gt 0 ] \
       && [ "${INSTANCE_NAV_RETURN_AT[$_wid]}" -lt "$next_wake" ]; then
      next_wake="${INSTANCE_NAV_RETURN_AT[$_wid]}"
    fi
    if [ "${INSTANCE_RELAUNCH_AT[$_wid]:-0}" -gt 0 ] \
       && [ "${INSTANCE_RELAUNCH_AT[$_wid]}" -lt "$next_wake" ]; then
      next_wake="${INSTANCE_RELAUNCH_AT[$_wid]}"
    fi
  done
  if [ "$next_remote_due" -gt 0 ] && [ "$next_remote_due" -lt "$next_wake" ]; then
    next_wake=$next_remote_due
  fi
  sleep_s=$((next_wake - now))
  [ "$sleep_s" -lt 1 ] && sleep_s=1
  [ "$sleep_s" -gt "$HEALTH_INTERVAL" ] && sleep_s=$HEALTH_INTERVAL
  # Interruptible background sleep so SIGUSR1 (MQTT commands) and SIGHUP wake
  # the watchdog loop immediately instead of waiting out the full sleep.
  if [ "${_MQTT_WAKE:-0}" -eq 0 ] && [ "$RELOAD_REQUESTED" != "true" ] && [ "$SHUTDOWN_REQUESTED" != "true" ]; then
    sleep "$sleep_s" 200>&- &
    _SLEEP_PID=$!
    wait "$_SLEEP_PID" 2>/dev/null || true
    _SLEEP_PID=""
  fi
done
