# Digital Signage, Playlist Rotation & Remote Fleet Config Guide

Turn stock **Raspberry Pi OS trixie 64-bit Desktop** (Wayland `labwc` or X11) into a self-healing **multi-dashboard rotator** or **fleet-managed digital signage player** — without reflashing a custom OS, running Docker, or giving a remote server shell access to your Pis.

---

## Part 1: Multi-URL / Dashboard Playlist Rotation

Rotate any number of web pages, dashboards, camera views, or signage slides on a single Chromium display (`MODE="chrome"`) — independently on **Display 1** and **Display 2**.

### Configuration variables

| Variable | Purpose | Default |
| --- | --- | --- |
| `URL_LIST` | Pipe-delimited (`\|`) playlist URLs for Display 1 (e.g. `"https://a\|https://b\|https://c"`). Blank uses `URL`. | *(empty)* |
| `URL_ROTATE_INTERVAL` | Seconds between slide transitions on Display 1 (`0` = disabled) | `0` |
| `URL_LIST_2` | Pipe-delimited (`\|`) playlist URLs for Display 2 | *(empty)* |
| `URL_ROTATE_INTERVAL_2` | Seconds between slide transitions on Display 2 (`0` = disabled) | `0` |
| `STALL_RETRIES` | Identical-frame checks before restart (`0` disables pixel-freeze restarts for static posters/slides) | `3` |

*(Legacy aliases `URL_LIST2` and `URL_ROTATE_INTERVAL2` are also accepted.)*

### How zero-flicker CDP rotation works

Instead of restarting Chromium (which flashes the desktop) or wrapping pages in an `<iframe>` (which breaks `X-Frame-Options` / `CSP frame-ancestors` on Home Assistant, Grafana, UniFi Protect, Frigate `:8971`, and Google Slides), `kiosk-monitor` navigates the active Chromium tab **in-place** over localhost Chrome DevTools Protocol (CDP):

- **Loopback-only, no external exposure:** When a Chrome instance has an active playlist (more than one URL and interval > 0), Chromium launches with `--remote-debugging-port=0 --remote-debugging-address=127.0.0.1` — deliberately **omitting** `--remote-allow-origins=*` so page JavaScript cannot hijack localhost CDP. (If you explicitly set `DEVTOOLS_REMOTE_PORT`, rotation uses that port, offset per instance as `port + id - 1`.)
- **Pure Python 3 stdlib client:** The watchdog reads Chromium's random port from `<PROFILE_ROOT>/chromium-<id>/DevToolsActivePort` and sends a `Page.navigate` command over an RFC-6455 loopback WebSocket with no `Origin` header and a 5-second timeout (zero extra `pip` or `apt` packages).
- **Decoupled timing:** The main loop sleeps until the earliest due event across `HEALTH_INTERVAL`, playlist rotation, and remote config sync — so a 15-second signage carousel rotates right on schedule without accelerating `grim` pixel captures or HTTP probes.
- **Unreachable-slide skipping & hang recovery:** Before navigating, the watchdog pre-probes candidate slides (`health_check_instance`) and skips temporarily down targets rather than rotating onto an error page (holding the current view if all slides are down, or trying remaining slides at startup before showing the waiting page). Each successful rotation resets pixel-freeze counters cleanly; if CDP times out or fails, the watchdog falls back to a clean instance restart.
- **Mixed Frigate + non-Frigate playlists:** If one slide in `URL_LIST` is Frigate Birdseye and others are Grafana or Home Assistant, `kiosk-monitor` scopes the Frigate helper extension strictly to the verified Frigate origin(s).

### Static slides & `STALL_RETRIES=0`

Pixel-freeze detection expects on-screen pixels to change within `HEALTH_INTERVAL * STALL_RETRIES` seconds (default `30 * 3 = 90s`). For static signage posters, menus, or dashboards that rotate slower than 90 seconds:

- Set `STALL_RETRIES=0` to cleanly disable pixel-freeze restarts (process liveness, HTTP health probes, `INSTANCE_MAX_MEM_MB`, and CDP timeouts continue protecting the kiosk; `--status` will never falsely flag `stalling`).
- Alternatively, raise `STALL_RETRIES` so `HEALTH_INTERVAL * STALL_RETRIES` exceeds `URL_ROTATE_INTERVAL`. (`kiosk-monitor --doctor` automatically warns if `URL_ROTATE_INTERVAL > HEALTH_INTERVAL * STALL_RETRIES` while `STALL_RETRIES > 0`.)

### Example 1: Homelab multi-dashboard wall (Frigate → Home Assistant → Grafana → Uptime Kuma)

