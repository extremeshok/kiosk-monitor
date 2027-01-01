#!/usr/bin/env bash
# ======================================================================
# frigate-birdseye-watchdog.sh
# ======================================================================
# Companion server-side watchdog for Frigate NVR hosts serving
# birdseye.restream: true over go2rtc/RTSP to one or more kiosks.
#
# When Frigate's raw yuv420p FIFO (/tmp/cache/birdseye) suffers a
# partial-read byte-offset desync while multiple RTSP clients stay
# connected, restarting a single kiosk never drops go2rtc's producer
# refcount to zero. This script samples go2rtc's live Birdseye JPEG
# frame using the same 2x2-quadrant out-of-gamut chroma detector as
# kiosk-monitor (BT.601 + BT.709 safe, ignores single broken tiles),
# confirms across two reads, and recycles go2rtc for 3 seconds so
# Frigate hits BrokenPipeError and recreates the FIFO cleanly without
# restarting Frigate or dropping recordings.
#
# Usage (typically via root cron every minute or systemd timer):
#   frigate-birdseye-watchdog.sh [OPTIONS]
#
# Options:
#   --container NAME     Exact running Docker container name (default: frigate)
#   --url URL            go2rtc frame URL inside container (default: http://127.0.0.1:1984/api/frame.jpeg?src=birdseye)
#   --host-url URL       Fetch frame URL directly from the host instead of docker exec
#   --cooldown SEC       Minimum seconds between recovery actions (default: 900)
#   --confirm-delay SEC  Seconds between initial hit and confirmation sample (default: 10)
#   --recovery-cmd CMD   Custom shell command run for recovery (overrides default s6 go2rtc recycle)
#   --dry-run            Detect and log only; do not execute recovery
#   -h, --help           Show this help and exit
# ======================================================================

set -Eeuo pipefail
umask 077

CONTAINER_NAME="${CONTAINER_NAME:-frigate}"
FRAME_URL="${FRAME_URL:-http://127.0.0.1:1984/api/frame.jpeg?src=birdseye}"
HOST_FRAME_URL="${HOST_FRAME_URL:-}"
COOLDOWN_SEC="${COOLDOWN_SEC:-900}"
CONFIRM_DELAY="${CONFIRM_DELAY:-10}"
RECOVERY_CMD="${RECOVERY_CMD:-}"
DRY_RUN="${DRY_RUN:-false}"
LOG_TAG="${LOG_TAG:-frigate-birdseye-watchdog}"

usage() {
  sed -n '2,29p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --container)
      shift; [ "$#" -gt 0 ] || { echo "Error: --container requires a name" >&2; exit 1; }
      CONTAINER_NAME="$1" ;;
    --container=*) CONTAINER_NAME="${1#--container=}" ;;
    --url)
      shift; [ "$#" -gt 0 ] || { echo "Error: --url requires a URL" >&2; exit 1; }
      FRAME_URL="$1" ;;
    --url=*) FRAME_URL="${1#--url=}" ;;
    --host-url)
      shift; [ "$#" -gt 0 ] || { echo "Error: --host-url requires a URL" >&2; exit 1; }
      HOST_FRAME_URL="$1" ;;
    --host-url=*) HOST_FRAME_URL="${1#--host-url=}" ;;
    --cooldown)
      shift; [ "$#" -gt 0 ] || { echo "Error: --cooldown requires seconds" >&2; exit 1; }
      COOLDOWN_SEC="$1" ;;
    --cooldown=*) COOLDOWN_SEC="${1#--cooldown=}" ;;
    --confirm-delay)
      shift; [ "$#" -gt 0 ] || { echo "Error: --confirm-delay requires seconds" >&2; exit 1; }
      CONFIRM_DELAY="$1" ;;
    --confirm-delay=*) CONFIRM_DELAY="${1#--confirm-delay=}" ;;
    --recovery-cmd)
      shift; [ "$#" -gt 0 ] || { echo "Error: --recovery-cmd requires a command" >&2; exit 1; }
      RECOVERY_CMD="$1" ;;
    --recovery-cmd=*) RECOVERY_CMD="${1#--recovery-cmd=}" ;;
    --dry-run) DRY_RUN="true" ;;
    -h|--help) usage; exit 0 ;;
    *) printf 'Error: unknown option: %s\n' "$1" >&2; usage >&2; exit 1 ;;
  esac
  shift
done

if ! [[ "$CONTAINER_NAME" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*$ ]]; then
  printf 'Error: invalid container name: %s\n' "$CONTAINER_NAME" >&2
  exit 1
fi
if ! [[ "$COOLDOWN_SEC" =~ ^[0-9]+$ ]]; then
  printf 'Error: --cooldown must be a non-negative integer\n' >&2
  exit 1
fi
if ! [[ "$CONFIRM_DELAY" =~ ^[0-9]+$ ]]; then
  printf 'Error: --confirm-delay must be a non-negative integer\n' >&2
  exit 1
fi

validate_http_url() {
  local u=$1
  case "$u" in
    http://*|https://*) ;;
    *) return 1 ;;
  esac
  [[ "$u" =~ [[:cntrl:][:space:]] ]] && return 1
  return 0
}

