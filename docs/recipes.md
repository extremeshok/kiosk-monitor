# Kiosk Recipes & Ready-to-Use Configs

Copy-paste configurations for common Raspberry Pi OS trixie (Wayland/labwc & X11) kiosk setups. Place your chosen snippet in `/etc/kiosk-monitor/kiosk-monitor.conf` and apply with:

```bash
sudo systemctl restart kiosk-monitor
# or validate + live-reload without restarting systemd:
sudo systemctl reload kiosk-monitor
```

> Looking for a deep dive? See [**docs/frigate-kiosk-guide.md**](frigate-kiosk-guide.md) (Frigate 0.14–0.18+) and [**docs/home-assistant-guide.md**](home-assistant-guide.md) (Home Assistant + live telemetry sensor).

---

## 1. Frigate NVR Birdseye + Secondary RTSP Camera Monitor

Chromium renders Frigate's Birdseye WebUI (with JSMpeg MSE-freeze protection, frameless edge-to-edge CSS, and dark High-Contrast theme) on HDMI 1 while VLC renders a direct hardware-decoded RTSP stream on HDMI 2:

```bash
MODE="chrome"
URL="http://frigate.local:5000/#birdseye"
OUTPUT="HDMI-A-1"

MODE2="vlc"
URL2="rtsp://frigate.local:8554/front_door"
OUTPUT2="HDMI-A-2"
VLC_NO_AUDIO=true

CHROME_VIA_JSMPEG=auto
FRIGATE_HIDE_CHROME=true
INSTANCE_MAX_MEM_MB=1536
RESTART_SCHEDULE="04:00"
```

Need Frigate's authenticated HTTPS port (`8971`)? Add:

```bash
URL="https://frigate.local:8971/#birdseye"
IGNORE_TLS_ERRORS=true
FRIGATE_CREDENTIALS_FILE="/etc/kiosk-monitor/frigate.cred" # chmod 0600
```

Not sure of your camera stream URLs or group names? Discover both WebUI views and RTSP streams in one command:

```bash
kiosk-monitor --discover-streams http://frigate.local:5000
```

---

## 2. Home Assistant Wall Dashboard with Night Screen Power-Off

Powers the monitor off cleanly overnight via `wlopm` (preserving Wayland window placement) and wakes it in the morning without false watchdog alarms:

```bash
MODE="chrome"
URL="http://homeassistant.local:8123/lovelace/wall-panel?kiosk"
OUTPUT="HDMI-A-1"

CHROME_SCALE="1.15"
DISPLAY_OFF_AT="23:00"
DISPLAY_ON_AT="06:30"
INSTANCE_MAX_MEM_MB=1536
RESTART_SCHEDULE="04:00"
```

Full walkthrough + Home Assistant JSON status sensor: [**docs/home-assistant-guide.md**](home-assistant-guide.md).

---

## 3. Dual-HDMI CCTV / RTSP Wall (UniFi Protect, Blue Iris, Scrypted, go2rtc, Reolink/Hikvision/Dahua)

Pure hardware-decoded VLC across two HDMI outputs with RTSP-over-TCP hardening, zero clock-drift grey-screens, live `ffprobe` dead-source detection, and Wayland placement verification:

```bash
MODE="vlc"
URL="rtsp://user:pass@192.168.1.50:554/h264Preview_01_main"
OUTPUT="HDMI-A-1"

MODE2="vlc"
URL2="rtsp://user:pass@192.168.1.51:554/h264Preview_01_main"
OUTPUT2="HDMI-A-2"

VLC_LOOP=true
VLC_NO_AUDIO=true
VLC_RTSP_HARDENING=auto
HEALTH_RTSP=auto
```

Tips:
- For **UniFi Protect**, enable the RTSPS/RTSP stream in Protect → Camera → Settings → Advanced and paste the `rtsps://` or `rtsp://` URL (change `rtsps://...:7441/...` with `?enableSrtp` removed to `rtsp://...:7447/...` if your VLC build prefers plain RTSP).
- For **high-jitter Wi-Fi cameras**, raise `VLC_NETWORK_CACHING=2500`.

---

## 4. Grafana / Prometheus / Uptime Kuma NOC Status TV

4K office wallboard showing Grafana or Uptime Kuma during business hours, trusting a local self-signed TLS cert, scaling cleanly for viewing distance, and powering the TV off after hours:

```bash
MODE="chrome"
URL="https://grafana.internal/d/noc-overview?orgId=1&kiosk&refresh=30s"
OUTPUT="HDMI-A-1"

CHROME_SCALE="1.5"
IGNORE_TLS_ERRORS=true
DISPLAY_OFF_AT="19:00"
DISPLAY_ON_AT="07:30"
INSTANCE_MAX_MEM_MB=1536
RESTART_SCHEDULE="04:00"
```

For dual-screen NOC walls, add `MODE2="chrome"` and `URL2="https://status.internal/status/infra"` on `OUTPUT2="HDMI-A-2"`.

---

## 5. Portrait Digital Signage (Lobby / Menu Board / Retail Display)

Rotated 90° portrait display with forced 1080p60 output, automatic waiting page if Wi-Fi/CMS is down at boot, RAM profile staging to minimize SD-card wear, and a clean 04:00 daily recycle:

```bash
MODE="chrome"
URL="https://signage.example.com/lobby-screen"
OUTPUT="HDMI-A-1"
FORCE_RESOLUTION="1920x1080@60"
FORCE_ROTATION="90"

WAIT_FOR_URL=true
PROFILE_TMPFS=true
DISPLAY_OFF_AT="21:00"
DISPLAY_ON_AT="07:00"
RESTART_SCHEDULE="04:00"
INSTANCE_MAX_MEM_MB=1536
```

> **Note on static signage:** If your signage page does not animate or update on-screen pixels within `HEALTH_INTERVAL * STALL_RETRIES` (default 90 s), raise `STALL_RETRIES` (e.g. `STALL_RETRIES=120`) so intentionally static posters aren't restarted as frozen.
