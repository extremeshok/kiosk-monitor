# Home Assistant Wall Dashboard Guide

Turn a Raspberry Pi 4 or 5 running stock **Raspberry Pi OS trixie 64-bit Desktop** (Wayland + `labwc`, with X11 fallback) into a self-healing **Home Assistant** wall display — with native **Home Assistant MQTT Auto-Discovery** (live status/RAM sensors, motion-triggered screen power via `wlopm`, restart/playlist controls, and doorbell live-camera popups with auto-return), automatic freeze recovery, overnight screen blanking, and memory-leak protection.

> **Fast start:** Generate a ready-to-copy install command, `kiosk-monitor.conf`, or zero-SSH Raspberry Pi Imager `cloud-init` file with the interactive [**Config & Install Builder**](https://extremeshok.github.io/kiosk-monitor/) (choose the **Home Assistant + MQTT** preset).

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
# (or set STALL_RETRIES=0 to disable pixel-freeze restarts) if your panel has no
# live clock/camera card. Tip: adding a seconds clock or live camera card lets
# freeze detection stay active.
STALL_RETRIES=6
```

*(Add the `MQTT_*` lines from [Section 5 — Option A](#option-a-home-assistant-mqtt-auto-discovery-recommended--zero-yaml) below to enable native Home Assistant Auto-Discovery and remote control.)*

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

## 5. Integrate & control from Home Assistant

### Option A: Home Assistant MQTT Auto-Discovery (Recommended — Zero YAML)

`kiosk-monitor` includes a built-in pure Python 3 stdlib **MQTT 3.1.1 bridge** (zero extra `pip` or `apt` packages; disabled with zero background processes when `MQTT_HOST` is blank). Once pointed at your Home Assistant MQTT broker (such as the Mosquitto broker add-on), your Pi registers automatically as a native Home Assistant device (**`kiosk-monitor (<hostname>)`**) under **Settings → Devices & Services → MQTT** — no `configuration.yaml` sensors required.

#### 1. Create a `0600` MQTT credentials file on the Pi

Keep broker passwords out of `kiosk-monitor.conf` by placing them in a dedicated `0600` file owned by your desktop user (`GUI_USER`, e.g. `pi`, which runs `kiosk-monitor.service`):

```bash
sudo install -d -m 0755 /etc/kiosk-monitor
sudo tee /etc/kiosk-monitor/mqtt.pass >/dev/null <<'EOF'
CHANGE_ME_MQTT_PASSWORD
EOF
sudo chown pi:pi /etc/kiosk-monitor/mqtt.pass
sudo chmod 0600 /etc/kiosk-monitor/mqtt.pass
```

*(Replace `pi:pi` with your `GUI_USER`. `MQTT_PASSWORD_FILE` accepts either a single-line raw password or `MQTT_USER=...` / `MQTT_PASSWORD=...` key-value lines.)*

#### 2. Enable MQTT in `/etc/kiosk-monitor/kiosk-monitor.conf`

Add the `MQTT_*` block (or configure it interactively via `sudo kiosk-monitor` → **Home Assistant / MQTT**):

```bash
MQTT_HOST="homeassistant.local"
MQTT_PORT="1883"                                     # auto-switches to 8883 if MQTT_TLS=true
MQTT_USER="kiosk"
MQTT_PASSWORD_FILE="/etc/kiosk-monitor/mqtt.pass"    # mode 0600, owned by GUI_USER
MQTT_NAVIGATE_ALLOWED_HOSTS="homeassistant.local,frigate.local"
```

Reload `kiosk-monitor` to connect and publish Home Assistant discovery configs immediately:

```bash
sudo systemctl reload kiosk-monitor
```

> **Security defaults:** All 13 `MQTT_*` settings are local-only (hard-denied in `REMOTE_CONFIG_URL` overlays). `MQTT_NAVIGATE_ALLOWED_HOSTS` restricts remote `cmd/navigate` URLs to exact hostnames/IPs you trust (and non-`http(s)://` schemes such as `file://`, `javascript:`, `chrome://`, and `data:` are always rejected). Set `MQTT_ALLOW_COMMANDS=false` for read-only sensors, or `MQTT_ALLOW_NAVIGATE=false` to keep display power/restart/next-slide controls while disabling remote URL navigation.

#### 3. Auto-discovered Home Assistant Device & MQTT topics

Under device **`kiosk-monitor (<node_id>)`** (where `<node_id>` defaults to your Pi's sanitized short hostname, or `MQTT_NODE_ID`), Home Assistant automatically discovers:

| Entity | HA Platform | Description / MQTT Topic |
| --- | --- | --- |
| **Display 1 Status** *(+ Display 2 if dual-HDMI)* | `sensor` | Live watchdog verdict (`healthy`, `stalling`, `no-window`, `source-unreachable`, `display-off`, `output-disconnected`, `backoff`, `process-down`) with JSON attributes (`active_url`, `mode`, `target_output`, `actual_output`, `window`, `health_fails`, `stall_count`, `rss_mb`, `playlist_index`, `playlist_total`) from `kiosk-monitor/<node_id>/state/1`. |
| **Display 1 Memory** *(+ Display 2 if dual-HDMI)* | `sensor` | Live process-tree RAM usage in `MiB` (`device_class: data_size`, `state_class: measurement`) from `kiosk-monitor/<node_id>/state/1`. |
| **Display Power** | `switch` | Turns HDMI output(s) on or off immediately (`SIGUSR1` wakeup) via `wlopm` (Wayland, layout-safe) or `xset dpms` (X11) without triggering false freeze or disconnect alarms (`kiosk-monitor/<node_id>/cmd/display` `ON`/`OFF`). Respects `DISPLAY_OFF_AT`/`DISPLAY_ON_AT` schedule transitions. |
| **Restart Display 1** *(+ Display 2 if dual-HDMI)* | `button` | Cleanly restarts only that display instance (`kiosk-monitor/<node_id>/cmd/restart`, payload `1`, `2`, or `all`). |
| **Next Slide 1** *(+ Next Slide 2 when `URL_LIST` is set)* | `button` | Advances an active Chromium playlist to the next slide over loopback CDP (`kiosk-monitor/<node_id>/cmd/next`, payload `1`, `2`, or `all`). |

Availability is tracked automatically via MQTT Last Will & Testament (`kiosk-monitor/<node_id>/availability` → `online` / `offline`).

#### Remote live-camera & URL popup topic (`cmd/navigate`)

For Chromium instances (when `MQTT_ALLOW_COMMANDS=true` and `MQTT_ALLOW_NAVIGATE=true`), publish to:

- **Topic:** `kiosk-monitor/<hostname>/cmd/navigate`
- **Payload (timed popup JSON):** `{"instance": 1, "url": "http://frigate.local:5000/#front_door", "duration": 45}`
- **Payload (permanent URL string):** `http://homeassistant.local:8123/lovelace/energy`

`kiosk-monitor` navigates Chromium in-place over loopback-only Chrome DevTools Protocol (`127.0.0.1`, zero browser restart). When `duration` (`1`–`86400` seconds) expires, it automatically navigates back to the dashboard URL that was active before the popup — even across back-to-back overlapping triggers.

#### Ready-to-paste Home Assistant Automations

##### Automation 1: Motion-triggered display wake / idle screen off (`wlopm`)

Wakes the wall panel instantly when someone walks into the hallway and blanks the monitor via `wlopm` after 10 minutes with no motion. *(Replace `kiosk_pi` with your Pi's hostname / `MQTT_NODE_ID`, or select the auto-discovered **Display Power** switch in the HA Automation UI.)*

```yaml
alias: "Wall Kiosk — Motion Display Power"
description: "Wake kiosk display on hallway motion and power it off after 10 minutes idle"
mode: restart
triggers:
  - trigger: state
    entity_id: binary_sensor.hallway_motion
    to: "on"
    id: motion_detected
  - trigger: state
    entity_id: binary_sensor.hallway_motion
    to: "off"
    for:
      minutes: 10
    id: motion_idle
actions:
  - choose:
      - conditions:
          - condition: trigger
            id: motion_detected
        sequence:
          - action: switch.turn_on
            target:
              entity_id: switch.kiosk_monitor_kiosk_pi_display_power
      - conditions:
          - condition: trigger
            id: motion_idle
        sequence:
          - action: switch.turn_off
            target:
              entity_id: switch.kiosk_monitor_kiosk_pi_display_power
```

##### Automation 2: Doorbell / person-detection live camera popup (with 45 s auto-return)

Wakes the wall panel (if blanked), jumps straight to your front-door Frigate live view over loopback CDP, and automatically returns to your Home Assistant dashboard after 45 seconds. *(Replace `<hostname>` in the MQTT topic and `kiosk_pi` in the switch entity with your Pi's hostname or `MQTT_NODE_ID`, and make sure `frigate.local` is listed in `MQTT_NAVIGATE_ALLOWED_HOSTS` if you enable the allowlist.)*

```yaml
alias: "Wall Kiosk — Front Door Camera Popup"
description: "Show live Frigate front door camera on doorbell press or person detection, then return to Home Assistant after 45s"
mode: restart
triggers:
  - trigger: state
    entity_id: binary_sensor.front_door_doorbell
    to: "on"
  - trigger: state
    entity_id: binary_sensor.front_door_person_occupancy
    to: "on"
actions:
  - action: switch.turn_on
    target:
      entity_id: switch.kiosk_monitor_kiosk_pi_display_power
  - action: mqtt.publish
    data:
      topic: "kiosk-monitor/<hostname>/cmd/navigate"
      payload: '{"instance": 1, "url": "http://frigate.local:5000/#front_door", "duration": 45}'
```

---

### Option B: SSH `command_line` Sensor (`--status --json`)

Don't run an MQTT broker? `kiosk-monitor --status --json` prints machine-readable JSON covering systemd state, display backend, MQTT bridge status, per-instance health verdict (`healthy`, `stalling`, `no-window`, `source-unreachable`, `display-off`, `output-disconnected`, `backoff`, `process-down`), mapped HDMI output, and live process-tree RAM usage (`rss_mb`).

Example output:

```json
{
  "version": "6.17.0",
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

#### Home Assistant `command_line` sensor (via SSH key)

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
2. Or set `STALL_RETRIES=0` (disables pixel-freeze restarts cleanly) or raise `STALL_RETRIES` (e.g. `STALL_RETRIES=120` = 1 hour) and rely on HTTP health checks + `INSTANCE_MAX_MEM_MB` + `RESTART_SCHEDULE`.

---

## 7. Diagnostics

Run the built-in read-only check anytime — it also verifies MQTT broker TCP/TLS reachability, `MQTT_PASSWORD_FILE` permissions, and Wayland `wlopm` availability:

```bash
sudo kiosk-monitor --doctor
kiosk-monitor --status
```

See also: [**docs/cloud-init.md**](cloud-init.md) for zero-SSH Raspberry Pi Imager provisioning, [**docs/recipes.md**](recipes.md) for Grafana, RTSP camera walls, and digital signage configs, or [**docs/frigate-kiosk-guide.md**](frigate-kiosk-guide.md) for Frigate NVR.
