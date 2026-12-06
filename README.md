# kiosk-monitor

Watchdog for kiosk-style displays. Launches Chromium in fullscreen kiosk mode **or** VLC against a video stream, then monitors the page/video for freezes and restarts automatically. Supports one or two displays at once, each running either Chromium or VLC independently.

![kiosk-monitor TUI walkthrough](docs/media/kiosk-monitor-demo.gif)

> Running Frigate? See [**docs/frigate-kiosk-guide.md**](docs/frigate-kiosk-guide.md)
> for a Frigate 0.14–0.18+ walk-through covering URL routes, authenticated HTTPS (`:8971`), Birdseye smart defaults, and 24/7 display hardening.

## Quick install
```bash
curl -fsSL https://raw.githubusercontent.com/extremeshok/kiosk-monitor/main/kiosk-monitor.sh \
  | sudo bash -s -- --install --mode chrome --url "http://frigate.local:5000/#birdseye"
```

Dual-display example (Chromium dashboard on primary, camera stream on secondary):
```bash
sudo kiosk-monitor --install \
  --mode chrome --url "http://frigate.local:5000/#birdseye" --output HDMI-A-1 \
  --mode2 vlc   --url2 "rtsp://frigate.local:8554/cam1"     --output2 HDMI-A-2
```

The installer:
1. Auto-detects the desktop user (or use `--gui-user USER`).
2. Copies the script to `/usr/local/bin/kiosk-monitor` (and removes any pre-v6.2 `kiosk-monitor.sh` leftover there).
3. Creates `/etc/kiosk-monitor/kiosk-monitor.conf` (and a `.sample`).
4. Writes `/etc/systemd/system/kiosk-monitor.service` with `ExecStart=/usr/local/bin/kiosk-monitor --run` and the correct `User=`, `XDG_RUNTIME_DIR=`, `WAYLAND_DISPLAY=` (plus `MemoryMax=` and `OOMPolicy=continue` when `SERVICE_MEMORY_MAX` is set).
5. Enables and starts the service (use `--no-start` to skip startup).

### Day-to-day commands
Running `kiosk-monitor` from an interactive terminal with no arguments opens the configuration TUI (pre-loaded with the current `kiosk-monitor.conf` values). Non-interactive callers (systemd, cron, scripts) must pass an explicit subcommand like `--run` — so piping the command at a daemon never silently starts the watchdog.

```bash
sudo kiosk-monitor                             # TUI (interactive terminal only; preloads current config)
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
kiosk-monitor --discover-streams URL [--rtsp-port PORT] [--user USER] [--password PASS] [--insecure]
                                               # probe Frigate or go2rtc, print WebUI views + RTSP stream URLs
kiosk-monitor --version
```

Global options accepted before or after any subcommand:
- `--config PATH` — use an alternate config file instead of `/etc/kiosk-monitor/kiosk-monitor.conf`.
- `--debug` — enable verbose debug tracing for `--run`.

`--update` fetches `kiosk-monitor.sh` + `kiosk-monitor.conf.sample` from `$BASE_URL` (default `https://raw.githubusercontent.com/extremeshok/kiosk-monitor/HEAD`). Override with `--base-url URL` for forks or staging branches.

## Interactive configuration

Run `sudo kiosk-monitor` on the Pi with no arguments to open the
menu-driven editor — no hand-editing `kiosk-monitor.conf` required. The
menu covers both display instances, `GUI_USER`, the Frigate helper
(including frameless mode, auth, and `CHROME_VIA_JSMPEG`), Discover
Streams (pick either a Frigate WebUI view for Chromium or an RTSP stream
for VLC), timing / memory limits / display schedules, logging, `--doctor`,
and **the systemd service itself** (install, enable on boot, start, stop,
restart, tail logs). Save + Apply stays in the menu; Save + Exit leaves it.

| Main menu                          | Service submenu                        |
| ---------------------------------- | -------------------------------------- |
| ![Main menu](docs/media/main-menu.png) | ![Service submenu](docs/media/service-menu.png) |

| Instance editor                           | Frigate helper                             |
| ----------------------------------------- | ------------------------------------------ |
| ![Instance editor](docs/media/instance-edit.png) | ![Frigate helper](docs/media/frigate-menu.png) |

See [**docs/media/README.md**](docs/media/README.md) for how these
screenshots and the demo GIF are regenerated.

