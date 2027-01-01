<div align="center">

![kiosk-monitor — Self-Healing Dual-HDMI Kiosk Watchdog for Raspberry Pi](docs/media/social-preview.png)

[![Latest Release](https://img.shields.io/github/v/release/extremeshok/kiosk-monitor?style=flat-square&color=10b981)](https://github.com/extremeshok/kiosk-monitor/releases/latest)
[![ShellCheck](https://img.shields.io/github/actions/workflow/status/extremeshok/kiosk-monitor/shellcheck.yml?branch=main&label=shellcheck&style=flat-square)](https://github.com/extremeshok/kiosk-monitor/actions/workflows/shellcheck.yml)
[![Tests](https://img.shields.io/github/actions/workflow/status/extremeshok/kiosk-monitor/integration.yml?branch=main&label=tests&style=flat-square)](https://github.com/extremeshok/kiosk-monitor/actions/workflows/integration.yml)
[![License](https://img.shields.io/github/license/extremeshok/kiosk-monitor?style=flat-square)](LICENSE)
[![Platform](https://img.shields.io/badge/Raspberry%20Pi%20OS-trixie%20%28Wayland%20%2B%20X11%29-c51a4a?style=flat-square&logo=raspberrypi&logoColor=white)](#requirements)

**Turn any Raspberry Pi into a zero-maintenance, self-healing 24/7 kiosk across one or two HDMI displays.**<br>
Built for **Frigate NVR**, **UniFi Protect**, **go2rtc / MediaMTX / Blue Iris / Viseron / Scrypted**, **Home Assistant**, **Grafana / Uptime Kuma**, and **fleet digital signage** — on stock Raspberry Pi OS (Wayland `labwc` first, X11 fallback retained).

[Config & Install Builder](https://extremeshok.github.io/kiosk-monitor/) · [Quick Install](#quick-install) · [Recipes & Guides](#guides--recipes) · [Why kiosk-monitor?](#why-kiosk-monitor) · [Interactive TUI](#interactive-configuration) · [Configuration](#configuration--etckiosk-monitorkiosk-monitorconf) · [Discussions](https://github.com/extremeshok/kiosk-monitor/discussions)

</div>

---

A three-line `chromium --kiosk` autostart script works until the first network hiccup, MSE stream freeze, Chromium OOM leak, or Wayland dual-HDMI reboot — leaving your wall monitor stuck on a frozen frame or bare desktop.

`kiosk-monitor` is a single self-contained Bash watchdog with an interactive TUI that launches **Chromium** and/or **hardware-decoded VLC**, continuously verifies real pixels, stream liveness, window placement, and RAM usage per output, and restarts **only the affected display** automatically.

## Guides & Recipes

- [**Frigate NVR Kiosk Guide**](docs/frigate-kiosk-guide.md) — Frigate 0.14–0.18+ routes (`/#birdseye`, `/?group=...`), MSE-freeze JSMpeg bypass, authenticated HTTPS (`:8971`), frameless walls, and `--discover-streams`.
- [**UniFi Protect Viewport Guide**](docs/unifi-protect-guide.md) — Raspberry Pi 4/5 Viewport alternative with Integration API discovery (`--api-key-file`), hardware-decoded VLC RTSP (`:7447`), Chromium Live View, and dual-HDMI layouts.
- [**Multi-NVR & Streaming Guide**](docs/nvr-guide.md) — setup and `--discover-streams` for **go2rtc** (`stream.html` multi-camera grids), **MediaMTX**, **Blue Iris UI3**, **Viseron**, **Scrypted NVR**, Agent DVR, ZoneMinder, and Moonfire NVR.
- [**Home Assistant Wall Dashboard Guide**](docs/home-assistant-guide.md) — zero-YAML **Home Assistant MQTT Auto-Discovery** (native status/RAM sensors, motion-triggered `wlopm` display switch, restart/next-slide buttons, doorbell camera popups with auto-return), full-screen Lovelace panels, and SSH `--status --json` fallback.
- [**Digital Signage, Playlists & Remote Fleet Config Guide**](docs/remote-config-signage.md) — zero-flicker CDP playlist rotation (`URL_LIST`), static-poster `STALL_RETRIES=0`, and safe pull-based HTTPS fleet sync (`REMOTE_CONFIG_URL` with strict 41-key allowlist).
- [**Zero-SSH Raspberry Pi Imager & `cloud-init` Guide**](docs/cloud-init.md) — flash pre-configured Raspberry Pi OS trixie SD cards for Frigate, Home Assistant, dual-HDMI RTSP, or `{hostname}` fleets without ever opening SSH.
- [**Ready-to-Use Recipes**](docs/recipes.md) — copy-paste configs for Frigate, Home Assistant, UniFi Protect / multi-NVR RTSP walls, Grafana / NOC TVs, rotating playlists, and fleet signage.

## Why kiosk-monitor?

| Capability | `kiosk-monitor` | DIY `chromium --kiosk` autostart | Custom OS image (e.g. FullPageOS) | Electron touch kiosks |
| --- | :---: | :---: | :---: | :---: |
| Installs on stock Raspberry Pi OS (no reflashing) | Yes (1 command / `.deb` / `cloud-init`) | Yes | No (replaces OS) | Yes |
| Wayland (`labwc`) + X11 support | **Both** | Manual | X11 / legacy-heavy | Varies |
| Independent **dual-HDMI** supervision | **Yes** (placement-verified) | Broken on Wayland | Single display | Single display |
| **Chromium + native HW VLC RTSP** on one Pi | **Yes** | Manual | Browser only | Browser only |
| **Pixel-based freeze detection** per monitor | **Yes** (`grim` / `import`; `0` opt-out) | No (PID stays alive) | No | No |
| Dead RTSP & bare-desktop (`no-window`) recovery | **Yes** (`ffprobe` + toplevel probe) | No | No | No |
| **Home Assistant MQTT Auto-Discovery & Remote Control** | **Built-in** (sensors, `wlopm` power switch, doorbell popups) | No | No | Partial / add-on |
| Zero-flicker **playlist rotation** (loopback CDP) | **Yes** (`URL_LIST`) | No | No | Partial |
| Safe pull-based **remote fleet config** (allowlisted) | **Yes** (`{hostname}` + ETag) | No | No | Varies |
| Chromium **memory-leak RSS guard** + daily recycle | **Yes** | No (OOM hangs SSH) | No | No |
| Scheduled screen power (`wlopm` / DPMS, layout-safe) | **Yes** | Manual | Manual | Partial |
| Multi-NVR `--discover-streams` & Frigate 0.14–0.18+ helper | **Built-in** | No | No | No |
| Remote CLI (`--display`, `--next`, `--navigate`, `--screenshot`) & **Alert Webhooks** | **Built-in** (`ntfy` / Discord / Slack / JSON) | No | No | No |
| Interactive TUI (10 presets) + `--doctor` + `--status --json` | **Yes** | No | Web config | Config / MQTT |

## How it works

```mermaid
flowchart LR
  WD["kiosk-monitor watchdog (systemd)"] --> D1["HDMI-A-1: Chromium or VLC"]
  WD --> D2["HDMI-A-2: Chromium or VLC"]
  D1 --> C1["Per-output checks: pixel freeze, HTTP/RTSP probe, window placement, RSS MiB"]
  D2 --> C2["Per-output checks: pixel freeze, HTTP/RTSP probe, window placement, RSS MiB"]
  C1 -->|frozen / dead / OOM| R1["Restart display 1 only"]
  C2 -->|frozen / dead / OOM| R2["Restart display 2 only"]
  WD --> ST["--status --json · HA MQTT · Alerts · --doctor · journald"]
```

---

## Quick install

> **Prefer a visual builder?** Use the interactive [**Config & Install Builder**](https://extremeshok.github.io/kiosk-monitor/) to pick from 10 presets (Frigate, Home Assistant + MQTT, UniFi Protect, go2rtc, MediaMTX, Blue Iris, Grafana, Playlists, Dual-HDMI, Fleet) and copy ready-to-run `curl` commands, `.deb` commands, `kiosk-monitor.conf`, or Raspberry Pi Imager `cloud-init` `user-data`.

### Frigate NVR Birdseye
```bash
curl -fsSL https://raw.githubusercontent.com/extremeshok/kiosk-monitor/main/kiosk-monitor.sh \
  | sudo bash -s -- --install --mode chrome --url "http://frigate.local:5000/#birdseye"
```

### Home Assistant / Grafana / any web dashboard
```bash
curl -fsSL https://raw.githubusercontent.com/extremeshok/kiosk-monitor/main/kiosk-monitor.sh \
  | sudo bash -s -- --install --mode chrome --url "http://homeassistant.local:8123/lovelace/wall-panel"
```

### Dual-display (Dashboard on HDMI 1 + RTSP camera on HDMI 2)
```bash
curl -fsSL https://raw.githubusercontent.com/extremeshok/kiosk-monitor/main/kiosk-monitor.sh \
  | sudo bash -s -- --install \
      --mode chrome --url "http://frigate.local:5000/#birdseye" --output HDMI-A-1 \
      --mode2 vlc   --url2 "rtsp://frigate.local:8554/cam1"     --output2 HDMI-A-2
```

### Debian / Raspberry Pi OS `.deb` package
Prefer a `.deb` package (includes `/usr/local/bin/kiosk-monitor`, bash completion, sample config, and `man kiosk-monitor`)? Download the latest release from [GitHub Releases](https://github.com/extremeshok/kiosk-monitor/releases/latest) (version-pinned `kiosk-monitor-vX.Y.Z-all.deb` files and `SHA256SUMS` are also attached to every release) and install via `apt`:

```bash
curl -fsSLO https://github.com/extremeshok/kiosk-monitor/releases/latest/download/kiosk-monitor-all.deb
sudo apt install ./kiosk-monitor-all.deb
sudo kiosk-monitor --install --mode chrome --url "http://frigate.local:5000/#birdseye"
```

### Zero-SSH Raspberry Pi Imager provisioning (`cloud-init`)
Flashing new Raspberry Pi OS trixie SD cards? Skip SSH altogether — drop a `#cloud-config` `user-data` file onto `bootfs` using [**docs/cloud-init.md**](docs/cloud-init.md) (or generate one in the [**Config & Install Builder**](https://extremeshok.github.io/kiosk-monitor/)) and your Pi boots straight into a configured kiosk.

The installer:
1. Auto-detects the desktop user (or pass `--gui-user USER`).
2. Installs the script to `/usr/local/bin/kiosk-monitor` (and installs bash completion).
3. Creates `/etc/kiosk-monitor/kiosk-monitor.conf` (and `.sample`).
4. Writes `/etc/systemd/system/kiosk-monitor.service` with `ExecStart=/usr/local/bin/kiosk-monitor --run` and the detected `User=`, `XDG_RUNTIME_DIR=`, `WAYLAND_DISPLAY=` (plus `MemoryMax=` / `OOMPolicy=continue` when `SERVICE_MEMORY_MAX` is set).
5. Enables and starts the service (pass `--no-start` to configure first; on an interactive TTY without `--url`/`--url2`, offers to launch the TUI with Quick-Start Presets — pass `--no-interactive` for unattended installs).

### Day-to-day commands
Running `kiosk-monitor` from an interactive terminal with no arguments opens the configuration TUI (pre-loaded with `/etc/kiosk-monitor/kiosk-monitor.conf`). Non-interactive callers (systemd, cron, scripts) must pass an explicit subcommand such as `--run`.

```bash
sudo kiosk-monitor                             # interactive TUI (preloads current config)
sudo kiosk-monitor --run [--debug]             # watchdog (what systemd ExecStart uses)
sudo kiosk-monitor --logs                      # tail `journalctl -u kiosk-monitor -f` (--follow/--no-follow/--lines N|all/--all)
sudo kiosk-monitor --configure                 # same TUI, explicit
sudo kiosk-monitor --update --check            # show installed vs. latest GitHub version (no changes)
sudo kiosk-monitor --update                    # fetch latest from GitHub, install, restart if running
sudo kiosk-monitor --update --local            # install from the current working-tree file (dev mode)
sudo kiosk-monitor --update --force            # reinstall even when the remote matches
sudo kiosk-monitor --remove [--purge]          # remove binaries; --purge also drops /etc/kiosk-monitor
sudo kiosk-monitor --reconfig                  # re-write kiosk-monitor.conf with every supported option (alias: --reconfigure)
kiosk-monitor --status [--json]                # show instance config, live runtime health + RSS, and service status
kiosk-monitor --doctor                         # read-only environment, Frigate, labwc rc.xml, and stream diagnostics
kiosk-monitor --display on|off                 # toggle display power via watchdog (or wlopm/DPMS directly if stopped)
kiosk-monitor --next [1|2|all]                 # advance active Chrome playlist slide immediately (default: 1)
kiosk-monitor --navigate [1|2] URL [--duration SEC]
                                               # navigate active Chrome display via loopback CDP (optional timed auto-return)
kiosk-monitor --screenshot [1|2] [-o PATH]     # capture live PNG of display output (default: /tmp/kiosk-monitor-screen-<id>.png)
kiosk-monitor --discover-streams URL [--rtsp-port PORT] [--user USER] [--password PASS] \
                                     [--api-key KEY | --api-key-file PATH] [--insecure]
                                               # probe Frigate, go2rtc, MediaMTX, Viseron, or UniFi Protect
                                               # and print WebUI views + RTSP stream URLs
kiosk-monitor --version
```

`--display`, `--next`, `--navigate`, and `--screenshot` work cleanly from SSH, `cron`, Home Assistant `shell_command`, or a Stream Deck **without needing MQTT**. Live control commands queue into an isolated `0600` `kiosk-monitor-cli.cmd` file and wake the watchdog immediately via `SIGUSR1` (so they work even when `MQTT_HOST=""` or `MQTT_ALLOW_COMMANDS=false`), `--display` falls back directly to `wlopm` / `xset dpms` when the watchdog is stopped, and `--screenshot` writes atomically (`0600`, refusing symlink targets).

Global options accepted before or after any subcommand:
- `--config PATH` — use an alternate config file instead of `/etc/kiosk-monitor/kiosk-monitor.conf`.
- `--debug` — enable verbose debug tracing for `--run`.

`--update` fetches `kiosk-monitor.sh` + `kiosk-monitor.conf.sample` from `$BASE_URL` (default `https://raw.githubusercontent.com/extremeshok/kiosk-monitor/HEAD`). Override with `--base-url URL` for forks or staging branches.

---

## Interactive configuration

![kiosk-monitor TUI walkthrough](docs/media/kiosk-monitor-demo.gif)

Run `sudo kiosk-monitor` on the Pi with no arguments for a menu-driven editor — no hand-editing `kiosk-monitor.conf` required. The menu includes **10 Quick-Start Presets** (Frigate NVR, Home Assistant, UniFi Protect, go2rtc, MediaMTX, Blue Iris UI3, Viseron / Scrypted, Grafana / NOC TV, Rotating Signage Playlist, and Remote-Managed Fleet), both display instances (including `URL_LIST` playlists), `GUI_USER`, the Frigate helper (frameless mode, auth, `CHROME_VIA_JSMPEG`), **Home Assistant / MQTT**, **Alerts (Webhook)**, **Remote config sync**, **Discover Streams**, timing / memory limits / display schedules, logging, `--doctor`, and **the systemd service itself** (install, enable on boot, start, stop, restart, tail logs). Save + Apply stays in the menu; Save + Exit leaves it.

| Main menu | Service submenu |
| --- | --- |
| ![Main menu](docs/media/main-menu.png) | ![Service submenu](docs/media/service-menu.png) |

| Instance editor | Frigate helper |
| --- | --- |
| ![Instance editor](docs/media/instance-edit.png) | ![Frigate helper](docs/media/frigate-menu.png) |

See [**docs/media/README.md**](docs/media/README.md) for how these screenshots and the demo GIF are regenerated.

---

## Key features

### Display & Supervision
- **Chromium and/or VLC across 1–2 HDMI displays** — mix and match independently (e.g. Chromium dashboard on HDMI 1 + hardware-decoded VLC RTSP stream on HDMI 2).
- **Wayland (`labwc`) first, X11 fallback retained** — auto-detects the active compositor and routes fullscreen windows cleanly, verifying real Wayland window-to-output placement via `zwlr_foreign_toplevel_manager_v1` and auto-healing broken `labwc` `rc.xml` files.
- **Per-monitor pixel freeze & corrupt-video detection** — captures each output independently (`grim` on Wayland; `import`/`maim`/`xwd` on X11) in a single pass to catch frozen frames and YUV/chroma corruption (BT.601/BT.709 zero-buffer green screens and rawvideo FIFO byte-desync, using 2×2-quadrant spread with escalating restart cooldown).
- **Dead-stream & blank-screen recovery** — probes HTTP/HTTPS targets and VLC `rtsp://` streams (`ffprobe`, skipped while Wayland confirms the window is mapped), detects windowless VLC retry loops (`no-window`), and uses debounced `/sys/class/drm` hotplug detection (`OUTPUT_MISS_GRACE`).
- **Zero-flicker playlist rotation** — `URL_LIST` / `URL_ROTATE_INTERVAL` (and `URL_LIST_2` / `URL_ROTATE_INTERVAL_2`) cycle Chromium dashboards or signage slides in-place over loopback-only CDP (`Page.navigate`) without browser restarts or `<iframe>` CSP failures, skipping unreachable slides and supporting `STALL_RETRIES=0` for static posters.
- **Safe pull-based remote fleet config** — `REMOTE_CONFIG_URL` (supporting `{hostname}`, ETag `304` no-op, offline cache fallback, auth header files, and optional SHA-256 pinning) overlays a strict 41-key allowlist from flat `KEY=VALUE` or JSON without shell-sourcing remote payloads or touching `/etc/kiosk-monitor/kiosk-monitor.conf`.
- **Multi-NVR discovery & auth-safe probing** — `--discover-streams` auto-detects Frigate, standalone go2rtc (including `stream.html` multi-camera grids), MediaMTX, Viseron, and UniFi Protect (`--api-key-file`); `HEALTH_ACCEPT_AUTH_REQUIRED=true` prevents HTTP 401/403 restart loops on authenticated WebUIs; URL credentials and query tokens are redacted across logs, `--status`, `--doctor`, and the waiting page.
- **Waiting page on offline boot** — displays a clean local status page that polls the target in-browser and redirects automatically the instant the server comes online.

### Stability, Power & Telemetry
- **Home Assistant MQTT Auto-Discovery & Remote Control** — pure Python 3 stdlib MQTT 3.1.1 bridge (zero extra `pip`/`apt` packages; off when `MQTT_HOST` is blank) registers a native HA device with per-display Status & Memory sensors, a motion-triggered **Display Power** switch (`wlopm` / DPMS), **Restart** & **Next Slide** buttons, and **doorbell / person-detection live camera popups** (`cmd/navigate` over loopback CDP with automatic return to your dashboard). See [**docs/home-assistant-guide.md**](docs/home-assistant-guide.md).
- **Direct CLI remote control & live screenshots** — `--display on|off`, `--next [1|2|all]`, `--navigate [1|2] URL [--duration SEC]`, and `--screenshot [1|2] [-o PATH]` deliver sub-second display power control, playlist advances, timed URL popups, and atomic `0600` PNG captures over SSH, `cron`, Home Assistant `shell_command`, or Stream Deck without needing MQTT.
- **Alert Webhooks (`ALERT_WEBHOOK_*`)** — non-blocking, per-`(instance, event)` rate-limited fault alerts to **ntfy**, **Discord**, **Slack**, or generic **JSON** endpoints (`ALERT_WEBHOOK_FORMAT=auto|json|ntfy|discord|slack`) on restart-storm backoff, OOM restarts, sustained HDMI disconnects, dead RTSP / `no-window`, corrupt video (`corrupt_stream`), and pixel-freeze restarts. Local-only (hard-denied in `REMOTE_CONFIG_URL`), HTTPS-enforced by default, with `0600` auth headers passed over stdin (`--max-redirs 0`).
- **OOM & memory-leak guard** — `INSTANCE_MAX_MEM_MB` monitors each instance's `/proc` process-tree RSS and cleanly restarts only the leaking browser before the kernel OOM-killer can hang SSH; `SERVICE_MEMORY_MAX` adds optional systemd `MemoryMax=` + `OOMPolicy=continue`.
- **Scheduled daily recycle & display power** — `RESTART_SCHEDULE="04:00"` recycles displays cleanly (staggered on dual-HDMI); `DISPLAY_OFF_AT` / `DISPLAY_ON_AT` powers screens off overnight via `wlopm` (preserving Wayland layout) or `xset dpms` without false alarms.
- **Hardware video decode preserved** — merges distro Chromium flags (`/etc/chromium.d/*`) with modern `AcceleratedVideo*` and `Vaapi*` features, disables kiosk background throttling/autoplay pauses, passes `--no-memcheck` on low-RAM boards, and hardens VLC live RTSP playback (`--rtsp-tcp`, `--clock-jitter=0`, `--clock-synchro=0`).
- **Diagnostics & JSON telemetry** — `kiosk-monitor --doctor` audits config, `rc.xml`, Frigate API/routes/auth, RTSP liveness, and placement; `kiosk-monitor --status --json` feeds Home Assistant or monitoring scripts; SIGHUP (`systemctl reload kiosk-monitor`) validates before live-reloading.
- **Bounded logs & isolated profiles** — copy-truncate rotation on `/dev/shm/kiosk.log` and `/tmp/kiosk-monitor-vlc-<id>.log`, isolated per-instance Chromium profiles, optional tmpfs RAM staging.

### Frigate NVR 0.14–0.18+ Support
- **Automatic MSE-freeze bypass (`CHROME_VIA_JSMPEG=auto`)** — bundled Manifest V3 extension switches Birdseye to Frigate's native JSMpeg player without disabling `birdseye.restream` for VLC/HomeKit, including cold-boot reachability re-probing.
- **Native theme, auto-fill & frameless walls** — writes valid JSON to `frigate-ui-theme` (`Light`/`Dark`/`System` + color palette), auto-fills both `/#birdseye` and `/?group=...`, and optionally hides sidebar/statusbar/toolbar (`FRIGATE_HIDE_CHROME=true`).
- **Authenticated HTTPS (`:8971`) & discovery** — supports `FRIGATE_USER`, `FRIGATE_PASSWORD`, `FRIGATE_CREDENTIALS_FILE`, `IGNORE_TLS_ERRORS`, automatic `/login` sign-in preserving `#birdseye`/`?group=...`, and `--discover-streams` printing both WebUI views and RTSP streams.

<details>
<summary><strong>Deep-dive: Wayland routing, Chromium flag merging, VLC clock-loss hardening &amp; Frigate extension internals</strong></summary>

- **Dual-display Wayland routing**: Because labwc's `MoveToOutput` action is a no-op on fullscreen windows, the managed `rc.xml` sets `<placement><policy>cursor</policy></placement>` and the watchdog warps the pointer onto each instance's output via `wlrctl` before launch. Window rules (`identifier=` for Chromium, `title=` for VLC) set `serverDecoration="no" skipWindowSwitcher="yes"` (omitting `skipTaskbar="yes"`, which suppresses `zwlr_foreign_toplevel_handle_v1` in labwc). Post-launch settle + `WAYLAND_REROUTE_GRACE` handles late-mapping HEVC surfaces, and `WAYLAND_PLACEMENT_VERIFY` queries `zwlr_foreign_toplevel_manager_v1` directly to confirm each VLC window landed on its target HDMI (and detects `no-window` retry loops). On X11, each window is positioned via `wmctrl` at launch and re-affirmed every health tick.
- **`labwc` `rc.xml` validation & auto-heal**: Managed `~/.config/labwc/rc.xml` writes are validated via Python's `xml.etree.ElementTree` before atomic install, with relayout-nudge comments appended at EOF after `</labwc_config>` so `<?xml ...?>` stays on line 1 (required by labwc 0.9.3+ / 0.20.2+). Corrupted managed `rc.xml` files are automatically repaired on startup, `--update`, and reload, dismissing stale `labnag` overlays.
- **Chromium flag merging**: Parses `/etc/chromium.d/*`, `/etc/chromium-browser/default`, `/etc/chromium*/customizations/*`, `/etc/default/chromium*`, and `~/.config/chromium-flags.conf` (ignoring comments and binaries), merges them into single `--enable-features=` and `--disable-features=` switches (since Chromium is last-wins on repeated switches), enables `OverlayScrollbar`, `AcceleratedVideoDecoder`, `AcceleratedVideoEncoder`, `AcceleratedVideoDecodeLinuxGL`, `AcceleratedVideoDecodeLinuxZeroCopyGL`, `VaapiVideoDecoder`, `VaapiVideoEncoder`, and `VaapiVideoDecodeLinuxGL`, disables `Translate`, `ChromeWhatsNewUI`, `IntensiveWakeUpThrottling`, `BackForwardCache`, `CalculateNativeWinOcclusion`, `GlobalVaapiLock`, `MediaSessionService`, and `HardwareMediaKeyHandling`, and adds `--no-memcheck`, `--autoplay-policy=no-user-gesture-required`, and the background-throttling disable triplet.
- **`CHROME_VIA_JSMPEG` shim**: Drops a `world: "MAIN"` content script (`force-jsmpeg.js`) that intercepts `/api/config` XHR + fetch responses and rewrites `birdseye.restream` to `false` before Frigate's React WebUI reads it, sidestepping Chromium's MSE `ChunkDemuxer` freeze ([issue #1](https://github.com/extremeshok/kiosk-monitor/issues/1)) while keeping `rtsp://host:8554/birdseye` active server-side. Scoped strictly to Frigate Chrome instances so a second non-Frigate dashboard is untouched.
- **VLC grey-screen / clock-loss hardening**: Restreamed feeds (e.g. Frigate Birdseye via go2rtc) emit uneven frame cadences while idle, causing VLC to inflate `pts_delay` (`ES_OUT_SET_(GROUP_)PCR is called too late`) until it loses its reference clock and renders solid grey. `VLC_RTSP_HARDENING=auto` applies `--rtsp-tcp`, `--clock-jitter=0`, `--clock-synchro=0`, and a `1500 ms` jitter buffer ahead of `VLC_EXTRA_ARGS`; pair with Frigate 0.17+ `birdseye.idle_heartbeat_fps: 1.0` to remove the cadence gap at the source.
- **systemd watchdog & non-blocking storm backoff**: When `NOTIFY_SOCKET` is set, the main loop sends `systemd-notify WATCHDOG=1` each tick. Repeated restarts place only the flapping instance into non-blocking backoff (`backoff` verdict) without stalling the other display.

</details>

---

## Requirements
- **Raspberry Pi OS trixie 64-bit Desktop** (Debian 13) or newer — minimum supported platform.
- Primary target: the stock `labwc` Wayland session on Raspberry Pi OS trixie Desktop. The X11 `rpd-x` session remains supported as a fallback.
- Primary-target prerequisites (`chromium`, `vlc`, `grim`, `wlr-randr`, `curl`, `python3`) are preinstalled on the stock trixie Desktop image. `--install` / `--update` install `wlrctl` (Wayland dual-output cursor routing) and `whiptail` (TUI) if missing, and install X11 fallback packages (`x11-apps`, `x11-xserver-utils`, `wmctrl`) only on X11 hosts. Pass `--skip-apt` to opt out.
- **Optional for Wayland scheduled blanking (`DISPLAY_OFF_AT`/`DISPLAY_ON_AT`):** `wlopm` (included on stock trixie Desktop).
- **Recommended on multi-display X11:** install `imagemagick` (or `maim`) so freeze-detection captures crop to each output instead of falling back to whole-root capture.

---

## Configuration — `/etc/kiosk-monitor/kiosk-monitor.conf`
Edit (or run `sudo kiosk-monitor`) and apply with `sudo systemctl reload kiosk-monitor` (or `restart`).

### Minimum
| Variable | Purpose | Default |
| --- | --- | --- |
| `MODE` | `chrome` or `vlc` for instance 1 | `chrome` |
| `URL` | Target page or stream for instance 1 | `http://frigate.local:5000/#birdseye` |
| `URL_LIST` | Optional pipe-delimited (`\|`) playlist URLs for Chrome CDP rotation on instance 1 | *(empty)* |
| `URL_ROTATE_INTERVAL` | Seconds between playlist slides on instance 1 (`0` = disabled) | `0` |
| `OUTPUT` | Output name (e.g. `HDMI-A-1`); blank → auto | *(auto)* |
| `MODE2` | `chrome`, `vlc`, or blank to disable instance 2 | *(disabled)* |
| `URL2` | Target for instance 2 | *(empty)* |
| `URL_LIST_2` | Optional pipe-delimited (`\|`) playlist URLs for Chrome CDP rotation on instance 2 | *(empty)* |
| `URL_ROTATE_INTERVAL_2` | Seconds between playlist slides on instance 2 (`0` = disabled) | `0` |
| `OUTPUT2` | Output name for instance 2; blank → auto | *(auto)* |
| `GUI_USER` | Desktop user; blank → auto-detect | *(auto)* |
| `FORCE_RESOLUTION` / `FORCE_RESOLUTION_2` | Force output mode (e.g. `1920x1080` or `1920x1080@60`). Applied via `wlr-randr` / `xrandr` at startup and hotplug; skipped when already matching to avoid fighting `kanshi`. | *(blank)* |
| `FORCE_ROTATION` / `FORCE_ROTATION_2` | Output orientation: `normal`, `90`, `180`, `270`, `flipped`, `flipped-90`, `flipped-180`, `flipped-270`. | *(blank)* |

> **Note on `kanshi`:** Raspberry Pi OS trixie Desktop autostarts `kanshi`, which can persist output changes to `~/.config/kanshi/config.init`. If a cleared `FORCE_RESOLUTION` / `FORCE_ROTATION` sticks across reboots, remove that file and log out/in. Run `wlr-randr` as the desktop user to list output names.

### Mode-specific
Chromium (`MODE=chrome`):
- `CHROMIUM_BIN` — path override (`/usr/bin/chromium` by default on trixie). Use unbranded Chromium; branded Google Chrome 137+ removed `--load-extension`.
- `CHROME_SCALE` — positive number passed to `--force-device-scale-factor` (e.g. `1.25` for 4K displays); blank = default scaling.
- `CHROME_EXTRA_ARGS` — free-form Chromium flags appended **last**, overriding managed flags.
- `IGNORE_TLS_ERRORS` — `true` passes `--ignore-certificate-errors` to Chromium and `-k` to `curl` health/API probes and `--discover-streams` (default `false`; useful for Frigate's self-signed HTTPS cert on port `8971` or LAN dashboards).
- `CHROME_VIA_JSMPEG` — `auto` (default) / `true` / `false`. Controls the extension's MAIN-world `/api/config` MSE-bypass shim for Frigate Birdseye.
- `DEVTOOLS_AUTO_OPEN`, `DEVTOOLS_REMOTE_PORT` — debugging helpers (`DEVTOOLS_REMOTE_PORT` automatically passes `--remote-allow-origins=*` and offsets per instance as `port + id - 1` on dual-Chrome rigs).

Frigate helper (applies to `MODE=chrome` instances pointed at Frigate; scoped per instance):
- **Smart defaults** — when a Chrome instance URL targets Birdseye (`/#birdseye`, `/?group=birdseye`, or legacy `/?birdseye`), any blank Frigate helper variable fills in automatically: `FRIGATE_BIRDSEYE_AUTO_FILL=true`, `FRIGATE_DARK_MODE=Dark`, `FRIGATE_THEME="High Contrast"`. Set a variable to `None` (or `false` for autofill) to explicitly opt out.
- `FRIGATE_BIRDSEYE_AUTO_FILL` — `true` fills the viewport on both dedicated `/#birdseye` (`#player-container`) and camera-group `/?group=...` (`.react-grid-layout.grid-layout`) views.
- `FRIGATE_HIDE_CHROME` — `true` enables frameless kiosk mode: hides Frigate's desktop sidebar, bottom statusbar, and dedicated-view Back/PiP top toolbar so live video fills the monitor edge-to-edge (default `false`).
- `FRIGATE_BIRDSEYE_WIDTH` / `FRIGATE_BIRDSEYE_HEIGHT` — explicit pixel dimensions for the grid/canvas. Leave blank to auto-size from the instance's display resolution.
- `FRIGATE_BIRDSEYE_MARGIN` — pixels subtracted from each axis when auto-sizing (default `80`; automatically `0` when `FRIGATE_HIDE_CHROME=true`).
- `FRIGATE_BIRDSEYE_MATCH_PATTERN` — override the extension match pattern (defaults to `scheme://host[:port]/*` derived from `URL`).
- `FRIGATE_BIRDSEYE_EXTENSION_DIR` — custom extension dir (default: `<PROFILE_ROOT>/chromium-<id>/frigate-helper`).
- `FRIGATE_DARK_MODE` — `Light`, `Dark`, `System`, `None`, or empty (smart-default).
- `FRIGATE_THEME` — `Default`, `Blue`, `Green`, `Nord`, `Red`, `High Contrast`, `None`, or empty (smart-default).
- `FRIGATE_THEME_STORAGE_KEY` — Frigate's `localStorage` JSON key (default `frigate-ui-theme`, storing `{"theme":"dark"|"light"|"system","colorScheme":"theme-..."}`).
- `FRIGATE_USER` / `FRIGATE_PASSWORD` — optional credentials for authenticated Frigate HTTPS (port `8971`), used for browser `/login` auto-login (preserving `#birdseye` / `?group=...`), API probes, `--discover-streams`, and `--doctor`. When `FRIGATE_PASSWORD` is set directly in `kiosk-monitor.conf`, keep the file mode `0640` (`root:<GUI_USER>`) — `--reconfig`/TUI enforce this automatically.
- `FRIGATE_CREDENTIALS_FILE` — path to a `0600` file containing `FRIGATE_USER=...` and `FRIGATE_PASSWORD=...` so secrets stay out of `kiosk-monitor.conf`.

Legacy `BIRDSEYE_*` config names still work (silently aliased).

VLC (`MODE=vlc`):
- `VLC_BIN` — path override (`/usr/bin/vlc` by default, falling back to `PATH` lookup for `vlc`/`cvlc`).
- `VLC_LOOP` (`true`/`false`), `VLC_NO_AUDIO` (`true`/`false`).
- `VLC_NETWORK_CACHING` — ms of network caching (raise for flaky RTSP). When set, always wins over the hardening default below.
- `VLC_RTSP_HARDENING` — `auto` (default) / `true` / `false`. With `auto`, live-stream URLs (`rtsp`/`rtsps`/`rtmp`/`rtmps`/`udp`) get a jitter buffer, `--rtsp-tcp` (rtsp/rtsps only), `--clock-jitter=0`, and `--clock-synchro=0`.
- `VLC_CLOCK_JITTER` — VLC `--clock-jitter` value the hardening applies (default `0` — disables `pts_delay` runaway).
- `VLC_CLOCK_SYNCHRO` — `0` (default, free-run), `-1` (VLC default), `1` (force sync).
- `VLC_NETWORK_CACHING_DEFAULT` — network cache (ms) applied when `VLC_NETWORK_CACHING` is unset (default `1500`).
- `VLC_EXTRA_ARGS` — free-form args appended **last** to VLC, overriding hardening defaults.

### Monitoring / timing
| Variable | Description | Default |
| --- | --- | --- |
| `HEALTH_INTERVAL` | Watchdog loop interval (seconds) | `30` |
| `HEALTH_CONNECT_TIMEOUT` | curl connect timeout per probe (seconds) | `3` |
| `HEALTH_TOTAL_TIMEOUT` | curl max time per probe (seconds) | `8` |
| `HEALTH_ACCEPT_AUTH_REQUIRED` | Treat HTTP `401`/`403` as reachable for authenticated NVR/dashboard WebUIs | `true` |
| `HEALTH_RETRIES` | Consecutive failed health probes before restart | `6` |
| `HEALTH_RTSP` | Probe VLC `rtsp://` sources with `ffprobe` every tick (`auto`/`true`/`false`; skipped while window is confirmed mapped) | `auto` |
| `STALL_RETRIES` | Identical-frame hashes before restart (Chromium; `0` disables pixel-freeze restarts for static signage) | `3` |
| `VLC_STALL_RETRIES` | Identical-frame hashes before restart (VLC; `0` disables) | `20` |
| `CORRUPT_DETECT` | YUV/chroma corruption detector (`auto`/`true`/`false`; `auto` enables for VLC and active Frigate Chrome views) | `auto` |
| `CORRUPT_RETRIES` | Consecutive corrupt-color frames before recovery (`0` disables; VLC RTSP uses a 3 s non-blocking flush + escalating cooldown) | `3` |
| `OUTPUT_MISS_GRACE` | Consecutive missed display polls before pausing an instance | `3` |
| `WAYLAND_REROUTE_GRACE` | Seconds after each (re)launch to re-assert labwc routing each tick (`0` disables) | `60` |
| `WAYLAND_REROUTE_SETTLE_TICKS` | Extra labwc re-route nudges in the post-launch settle | `3` |
| `WAYLAND_REROUTE_SETTLE_INTERVAL` | Seconds between settle re-nudges | `4` |
| `WAYLAND_CURSOR_ROUTING` | Place fullscreen windows by warping the pointer onto target output (`auto`/`true`/`false`; needs `wlrctl`) | `auto` |
| `WAYLAND_MAP_TIMEOUT` | Max seconds to wait for a Wayland window to map before launching the next instance | `25` |
| `WAYLAND_PLACEMENT_VERIFY` | Ground-truth each VLC window's output via `zwlr_foreign_toplevel_manager_v1` (`auto`/`true`/`false`) | `auto` |
| `WAYLAND_PLACEMENT_BAD_TICKS` | Consecutive wrong-output ticks before restarting an instance | `2` |
| `WAYLAND_NO_WINDOW_TICKS` | Consecutive ticks a VLC instance has no mapped window before restarting | `4` |
| `SCREEN_DELAY` | Seconds of runtime before freeze checks begin | `120` |
| `SCREEN_SAMPLE_MODE` | `sample` (top-left 50%) or `full` frame | `sample` |
| `SCREEN_SAMPLE_BYTES` | Byte-sampling fallback when image parsing fails | `524288` |
| `RESTART_WINDOW` | Seconds the restart-rate ring buffer covers | `600` |
| `MAX_RESTARTS` | Max restarts within `RESTART_WINDOW` before non-blocking 5-min backoff | `10` |
| `CLEAN_RESET` | Continuous healthy-run seconds that reset the restart history | `600` |

### Memory guard, schedules & systemd limits
| Variable | Description | Default |
| --- | --- | --- |
| `INSTANCE_MAX_MEM_MB` | Restart an instance cleanly if its `/proc` process-tree RSS reaches or exceeds N MiB (`0` disables) | `0` |
| `RESTART_SCHEDULE` | Local 24h `HH:MM` for a clean daily recycle (e.g. `"04:00"`; instance 2 staggers +60 s; requires ≥300 s uptime; no storm-backoff penalty; blank = off) | *(blank)* |
| `DISPLAY_OFF_AT` | Local 24h `HH:MM` to blank output(s) via `wlopm` (Wayland) or `xset dpms` (X11) (e.g. `"22:00"`) | *(blank)* |
| `DISPLAY_ON_AT` | Local 24h `HH:MM` to wake output(s) (e.g. `"07:00"`; both `DISPLAY_OFF_AT` and `DISPLAY_ON_AT` required) | *(blank)* |
| `SERVICE_MEMORY_MAX` | Optional systemd `MemoryMax=` cap (e.g. `"2G"`); also writes `OOMPolicy=continue` on `--install`/`--update` | *(blank)* |

### Pull-based remote config sync (local-only control plane)
See [**docs/remote-config-signage.md**](docs/remote-config-signage.md) for payload formats (`KEY=VALUE` and JSON), offline cache behavior, and the full 41-key allowlist vs. local-only denylist.

| Variable | Description | Default |
| --- | --- | --- |
| `REMOTE_CONFIG_URL` | HTTPS URL to flat `KEY=VALUE` or JSON overlay (supports `{hostname}` expanded from `hostname -s`; blank disables) | *(blank)* |
| `REMOTE_CONFIG_INTERVAL` | Seconds between conditional ETag polls (`0` = boot/`SIGHUP` only; minimum `60`) | `300` |
| `REMOTE_CONFIG_AUTH_FILE` | Optional `0600` file with HTTP header lines (e.g. `Authorization: Bearer ...`), passed to `curl` over stdin | *(blank)* |
| `REMOTE_CONFIG_SHA256` | Optional pinned 64-char hex SHA-256 digest of the remote payload | *(blank)* |
| `REMOTE_CONFIG_ALLOW_INSECURE_HTTP` | `true` permits plain `http://` remote config URLs (default enforces HTTPS-only and never inherits `IGNORE_TLS_ERRORS`) | `false` |

### Home Assistant MQTT (`MQTT_*`, local-only)
Pure Python 3 stdlib MQTT 3.1.1 bridge (zero extra `pip`/`apt` dependencies). All 13 `MQTT_*` keys are local-only and hard-denied in `REMOTE_CONFIG_URL` payloads. See [**docs/home-assistant-guide.md**](docs/home-assistant-guide.md) for auto-discovered entities, `cmd/navigate` payloads, and ready-to-paste HA automations.

| Variable | Description | Default |
| --- | --- | --- |
| `MQTT_HOST` | MQTT broker hostname or IP (blank disables the bridge completely — no background process or sockets) | *(blank)* |
| `MQTT_PORT` | Broker TCP port (`1883` plain; auto-switches to `8883` when `MQTT_TLS=true` and port is unset/default) | `1883` |
| `MQTT_TLS` | `true` connects to the broker over TLS | `false` |
| `MQTT_TLS_INSECURE` | `true` skips TLS certificate verification for self-signed LAN brokers | `false` |
| `MQTT_USER` | Optional broker username | *(blank)* |
| `MQTT_PASSWORD` | Optional broker password (if set inline, keep config `0640 root:<GUI_USER>`, or use `MQTT_PASSWORD_FILE`) | *(blank)* |
| `MQTT_PASSWORD_FILE` | Optional `0600` file containing a raw password or `MQTT_USER=`/`MQTT_PASSWORD=` lines | *(blank)* |
| `MQTT_TOPIC_PREFIX` | Base MQTT topic prefix (`[A-Za-z0-9/_-]+`) | `kiosk-monitor` |
| `MQTT_DISCOVERY_PREFIX` | Home Assistant MQTT Auto-Discovery prefix (set to `""` to disable auto-discovery while keeping raw topics) | `homeassistant` |
| `MQTT_NODE_ID` | Device/topic identifier (`[A-Za-z0-9_-]+`; blank auto-derives sanitized `hostname -s`) | *(auto)* |
| `MQTT_ALLOW_COMMANDS` | `false` runs in read-only telemetry mode (does not subscribe to `cmd/#` or expose switches/buttons) | `true` |
| `MQTT_ALLOW_NAVIGATE` | `false` disables remote `cmd/navigate` while keeping display power, restart, and next-slide controls | `true` |
| `MQTT_NAVIGATE_ALLOWED_HOSTS` | Optional comma-separated exact hostname/IP allowlist for `cmd/navigate` (e.g. `frigate.local,192.168.1.50`) | *(blank)* |

### Alert Webhooks (`ALERT_*`, local-only)
Non-blocking fault notifications fired asynchronously on restart-storm `backoff`, `oom` restarts, sustained `output_disconnected`, `no_window`, `dead_rtsp`, `corrupt_stream`, and pixel `freeze` restarts. All 5 `ALERT_*` keys are local-only (hard-denied in `REMOTE_CONFIG_URL` payloads) and never inherit `IGNORE_TLS_ERRORS`.

| Variable | Description | Default |
| --- | --- | --- |
| `ALERT_WEBHOOK_URL` | HTTPS webhook URL (`ntfy`, Discord, Slack, or generic JSON; blank disables alerts) | *(blank)* |
| `ALERT_WEBHOOK_FORMAT` | Payload format: `auto` (detects `ntfy.sh` / `/ntfy`, Discord, Slack, else JSON), `json`, `ntfy`, `discord`, or `slack` | `auto` |
| `ALERT_WEBHOOK_AUTH_FILE` | Optional `0600` file with HTTP header lines (e.g. `Authorization: Bearer ...`), passed via `curl -K -` stdin with redirects disabled (`--max-redirs 0`) | *(blank)* |
| `ALERT_COOLDOWN` | Minimum seconds between repeated alerts per `(instance, event)` key (`0` disables cooldown) | `900` |
| `ALERT_WEBHOOK_ALLOW_INSECURE_HTTP` | `true` permits plain `http://` webhook URLs (default enforces HTTPS-only and never inherits `IGNORE_TLS_ERRORS`) | `false` |

### Boot readiness
| Variable | Description | Default |
| --- | --- | --- |
| `MIN_UPTIME_BEFORE_START` | Block until system uptime ≥ N seconds | `60` |
| `GUI_SESSION_WAIT_TIMEOUT` | Max seconds to wait for a loginctl session to appear | `300` |
| `WAYLAND_READY_TIMEOUT` | Max seconds to wait for `wayland-*` socket + compositor | `300` |
| `SESSION_READY_DELAY` | Extra seconds to pause after session is up | `0` |
| `SESSION_READY_CMD` | Optional command to poll until it returns 0 | *(unset)* |
| `SESSION_READY_TIMEOUT` | Max seconds to wait for `SESSION_READY_CMD` (0 = forever) | `0` |
| `WAIT_FOR_URL` | `true` uses the Chromium waiting page and gates VLC `rtsp://` starts on a real stream probe | `true` |
| `WAIT_FOR_URL_TIMEOUT` | Seconds to wait for VLC's initial URL probe (0 = forever for http) | `0` |
| `WAIT_FOR_RTSP_TIMEOUT` | Cap on the VLC `rtsp://` startup gate so one dead stream can't block the other instance's launch (`0` disables the gate) | `60` |
| `CHROME_LAUNCH_DELAY` | Seconds between spawning Chromium and resolving its main PID | `3` |
| `CHROME_READY_DELAY` | Seconds before looking up the main-browser PID | `2` |
| `VLC_LAUNCH_DELAY` | Seconds between spawning VLC and resolving its PID | `3` |

### Profile / cache (Chromium)
| Variable | Description | Default |
| --- | --- | --- |
| `PROFILE_ROOT` | Profile parent dir (each chrome instance gets its own `chromium-N` subdir) | `~/.local/share/kiosk-monitor` |
| `PROFILE_TMPFS` | `true` stages profiles in RAM | `false` |
| `PROFILE_TMPFS_PATH` | tmpfs profile root | `/dev/shm/kiosk-monitor` |
| `PROFILE_SYNC_BACK` | `true` rsyncs the tmpfs profile back to disk on shutdown | `false` |
| `PROFILE_TMPFS_PURGE` | `true` wipes the tmpfs profile on shutdown | `false` |
| `PROFILE_ARCHIVE` | Optional tar archive extracted into the profile before launch | *(unset)* |
| `PROFILE_SYNC_INTERVAL` | Seconds between background tmpfs → disk syncs (0 disables) | `0` |

### Logging & paths
| Variable | Description | Default |
| --- | --- | --- |
| `DEBUG` | `true` enables verbose debug tracing (same as `--run --debug`) | `false` |
| `LOG` | Watchdog log file path (stdout also flows to `journald`) | `/dev/shm/kiosk.log` |
| `LOG_MAX_BYTES` | Copy-truncate threshold in bytes for `$LOG` and `/tmp/kiosk-monitor-vlc-<id>.log` (`0` disables) | `2097152` |
| `LOG_ROTATE_KEEP` | Keep `.1` rotated copy (`1`) or truncate in place without backup (`0`) | `1` |
| `STATE_FILE` | Per-tick atomic runtime snapshot read by `--status` and `--status --json` | `/dev/shm/kiosk-monitor.state` |
| `LOCK_FILE` | `flock` lock file preventing duplicate watchdog instances | `/var/lock/kiosk-monitor.lock` |

---

## Waiting page & cold-boot behaviour

When a Chromium target isn't reachable at launch (`WAIT_FOR_URL=true`), `kiosk-monitor` atomically writes `<PROFILE_ROOT>/chromium-<id>/kiosk-monitor-waiting-<id>.html` showing a `"Waiting for target"` headline, the URL, and a spinner. It polls in-browser every 3 seconds and navigates automatically once the server responds. While on the waiting page, health-failure and freeze restarts are suppressed; once reachable, any failed cold-boot `CHROME_VIA_JSMPEG=auto` probe is re-evaluated immediately.

The generated systemd unit (`/etc/systemd/system/kiosk-monitor.service`) uses `TimeoutStartSec=infinity`, `Restart=always`, `RestartSec=5`, `StartLimitIntervalSec=0`, and waits for `MIN_UPTIME_BEFORE_START` + a live Wayland (`labwc`, `sway`, `hyprland`, `river`, `weston`) or X11 session. If `tailscaled.service` is enabled on the host, `--install` / `--update` automatically order `kiosk-monitor.service` after `tailscaled.service`.

---

## Troubleshooting & FAQ

- **Static dashboard or signage poster keeps restarting every 90 seconds?** Pixel freeze detection expects something on screen to move (clock, live camera, metric chart). Either add a clock tile, set `STALL_RETRIES=0` to disable pixel-freeze restarts cleanly, or raise `STALL_RETRIES` (e.g. `STALL_RETRIES=120`) in `kiosk-monitor.conf`.
- **Authenticated NVR / dashboard WebUI (UniFi Protect, Blue Iris UI3, Scrypted, Grafana) restarts every ~3 minutes?** Confirm `HEALTH_ACCEPT_AUTH_REQUIRED=true` (default in v6.16.0+) so HTTP `401`/`403` health probes treat the server as reachable while Chromium holds its session cookie.
- **UniFi Protect VLC stream fails with `rtsps://...:7441/...?enableSrtp`?** Switch to plain `rtsp://<console>:7447/<token>` (drop `?enableSrtp`) or run `kiosk-monitor --discover-streams https://<console> --api-key-file /etc/kiosk-monitor/protect.key --insecure`. See [**docs/unifi-protect-guide.md**](docs/unifi-protect-guide.md).
- **Chromium leaks RAM over days of uptime?** Set `INSTANCE_MAX_MEM_MB=1536` and/or `RESTART_SCHEDULE="04:00"` (plus optional `SERVICE_MEMORY_MAX="2G"`). For Frigate Birdseye, keep `CHROME_VIA_JSMPEG=auto` so Chromium avoids MSE buffer growth.
- **Frigate shows "All Cameras" instead of Birdseye?** Frigate 0.14–0.18 uses `/#birdseye` (or `/?group=<Name>`), not `/?Birdseye` or `/birdseye`. Run `kiosk-monitor --discover-streams http://<frigate>:5000` to print valid WebUI URLs and RTSP streams.
- **Self-signed HTTPS dashboard (e.g. Frigate port `8971` or local Grafana)?** Set `IGNORE_TLS_ERRORS=true` (and `FRIGATE_CREDENTIALS_FILE` for authenticated Frigate).
- **Need to inspect what's happening live?**
  ```bash
  sudo kiosk-monitor --doctor
  kiosk-monitor --status --json
  sudo kiosk-monitor --logs
  ```
- **Manual debug run or testing a scratch config:**
  ```bash
  sudo LOG=/tmp/kiosk.log /usr/local/bin/kiosk-monitor --run --debug
  kiosk-monitor --config /tmp/test.conf --doctor
  ```

### Example: freeze detection in action
```text
2026-12-06 13:24:12 [1 chrome@HDMI-A-1] Launching Chromium on HDMI-A-1 (1920x1080+0+0) → http://frigate.local:5000/#birdseye
2026-12-06 13:24:55 [1 chrome@HDMI-A-1] Chromium main PID=17258
2026-12-06 13:34:31 [1 chrome@HDMI-A-1] screen unchanged 1/3
2026-12-06 13:35:01 [1 chrome@HDMI-A-1] screen unchanged 2/3
2026-12-06 13:35:32 [1 chrome@HDMI-A-1] screen unchanged 3/3
2026-12-06 13:35:32 [1 chrome@HDMI-A-1] screen appears frozen — restarting
```

## Contributing & Community

- **Questions, recipes & wall-monitor setups**: Join [GitHub Discussions](https://github.com/extremeshok/kiosk-monitor/discussions).
- **Bugs & feature requests**: Open an [Issue](https://github.com/extremeshok/kiosk-monitor/issues/new/choose) with `--doctor` and `--status` output.
- **Pull requests**: See [CONTRIBUTING.md](CONTRIBUTING.md) (offline test suite, `shellcheck -x -S warning`).