```bash
MODE="chrome"
URL="http://frigate.local:5000/#birdseye"
URL_LIST="http://frigate.local:5000/#birdseye|http://homeassistant.local:8123/lovelace/wall?kiosk|https://grafana.local/d/noc?kiosk|http://uptime.local:3001/status/homelab"
URL_ROTATE_INTERVAL=45
OUTPUT="HDMI-A-1"

CHROME_VIA_JSMPEG=auto
HEALTH_ACCEPT_AUTH_REQUIRED=true
STALL_RETRIES=0
INSTANCE_MAX_MEM_MB=1536
RESTART_SCHEDULE="04:00"
```

### Example 2: Dual-HDMI retail / lobby signage

```bash
# Display 1: Portrait menu board cycling 3 slides every 20s
MODE="chrome"
URL="https://signage.example.com/breakfast"
URL_LIST="https://signage.example.com/breakfast|https://signage.example.com/lunch|https://signage.example.com/specials"
URL_ROTATE_INTERVAL=20
OUTPUT="HDMI-A-1"
FORCE_RESOLUTION="1920x1080@60"
FORCE_ROTATION="90"

# Display 2: Landscape promo board cycling 2 slides every 60s
MODE2="chrome"
URL2="https://signage.example.com/events"
URL_LIST_2="https://signage.example.com/events|https://signage.example.com/announcements"
URL_ROTATE_INTERVAL_2=60
OUTPUT2="HDMI-A-2"

STALL_RETRIES=0
PROFILE_TMPFS=true
DISPLAY_OFF_AT="21:00"
DISPLAY_ON_AT="07:00"
INSTANCE_MAX_MEM_MB=1536
RESTART_SCHEDULE="04:00"
```

TUI shortcut: `sudo kiosk-monitor` → **Quick-Start Presets → 9. Rotating Signage Playlist**, or edit `URL_LIST` and `URL_ROTATE_INTERVAL` directly inside **Instance 1 / Instance 2**.

---

## Part 2: Safe Pull-Based Remote Config Sync

Manage a fleet of 2 to 50+ Raspberry Pi screens from a central Git repository (GitHub raw, Forgejo/Gitea, GitLab), private Gist, NAS, or Nginx server — without SSHing into every Pi or running Ansible.

### Local control-plane variables (`/etc/kiosk-monitor/kiosk-monitor.conf`)

These five keys live **only** in each Pi's root-owned local `/etc/kiosk-monitor/kiosk-monitor.conf` and can never be overridden remotely:

| Variable | Purpose | Default |
| --- | --- | --- |
| `REMOTE_CONFIG_URL` | HTTPS endpoint for the remote overlay. Supports `{hostname}`, expanded locally from sanitized `hostname -s` (`^[A-Za-z0-9._-]+$`). Blank disables remote sync. | *(empty)* |
| `REMOTE_CONFIG_INTERVAL` | Seconds between conditional polls (`0` = fetch at boot & `SIGHUP` only; non-zero values below `60` are clamped to `60`). | `300` |
| `REMOTE_CONFIG_AUTH_FILE` | Optional `0600` file containing HTTP header lines (e.g. `Authorization: Bearer ...`), passed to `curl --config -` over stdin (never visible in `ps`). | *(empty)* |
| `REMOTE_CONFIG_SHA256` | Optional pinned 64-character hex SHA-256 digest of the raw remote payload for immutable deployments. | *(empty)* |
| `REMOTE_CONFIG_ALLOW_INSECURE_HTTP` | `true` permits plain `http://` remote config URLs on trusted LANs. Default `false` enforces **HTTPS-only** (`--proto =https --proto-redir =https`) and never inherits `IGNORE_TLS_ERRORS=true`. | `false` |

### Local Pi setup example

1. Create an auth header file (optional — skip for public/LAN endpoints):

```bash
sudo sh -c 'umask 077 && printf "Authorization: Bearer %s\n" "YOUR_READONLY_TOKEN" > /etc/kiosk-monitor/remote.auth'
sudo chown root:<GUI_USER> /etc/kiosk-monitor/remote.auth
sudo chmod 0640 /etc/kiosk-monitor/remote.auth
```

*(Because `kiosk-monitor.service` runs as `<GUI_USER>`, ensure the auth file is readable by `<GUI_USER>` — e.g. `0600` owned by `<GUI_USER>`, or `0640` `root:<GUI_USER>`. `--doctor` flags world-readable or unreadable auth files.)*

2. Configure `/etc/kiosk-monitor/kiosk-monitor.conf` on each Pi:

```bash
# Local fallback config (used only if remote server is unreachable on first boot)
MODE="chrome"
URL="https://signage.example.com/fallback"
OUTPUT="HDMI-A-1"

# Fleet pull-based remote overlay ({hostname} expands from `hostname -s`, e.g. lobby-pi-01)
REMOTE_CONFIG_URL="https://config.example.com/kiosks/{hostname}.conf"
REMOTE_CONFIG_INTERVAL=300
REMOTE_CONFIG_AUTH_FILE="/etc/kiosk-monitor/remote.auth"
REMOTE_CONFIG_ALLOW_INSECURE_HTTP=false
```