## Features
- **Two launch modes** per instance: `chrome` (fullscreen Chromium) or `vlc` (fullscreen video player).
- **Works on Wayland/labwc first, with X11 fallback retained** — detects labwc or a reachable X11 DISPLAY and picks the right capture + output tooling automatically.
- **Dual-display** support — tested end-to-end on **both Wayland (labwc) and X11** (Chromium on one HDMI + VLC RTSP on the other, both kiosk-fullscreen, both supervised independently). On Wayland, **fullscreen** windows are routed to the right HDMI by *placement*: the managed `rc.xml` sets `<placement><policy>cursor</policy></placement>` and the watchdog warps the pointer onto each instance's output (via `wlrctl`) immediately before launching it, so the surface maps fullscreen there. This is necessary because labwc's `MoveToOutput` action is a **no-op on fullscreen windows** — so the window rule alone (Chromium matched by `identifier=`, VLC by `title=`) cannot move a fullscreen VLC; the rules are kept for `serverDecoration`/`skipWindowSwitcher` and as a backup for non-fullscreen windows. On X11 each instance is routed to its configured output after launch **and on every health-check tick** via `wmctrl` (drop fullscreen → move/resize to target rect → re-add fullscreen), which also catches VLC's `--loop` behaviour of destroying and recreating its video window on every RTSP reconnect. On Wayland a post-launch *settle* plus a `WAYLAND_REROUTE_GRACE`-second window of re-nudges backs this up for late-mapping surfaces (an **HEVC** camera can't create its window until the first keyframe carrying VPS/SPS/PPS arrives, seconds after launch). `WAYLAND_PLACEMENT_VERIFY` (default `auto`) closes the loop: a pure-stdlib probe speaks the compositor's `zwlr_foreign_toplevel_manager_v1` protocol directly to read back which HDMI each VLC window is actually on, so the watchdog can tell a genuinely wrong placement (or a VLC with no mapped window at all) from a merely-still-mapping one and restart only the affected instance.
- **labwc `rc.xml` XML validation & auto-heal** — managed `~/.config/labwc/rc.xml` writes are validated with Python's `xml.etree.ElementTree` before atomic installation, with relayout-nudge comments appended at EOF after `</labwc_config>` so `<?xml ...?>` always remains on line 1 (required by labwc 0.9.3+ / 0.20.2+). Broken managed `rc.xml` files from older versions are auto-healed on startup, `--update`, and reload, automatically dismissing stale `labnag` config-error overlays. `--doctor` also validates `rc.xml` XML syntax.
- **"Waiting for target" page** — when the configured kiosk URL isn't reachable at startup, Chromium launches a local HTML page that shows the target, a spinner, and the retry count; its JS polls the URL and auto-navigates once it responds. No more silent blank screens.
- **Per-output freeze detection** using `grim` (Wayland) or `import` / `maim` / `xwd` (X11): each instance is checked against its own monitor so a hang on one display never restarts the other. On X11 the watchdog crops to the instance's output rectangle when ImageMagick or `maim` is available, falling back to a whole-root capture if neither is.
- **Hardware video decode preserved & Chromium polish** — kiosk-monitor parses distro Chromium flag snippets (`/etc/chromium.d/*`, `/etc/chromium-browser/default`, `/etc/chromium*/customizations/*`, `~/.config/chromium-flags.conf`), merges them with its own `--enable-features=` / `--disable-features=` additions, and emits one switch each (Chromium's parser is last-wins on repeated switches). The merged enable list adds modern `AcceleratedVideoDecoder`, `AcceleratedVideoEncoder`, `AcceleratedVideoDecodeLinuxGL`, and `AcceleratedVideoDecodeLinuxZeroCopyGL` alongside `VaapiVideoDecoder`, `VaapiVideoEncoder`, and `VaapiVideoDecodeLinuxGL`. Launches pass `--no-memcheck` (suppressing RPi Chromium's blocking low-memory zenity dialog on ≤512 MB boards), support `CHROME_SCALE` (`--force-device-scale-factor`) for HiDPI/4K displays, and accept free-form `CHROME_EXTRA_ARGS` appended last.
- **Kiosk-mode background throttling disabled** — `--disable-background-timer-throttling`, `--disable-renderer-backgrounding`, `--disable-backgrounding-occluded-windows`, plus `IntensiveWakeUpThrottling`, `BackForwardCache`, and `CalculateNativeWinOcclusion` in the disable-features list. Keeps JS timers, video pumps, and the page itself responsive even when compositor occlusion detection misfires.
- **Autoplay-policy override** — `--autoplay-policy=no-user-gesture-required`. Without this, Chromium leaves an MSE-backed `<video>` paused after a buffer underrun until a user click activates the document. Also disables `MediaSessionService` and `HardwareMediaKeyHandling` so two kiosks pointed at the same stream URL don't fight each other for the active media session.
- **Frigate 0.14–0.18+ helper & authenticated HTTPS (`:8971`)** — per-instance Chromium extension (scoped so a non-Frigate second display is never mutated) writes valid JSON to `localStorage["frigate-ui-theme"]` (`Light`, `Dark`, or `System` + color palette), auto-fills both dedicated `/#birdseye` and camera-group `/?group=...` layouts (`FRIGATE_BIRDSEYE_AUTO_FILL`), optionally hides the sidebar, statusbar, and top toolbar for edge-to-edge frameless walls (`FRIGATE_HIDE_CHROME=true`), and supports authenticated port `8971` (`FRIGATE_USER`, `FRIGATE_PASSWORD`, `FRIGATE_CREDENTIALS_FILE`, `IGNORE_TLS_ERRORS`) with automatic `/login` sign-in that preserves `/#birdseye` and `/?group=...` routes.
- **`CHROME_VIA_JSMPEG` for the Frigate Birdseye Chromium freeze** — the bundled Chromium extension drops a `world: "MAIN"` content script (`force-jsmpeg.js`) that intercepts the page's `/api/config` XHR + fetch responses and rewrites `birdseye.restream` to `false` before Frigate's React WebUI reads it. Frigate's `LiveBirdseyeView` and `DraggableGridLayout` then take their native JSMpeg branch, mounting a canvas player against `/live/jsmpeg/birdseye` — never touching MSE and never hitting the chunk-demuxer freeze ([issue #1](https://github.com/extremeshok/kiosk-monitor/issues/1)). Server-side config is untouched so `rtsp://host:8554/birdseye` keeps working for VLC/HomeKit in parallel. The knob is a tristate: `auto` (default — probes Frigate at startup, re-probes on first target reachability after cold-boot outages, and also auto-recovers on a freeze), `true` (always inject), `false` (never inject).
- **Memory-leak & OOM protection + scheduled recycle** — `INSTANCE_MAX_MEM_MB` walks each instance's `/proc` process tree RSS on every watchdog tick and restarts only the leaking instance before the kernel OOM-killer can lock up SSH or kill the second display. `SERVICE_MEMORY_MAX` adds systemd `MemoryMax=` and `OOMPolicy=continue` to the unit. `RESTART_SCHEDULE` (e.g. `"04:00"`) performs a clean daily recycle (staggered by +60 s on instance 2, without incrementing storm-backoff history).
- **Scheduled display power (`DISPLAY_OFF_AT` / `DISPLAY_ON_AT`)** — powers displays off and back on at local 24h `HH:MM` times using `wlopm --off/--on <OUTPUT>` on Wayland (preserving multi-output layout) or `xset dpms force off/on` on X11. While blanked, output-miss, no-window, and freeze restarts are suppressed and `--status` reports `display-off`; power is restored on service shutdown.
- **`--discover-streams URL` subcommand + doctor diagnostics** — probes Frigate or go2rtc (supporting `--user`, `--password`, `--insecure`, and `--rtsp-port`) and prints both copy-pasteable **Frigate WebUI views** (`/#birdseye`, `/?group=<Name>`, `/#<camera>`) and **RTSP stream URLs**. `--doctor` checks Frigate version/config, URL traps (`/?Birdseye`, `/#Birdseye`, `/birdseye`), auth/TLS errors, Frigate 0.17+ restricted viewer roles, `birdseye.idle_heartbeat_fps`, extension manifest drift, labwc `rc.xml` XML syntax, branded `google-chrome` usage, VLC RTSP liveness, and Wayland placement.
- **URL health checks & non-blocking storm protection** — independent per-instance HTTP/HTTPS and VLC RTSP (`ffprobe`) probes; repeated restarts put only the flapping instance into non-blocking backoff (`backoff` verdict) without stalling supervision of the other display.
- **VLC live-stream hardening (`VLC_RTSP_HARDENING`)** — for `rtsp`/`rtsps`/`rtmp`/`rtmps`/`udp` URLs the VLC launcher pins a jitter buffer, forces RTSP-over-TCP, and sets `--clock-jitter=0` and `--clock-synchro=0`. This stops the "grey screen, then footage returns" failure where an uneven restream cadence makes VLC inflate `pts_delay` until it loses the reference clock. Pair with Frigate 0.17+ `birdseye.idle_heartbeat_fps` (e.g. `1.0`) to eliminate the cadence gap at the source. All flags are overridable via `VLC_EXTRA_ARGS`.
- **Debounced output-pause (`OUTPUT_MISS_GRACE`)** — an instance is only paused after its display reads absent on N consecutive watchdog polls, with a `/sys/class/drm` connector-status fallback as kernel ground truth.
- **Machine-readable status (`--status --json`)** — emits JSON with config, service state, live per-instance verdict, window mapping, health/stall counters, and RSS MiB (masking `FRIGATE_PASSWORD`) for Home Assistant and monitoring scripts.
- **Auto-detects the default desktop user** (active seat0 session → systemd autologin → lightdm autologin → `SUDO_USER` → first non-system UID).
- **Validated SIGHUP config reload** — `sudo systemctl reload kiosk-monitor` validates the updated config before stopping running instances, resets defaults cleanly, and relaunches without a full service restart.
- Dedicated, isolated Chromium profiles per instance with optional tmpfs staging and periodic sync back to disk.
- Copy-truncate log rotation on `/dev/shm/kiosk.log` and `/tmp/kiosk-monitor-vlc-<id>.log`; configurable via `LOG_MAX_BYTES` / `LOG_ROTATE_KEEP`.

