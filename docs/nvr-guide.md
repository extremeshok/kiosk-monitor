# Multi-NVR & Streaming Server Kiosk Guide

Practical setup and `--discover-streams` reference for running **go2rtc**, **MediaMTX**, **Blue Iris UI3**, **Viseron**, **Scrypted NVR**, **Agent DVR**, **ZoneMinder**, and **Moonfire NVR** on a Raspberry Pi 4 or 5 running stock **Raspberry Pi OS trixie 64-bit Desktop** (Wayland `labwc` + X11 fallback).

> Looking for **Frigate NVR** or **UniFi Protect**? See the dedicated guides:
> - [**Frigate NVR Kiosk Guide**](frigate-kiosk-guide.md)
> - [**UniFi Protect Viewport Guide**](unifi-protect-guide.md)

---

## Unified stream & view discovery (`--discover-streams`)

`kiosk-monitor --discover-streams` automatically detects your backend and prints copy-pasteable `MODE="chrome"` and `MODE="vlc"` URLs:

```bash
kiosk-monitor --discover-streams <URL> \
  [--rtsp-port N] \
  [--user USER --password PASS] \
  [--api-key KEY | --api-key-file PATH] \
  [--insecure]
```

Auto-probe order:
1. **Frigate NVR** (`/api/go2rtc/streams` → `/api/config` + `/api/version`)
2. **Standalone go2rtc** (`/api/streams` + `/api/config`)
3. **MediaMTX** (`/v3/paths/list` + `/v3/config/global/get`)
4. **Viseron** (`/api/v1/cameras`)
5. **UniFi Protect Integration API** (`/proxy/protect/integration/v1/cameras` + `/rtsps-stream`; probed first when `--api-key` or `--api-key-file` is passed, or when `UNIFI_PROTECT_API_KEY` is set)

All Basic Auth and `X-API-KEY` credentials are sent to `curl` over stdin (`curl -K -`), never on the process command line.

Prefer a guided setup? Run `sudo kiosk-monitor` and select **Quick-Start Presets** to pick a pre-tuned template for any of the platforms below.

### Built-in multi-NVR safeguards

- **Authenticated WebUIs (`HEALTH_ACCEPT_AUTH_REQUIRED=true`)**: Enabled by default so HTTP `401`/`403` responses from unauthenticated watchdog health probes are treated as "server reachable" rather than restart-looping Chromium while it holds a valid browser login session.
- **Verified Frigate detection**: Generic `?group=...` URLs (such as Blue Iris UI3) or non-Frigate apps on ports `5000`/`8971` are verified against Frigate's API before any Frigate extension or credentials are used, so mixed dual-Chrome setups never cross-inject.
- **Credential redaction**: Embedded `user:pass@` userinfo and `api_key`/`token`/`password` query parameters are automatically redacted in logs, `--status`, `--status --json`, `--doctor`, and the waiting page.

---

## 1. go2rtc (Multi-Camera Grids & RTSP)

**go2rtc** is an ideal bridge between IP cameras (or any NVR) and a Raspberry Pi wall monitor. Beyond low-latency RTSP restreaming for VLC, go2rtc ships a built-in `stream.html` page that renders **multi-camera WebRTC/MSE grids** directly inside Chromium with zero extra software.

### Discover streams & auto-generate a grid URL

```bash
kiosk-monitor --discover-streams http://go2rtc.local:1984
# With HTTP Basic Auth:
kiosk-monitor --discover-streams http://go2rtc.local:1984 --user admin --password secret
```

`--discover-streams` reads `/api/streams` and parses `/api/config` for the live `rtsp.listen` port and `api.base_path`, then prints:
- Individual Chromium `stream.html` views (`stream.html?src=<name>&mode=webrtc,mse`)
- A ready-to-paste **multi-camera grid URL** (`width=50%` for 2–4 streams, `33%` for 5–9, `25%` for 10+)
- Direct VLC `rtsp://<host>:<port>/<stream>` URLs

### Copy-paste config: 2×2 go2rtc grid on HDMI 1 + dedicated VLC camera on HDMI 2