ACTIVE_URL="$FRAME_URL"
FETCH_MODE="container"
if [ -n "$HOST_FRAME_URL" ]; then
  ACTIVE_URL="$HOST_FRAME_URL"
  FETCH_MODE="host"
fi
if ! validate_http_url "$ACTIVE_URL"; then
  printf 'Error: frame URL must be a valid http(s):// URL without whitespace or control chars\n' >&2
  exit 1
fi

log_msg() {
  local msg=$1
  if command -v logger >/dev/null 2>&1; then
    logger -t "$LOG_TAG" -- "$msg" 2>/dev/null || true
  fi
  printf '%s [%s] %s\n' "$(date '+%F %T')" "$LOG_TAG" "$msg"
}

uid=$(id -u)
if [ "$uid" -eq 0 ]; then
  STATE_DIR="/run/frigate-birdseye-watchdog"
else
  STATE_DIR="${XDG_RUNTIME_DIR:-/run/user/${uid}}/frigate-birdseye-watchdog"
fi

if [ -L "$STATE_DIR" ]; then
  printf 'Error: refusing symlink state directory %s\n' "$STATE_DIR" >&2
  exit 1
fi
mkdir -p "$STATE_DIR"
chmod 0700 "$STATE_DIR"
owner=$(stat -c %u "$STATE_DIR" 2>/dev/null || stat -f %u "$STATE_DIR" 2>/dev/null || echo "")
if [ -n "$owner" ] && [ "$owner" != "$uid" ]; then
  printf 'Error: state directory %s is not owned by uid %s\n' "$STATE_DIR" "$uid" >&2
  exit 1
fi

LOCK_FILE="${STATE_DIR}/watchdog.lock"
COOLDOWN_FILE="${STATE_DIR}/last-recovery"
for _sf in "$LOCK_FILE" "$COOLDOWN_FILE"; do
  if [ -L "$_sf" ]; then
    printf 'Error: refusing symlink state file %s\n' "$_sf" >&2
    exit 1
  fi
done

exec 9>"$LOCK_FILE"
if command -v flock >/dev/null 2>&1; then
  flock -n 9 || exit 0
fi

FRAME_TMP=""
cleanup() {
  [ -n "${FRAME_TMP:-}" ] && rm -f "$FRAME_TMP" 2>/dev/null || true
}
trap cleanup EXIT

find_exact_container() {
  local matches count
  command -v docker >/dev/null 2>&1 || return 1
  matches=$(docker ps --filter "status=running" --format '{{.Names}}' 2>/dev/null \
    | awk -v t="$CONTAINER_NAME" '$0 == t')
  count=$(printf '%s\n' "$matches" | awk 'NF{c++} END{print c+0}')
  if [ "$count" -ne 1 ]; then
    return 1
  fi
  printf '%s\n' "$matches"
}

TARGET_CONTAINER=""
if [ "$FETCH_MODE" = "container" ] || [ -z "$RECOVERY_CMD" ]; then
  if ! TARGET_CONTAINER=$(find_exact_container); then
    exit 0
  fi
fi

