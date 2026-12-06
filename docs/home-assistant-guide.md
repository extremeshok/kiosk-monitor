# Home Assistant Wall Dashboard Guide

Turn a Raspberry Pi 4 or 5 running stock **Raspberry Pi OS trixie 64-bit Desktop** (Wayland + `labwc`, with X11 fallback) into a self-healing **Home Assistant** wall display — with automatic freeze recovery, overnight screen blanking, memory-leak protection, and live kiosk telemetry back into Home Assistant.

---

## 1. 10-second install

Point `kiosk-monitor` at your Home Assistant dashboard URL:

```bash
curl -fsSL https://raw.githubusercontent.com/extremeshok/kiosk-monitor/main/kiosk-monitor.sh \
  | sudo bash -s -- --install \
      --mode chrome \
      --url "http://homeassistant.local:8123/lovelace/wall-panel"
```

Prefer an interactive menu? After installing, run:

```bash
sudo kiosk-monitor
```

---

## 2. Recommended `/etc/kiosk-monitor/kiosk-monitor.conf` for Home Assistant

```bash
# Display 1: Home Assistant wall dashboard
MODE="chrome"
URL="http://homeassistant.local:8123/lovelace/wall-panel"
OUTPUT=""                         # auto-pick primary HDMI (or e.g. HDMI-A-1)

# Scale UI cleanly on 4K TVs or high-DPI wall monitors (optional)
#CHROME_SCALE="1.25"

# Trust self-signed local HTTPS (if using https://homeassistant.local:8123 with a local CA)
IGNORE_TLS_ERRORS=false

# Blank the screen overnight via wlopm (Wayland) or DPMS (X11), preserving layout
DISPLAY_OFF_AT="23:00"
DISPLAY_ON_AT="06:30"

# Protect against long-running Chromium memory growth (WebRTC/camera cards)
INSTANCE_MAX_MEM_MB=1536
RESTART_SCHEDULE="04:00"

# Home Assistant dashboards are static between state changes; raise STALL_RETRIES
# or disable pixel-freeze restarts if your panel has no live clock/camera card.
# Tip: adding a seconds clock or live camera card lets freeze detection stay active.
STALL_RETRIES=6
```

Reload without dropping your desktop session:

```bash
sudo systemctl reload kiosk-monitor
```

---

## 3. Hiding the Home Assistant sidebar and top bar

Home Assistant does not ship a built-in URL parameter to hide chrome, so pick either:

- **[kiosk-mode](https://github.com/NemesisRE/kiosk-mode)** (HACS Frontend): append `?kiosk` or `?hide_header&hide_sidebar` to your dashboard URL:
  ```bash
  URL="http://homeassistant.local:8123/lovelace/wall-panel?kiosk"
  ```
- **Dedicated kiosk user**: create a non-admin Home Assistant user (e.g. `wallpanel`) with **Local access only** enabled, log in once on the Pi (the isolated profile at `~/.local/share/kiosk-monitor/chromium-1` persists the session across restarts), and set its default dashboard to your wall view.

---

## 4. Dual-display Home Assistant + Live Camera Feed

A single Raspberry Pi 5 can drive **Home Assistant on HDMI 1** and a **hardware-decoded VLC RTSP camera stream (Frigate, UniFi Protect, go2rtc, Reolink, etc.) on HDMI 2** independently:

```bash
MODE="chrome"
URL="http://homeassistant.local:8123/lovelace/wall-panel?kiosk"
OUTPUT="HDMI-A-1"

MODE2="vlc"
URL2="rtsp://frigate.local:8554/front_door"
OUTPUT2="HDMI-A-2"
VLC_NO_AUDIO=true
```

If either display freezes or drops its stream, `kiosk-monitor` restarts **only the affected display** without touching the other.

---

## 5. Monitor kiosk health inside Home Assistant (`--status --json`)

`kiosk-monitor --status --json` prints machine-readable JSON covering systemd state, display backend, per-instance health verdict (`healthy`, `stalling`, `no-window`, `source-unreachable`, `display-off`, `output-disconnected`, `backoff`, `process-down`), mapped HDMI output, and live process-tree RAM usage (`rss_mb`).

Example output:

```json
{
  "version": "6.15.0",
  "display_backend": "wayland",
  "service": { "installed": true, "active": "active", "enabled": "enabled" },
  "instances": [
    {
      "id": "1",
      "mode": "chrome",
      "output": "HDMI-A-1",
      "runtime": {
        "verdict": "healthy",
        "window": "mapped",
        "actual_output": "HDMI-A-1",
        "health_fails": 0,
        "stall_count": 0,
        "rss_mb": 412
      }
    }
  ]
}
```

### Home Assistant `command_line` sensor (via SSH key)

Add a sensor to Home Assistant's `configuration.yaml` (using an SSH key authorized for your Pi user):

```yaml
command_line:
  - sensor:
      name: "Wall Kiosk Status"
      unique_id: wall_kiosk_status
      command: >-
        ssh -i /config/.ssh/id_ed25519 -o StrictHostKeyChecking=accept-new -o ConnectTimeout=5
        pi@kiosk-pi.local "kiosk-monitor --status --json"
      scan_interval: 60
      value_template: "{{ value_json.instances[0].runtime.verdict | default('unknown') }}"
      json_attributes_path: "$.instances[0].runtime"
      json_attributes:
        - window
        - actual_output
        - health_fails
        - stall_count
        - rss_mb
```

From there you can alert if the state is not `healthy` / `display-off` for 5 minutes, or graph Chromium's `rss_mb` right inside Home Assistant.

---

## 6. Handling static dashboards & freeze detection

`kiosk-monitor` detects frozen browsers by hashing captured monitor pixels every `HEALTH_INTERVAL` seconds (`30s` default). If a Home Assistant dashboard has **no moving elements at all** (no clock showing minutes/seconds, no camera card, no live graph), consecutive frames look identical and will trigger freeze restarts.

Two easy ways to handle static dashboards:
1. Add a lightweight clock or live sensor/camera tile to the view (recommended — keeps real browser-hang detection working).
2. Or raise `STALL_RETRIES` (e.g. `STALL_RETRIES=120` = 1 hour) and rely on HTTP health checks + `INSTANCE_MAX_MEM_MB` + `RESTART_SCHEDULE`.

---

## 7. Diagnostics

Run the built-in read-only check anytime:

```bash
sudo kiosk-monitor --doctor
kiosk-monitor --status
```

See also: [**docs/recipes.md**](recipes.md) for Grafana, RTSP camera walls, and digital signage configs, or [**docs/frigate-kiosk-guide.md**](frigate-kiosk-guide.md) for Frigate NVR.