```bash
# Display 1: 4-camera WebRTC/MSE grid in Chromium
MODE="chrome"
URL="http://go2rtc.local:1984/stream.html?src=front_door&src=driveway&src=backyard&src=garage&mode=webrtc,mse&width=50%"
OUTPUT="HDMI-A-1"

# Display 2: Dedicated full-screen hardware-decoded VLC camera
MODE2="vlc"
URL2="rtsp://go2rtc.local:8554/front_door"
OUTPUT2="HDMI-A-2"

VLC_LOOP=true
VLC_NO_AUDIO=true
VLC_RTSP_HARDENING=auto
HEALTH_RTSP=auto
INSTANCE_MAX_MEM_MB=1536
RESTART_SCHEDULE="04:00"
```

TUI shortcut: `sudo kiosk-monitor` → **Quick-Start Presets → 4. go2rtc Multi-Camera Grid / RTSP**.

---

## 2. MediaMTX (WebRTC Kiosk Player & RTSP)

**MediaMTX** exposes both a built-in WebRTC player (`:8889`) with native kiosk query flags and an RTSP server (`:8554`).

### Enable the control API for discovery

MediaMTX's HTTP API on port `9997` is disabled by default. Enable it in `mediamtx.yml` and restart MediaMTX:

```yaml
api: yes
apiAddress: :9997
```

Then run discovery (optional `--user` / `--password` supported if API auth is configured):

```bash
kiosk-monitor --discover-streams http://mediamtx.local:9997
```

`--discover-streams` queries `/v3/paths/list` and `/v3/config/global/get` to detect your configured RTSP, WebRTC, and HLS ports and TLS settings, printing:
- Chromium WebRTC kiosk views: `http://<host>:8889/<path>?controls=false&muted=true&autoplay=true`
- VLC RTSP streams: `rtsp://<host>:8554/<path>`
- HLS fallback URLs: `http://<host>:8888/<path>/index.m3u8`

### Copy-paste configs

**Chromium built-in WebRTC kiosk player:**

```bash
MODE="chrome"
URL="http://mediamtx.local:8889/cam1?controls=false&muted=true&autoplay=true"
OUTPUT="HDMI-A-1"
INSTANCE_MAX_MEM_MB=1536
RESTART_SCHEDULE="04:00"
```

**Hardware-decoded VLC RTSP:**

```bash
MODE="vlc"
URL="rtsp://mediamtx.local:8554/cam1"
OUTPUT="HDMI-A-1"
VLC_LOOP=true
VLC_NO_AUDIO=true
VLC_RTSP_HARDENING=auto
HEALTH_RTSP=auto
```

TUI shortcut: `sudo kiosk-monitor` → **Quick-Start Presets → 5. MediaMTX WebRTC / RTSP**.

---

## 3. Blue Iris UI3

Blue Iris's **UI3** web interface already supports native kiosk query parameters:
- `group=<GroupName>` — open a specific camera group (e.g. `AllCameras` or `Index`)
- `maximize=1` — hide UI3 chrome and fill the screen with video
- `timeout=0` — disable UI3's idle timeout blanking

### Copy-paste config

```bash
MODE="chrome"
URL="http://blueiris.local:81/ui3.htm?group=AllCameras&maximize=1&timeout=0"
OUTPUT="HDMI-A-1"

HEALTH_ACCEPT_AUTH_REQUIRED=true
INSTANCE_MAX_MEM_MB=1024
RESTART_SCHEDULE="04:00"
PROFILE_TMPFS=false               # persist UI3 login cookie across reboots
```

Tips:
- In **Blue Iris Settings → Web server → Users**, create a dedicated non-admin kiosk user (or allow LAN-only anonymous view if desired) and sign in once on the Pi.
- `kiosk-monitor` verifies Frigate origins before activating its Frigate helper, so Blue Iris's `?group=...` query parameter never triggers Frigate extension injection — even when paired with Frigate on a second HDMI display.
- Want to cycle between two Blue Iris camera groups on one TV? Use a playlist (`URL_LIST="http://blueiris.local:81/ui3.htm?group=Exterior&maximize=1&timeout=0|http://blueiris.local:81/ui3.htm?group=Interior&maximize=1&timeout=0"` and `URL_ROTATE_INTERVAL=30`) — see [docs/remote-config-signage.md](remote-config-signage.md).

TUI shortcut: `sudo kiosk-monitor` → **Quick-Start Presets → 6. Blue Iris UI3**.

---

## 4. Viseron

**Viseron** serves a native multi-camera live view at `/live` (default port `8888`) and exposes camera metadata at `/api/v1/cameras`.

