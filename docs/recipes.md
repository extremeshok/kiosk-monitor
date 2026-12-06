# Kiosk Recipes & Ready-to-Use Configs

Copy-paste configurations for common Raspberry Pi OS trixie (Wayland/labwc & X11) kiosk setups. Place your chosen snippet in `/etc/kiosk-monitor/kiosk-monitor.conf` and apply with:

```bash
sudo systemctl restart kiosk-monitor
# or validate + live-reload without restarting systemd:
sudo systemctl reload kiosk-monitor
```

> Looking for a deep dive? See:
> - [**Frigate NVR Kiosk Guide**](frigate-kiosk-guide.md) (Frigate 0.14–0.18+)
> - [**Home Assistant Wall Dashboard Guide**](home-assistant-guide.md) (Lovelace + live telemetry sensor)
> - [**UniFi Protect Viewport Guide**](unifi-protect-guide.md) (VLC RTSP + Chromium Live View + Integration API discovery)
> - [**Multi-NVR & Streaming Guide**](nvr-guide.md) (go2rtc grids, MediaMTX, Blue Iris UI3, Viseron, Scrypted, Agent DVR, ZoneMinder, Moonfire)
> - [**Digital Signage, Playlists & Remote Fleet Config Guide**](remote-config-signage.md) (CDP rotation + safe HTTPS fleet sync)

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
- For **UniFi Protect**, discover VLC-ready streams automatically with `kiosk-monitor --discover-streams https://<console> --api-key-file /etc/kiosk-monitor/protect.key --insecure`, or convert pasted `rtsps://...:7441/<token>?enableSrtp` URLs to `rtsp://...:7447/<token>`. See [**docs/unifi-protect-guide.md**](unifi-protect-guide.md).
- For **go2rtc**, **MediaMTX**, **Blue Iris UI3**, **Viseron**, **Scrypted**, and other NVRs, see [**docs/nvr-guide.md**](nvr-guide.md).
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

> **Note on static signage:** If your signage page does not animate or update on-screen pixels within `HEALTH_INTERVAL * STALL_RETRIES` (default 90 s), set `STALL_RETRIES=0` to disable pixel-freeze restarts cleanly (or raise `STALL_RETRIES` to a higher value).

---

## 6. Rotating Multi-Dashboard or Signage Playlist (Zero-Flicker CDP)

Cycle multiple dashboards or signage slides in-place inside a single Chromium instance without browser restarts or `<iframe>` CSP breakage, skipping temporarily unreachable slides automatically:

```bash
MODE="chrome"
URL="http://frigate.local:5000/#birdseye"
URL_LIST="http://frigate.local:5000/#birdseye|http://homeassistant.local:8123/lovelace/wall?kiosk|https://grafana.local/d/noc?kiosk"
URL_ROTATE_INTERVAL=45
OUTPUT="HDMI-A-1"

STALL_RETRIES=0
HEALTH_ACCEPT_AUTH_REQUIRED=true
INSTANCE_MAX_MEM_MB=1536
RESTART_SCHEDULE="04:00"
```

---

## 7. Fleet-Managed Signage with Safe Remote Config Sync

Pull display, playlist, and schedule updates from a central HTTPS server or Git repo (with per-Pi `{hostname}` expansion, ETag `304` no-op, offline cache fallback, and a strict 39-key allowlist that blocks remote command execution):

```bash
MODE="chrome"
URL="https://signage.example.com/fallback"
OUTPUT="HDMI-A-1"

REMOTE_CONFIG_URL="https://config.example.com/kiosks/{hostname}.conf"
REMOTE_CONFIG_INTERVAL=300
REMOTE_CONFIG_AUTH_FILE="/etc/kiosk-monitor/remote.auth"   # chmod 0600
REMOTE_CONFIG_ALLOW_INSECURE_HTTP=false
```

Full setup, JSON/KEY=VALUE payload examples, and allowlist/denylist reference: [**docs/remote-config-signage.md**](remote-config-signage.md).