## Requirements
- **Raspberry Pi OS trixie 64-bit Desktop** (Debian 13) or newer — this is the minimum supported platform.
- Primary target: the stock labwc Wayland session on Raspberry Pi OS trixie Desktop. The X11 `rpd-x` session remains supported as a fallback.
- Primary-target prerequisites (`chromium`, `vlc`, `grim`, `wlr-randr`, `curl`, `python3`) are preinstalled on the stock trixie Desktop image. `--install` / `--update` install `wlrctl` (Wayland dual-output cursor routing) and `whiptail` (TUI) if missing, and install X11 fallback packages (`x11-apps`, `x11-xserver-utils`, `wmctrl`) only on X11 hosts. Pass `--skip-apt` to opt out.
- **Optional for Wayland scheduled blanking (`DISPLAY_OFF_AT`/`DISPLAY_ON_AT`):** `wlopm` (included on stock trixie Desktop).
- **Recommended on multi-display X11:** install `imagemagick` (or `maim`) so the watchdog can crop the freeze-detection capture to each output. Without one of those installed the X11 path falls back to whole-root capture, which can't isolate a freeze on a single display when the other one is still moving.

## Configuration — `/etc/kiosk-monitor/kiosk-monitor.conf`
Edit and then `sudo systemctl restart kiosk-monitor` (or `sudo systemctl reload kiosk-monitor`).