### Discover cameras

```bash
kiosk-monitor --discover-streams http://viseron.local:8888
```

### Copy-paste config

```bash
MODE="chrome"
URL="http://viseron.local:8888/live"
OUTPUT="HDMI-A-1"

HEALTH_ACCEPT_AUTH_REQUIRED=true
INSTANCE_MAX_MEM_MB=1536
RESTART_SCHEDULE="04:00"
```

If you also run Viseron's bundled go2rtc (`:8554`), you can pair `/live` on `HDMI-A-1` with a direct VLC RTSP feed on `HDMI-A-2`:

```bash
MODE2="vlc"
URL2="rtsp://viseron.local:8554/front_door"
OUTPUT2="HDMI-A-2"
VLC_NO_AUDIO=true
```

TUI shortcut: `sudo kiosk-monitor` → **Quick-Start Presets → 7. Viseron / Scrypted NVR**.

---

## 5. Scrypted & Scrypted NVR

### Option A: Rebroadcast plugin RTSP (`MODE="vlc"`, recommended for 24/7 single-cam displays)

Enable the **Rebroadcast** plugin in Scrypted, copy the local RTSP restream URL for your camera, and point `kiosk-monitor` directly at it:

```bash
MODE="vlc"
URL="rtsp://scrypted.local:8554/front_door"
OUTPUT="HDMI-A-1"

VLC_LOOP=true
VLC_NO_AUDIO=true
VLC_RTSP_HARDENING=auto
HEALTH_RTSP=auto
```

For multi-camera grids from Scrypted Rebroadcast streams, feed them into a local `go2rtc` instance and display `stream.html` in Chromium.

### Option B: Scrypted NVR Web UI (`MODE="chrome"`)

```bash
MODE="chrome"
URL="https://scrypted.local:10443/"
OUTPUT="HDMI-A-1"

IGNORE_TLS_ERRORS=true
HEALTH_ACCEPT_AUTH_REQUIRED=true
INSTANCE_MAX_MEM_MB=1536
RESTART_SCHEDULE="04:00"
PROFILE_TMPFS=false               # keep Scrypted login session across reboots
```

Sign in once on the Pi so Chromium saves your session in its isolated profile (`~/.local/share/kiosk-monitor/chromium-1`).

TUI shortcut: `sudo kiosk-monitor` → **Quick-Start Presets → 7. Viseron / Scrypted NVR**.

---

## 6. Agent DVR, ZoneMinder & Moonfire NVR

### Agent DVR

Point Chromium at Agent DVR's web UI (`:8090`), or play an Agent DVR RTSP restream directly in VLC:

```bash
MODE="chrome"
URL="http://agentdvr.local:8090/"
OUTPUT="HDMI-A-1"
HEALTH_ACCEPT_AUTH_REQUIRED=true
INSTANCE_MAX_MEM_MB=1536
RESTART_SCHEDULE="04:00"
```

### ZoneMinder

Display ZoneMinder's multi-camera montage view in Chromium:

```bash
MODE="chrome"
URL="http://zoneminder.local/zm/?view=montage"
OUTPUT="HDMI-A-1"
HEALTH_ACCEPT_AUTH_REQUIRED=true
INSTANCE_MAX_MEM_MB=1024
RESTART_SCHEDULE="04:00"
```

### Moonfire NVR

Moonfire NVR is timeline-focused; for a live wall view, either open its web UI in Chromium (set `STALL_RETRIES=0` if the view stays static) or display your cameras' direct RTSP streams via VLC / `go2rtc`:

```bash
MODE="chrome"
URL="http://moonfire.local:8080/"
OUTPUT="HDMI-A-1"
HEALTH_ACCEPT_AUTH_REQUIRED=true
STALL_RETRIES=0
INSTANCE_MAX_MEM_MB=1024
```

---

## Verify your setup

After editing `/etc/kiosk-monitor/kiosk-monitor.conf`:

```bash
sudo systemctl reload kiosk-monitor
sudo kiosk-monitor --doctor
kiosk-monitor --status
```

See also: [**UniFi Protect Viewport Guide**](unifi-protect-guide.md), [**Frigate NVR Kiosk Guide**](frigate-kiosk-guide.md), [**Digital Signage & Fleet Config Guide**](remote-config-signage.md), and [**Ready-to-Use Recipes**](recipes.md).