3. Apply immediately or trigger an on-demand sync anytime:

```bash
sudo systemctl reload kiosk-monitor
```

TUI shortcut: `sudo kiosk-monitor` → **Quick-Start Presets → 10. Remote-Managed Fleet Kiosk**, or **Remote config sync** from the main menu.

### Supported remote payload formats

Remote payloads are capped at **64 KiB (65,536 bytes)**, must be valid UTF-8 with no NUL bytes, and are **never shell-sourced or `eval`'d**. A strict Python 3 stdlib parser accepts either of two flat formats:

**Format A — Strict `KEY=VALUE` literal subset** (comments `#`, single- or double-quoted strings, or unquoted literal tokens without `; | & > <`; rejects `$(`, `${`, backticks, multiline values, and control characters):

```ini
# lobby-pi-01.conf
MODE="chrome"
URL="https://signage.example.com/welcome"
URL_LIST="https://signage.example.com/welcome|https://signage.example.com/menu|https://signage.example.com/events"
URL_ROTATE_INTERVAL=30
STALL_RETRIES=0
DISPLAY_OFF_AT="21:00"
DISPLAY_ON_AT="07:00"
INSTANCE_MAX_MEM_MB=1536
RESTART_SCHEDULE="04:00"
```

**Format B — Flat JSON object** (strings, numbers, booleans, or `null` only; nested objects and arrays are rejected):

```json
{
  "MODE": "chrome",
  "URL": "https://signage.example.com/welcome",
  "URL_LIST": "https://signage.example.com/welcome|https://signage.example.com/menu|https://signage.example.com/events",
  "URL_ROTATE_INTERVAL": 30,
  "STALL_RETRIES": 0,
  "DISPLAY_OFF_AT": "21:00",
  "DISPLAY_ON_AT": "07:00",
  "INSTANCE_MAX_MEM_MB": 1536,
  "RESTART_SCHEDULE": "04:00"
}
```

### Offline resilience, ETag no-op & flicker-free reloads

- **Conditional polling:** Every poll sends `If-None-Match` (`ETag`) and `If-Modified-Since` (`Last-Modified`). An HTTP `304 Not Modified` response is a zero-flicker no-op.
- **Canonical change detection:** Even when a server returns HTTP `200`, `kiosk-monitor` hashes the sorted effective allowlisted key/value pairs and **only reloads displays when the effective configuration actually changed**.
- **Pre-validated atomic rollout:** Every fetched payload is parsed, type/range-checked, merged with local config, and passed through `validate_runtime_config` in a subshell **before** committing cache or touching running displays. A syntax error or bad value on the server keeps the current screen running uninterrupted.
- **Offline cold-boot cache:** Validated snapshots are written atomically (`0600`) to `${PROFILE_PERSIST_ROOT}` (default `/home/<GUI_USER>/.local/share/kiosk-monitor/`) as `remote-config.cache`, `remote-config.etag`, and `remote-config.meta`. Local `/etc/kiosk-monitor/kiosk-monitor.conf` is never modified by the unprivileged runtime daemon. If the network is down on reboot, the Pi boots straight from `remote-config.cache` (`status=cached-fallback`, `source=cache`).

---

## Security Model: Allowlist vs. Local-Only Denylist

Because `/etc/kiosk-monitor/kiosk-monitor.conf` is root-owned and sourced during administrative commands (`--update`, `--configure`, `--reconfig`), remote config sync enforces strict privilege separation: the runtime daemon never writes `/etc/kiosk-monitor/kiosk-monitor.conf`, never executes remote content as shell, and applies **only** the 41 allowlisted display/playlist/timing keys below.

### Allowlisted remote keys (41 keys)