### Minimum
| Variable   | Purpose                                                      | Default |
| ---------- | ------------------------------------------------------------ | ------- |
| `MODE`     | `chrome` or `vlc` for instance 1                             | `chrome` |
| `URL`      | Target page or stream for instance 1                         | `http://frigate.local:5000/#birdseye` |
| `OUTPUT`   | Output name (e.g. `HDMI-A-1`); blank → auto                  | *(auto)* |
| `MODE2`    | `chrome`, `vlc`, or blank to disable instance 2              | *(disabled)* |
| `URL2`     | Target for instance 2                                        | *(empty)* |
| `OUTPUT2`  | Output name for instance 2; blank → auto                     | *(auto)* |
| `GUI_USER` | Desktop user; blank → auto-detect                            | *(auto)* |
| `FORCE_RESOLUTION` / `FORCE_RESOLUTION_2` | Force the instance's output to a specific mode (e.g. `1920x1080` or `1920x1080@60`). Applied via `wlr-randr` / `xrandr` at startup and after hotplug. Skipped when the output already matches to avoid fighting `kanshi`. Blank = leave alone. | *(blank)* |
| `FORCE_ROTATION` / `FORCE_ROTATION_2`     | Force the instance's output orientation. One of `normal`, `90`, `180`, `270`, `flipped`, `flipped-90`, `flipped-180`, `flipped-270`. | *(blank)* |

> **Note on output managers:** Raspberry Pi OS trixie Desktop autostarts `kanshi`, which observes output changes and can persist them to `~/.config/kanshi/config.init`. If a `FORCE_RESOLUTION` / `FORCE_ROTATION` change sticks across reboots even after you clear the variables, delete that file and respawn `wf-panel-pi` / `pcmanfm-pi` (or log out and back in).

Run `wlr-randr` as the desktop user to list available output names.