PY_ANALYZE=$(cat <<'PY'
import glob, os, shutil, subprocess, sys, urllib.request

mode = sys.argv[1]
url = sys.argv[2]

ffmpeg = shutil.which("ffmpeg")
if not ffmpeg:
    cands = sorted(glob.glob("/usr/lib/ffmpeg/*/bin/ffmpeg"), reverse=True)
    ffmpeg = cands[0] if cands else ""
if not ffmpeg:
    sys.exit(2)

if mode == "url":
    try:
        with urllib.request.urlopen(url, timeout=6) as resp:
            jpg = resp.read(16 * 1024 * 1024 + 1)
        if not jpg or len(jpg) > 16 * 1024 * 1024:
            sys.exit(2)
    except Exception:
        sys.exit(2)
else:
    with open(url, "rb") as fh:
        jpg = fh.read(16 * 1024 * 1024 + 1)
    if not jpg or len(jpg) > 16 * 1024 * 1024:
        sys.exit(2)

try:
    probe = subprocess.run(
        [ffmpeg, "-hide_banner", "-loglevel", "error", "-i", "pipe:0",
         "-frames:v", "1", "-f", "image2pipe", "-vcodec", "ppm", "pipe:1"],
        input=jpg, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, timeout=10,
    )
except Exception:
    sys.exit(2)

data = probe.stdout
if not data.startswith(b"P6"):
    sys.exit(2)

pos = 2
n = len(data)
def read_tok():
    global pos
    tok = bytearray()
    while pos < n:
        ch = data[pos]
        pos += 1
        if ch == 35:  # '#'
            nl = data.find(b"\n", pos)
            if nl == -1:
                return None
            pos = nl + 1
            continue
        if ch in (32, 9, 13, 10):
            if tok:
                return tok.decode("ascii")
            continue
        tok.append(ch)
    return None

wt, ht, mt = read_tok(), read_tok(), read_tok()
if not wt or not ht or not mt:
    sys.exit(2)
w, h, mv = int(wt), int(ht), int(mt)
if w <= 0 or h <= 0 or mv not in (255, 65535) or w > 8192 or h > 8192:
    sys.exit(2)
bpc = 2 if mv > 255 else 1
row_bytes = w * 3 * bpc
if n - pos < h * row_bytes:
    sys.exit(2)

sx = 1 if w < 64 else (max(1, w // 200) | 1)
sy = 1 if h < 64 else (max(1, h // 112) | 1)
step = sx * 3 * bpc
off_g, off_b, h2 = bpc, 2 * bpc, h >> 1
q_cg = [0] * 4; q_sg = [0] * 4; q_mg = [0] * 4
q_sp = [0] * 4; q_mp = [0] * 4; q_tot = [0] * 4

for r in range(0, h, sy):
    off = pos + r * row_bytes
    row = data[off:off + row_bytes]
    rs = row[0::step]; gs = row[off_g::step]; bs = row[off_b::step]
    rn = len(rs); mid = rn >> 1
    qr = 2 if r >= h2 else 0
    for q, sl in ((qr, slice(0, mid)), (qr + 1, slice(mid, rn))):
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

tot = sum(q_tot)
if tot == 0:
    sys.exit(2)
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
corrupt = r1 or r2 or r3
q_hit = max(q_dual_mod, q_dual_str, q_clip_g, q_str_g)
print(f"cg:{cg_p:.1f}% sg:{sg_p:.1f}% sp:{sp_p:.1f}% mg:{mg_p:.1f}% mp:{mp_p:.1f}% q:{q_hit}/{active_q} corrupt={int(corrupt)}")
sys.exit(1 if corrupt else 0)
PY
)

run_with_timeout() {
  local secs=$1
  shift
  if command -v timeout >/dev/null 2>&1; then
    timeout "$secs" "$@"
  else
    "$@"
  fi
}

check_frame() {
  if [ "$FETCH_MODE" = "container" ]; then
    run_with_timeout 20 docker exec "$TARGET_CONTAINER" python3 -c "$PY_ANALYZE" url "$ACTIVE_URL"
  else
    FRAME_TMP=$(mktemp "${STATE_DIR}/frame.XXXXXX")
    if ! curl -fsSL --connect-timeout 3 --max-time 6 -- "$ACTIVE_URL" >"$FRAME_TMP" 2>/dev/null; then
      rm -f "$FRAME_TMP"; FRAME_TMP=""
      return 2
    fi
    local rc=0
    run_with_timeout 15 python3 -c "$PY_ANALYZE" file "$FRAME_TMP" || rc=$?
    rm -f "$FRAME_TMP"; FRAME_TMP=""
    return "$rc"
  fi
}

out1=""
rc1=0
out1=$(check_frame) || rc1=$?
if [ "$rc1" -eq 0 ]; then
  if [ "$DRY_RUN" = "true" ]; then
    log_msg "healthy ($out1)"
  fi
  exit 0
fi
[ "$rc1" -eq 1 ] || exit 0

if [ "$CONFIRM_DELAY" -gt 0 ]; then
  sleep "$CONFIRM_DELAY"
fi
out2=""
rc2=0
out2=$(check_frame) || rc2=$?
if [ "$rc2" -eq 0 ]; then
  exit 0
fi
[ "$rc2" -eq 1 ] || exit 0

now=$(date +%s)
last=0
if [ -f "$COOLDOWN_FILE" ] && [ ! -L "$COOLDOWN_FILE" ]; then
  raw_last=$(cat "$COOLDOWN_FILE" 2>/dev/null || echo 0)
  [[ "$raw_last" =~ ^[0-9]+$ ]] && last="$raw_last"
fi
if [ "$COOLDOWN_SEC" -gt 0 ] && [ "$last" -gt 0 ] && [ $((now - last)) -lt "$COOLDOWN_SEC" ]; then
  log_msg "Birdseye corrupt ($out2) but in cooldown ($((COOLDOWN_SEC - (now - last)))s remaining)"
  exit 0
fi

if [ "$DRY_RUN" = "true" ]; then
  log_msg "DRY-RUN: would recover Birdseye ($out1 -> $out2)"
  exit 1
fi

cd_tmp=$(mktemp "${STATE_DIR}/cooldown.XXXXXX")
printf '%s\n' "$now" > "$cd_tmp"
mv -f "$cd_tmp" "$COOLDOWN_FILE"

if [ -n "$RECOVERY_CMD" ]; then
  log_msg "Birdseye YUV desync confirmed ($out1 -> $out2) — running custom recovery command"
  bash -c "$RECOVERY_CMD"
else
  log_msg "Birdseye YUV desync confirmed ($out1 -> $out2) — recycling go2rtc inside '$TARGET_CONTAINER' for 3s"
  docker exec "$TARGET_CONTAINER" sh -c '/command/s6-svc -d /var/run/service/go2rtc && sleep 3 && /command/s6-svc -u /var/run/service/go2rtc'
fi

sleep 10
out3=""
out3=$(check_frame || true)
log_msg "Post-recovery check: ${out3:-unavailable}"
exit 0