| Category | Allowed keys |
| --- | --- |
| **Display 1** | `MODE`, `URL`, `OUTPUT`, `FORCE_RESOLUTION`, `FORCE_ROTATION` |
| **Display 2** | `MODE2`, `URL2`, `OUTPUT2`, `FORCE_RESOLUTION_2`, `FORCE_ROTATION_2` |
| **Playlists** | `URL_LIST`, `URL_LIST_2`, `URL_ROTATE_INTERVAL`, `URL_ROTATE_INTERVAL_2` |
| **Chromium & Frigate UI** | `CHROME_SCALE`, `CHROME_VIA_JSMPEG`, `FRIGATE_BIRDSEYE_AUTO_FILL`, `FRIGATE_HIDE_CHROME`, `FRIGATE_BIRDSEYE_WIDTH`, `FRIGATE_BIRDSEYE_HEIGHT`, `FRIGATE_BIRDSEYE_MARGIN`, `FRIGATE_DARK_MODE`, `FRIGATE_THEME` |
| **VLC playback** | `VLC_LOOP`, `VLC_NO_AUDIO`, `VLC_NETWORK_CACHING`, `VLC_RTSP_HARDENING`, `VLC_CLOCK_JITTER`, `VLC_CLOCK_SYNCHRO` |
| **Watchdog, memory & schedules** | `HEALTH_INTERVAL`, `HEALTH_ACCEPT_AUTH_REQUIRED`, `STALL_RETRIES`, `VLC_STALL_RETRIES`, `CORRUPT_DETECT`, `CORRUPT_RETRIES`, `HEALTH_RETRIES`, `SCREEN_DELAY`, `INSTANCE_MAX_MEM_MB`, `RESTART_SCHEDULE`, `DISPLAY_OFF_AT`, `DISPLAY_ON_AT` |

### Hard-denied local-only keys (rejected & logged if present remotely)

Any key outside the 41-key allowlist is dropped and logged (`remote-config: rejected disallowed key '...'`). In particular, a remote endpoint can **never** modify:

- **Command / binary / argument execution:** `SESSION_READY_CMD`, `CHROMIUM_BIN`, `VLC_BIN`, `CHROME_EXTRA_ARGS`, `VLC_EXTRA_ARGS`
- **Update & system paths / user boundaries:** `BASE_URL`, `INSTALL_DIR`, `SERVICE_PATH`, `SERVICE_MEMORY_MAX`, `GUI_USER`, `LOG`, `LOCK_FILE`, `STATE_FILE`, `PROFILE_ROOT`, `PROFILE_TMPFS`, `PROFILE_TMPFS_PATH`, `PROFILE_SYNC_BACK`, `PROFILE_TMPFS_PURGE`, `PROFILE_ARCHIVE`, `PROFILE_SYNC_INTERVAL`
- **TLS verification & DevTools exposure:** `IGNORE_TLS_ERRORS`, `DEVTOOLS_AUTO_OPEN`, `DEVTOOLS_REMOTE_PORT`
- **Credentials & extension code paths:** `FRIGATE_USER`, `FRIGATE_PASSWORD`, `FRIGATE_CREDENTIALS_FILE`, `FRIGATE_BIRDSEYE_MATCH_PATTERN`, `FRIGATE_BIRDSEYE_EXTENSION_DIR`, `FRIGATE_THEME_STORAGE_KEY`
- **Remote control plane itself:** `REMOTE_CONFIG_URL`, `REMOTE_CONFIG_INTERVAL`, `REMOTE_CONFIG_AUTH_FILE`, `REMOTE_CONFIG_SHA256`, `REMOTE_CONFIG_ALLOW_INSECURE_HTTP`

### URL scheme & value validation

- **`MODE=chrome` URLs** (`URL`, `URL2`, `URL_LIST`, `URL_LIST_2`): strictly `http://` or `https://` — blocks `file://`, `javascript:`, `chrome://`, `data:`, whitespace, control characters, and leading `-` flags.
- **`MODE=vlc` URLs**: strictly `rtsp://`, `rtsps://`, `rtmp://`, `rtmps://`, `http://`, `https://`, or `udp://` with the same character hygiene.
- **Strict typing:** All booleans, tristates, `HH:MM` schedules, `OUTPUT` identifiers, `FORCE_RESOLUTION` / `FORCE_ROTATION` values, `CHROME_SCALE` (`0 < x <= 10`), and integer intervals/limits are range-checked before acceptance.

---

## Fleet telemetry & diagnostics

Inspect active playlist slide and remote-sync state anytime:

```bash
kiosk-monitor --status
kiosk-monitor --status --json
sudo kiosk-monitor --doctor
```

Example excerpt from `kiosk-monitor --status --json`:

```json
{
  "remote_config": {
    "enabled": true,
    "url": "https://config.example.com/kiosks/{hostname}.conf",
    "interval": 300,
    "allow_insecure_http": false,
    "status": "not-modified",
    "source": "remote",
    "last_sync": 1796550000
  },
  "instances": [
    {
      "id": 1,
      "mode": "chrome",
      "url_rotate_interval": 30,
      "runtime": {
        "verdict": "healthy",
        "active_url": "https://signage.example.com/menu",
        "playlist_index": 2,
        "playlist_total": 3,
        "rss_mb": 388
      }
    }
  ]
}
```

See also: [**Ready-to-Use Recipes**](recipes.md), [**Home Assistant Wall Dashboard Guide**](home-assistant-guide.md), [**UniFi Protect Viewport Guide**](unifi-protect-guide.md), and [**Multi-NVR & Streaming Guide**](nvr-guide.md).