### Mode-specific
Chromium (`MODE=chrome`):
- `CHROMIUM_BIN` — path override (`/usr/bin/chromium` by default on trixie). Use unbranded Chromium; branded Google Chrome 137+ removed `--load-extension`.
- `CHROME_SCALE` — positive number passed to `--force-device-scale-factor` (e.g. `1.25` for 4K displays); blank = default scaling.
- `CHROME_EXTRA_ARGS` — free-form Chromium flags appended **last**, overriding managed flags.
- `IGNORE_TLS_ERRORS` — `true` passes `--ignore-certificate-errors` to Chromium and `-k` to `curl` health/API probes and `--discover-streams` (default `false`; useful for Frigate's self-signed HTTPS cert on port `8971`).
- `CHROME_VIA_JSMPEG` — `auto` (default) / `true` / `false`. Controls the extension's MAIN-world `/api/config` MSE-bypass shim for Frigate Birdseye.
- `DEVTOOLS_AUTO_OPEN`, `DEVTOOLS_REMOTE_PORT` — debugging helpers (`DEVTOOLS_REMOTE_PORT` automatically passes `--remote-allow-origins=*` and offsets per instance as `port + id - 1` on dual-Chrome rigs).

Frigate helper (applies to `MODE=chrome` instances pointed at Frigate; scoped per instance):
- **Smart defaults** — when a Chrome instance URL targets Birdseye (`/#birdseye`, `/?group=birdseye`, or legacy `/?birdseye`), any blank Frigate helper variable fills in automatically: `FRIGATE_BIRDSEYE_AUTO_FILL=true`, `FRIGATE_DARK_MODE=Dark`, `FRIGATE_THEME="High Contrast"`. Set a variable to `None` (or `false` for autofill) to explicitly opt out.
- `FRIGATE_BIRDSEYE_AUTO_FILL` — `true` fills the viewport on both dedicated `/#birdseye` (`#player-container`) and camera-group `/?group=...` (`.react-grid-layout.grid-layout`) views.
- `FRIGATE_HIDE_CHROME` — `true` enables frameless kiosk mode: hides Frigate's desktop sidebar, bottom statusbar, and dedicated-view Back/PiP top toolbar so live video fills the monitor edge-to-edge (default `false`).
- `FRIGATE_BIRDSEYE_WIDTH` / `FRIGATE_BIRDSEYE_HEIGHT` — explicit pixel dimensions for the grid/canvas. Leave blank to auto-size from the instance's display resolution (via `wlr-randr` / `xrandr`).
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
- `VLC_RTSP_HARDENING` — `auto` (default) / `true` / `false`. With `auto`, live-stream URLs (`rtsp`/`rtsps`/`rtmp`/`rtmps`/`udp`) get a jitter buffer, `--rtsp-tcp` (rtsp/rtsps only), `--clock-jitter=0`, and `--clock-synchro=0`. This stops the **"grey screen, then footage returns"** failure where an uneven restream cadence makes VLC inflate `pts_delay` until it loses the reference clock.
- `VLC_CLOCK_JITTER` — VLC `--clock-jitter` value the hardening applies (default `0` — disables `pts_delay` runaway).
- `VLC_CLOCK_SYNCHRO` — VLC `--clock-synchro` value the hardening applies. `0` (default) makes VLC free-run on its own clock instead of resetting to the stream's RTCP reference clock; `-1` restores VLC's default; `1` forces synchronization on.
- `VLC_NETWORK_CACHING_DEFAULT` — network cache (ms) the hardening applies for live streams when `VLC_NETWORK_CACHING` is unset (default `1500`).
- `VLC_EXTRA_ARGS` — free-form args appended **last** to the VLC command line, so they override the hardening defaults (e.g. `--no-rtsp-tcp`, a different `--clock-jitter=N`).

### Monitoring / timing
| Variable                | Description                                                     | Default |
| ----------------------- | --------------------------------------------------------------- | ------- |
| `HEALTH_INTERVAL`       | Watchdog loop interval (seconds)                                | `30` |
| `HEALTH_CONNECT_TIMEOUT`| curl connect timeout per probe (seconds)                        | `3` |
| `HEALTH_TOTAL_TIMEOUT`  | curl max time per probe (seconds)                               | `8` |
| `HEALTH_RETRIES`        | Consecutive failed health probes before restart                 | `6` |
| `HEALTH_RTSP`           | Probe VLC `rtsp://` sources with `ffprobe` every tick (verifying video stream metadata) — catches a stream dead at the server that VLC's `--loop` retries forever with no window mapped (`auto`/`true`/`false`; auto = when `ffprobe` is installed). Probe failures are not counted while the window is confirmed mapped | `auto` |
| `STALL_RETRIES`         | Identical-frame hashes before restart (Chromium)                | `3` |
| `VLC_STALL_RETRIES`     | Identical-frame hashes before restart (VLC)                     | `20` |
| `OUTPUT_MISS_GRACE`     | Consecutive missed display polls before pausing an instance     | `3` |
| `WAYLAND_REROUTE_GRACE` | Seconds after each (re)launch the watchdog re-asserts labwc routing each tick (Wayland multi-output; `0` disables) | `60` |
| `WAYLAND_REROUTE_SETTLE_TICKS` | Extra labwc re-route nudges in the post-launch settle | `3` |
| `WAYLAND_REROUTE_SETTLE_INTERVAL` | Seconds between settle re-nudges | `4` |
| `WAYLAND_CURSOR_ROUTING` | Place fullscreen windows on their output by warping the pointer there before launch (`auto`/`true`/`false`; needs `wlrctl`) | `auto` |
| `WAYLAND_MAP_TIMEOUT` | Max seconds to wait for a Wayland window to map before launching the next instance | `25` |
| `WAYLAND_PLACEMENT_VERIFY` | Ground-truth each VLC instance's actual output via the compositor's wlr-foreign-toplevel protocol and restart one confirmed stuck on the wrong screen (`auto`/`true`/`false`) | `auto` |
| `WAYLAND_PLACEMENT_BAD_TICKS` | Consecutive ticks an instance must be confirmed on the wrong output before restarting it | `2` |
| `WAYLAND_NO_WINDOW_TICKS` | Consecutive ticks the placement probe must confirm a VLC instance has **no window on any output** (bare desktop showing) before restarting it | `4` |
| `SCREEN_DELAY`          | Seconds of runtime before freeze checks begin                   | `120` |
| `SCREEN_SAMPLE_MODE`    | `sample` (top-left 50%) or `full` frame                         | `sample` |
| `SCREEN_SAMPLE_BYTES`   | Byte-sampling fallback when image parsing fails                 | `524288` |
| `RESTART_WINDOW`        | Seconds the restart-rate ring buffer covers                     | `600` |
| `MAX_RESTARTS`          | Max restarts allowed within `RESTART_WINDOW` before non-blocking 5-min backoff | `10` |
| `CLEAN_RESET`           | Continuous healthy-run seconds that reset the restart history   | `600` |

### Memory guard, schedules & systemd limits
| Variable              | Description                                                                                             | Default |
| --------------------- | ------------------------------------------------------------------------------------------------------- | ------- |
| `INSTANCE_MAX_MEM_MB` | Restart an instance cleanly if its `/proc` process-tree RSS reaches or exceeds N MiB (`0` disables)     | `0` |
| `RESTART_SCHEDULE`    | Local 24h `HH:MM` for a clean daily recycle (e.g. `"04:00"`; instance 2 staggers +60 s; requires ≥300 s uptime; no storm-backoff penalty; blank = off) | *(blank)* |
| `DISPLAY_OFF_AT`      | Local 24h `HH:MM` to blank output(s) via `wlopm` (Wayland) or `xset dpms` (X11) (e.g. `"22:00"`)        | *(blank)* |
| `DISPLAY_ON_AT`       | Local 24h `HH:MM` to wake output(s) (e.g. `"07:00"`; both `DISPLAY_OFF_AT` and `DISPLAY_ON_AT` required) | *(blank)* |
| `SERVICE_MEMORY_MAX`  | Optional systemd `MemoryMax=` cap (e.g. `"2G"`); also writes `OOMPolicy=continue` on `--install`/`--update` | *(blank)* |

### Boot readiness
| Variable                 | Description                                                                  | Default |
| ------------------------ | ---------------------------------------------------------------------------- | ------- |
| `MIN_UPTIME_BEFORE_START`| Block until system uptime ≥ N seconds                                        | `60` |
| `GUI_SESSION_WAIT_TIMEOUT`| Max seconds to wait for a loginctl session to appear                        | `300` |
| `WAYLAND_READY_TIMEOUT`   | Max seconds to wait for `wayland-*` socket + compositor                     | `300` |
| `SESSION_READY_DELAY`    | Extra seconds to pause after session is up                                   | `0` |
| `SESSION_READY_CMD`      | Optional command to poll until it returns 0                                  | *(unset)* |
| `SESSION_READY_TIMEOUT`  | Max seconds to wait for `SESSION_READY_CMD` (0 = forever)                    | `0` |
| `WAIT_FOR_URL`           | `true` uses the Chromium waiting page and gates VLC `rtsp://` starts on a real stream probe | `true` |
| `WAIT_FOR_URL_TIMEOUT`   | Seconds to wait for VLC's initial URL probe (0 = forever for http)           | `0` |
| `WAIT_FOR_RTSP_TIMEOUT`  | Cap on the VLC `rtsp://` startup gate so one dead stream can't block the other instance's launch (`0` disables the gate — never "wait forever") | `60` |
| `CHROME_LAUNCH_DELAY`    | Seconds to sleep between spawning Chromium and resolving its main PID        | `3` |
| `CHROME_READY_DELAY`     | Seconds to sleep before looking up the main-browser PID                      | `2` |
| `VLC_LAUNCH_DELAY`       | Seconds to sleep between spawning VLC and resolving its PID                  | `3` |

### Profile / cache (Chromium)
| Variable                 | Description                                                                    | Default |
| ------------------------ | ------------------------------------------------------------------------------ | ------- |
| `PROFILE_ROOT`           | Profile parent dir (each chrome instance gets its own `chromium-N` subdir)     | `~/.local/share/kiosk-monitor` |
| `PROFILE_TMPFS`          | `true` stages profiles in RAM                                                  | `false` |
| `PROFILE_TMPFS_PATH`     | tmpfs profile root                                                             | `/dev/shm/kiosk-monitor` |
| `PROFILE_SYNC_BACK`      | `true` rsyncs the tmpfs profile back to disk on shutdown                       | `false` |
| `PROFILE_TMPFS_PURGE`    | `true` wipes the tmpfs profile on shutdown                                     | `false` |
| `PROFILE_ARCHIVE`        | Optional tar archive extracted into the profile before launch                  | *(unset)* |
| `PROFILE_SYNC_INTERVAL`  | Seconds between background tmpfs → disk syncs (0 disables)                     | `0` |

### Logging & paths
| Variable           | Description                                                                              | Default |
| ------------------ | ---------------------------------------------------------------------------------------- | ------- |
| `DEBUG`            | `true` enables verbose debug tracing (same as passing `--debug` to `--run`)              | `false` |
| `LOG`              | Watchdog log file path (stdout also flows to `journald`)                                 | `/dev/shm/kiosk.log` |
| `LOG_MAX_BYTES`    | Copy-truncate threshold in bytes for `$LOG` and `/tmp/kiosk-monitor-vlc-<id>.log` (`0` disables) | `2097152` |
| `LOG_ROTATE_KEEP`  | Keep `.1` rotated copy (`1`) or truncate in place without backup (`0`)                   | `1` |
| `STATE_FILE`       | Per-tick atomic runtime snapshot read by `--status` and `--status --json`                | `/dev/shm/kiosk-monitor.state` |
| `LOCK_FILE`        | `flock` lock file preventing duplicate watchdog instances                                | `/var/lock/kiosk-monitor.lock` |

## Runtime behaviour
- Logs go to stdout (`journald`) and `/dev/shm/kiosk.log` (override via `LOG=...`). Follow them live with `sudo kiosk-monitor --logs` or `journalctl -u kiosk-monitor -f`. Both `$LOG` and `/tmp/kiosk-monitor-vlc-<id>.log` are copy-truncated once they exceed `LOG_MAX_BYTES` (default 2 MiB), keeping a `.1` backup when `LOG_ROTATE_KEEP > 0`.
- Each Chromium instance runs with its own `--user-data-dir`, isolating cookies/session state. Chromium is launched with `--ozone-platform=wayland` on Wayland and `--ozone-platform=x11` on X11.
- VLC runs with `--intf=dummy` (no UI), `--fullscreen`, and a unique `--logfile` as a process fingerprint. For live-stream URLs the launcher appends `VLC_RTSP_HARDENING` flags (`--clock-jitter`, `--clock-synchro`, `--rtsp-tcp`, default `--network-caching`) ahead of `VLC_NETWORK_CACHING`/`VLC_EXTRA_ARGS` so operator overrides win.
- **Grey-screen / clock-loss on restreamed feeds:** a restreamed Frigate birdseye (go2rtc re-encode) delivers frames with an uneven cadence — during idle stretches it emits few/no frames, so VLC's PCR arrives "late", it grows `pts_delay` (default `--clock-jitter` window is 5000 ms), and once it gives up it loses the reference clock and stops painting, showing a solid grey until frames resume. The tell in `/tmp/kiosk-monitor-vlc-<id>.log` is repeated `ES_OUT_SET_(GROUP_)PCR is called too late (pts_delay increased to …)`, `buffer deadlock prevented`, and `no reference clock`. `VLC_RTSP_HARDENING` (on by default for live URLs) caps this with `--clock-jitter=0`, `--clock-synchro=0`, `--rtsp-tcp`, and a jitter buffer; the complete fix also sets Frigate 0.17+ `birdseye.idle_heartbeat_fps` (e.g. `1.0`) so the stream never goes silent.
- Window placement is computed from `wlr-randr --json` on Wayland or `xrandr --query` on X11: each instance launches at its output's top-left with that output's native resolution, and the compositor fullscreens it to the containing monitor. The output query is non-destructive — a transient `wlr-randr`/`xrandr` failure keeps the last-known-good output list rather than reading as "all displays gone" — and an instance is only paused after its display is missing for `OUTPUT_MISS_GRACE` consecutive polls, with a `/sys/class/drm` connector-status fallback as kernel ground truth.
- Managed `~/.config/labwc/rc.xml` updates are validated via Python's `xml.etree.ElementTree` before atomic install, with relayout-nudge comments appended at EOF after `</labwc_config>` so `<?xml ...?>` stays on line 1. Any previously corrupted managed `rc.xml` is automatically repaired on startup, `--update`, or reload, and any stale `labnag` overlay is dismissed.
- Freeze detection uses `grim -o <OUTPUT>` on Wayland and prefers `import -window root -crop` (ImageMagick) → `maim -g` → `xwd -root` on X11. Each instance is compared against its own monitor's pixels, so a freeze on one display never restarts the other. On X11 multi-monitor setups without ImageMagick or `maim` installed, the watchdog falls back to a whole-root hash and logs a debug hint.
- Chromium launches with merged `--enable-features=` / `--disable-features=` switches: kiosk-monitor parses `/etc/chromium.d/*`, `/etc/chromium-browser/default`, `/etc/chromium*/customizations/*`, `/etc/default/chromium*`, and `~/.config/chromium-flags.conf` (ignoring comments and binary files) for any feature lists already configured by the distro, combines them with its own additions, and emits one switch each. The merged enable list includes `OverlayScrollbar`, `AcceleratedVideoDecoder`, `AcceleratedVideoEncoder`, `AcceleratedVideoDecodeLinuxGL`, `AcceleratedVideoDecodeLinuxZeroCopyGL`, `VaapiVideoDecoder`, `VaapiVideoEncoder`, and `VaapiVideoDecodeLinuxGL`.
- Chromium also gets `--no-memcheck`, the kiosk-mode triplet (`--disable-background-timer-throttling`, `--disable-renderer-backgrounding`, `--disable-backgrounding-occluded-windows`), and `--autoplay-policy=no-user-gesture-required` unconditionally, plus `Translate`, `ChromeWhatsNewUI`, `IntensiveWakeUpThrottling`, `BackForwardCache`, `CalculateNativeWinOcclusion`, `GlobalVaapiLock`, `MediaSessionService`, and `HardwareMediaKeyHandling` in the merged disable list.
- When `NOTIFY_SOCKET` is set (e.g. if you add a `WatchdogSec=` drop-in), the main loop sends `systemd-notify WATCHDOG=1` every tick.
- Sending `SIGHUP` (via `sudo systemctl reload kiosk-monitor`) validates the updated config file in a subshell before stopping running instances, resets defaults cleanly, and relaunches.

## Waiting page
When a Chromium instance's configured URL isn't reachable at launch time, `kiosk-monitor` atomically writes `<PROFILE_ROOT>/chromium-<id>/kiosk-monitor-waiting-<id>.html` and points Chromium at that `file://` page instead of leaving the display blank or showing Chromium's error page. The page:
- shows the target URL prominently with a `"Waiting for target"` headline and a spinner;
- polls the target via `fetch(URL, { mode: 'no-cors', cache: 'no-store' })` every 3 seconds in the browser (no bash involved);
- navigates to the real URL the moment the target responds (any response — 200, 302, 401, 500 — all count).

While the instance is on the waiting page the watchdog **does not** count health-probe failures against `HEALTH_RETRIES` and **does not** run freeze detection against the (intentionally static) page. Once the URL probe succeeds the log records `target <URL> now reachable — waiting page will redirect`, re-probes `CHROME_VIA_JSMPEG=auto` if the cold-boot probe failed earlier, and resumes normal health + freeze supervision.

Set `WAIT_FOR_URL=false` to disable the Chromium waiting page and launch directly at the configured URL even when the initial health probe fails. When enabled, the waiting page is only used if the target fails the initial probe. If the URL is reachable, Chromium launches directly at it with no indirection.

VLC instances still block on the `wait_for_url_ready_instance` startup gate (bounded by `WAIT_FOR_RTSP_TIMEOUT` for `rtsp://` sources); only Chromium gets the visual waiting page.

## Cold-boot behaviour
The systemd unit is installed with the expectation that a freshly-booted Pi may take a minute or more before the desktop session is ready:
- `MIN_UPTIME_BEFORE_START=60` (config) — the script waits until system uptime reaches this before doing anything user-visible.
- `wait_for_display_ready` sits in a loop probing for a Wayland compositor (`labwc`, `sway`, `hyprland`, `river`, `weston`) or a reachable X11 DISPLAY, logging `Waiting for a graphical session…` once and `Still waiting for a graphical session (waited Ns)…` every 60 s.
- `TimeoutStartSec=infinity` on the unit — systemd never kills the service mid-wait, no matter how long the desktop takes.
- `Restart=always`, `RestartSec=5`, `StartLimitIntervalSec=0`, `StartLimitBurst=0` — if the desktop never arrives the service exits 1 after `WAYLAND_READY_TIMEOUT` seconds (default 300) and systemd restarts it 5 s later, forever.

## Manual run / debugging
```bash
sudo LOG=/tmp/kiosk.log /usr/local/bin/kiosk-monitor --run --debug
```
You can also point any subcommand at a scratch config without touching `/etc/kiosk-monitor/kiosk-monitor.conf`:
```bash
kiosk-monitor --config /tmp/test.conf --doctor
kiosk-monitor --config /tmp/test.conf --status --json
```
Press `Ctrl+C` to stop; systemd will relaunch if the service is enabled.

## systemd unit
`/etc/systemd/system/kiosk-monitor.service` (generated by `--install` / `--update`; the reference `kiosk-monitor.service` in the repo uses `<desktop-user>` / `/run/user/1000` placeholders rather than invalid `%i` template specifiers):
```ini
[Unit]
Description=Kiosk Monitor Watchdog (Chromium + VLC, dual-display)
Documentation=https://github.com/extremeshok/kiosk-monitor
After=network-online.target
Wants=network-online.target
StartLimitIntervalSec=0
StartLimitBurst=0

[Service]
Type=simple
User=<detected desktop user>
Environment=GUI_USER=<detected desktop user>
Environment=XDG_RUNTIME_DIR=/run/user/<uid>
Environment=WAYLAND_DISPLAY=wayland-0
EnvironmentFile=-/etc/kiosk-monitor/kiosk-monitor.conf
ExecStart=/usr/local/bin/kiosk-monitor --run
ExecStop=/bin/kill -s TERM $MAINPID
ExecReload=/bin/kill -s HUP $MAINPID
TimeoutStartSec=infinity
TimeoutStopSec=30
Restart=always
RestartSec=5
SyslogIdentifier=kiosk-monitor
StandardOutput=journal
StandardError=journal
SuccessExitStatus=0 130 143

[Install]
WantedBy=multi-user.target
WantedBy=graphical.target
```
When `SERVICE_MEMORY_MAX` is configured (e.g. `SERVICE_MEMORY_MAX="2G"`), `--install` and `--update` also emit `MemoryMax=2G` and `OOMPolicy=continue` under `[Service]`.

Reload after any manual edit: `sudo systemctl daemon-reload`.

If `tailscaled.service` is enabled on the host, `--install`/`--update` automatically add `Requires=tailscaled.service` and include it in the `After=` chain.

## Frigate Birdseye auto-fill & frameless mode
For Chromium instances pointed at Frigate's Birdseye (`/#birdseye`) or camera-group (`/?group=...`) views, `FRIGATE_BIRDSEYE_AUTO_FILL=true` generates a minimal Manifest V3 Chrome extension in `<PROFILE_ROOT>/chromium-<id>/frigate-helper/` (`fullscreen.css`, `frigate-helper.js`, `manifest.json`, and `force-jsmpeg.js` when JSMpeg bypass is active) that scales the grid and player canvas to fill the display. Set `FRIGATE_HIDE_CHROME=true` to also hide Frigate's sidebar, bottom statusbar, and top toolbar for a frameless edge-to-edge camera wall.

Because `frigate-helper/fullscreen.css` is regenerated on launch from `kiosk-monitor.conf`, tune sizing via `FRIGATE_BIRDSEYE_WIDTH`, `FRIGATE_BIRDSEYE_HEIGHT`, `FRIGATE_BIRDSEYE_MARGIN`, and `FRIGATE_HIDE_CHROME` (or point `FRIGATE_BIRDSEYE_EXTENSION_DIR` at a custom directory if needed) and reload with `sudo systemctl reload kiosk-monitor`.

## Example: freeze detection in action
```
2026-12-06 13:24:12 [1 chrome@HDMI-A-1] Launching Chromium on HDMI-A-1 (1920x1080+0+0) → http://frigate.local:5000/#birdseye
2026-12-06 13:24:55 [1 chrome@HDMI-A-1] Chromium main PID=17258
2026-12-06 13:34:31 [1 chrome@HDMI-A-1] screen unchanged 1/3
2026-12-06 13:35:01 [1 chrome@HDMI-A-1] screen unchanged 2/3
2026-12-06 13:35:32 [1 chrome@HDMI-A-1] screen unchanged 3/3
2026-12-06 13:35:32 [1 chrome@HDMI-A-1] screen appears frozen — restarting
```
