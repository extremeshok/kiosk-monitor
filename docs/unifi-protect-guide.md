# UniFi Protect Raspberry Pi Viewport Guide

Turn a Raspberry Pi 4 or 5 running stock **Raspberry Pi OS trixie 64-bit Desktop** (Wayland + `labwc`, with X11 fallback) into a self-healing **UniFi Protect Viewport alternative** — driving one or two HDMI displays with zero OS reflashing, automatic recovery from stream freezes or console reboots, and built-in Protect Integration API stream discovery.

---

## Choose your display mode

`kiosk-monitor` supports two ways to display UniFi Protect cameras on a Raspberry Pi:

| Mode | Best for | Pros | Trade-offs |
| --- | --- | --- | --- |
| **A. Direct VLC RTSP** (`MODE="vlc"`) | 24/7 single-camera or dual-camera wall monitors | Hardware-decoded, low RAM/CPU, zero browser session expiry, `ffprobe` dead-stream recovery, Wayland placement verification | One camera feed per HDMI output (pair with [go2rtc](nvr-guide.md#1-go2rtc-multi-camera-grids--rtsp) for multi-cam grids) |
| **B. Chromium Live View** (`MODE="chrome"`) | Multi-camera Protect Live View grids (`/protect/liveview/<id>`) | Uses your existing Protect Live View layouts directly | Higher RAM usage (mitigated with `INSTANCE_MAX_MEM_MB` + `RESTART_SCHEDULE`), requires one-time local login |

You can also **combine both on one Pi 5** — e.g. a Protect Live View grid on `HDMI-A-1` and a hardware-decoded front-door RTSP stream (or go2rtc grid) on `HDMI-A-2`.

---

## Mode A: Direct hardware-decoded VLC RTSP

### 1. Discover your camera streams automatically (`--discover-streams`)

UniFi Protect v5.3–v7.x exposes an official local Integration API. Generate a read-only API key in **Protect → Settings → Control Plane → Integrations**, save it to a `0600` file on the Pi, and probe the console:

```bash
sudo install -d -m 0755 /etc/kiosk-monitor
sudo sh -c 'umask 077 && printf "%s\n" "YOUR_PROTECT_API_KEY" > /etc/kiosk-monitor/protect.key'

sudo kiosk-monitor --discover-streams https://192.168.1.1 \
  --api-key-file /etc/kiosk-monitor/protect.key \
  --insecure
```

`--discover-streams` also accepts `--api-key KEY` or the `UNIFI_PROTECT_API_KEY` environment variable (prefer `--api-key-file` so the key never enters shell history). `kiosk-monitor` passes the `X-API-KEY` header to `curl` strictly over stdin (`curl -K -`), never on the process command line.

It queries `/proxy/protect/integration/v1/cameras` and each camera's `/rtsps-stream` endpoint, then prints both the raw `rtsps://` URLs and VLC-ready `rtsp://<console>:7447/<token>` URLs (override the port with `--rtsp-port N` if needed).

### 2. Manual RTSPS → RTSP conversion (without an API key)

If you prefer copying a stream URL directly from **Protect → UniFi Devices → Camera → Settings → Advanced → RTSPS Stream**, UniFi Protect gives you a URL shaped like:

```text
rtsps://192.168.1.1:7441/AbCdEfGhIjKlMnOp?enableSrtp
```

VLC on Raspberry Pi OS works far more reliably with Protect's plain local RTSP port (`7447`) without `?enableSrtp`:

1. Change the scheme from `rtsps://` to `rtsp://`.
2. Change port `7441` to `7447`.
3. Remove `?enableSrtp` from the end.

Result:

```text
rtsp://192.168.1.1:7447/AbCdEfGhIjKlMnOp
```

> **Tip:** Both the interactive TUI preset (**Quick-Start Presets → 3. UniFi Protect**) and `kiosk-monitor --doctor` know about this conversion: the preset normalizes pasted `rtsps://...:7441/...?enableSrtp` URLs automatically, and `--doctor` emits a `[warn]` reminder if one is still in your config.

### 3. Install and configure VLC RTSP mode

Quick one-command install:

```bash
curl -fsSL https://raw.githubusercontent.com/extremeshok/kiosk-monitor/main/kiosk-monitor.sh \
  | sudo bash -s -- --install \
      --mode vlc \
      --url "rtsp://192.168.1.1:7447/AbCdEfGhIjKlMnOp"
```

Recommended `/etc/kiosk-monitor/kiosk-monitor.conf` for a single-camera RTSP Viewport:

```bash
MODE="vlc"
URL="rtsp://192.168.1.1:7447/AbCdEfGhIjKlMnOp"
OUTPUT="HDMI-A-1"

VLC_LOOP=true
VLC_NO_AUDIO=true
VLC_RTSP_HARDENING=auto        # applies --rtsp-tcp, --clock-jitter=0, --clock-synchro=0, 1500ms buffer
HEALTH_RTSP=auto               # probes the RTSP stream with ffprobe each tick
VLC_STALL_RETRIES=20           # ~10 min of identical frames before freeze restart (0 = disable)
```

For Wi-Fi cameras or high-jitter links, increase the network buffer:

```bash
VLC_NETWORK_CACHING=2500
```

> **Security note:** UniFi Protect RTSP URL tokens act as bearer credentials. Keep `/etc/kiosk-monitor/kiosk-monitor.conf` mode `0640` (`root:<GUI_USER>`) or stricter (`sudo chmod 0640 /etc/kiosk-monitor/kiosk-monitor.conf`). If your URLs also carry `user:pass@` or `api_key=`/`token=` query parameters, `kiosk-monitor` automatically redacts them across logs, `--status`, `--doctor`, and the waiting page.

---

## Mode B: Chromium Protect Live View (`/protect/liveview`)

Use Chromium mode when you want UniFi Protect's native multi-camera Live View layouts on your wall monitor.

### 1. Create a dedicated local viewer account

In **UniFi OS → Admins & Users**, create a **Local Access Only** user with **View Only** permissions for Protect. Avoid using an owner account or a cloud account with 2FA on a wall display.

### 2. Configure `/etc/kiosk-monitor/kiosk-monitor.conf`

Copy the specific Live View URL from your browser (for example `https://192.168.1.1/protect/liveview/64f1a2b3c4d5e6f708192a3b`, or `https://192.168.1.1/protect/liveview` for the default view):

```bash
MODE="chrome"
URL="https://192.168.1.1/protect/liveview/64f1a2b3c4d5e6f708192a3b"
OUTPUT="HDMI-A-1"

# UniFi OS consoles serve a self-signed HTTPS certificate by default
IGNORE_TLS_ERRORS=true

# Treat HTTP 401/403 from unauthenticated curl probes as "console reachable"
# so Chromium is never restart-looped while holding a valid browser session
HEALTH_ACCEPT_AUTH_REQUIRED=true

# Guard against long-running Chromium WebRTC/MSE memory growth
INSTANCE_MAX_MEM_MB=1536
RESTART_SCHEDULE="04:00"

# Keep the isolated Chromium profile on disk so your Protect login persists across reboots
PROFILE_TMPFS=false

# Optional: raise stall threshold if all cameras in a quiet area stay static for minutes
STALL_RETRIES=6
```

Apply the config:

```bash
sudo systemctl reload kiosk-monitor
```

### 3. Sign in once on the Pi

The first time Chromium opens your console URL, attach a keyboard/mouse (or connect over VNC/WayVNC) and sign in with your local View Only Protect account. Because `kiosk-monitor` stores each Chromium instance's profile at `/home/<GUI_USER>/.local/share/kiosk-monitor/chromium-1`, your session cookie survives watchdog restarts and reboots.

Prefer a guided setup? Run `sudo kiosk-monitor`, choose **Quick-Start Presets**, and pick **3. UniFi Protect (Live View or RTSP Viewport)**.

---

## Dual-HDMI Viewport recipes

A Raspberry Pi 4 or 5 can drive two independent monitors from a single `kiosk-monitor` service. If one display freezes or drops a stream, only that display restarts.

### Live View grid on HDMI 1 + direct VLC RTSP camera on HDMI 2

```bash
# Display 1: UniFi Protect Live View grid in Chromium
MODE="chrome"
URL="https://192.168.1.1/protect/liveview/64f1a2b3c4d5e6f708192a3b"
OUTPUT="HDMI-A-1"

# Display 2: Dedicated entrance camera in hardware-decoded VLC
MODE2="vlc"
URL2="rtsp://192.168.1.1:7447/AbCdEfGhIjKlMnOp"
OUTPUT2="HDMI-A-2"

IGNORE_TLS_ERRORS=true
HEALTH_ACCEPT_AUTH_REQUIRED=true
VLC_LOOP=true
VLC_NO_AUDIO=true
VLC_RTSP_HARDENING=auto
HEALTH_RTSP=auto
INSTANCE_MAX_MEM_MB=1536
RESTART_SCHEDULE="04:00"
```

### Live View on HDMI 1 + go2rtc multi-camera grid on HDMI 2

If you want a second multi-camera grid without maintaining a second authenticated Protect browser session, point `go2rtc` at your Protect `rtsp://...:7447/<token>` streams and display go2rtc's built-in `stream.html` grid on HDMI 2 (see [docs/nvr-guide.md](nvr-guide.md#1-go2rtc-multi-camera-grids--rtsp)):

```bash
# Display 1: UniFi Protect Live View
MODE="chrome"
URL="https://192.168.1.1/protect/liveview/64f1a2b3c4d5e6f708192a3b"
OUTPUT="HDMI-A-1"

# Display 2: Lightweight 2x2 go2rtc WebRTC/MSE camera grid
MODE2="chrome"
URL2="http://go2rtc.local:1984/stream.html?src=driveway&src=porch&src=garage&src=backyard&mode=webrtc,mse&width=50%"
OUTPUT2="HDMI-A-2"

IGNORE_TLS_ERRORS=true
HEALTH_ACCEPT_AUTH_REQUIRED=true
INSTANCE_MAX_MEM_MB=1536
RESTART_SCHEDULE="04:00"
```

---

## Diagnostics & troubleshooting

```bash
sudo kiosk-monitor --doctor      # validates RTSP reachability, flags rtsps://:7441?enableSrtp, checks labwc rc.xml
kiosk-monitor --status           # shows live health verdict, mapped HDMI output, and RSS memory per display
kiosk-monitor --status --json    # machine-readable telemetry (credentials redacted)
sudo kiosk-monitor --logs        # live journald log stream
```

- **Chromium restarts every ~3 minutes on Protect Live View?** Confirm `HEALTH_ACCEPT_AUTH_REQUIRED=true` (default in v6.16.0+) and `IGNORE_TLS_ERRORS=true` are set in `/etc/kiosk-monitor/kiosk-monitor.conf`.
- **VLC shows bare desktop or `source-unreachable`?** Run `sudo kiosk-monitor --doctor` and verify your URL uses `rtsp://<console>:7447/<token>` (not `rtsps://...:7441/...?enableSrtp`) and that RTSPS streaming is enabled for that camera in Protect.
- **Want overnight TV power-off?** Add `DISPLAY_OFF_AT="23:00"` and `DISPLAY_ON_AT="06:30"` — `kiosk-monitor` blanks the HDMI cleanly via `wlopm` (Wayland) or DPMS (X11) without breaking window placement.

See also: [**Multi-NVR & Streaming Guide**](nvr-guide.md), [**Frigate NVR Kiosk Guide**](frigate-kiosk-guide.md), and [**Ready-to-Use Recipes**](recipes.md).
