# Changelog

All notable changes to kiosk-monitor are recorded here. The format
follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/) and
the project uses [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [6.19.0] — 2027-01-01

### Added

- **Single-Pass YUV/Chroma Corrupt-Video Detection (`CORRUPT_DETECT`, `CORRUPT_RETRIES`)**:
  - Reuses the existing per-tick PPM capture inside `_capture_output_ppm` /
    `_analyze_ppm_frame` / `capture_output_frame` (keeping
    `capture_output_hash` stdout pure SHA-256 hex for compatibility) with a
    pure Python 3 stdlib adaptive odd-stride full-frame scanner handling both
    8-bit and ImageMagick Q16 16-bit P6 PPMs (~2–5 ms at 1080p/4K, ~24 KiB
    peak Python RAM).
  - Detects both dual-polarity YUV420p FIFO byte-offset desyncs (neon green +
    magenta/pink) and BT.601/BT.709 zero-buffer green screens using
    out-of-gamut clamping and 2×2-quadrant spread so natural lawns, stuck
    IR-cut cameras, single bad camera tiles, and UI/signage colors do not
    false-positive.
  - Scoped via `CORRUPT_DETECT=auto|true|false` (`auto` enables for VLC and
    active Frigate Chrome views, respecting mixed playlists and popup
    navigation) and `CORRUPT_RETRIES=3` (`0` disables); added both keys to
    the remote-config allowlist (now **41 keys**), `kiosk-monitor.conf.sample`,
    and the TUI Timing submenu.
  - Added non-blocking delayed relaunch (`INSTANCE_RELAUNCH_AT`, 3 s flush
    pause for VLC `rtsp://`/`rtsps://` corrupt recoveries) and escalating
    corrupt-restart cooldowns (`5 min → 15 min → 30 min`) to prevent
    bare-desktop restart storms on multi-viewport upstream desyncs.
  - Exposed `STATE_<id>_CORRUPT`, `corrupt-video` and `restarting` verdicts,
    `corrupt_count` in `--status`, `--status --json`, and the MQTT bridge
    state payload, `corrupt_detect`/`corrupt_retries` in `--status --json`
    `limits`, and the `corrupt_stream` `ALERT_WEBHOOK` event.
- **Companion Server-Side Frigate Watchdog (`contrib/frigate-birdseye-watchdog.sh`)**:
  - Added a hardened root/container-side watchdog for Frigate hosts serving
    `birdseye.restream: true` to multiple RTSP viewports (exact container-name
    matching, `0700` state dir with symlink checks, `flock`, 2-sample
    confirmation, 15-min cooldown, `--dry-run`, and default 3 s `s6-svc`
    `go2rtc` recycle with zero Frigate downtime or lost recordings).
  - Documented `/tmp/cache/birdseye` FIFO desync diagnosis and recovery in
    [`docs/frigate-kiosk-guide.md`](docs/frigate-kiosk-guide.md), and added
    `contrib/*.sh` to `bash -n` and `shellcheck` in CI workflows.

### Fixed

- **Skip `HEALTH_RTSP` `ffprobe` when Wayland confirms the VLC window is mapped**:
  - `health_check_instance` now skips invoking `ffprobe` when
    `INSTANCE_WINDOW_ABSENT[$id]` is `"no"` (unless explicitly forced by
    `wait_for_url_ready_instance`), removing redundant RTSP sessions every
    tick and fixing a latent bug where mapped probe failures prevented
    `INSTANCE_HEALTHY_SINCE` / `CLEAN_RESET` from arming.
- **Fix `_doctor_check_frigate` blind spot on VLC-only Birdseye rigs**:
  - VLC-only kiosks targeting `rtsp*://<host>[:port]/birdseye` now probe the
    Frigate HTTP API for version, `idle_heartbeat_fps`, and multi-viewport
    FIFO desync guidance.
- **Fix X11 `maim` capture tempfile permissions under root**:
  - Stream `maim -f ppm` to stdout instead of passing a root-owned `0600`
    tempfile path, preventing `EACCES` under Debian 13 `fs.protected_regular=2`.
- **Harden alert webhook config escaping, state parsing & symlink checks**:
  - Strip C0/DEL control characters in `_curl_cfg_escape` and sanitize
    `event`/`msg` in `_send_alert_webhook`; preserve `ALERT_LAST_SENT` across
    remote-cache reloads; harden `_state_get` against `=` truncation; add
    symlink guards when reading `STATE_FILE` in `--status` and `--status --json`;
    fix cold-boot `INSTANCE_IS_FRIGATE` latching for non-birdseye Frigate URLs.
- **CI**: Merged Dependabot PRs #9 (`actions/upload-pages-artifact` 5.0.1) and
  #10 (`softprops/action-gh-release` 3.1.1).

## [6.18.0] — 2026-12-06

### Added

- **Direct CLI Remote Control & Live Screenshots (`--display`, `--next`, `--navigate`, `--screenshot`)**:
  - `--display on|off`: toggles display power immediately via the running
    watchdog (`display_on`/`display_off` queued with `SIGUSR1` wakeup so
    manual overrides cooperate cleanly with `DISPLAY_OFF_AT`/`DISPLAY_ON_AT`),
    or falls back directly to `wlopm --on/--off` (Wayland) /
    `xset dpms force on/off` (X11) when the watchdog is stopped.
  - `--next [1|2|all]`: advances active Chromium playlists immediately via
    loopback Chrome DevTools Protocol (default `1`; exits non-zero if the
    watchdog is not running).
  - `--navigate [1|2] URL [--duration SEC]`: navigates an active Chromium
    display in-place via loopback CDP with an optional `1..86400` s timed
    popup that returns automatically to the previous URL; enables
    loopback-only CDP on demand (`_INSTANCE_CLI_CDP`) if a single-URL
    Chromium instance lacked `DevToolsActivePort`.
  - `--screenshot [1|2] [-o PATH | --output PATH]`: captures a live PNG of
    the connected output via `grim` (Wayland) or `import`/`maim` output crop
    (X11) and prints the saved path (default
    `/tmp/kiosk-monitor-screen-<id>.png`).
  - Added `STATE_PID` emission in `write_runtime_state()` and watchdog PID
    resolution (`_find_watchdog_pid()` with `systemctl MainPID`/`pgrep`
    fallback), making all four subcommands scriptable from SSH, `cron`, Home
    Assistant `shell_command`, or Stream Deck without needing MQTT.
- **Alert Webhooks (`ALERT_WEBHOOK_*`, local-only)**:
  - Added non-blocking, per-`(instance, event)` rate-limited fault
    notifications with 5 local-only config knobs: `ALERT_WEBHOOK_URL`,
    `ALERT_WEBHOOK_FORMAT` (`auto` | `json` | `ntfy` | `discord` | `slack`),
    `ALERT_WEBHOOK_AUTH_FILE`, `ALERT_COOLDOWN` (default `900` s; `0`
    disables), and `ALERT_WEBHOOK_ALLOW_INSECURE_HTTP` (default `false`).
  - Auto-detects `ntfy` (`ntfy.sh` or `/ntfy` path with `Title`/`Priority`/
    `Tags` headers), `discord` (`discord(app).com/api/webhooks`), `slack`
    (`hooks.slack.com`), or structured generic `json` payloads (`source`,
    `version`, `host`, `timestamp`, `instance`, `mode`, `output`, `event`,
    `message`), firing asynchronously on restart-storm `backoff`, `oom`
    restarts, sustained `output_disconnected`, `no_window`, `dead_rtsp`, and
    pixel `freeze` restarts.
  - Added redacted `alerts` reporting in `--status` and `--status --json`,
    `_doctor_check_alerts()` in `--doctor` (URL hygiene +
    `ALERT_WEBHOOK_AUTH_FILE` readability and `0600` check), an **Alerts
    (Webhook)** submenu in `sudo kiosk-monitor` (`--configure`), and an
    **Alert Webhooks** card in the GitHub Pages Config & Install Builder.
- **Stable Versionless `.deb` Release Asset**:
  - Updated `.github/workflows/release.yml` to publish a versionless
    `kiosk-monitor-all.deb` asset alongside `kiosk-monitor-<tag>-all.deb`
    (both verified in `SHA256SUMS`), enabling stable
    `releases/latest/download/kiosk-monitor-all.deb` install commands across
    [`README.md`](README.md), [`docs/cloud-init.md`](docs/cloud-init.md), and
    [`site/index.html`](site/index.html).
- **Refreshed `v6.18.0` TUI Screenshots, Demo GIF, Man Page & Tests**:
  - Regenerated authentic Raspberry Pi OS trixie (`labwc` + `lxterminal` +
    `whiptail`) screenshots (`docs/media/main-menu.png`, `service-menu.png`,
    `instance-edit.png`, `frigate-menu.png`) and
    `docs/media/kiosk-monitor-demo.gif` from `v6.18.0` using a clean
    placeholder config, and updated [`docs/media/README.md`](docs/media/README.md)
    for the current 17-entry main menu layout.
  - Synced `kiosk-monitor.conf.sample`, `kiosk-monitor.bash-completion`,
    `packaging/kiosk-monitor.1`, and `usage()`, and added offline test
    coverage (`tests/test_v618_cli_alerts.sh`).

### Fixed

- **GitHub Pages Mobile & Desktop Layout (`site/index.html`)**:
  - Fixed horizontal overflow on mobile viewports (`390×844`) across hero
    and responsive grids (`minmax(0, 1fr)` and `min-width: 0`) with a
    horizontally scrollable hero quick-install command pill and stacked
    full-width Copy button.
  - Fixed mobile Config Builder output-tab clipping by tightening tab labels
    (`1. Quick Install`, `2. Config`, `3. cloud-init`) with wrapping on
    narrow viewports.
  - Balanced the Guides grid with an 8th card (**Remote Control CLI & Alert
    Webhooks**) in a responsive `4` / `2` / `1` column grid (zero orphan
    cards) and removed lazy loading from the TUI demo GIF.
  - Kept all 5 desktop hero CTAs and the Config Builder output toolbar on
    single rows (`1440×900` and `1280×800`), prevented code-viewport
    horizontal overflow, and added `scroll-margin-top` so section anchor
    jumps clear the sticky topbar.

### Security

- **Hard-denied `ALERT_*` keys in remote fleet config**: All 5 `ALERT_*`
  variables are local-only and rejected by `_parse_remote_config()` /
  `_apply_remote_parsed_file()` (both `KEY=VALUE` and JSON overlays),
  preventing remote payloads from redirecting alerts or leaking host
  telemetry.
- **No-redirect auth & HTTPS enforcement for alert webhooks**:
  `ALERT_WEBHOOK_URL` enforces HTTPS by default (`--proto =https
  --proto-redir =https`), never inherits `IGNORE_TLS_ERRORS=true`, sends
  both the webhook URL and `ALERT_WEBHOOK_AUTH_FILE` headers via `curl -K -`
  stdin rather than process `argv`, and disables HTTP redirects
  (`--max-redirs 0`) whenever `ALERT_WEBHOOK_AUTH_FILE` is configured.
- **Symlink-safe `0600` screenshots**: `--screenshot` refuses symlinked or
  directory output paths and writes atomically through a `0600` temporary
  file (`umask 077 && mktemp` + `mv -f`).
- **Isolated local CLI command queue (`kiosk-monitor-cli.cmd`)**: Local
  `--display`, `--next`, and `--navigate` commands queue under `flock` into
  a dedicated `0600` `kiosk-monitor-cli.cmd` file separate from
  `kiosk-monitor-mqtt.cmd`, allowing local CLI control even when
  `MQTT_HOST=""` or `MQTT_ALLOW_COMMANDS=false` without relaxing
  `MQTT_ALLOW_COMMANDS` / `MQTT_NAVIGATE_ALLOWED_HOSTS` checks on MQTT
  commands. `--navigate` validates `http://`/`https://` schemes and rejects
  unsafe URLs (`file://`, `javascript:`, `chrome://`, `data:`, control
  characters, leading `-`) and out-of-range durations.

## [6.17.0] — 2026-12-06

### Added

- **Home Assistant MQTT Auto-Discovery & Remote Control (`MQTT_*`)**:
  - Added a built-in pure Python 3 stdlib MQTT 3.1.1 bridge (zero extra
    `pip`/`apt` dependencies; completely disabled with no background process
    or sockets when `MQTT_HOST` is blank) with 13 local-only configuration
    knobs: `MQTT_HOST`, `MQTT_PORT` (defaults to `1883`, auto-switching to
    `8883` when `MQTT_TLS=true` and unset/default), `MQTT_TLS`,
    `MQTT_TLS_INSECURE`, `MQTT_USER`, `MQTT_PASSWORD`, `MQTT_PASSWORD_FILE`
    (supports both raw password files and `MQTT_USER=`/`MQTT_PASSWORD=`
    key-value format), `MQTT_TOPIC_PREFIX`, `MQTT_DISCOVERY_PREFIX` (default
    `homeassistant`; blank disables auto-discovery), `MQTT_NODE_ID` (defaults
    to sanitized `hostname -s`), `MQTT_ALLOW_COMMANDS`, `MQTT_ALLOW_NAVIGATE`,
    and `MQTT_NAVIGATE_ALLOWED_HOSTS`.
  - Publishes retained Home Assistant MQTT Auto-Discovery payloads under
    device `kiosk-monitor (<node_id>)` with LWT `availability`
    (`online`/`offline`): per-display Status and Memory (`MiB`) sensors, a
    Display Power switch (`wlopm` on Wayland, `xset dpms` on X11, cooperating
    cleanly with `DISPLAY_OFF_AT`/`DISPLAY_ON_AT` schedule boundaries without
    false freeze/disconnect alarms), Restart Display 1/2 buttons, and Next
    Slide 1/2 buttons when `URL_LIST`/`URL_LIST_2` is configured.
  - Added remote `cmd/navigate` support over loopback-only Chrome DevTools
    Protocol (accepting either a plain `http(s)://` URL or JSON
    `{"instance", "url", "duration"}`, clamped `0..86400` s) for doorbell and
    person-detection live camera popups with automatic return to the previous
    dashboard URL (preserving the original return URL across overlapping timed
    popups).
  - Added `SIGUSR1` interruptible watchdog wakeup for sub-second MQTT command
    execution, `mqtt` telemetry in `--status` and `--status --json`,
    `_doctor_check_mqtt` (TCP/TLS broker reachability, `MQTT_PASSWORD_FILE`
    permissions, inline password permission warning, and Wayland `wlopm`
    check) in `--doctor`, and a **Home Assistant / MQTT** TUI submenu in
    `sudo kiosk-monitor` (plus optional MQTT prompts in the Home Assistant
    Quick-Start preset).
- **Interactive GitHub Pages Config & Install Builder (`https://extremeshok.github.io/kiosk-monitor/`)**:
  - Added a self-contained static site (`site/index.html`, `site/sitemap.xml`,
    `site/robots.txt`) deployed via `.github/workflows/pages.yml` with all 10
    one-click presets (including automatic UniFi Protect
    `rtsps://:7441/?enableSrtp` to `rtsp://:7447/` conversion), single/dual
    HDMI controls, Frigate NVR helpers, Home Assistant MQTT settings, and
    Fleet Remote Config — generating ready-to-copy `curl | sudo bash`
    commands, `.deb` install commands, `/etc/kiosk-monitor/kiosk-monitor.conf`,
    and Raspberry Pi Imager `cloud-init` `user-data`.
- **Debian / Raspberry Pi OS `.deb` Package & Man Page**:
  - Added `packaging/build-deb.sh` and `packaging/kiosk-monitor.1` (installed
    to `/usr/share/man/man1/kiosk-monitor.1.gz`) producing `Architecture: all`
    `.deb` packages with `/usr/local/bin/kiosk-monitor`,
    `/etc/kiosk-monitor/kiosk-monitor.conf.sample`,
    `/etc/bash_completion.d/kiosk-monitor`, docs, and safe
    `postinst`/`prerm`/`postrm` maintainer scripts that preserve user
    configuration until `purge`.
  - Updated `.github/workflows/release.yml` and `.github/workflows/shellcheck.yml`
    to lint `packaging/build-deb.sh`, verify `.deb` builds in CI, include
    `kiosk-monitor-<tag>-all.deb` in `SHA256SUMS`, and attach it to GitHub
    Releases.
- **Zero-SSH Raspberry Pi Imager & `cloud-init` Provisioning Guide**:
  - Added [`docs/cloud-init.md`](docs/cloud-init.md) covering Raspberry Pi OS
    trixie NoCloud `user-data` merging, pinned `.deb` vs. upstream installs,
    Desktop Autologin (`B4`), standalone Wi-Fi `network-config`, and four
    ready-to-paste templates (Frigate NVR + authenticated HTTPS `:8971`, Home
    Assistant wall panel, Dual-HDMI RTSP wall, and `{hostname}` Fleet Remote
    Config).
- **Documentation & Tests**:
  - Updated [`README.md`](README.md) and
    [`docs/home-assistant-guide.md`](docs/home-assistant-guide.md) (promoting
    zero-YAML Home Assistant MQTT Auto-Discovery with ready-to-paste motion
    display-power and doorbell live-camera popup automations) and added
    offline MQTT test coverage (`tests/test_mqtt.sh`).

### Security

- **Hard-denied `MQTT_*` keys in remote fleet config**: All 13 `MQTT_*`
  variables are local-only and rejected by `_parse_remote_config()`,
  preventing remote config payloads from redirecting broker connections or
  enabling remote commands/navigation.
- **Unprivileged MQTT bridge & `0600` credential handoff**: The MQTT bridge
  runs unprivileged as `GUI_USER` with FD `200>&-` closed, reads credentials
  from a `0600` JSON file that is unlinked immediately on startup (never
  exposed in process `argv`), queues validated commands under `flock` into a
  `0600` command file, masks `MQTT_PASSWORD` as `"***"` in `--status --json`,
  and enforces mode `0640` (`root:<GUI_USER>`) on
  `/etc/kiosk-monitor/kiosk-monitor.conf` whenever `MQTT_PASSWORD` or
  `FRIGATE_PASSWORD` is written inline by `--reconfig` or the TUI.
- **Strict remote `cmd/navigate` validation & loopback-only CDP**: Remote
  navigation accepts only `http://` and `https://` URLs (rejecting `file://`,
  `javascript:`, `chrome://`, `data:`, control characters, and leading `-`),
  supports an optional exact hostname/IP allowlist
  (`MQTT_NAVIGATE_ALLOWED_HOSTS`), and binds Chromium's internal DevTools
  socket strictly to `127.0.0.1` without `--remote-allow-origins=*` (omitted
  entirely when `MQTT_ALLOW_COMMANDS=false` or `MQTT_ALLOW_NAVIGATE=false`).

## [6.16.0] — 2026-12-06

### Added

- **Multi-URL / Dashboard Playlist Rotation (`URL_LIST`, `URL_ROTATE_INTERVAL`, `URL_LIST_2`, `URL_ROTATE_INTERVAL_2`)**:
  - Added per-instance pipe-delimited (`|`) playlist URLs (also honoring
    `URL_LIST2` / `URL_ROTATE_INTERVAL2` aliases) that rotate Chromium slides
    in-place via loopback-only Chrome DevTools Protocol (`Page.navigate`)
    using a pure Python 3 stdlib RFC-6455 WebSocket client
    (`_chrome_cdp_navigate()` reading `<PROFILE_ROOT>/chromium-<id>/DevToolsActivePort`, 5 s
    timeout, zero browser restarts, zero extra `pip`/`apt` dependencies).
  - Decoupled watchdog main-loop wakeups (`min(next_health_due,
    next_rotate_due, next_remote_due)`) so playlist intervals fire on time
    without accelerating `grim` or `ffprobe` health checks.
  - Pre-probes candidate slides via `health_check_instance()` to skip
    temporarily unreachable targets (trying alternate slides at launch before
    falling back to the waiting page, holding the current view if all slides
    are down), resets pixel-freeze counters cleanly on each transition, falls
    back to a clean restart if CDP navigation fails, scopes Frigate extension
    injection strictly to verified Frigate origins in mixed playlists,
    surfaces `active_url`, `playlist_index`, and `playlist_total` in
    `--status` and `--status --json`, and warns in `--doctor` when
    `URL_ROTATE_INTERVAL > HEALTH_INTERVAL * STALL_RETRIES`.
- **Safe Pull-Based Remote Config Sync (`REMOTE_CONFIG_URL`, `REMOTE_CONFIG_INTERVAL`, `REMOTE_CONFIG_AUTH_FILE`, `REMOTE_CONFIG_SHA256`, `REMOTE_CONFIG_ALLOW_INSECURE_HTTP`)**:
  - Added a local-only fleet sync control plane supporting `{hostname}`
    expansion (sanitized from `hostname -s`), conditional polling with
    `ETag`/`If-None-Match` and `Last-Modified`/`If-Modified-Since`
    (`304 Not Modified` no-op), canonical SHA-256 deduplication of effective
    allowlisted settings to prevent unnecessary display reloads, subshell
    `validate_runtime_config()` pre-validation before rollout, atomic `0600`
    cache storage in `${PROFILE_PERSIST_ROOT}/remote-config.{cache,etag,meta}`,
    and offline cold-boot fallback to the cached snapshot.
  - Added strict Python 3 stdlib parser (`_parse_remote_config()`) accepting
    flat `KEY=VALUE` literal syntax or flat JSON objects (max 64 KiB, UTF-8,
    no NUL bytes), enforcing a 39-key display/playlist/timing allowlist, and
    reporting sync status in `--status`, `--status --json`, and `--doctor`.
- **Unified Multi-NVR `--discover-streams` & `--doctor` Diagnostics**:
  - Added `--api-key`, `--api-key-file`, and `UNIFI_PROTECT_API_KEY` support
    to `--discover-streams`.
  - Expanded `--discover-streams` auto-probe across **standalone go2rtc**
    (`/api/streams` + `/api/config` parsing live `rtsp.listen` and
    `api.base_path`, printing RTSP URLs alongside `stream.html` single-camera
    and auto-sized multi-camera WebRTC/MSE grid URLs), **MediaMTX**
    (`/v3/paths/list` + `/v3/config/global/get` printing RTSP, WebRTC kiosk
    `?controls=false&muted=true&autoplay=true`, HLS fallback, and a `:9997`
    `api: yes` hint), **Viseron** (`/api/v1/cameras` printing `/live` and
    camera IDs), and **UniFi Protect Integration API**
    (`/proxy/protect/integration/v1/cameras` + `/rtsps-stream` printing raw
    `rtsps://` and VLC-ready `rtsp://<host>:7447/<token>` URLs).
  - Added `--doctor` `[warn]` hint when a `MODE=vlc` URL uses UniFi Protect's
    `rtsps://...:7441/...?enableSrtp` format, explaining how to convert it to
    plain `rtsp://<host>:7447/<token>`.
- **Authenticated WebUI Reachability & Static Signage Support**:
  - Added `HEALTH_ACCEPT_AUTH_REQUIRED` (default `true`) so HTTP `401` and
    `403` responses count as reachable during `MODE=chrome` HTTP health
    checks, supporting authenticated NVR and dashboard WebUIs (UniFi Protect,
    Blue Iris UI3, Scrypted, Viseron, Grafana).
  - Enabled `STALL_RETRIES=0` and `VLC_STALL_RETRIES=0` to cleanly disable
    pixel-freeze restarts for static signage posters and low-change views.
- **TUI Quick-Start Presets & Interactive `--install` Onboarding**:
  - Added **Quick-Start Presets** (`_tui_presets_menu()`) to `sudo kiosk-monitor`
    (`--configure`) with 10 templates (Frigate NVR, Home Assistant, UniFi
    Protect Live View / RTSP with automatic `rtsps://:7441?enableSrtp`
    normalization, go2rtc Multi-Camera Grid / RTSP, MediaMTX WebRTC / RTSP,
    Blue Iris UI3, Viseron / Scrypted NVR, Grafana / Uptime Kuma NOC TV,
    Rotating Signage Playlist, and Remote-Managed Fleet Kiosk), alongside TUI
    editors for playlists and remote config sync.
  - Interactive TTY `--install` invocations without `--url`/`--url2` (and
    without existing config, `--no-start`, or `--no-interactive`) now offer
    to open `--configure` right after install; piped and automated installs
    stay non-interactive (added `--no-interactive` option).
- **Documentation**:
  - Added [`docs/unifi-protect-guide.md`](docs/unifi-protect-guide.md),
    [`docs/nvr-guide.md`](docs/nvr-guide.md), and
    [`docs/remote-config-signage.md`](docs/remote-config-signage.md), and
    updated [`README.md`](README.md) and [`docs/recipes.md`](docs/recipes.md).

### Changed

- Tightened `is_frigate_url()` so direct heuristic matching covers only
  unmistakable Frigate Birdseye patterns (`/#birdseye`, `/?birdseye`,
  `/?group=birdseye`); weak candidates (`?group=*`, `*frigate*`, `*:5000`,
  `*:8971`) now require cached unauthenticated origin verification against
  Frigate's API (`/api/auth/first_time_login`, `/api/version`, `/api/config`)
  so Blue Iris UI3 (`ui3.htm?group=...`), Grafana, and other `:5000`/`:8971`
  apps never receive Frigate extension injection or credential POSTs.
- Synced `kiosk-monitor.conf.sample`, `kiosk-monitor.bash-completion`,
  `usage()`, `reset_config_defaults()`, `normalize_config_values()`,
  `write_effective_config_file()`, `--status`, `--status --json`, and
  `--doctor` with all `6.16.0` keys and flags.

### Fixed

- Fixed `_frigate_api_get()` so explicitly empty credentials never fall back
  to `FRIGATE_USER`/`FRIGATE_PASSWORD` during unauthenticated origin probes.
- Fixed `normalize_config_values()` and `instance_runtime_verdict()` so
  `STALL_RETRIES=0` and `VLC_STALL_RETRIES=0` are preserved instead of
  clamped to `1` and never report false `stalling` verdicts in `--status`.
- Fixed authenticated NVR and dashboard WebUIs returning HTTP `401`/`403` to
  unauthenticated `curl` health probes from restart-looping Chromium while
  holding a live browser session.

### Security

- **Zero-shell-execution remote config boundary**: Remote payloads are never
  Bash-`source`d or `eval`'d and never write to root-owned
  `/etc/kiosk-monitor/kiosk-monitor.conf`. `_parse_remote_config()` hard-denies
  all keys outside the 39-key allowlist (blocking `SESSION_READY_CMD`,
  `CHROMIUM_BIN`, `VLC_BIN`, `CHROME_EXTRA_ARGS`, `VLC_EXTRA_ARGS`,
  `BASE_URL`, `INSTALL_DIR`, `SERVICE_*`, `GUI_USER`, `PROFILE_*`,
  `FRIGATE_USER`/`PASSWORD`/`CREDENTIALS_FILE`/`MATCH_PATTERN`/`EXTENSION_DIR`,
  `IGNORE_TLS_ERRORS`, `DEVTOOLS_*`, `LOG`, `LOCK_FILE`, `STATE_FILE`, and
  `REMOTE_CONFIG_*`), rejects shell expansions (`$(`, `${`, backticks) and
  unquoted metacharacters, enforces strict URL schemes (`http(s)://` for
  Chrome; `rtsp(s)/rtmp(s)/http(s)/udp://` for VLC; blocks `file://`,
  `javascript:`, `chrome://`, `data:`, control chars, and leading `-`),
  defaults to HTTPS-only (`--proto =https --proto-redir =https`, never
  inheriting `IGNORE_TLS_ERRORS=true`), and supports `REMOTE_CONFIG_SHA256`
  digest pinning plus stdin-passed `REMOTE_CONFIG_AUTH_FILE`.
- **Loopback-only internal CDP**: Automatic playlist rotation launches
  Chromium with `--remote-debugging-port=0 --remote-debugging-address=127.0.0.1`
  without `--remote-allow-origins=*`, and the Python stdlib WebSocket client
  omits the `Origin` header so untrusted page scripts cannot hijack localhost
  CDP.
- **URL credential redaction & CLI argument hygiene**: Added
  `_redact_url_credentials()`, `_redact_url_list()`, and `_url_is_safe_arg()`
  to redact `user:pass@` userinfo and sensitive query parameters (`api_key`,
  `token`, `password`, `secret`, etc.) across watchdog logs, waiting-page
  HTML, `STATE_FILE`, `--status`, `--status --json`, and `--doctor`, pass
  `--` before URLs in `curl`, `ffprobe`, Chromium, and VLC, and send
  `--discover-streams` API keys and Basic Auth headers strictly via
  `curl -K -` stdin rather than process argv.

## [6.15.0] — 2026-12-06

### Added

- **Frigate 0.14–0.18.x integration and authenticated HTTPS (`:8971`)**:
  - Added `FRIGATE_USER`, `FRIGATE_PASSWORD`, `FRIGATE_CREDENTIALS_FILE`
    (mode `0600` key=value file), and `IGNORE_TLS_ERRORS` (passes
    `--ignore-certificate-errors` to Chromium and `-k` to `curl` probes)
    across health checks, `CHROME_VIA_JSMPEG=auto` probing,
    `--discover-streams`, and `--doctor`.
  - Added browser `/login` auto-login in `frigate-helper.js` (`POST /api/login`
    with `X-CSRF-TOKEN: 1`) that redirects directly back to the configured
    `URL` (preserving `/#birdseye` and `/?group=...`), capped at 3 retries per
    5 minutes in `sessionStorage` to avoid Frigate's login rate limit, with
    `0700`/`0600` extension permissions when credentials are set.
  - Added `FRIGATE_HIDE_CHROME` (default `false`) for edge-to-edge frameless
    wall monitors — hides Frigate's desktop sidebar, bottom statusbar, and
    dedicated-view Back/PiP toolbar, and zeroes out auto-fill margins.
  - Added `FRIGATE_DARK_MODE="System"`, `FRIGATE_BIRDSEYE_AUTO_FILL` layout
    support for both dedicated `/#birdseye` (`#player-container`) and
    camera-group `/?group=...` (`.react-grid-layout.grid-layout`) views,
    `/?group=birdseye` smart-default matching, and per-instance extension
    scoping so a non-Frigate second Chrome display is never modified.
  - Extended `--discover-streams` with `--user`, `--password`, and
    `--insecure` (`-k`), `/api/version` detection, **Frigate WebUI view**
    discovery (`/#birdseye`, `/?group=<Name>`, `/#<camera>`), and a
    `birdseye.idle_heartbeat_fps: 1.0` tip (Frigate 0.17+) when `0`. The TUI
    Discover Streams flow now lets operators assign either a WebUI view
    (`MODE=chrome`) or an RTSP stream (`MODE=vlc`).
  - Added `_doctor_check_frigate()` to `--doctor`: live Frigate version and
    config summary, URL trap warnings (`/?Birdseye`, `/#Birdseye`, `/birdseye`)
    with discovered group names, HTTP 401 and TLS error diagnostics, Frigate
    0.17+ camera-restricted role warning on Birdseye, `idle_heartbeat_fps=0`
    warning with VLC RTSP birdseye, on-disk `manifest.json` drift detection,
    and world-readable config warning when `FRIGATE_PASSWORD` is stored inline.
- **Memory-leak protection, scheduled recycles, and display blanking**:
  - `INSTANCE_MAX_MEM_MB` (default `0`): sums each instance's `/proc`
    process-tree RSS every watchdog tick and cleanly restarts only the leaking
    instance before kernel OOM can hang SSH or kill the second display; live
    RSS is reported in `--status` and `--status --json`.
  - `SERVICE_MEMORY_MAX` (default blank): writes systemd `MemoryMax=` and
    `OOMPolicy=continue` into the generated unit on `--install`/`--update`.
  - `RESTART_SCHEDULE` (default blank): local 24h `HH:MM` clean daily recycle
    (requires ≥300 s uptime, staggers instance 2 by +60 s, does not count
    against restart-storm backoff).
  - `DISPLAY_OFF_AT` / `DISPLAY_ON_AT` (default blank): scheduled display
    power-off and wake via `wlopm --off/--on <OUTPUT>` on Wayland or
    `xset dpms force off/on` on X11; suppresses false output-miss, no-window,
    and freeze alarms while blanked (`display-off` verdict) and restores power
    on service exit.
  - `systemd-notify WATCHDOG=1` heartbeat in the main loop when `NOTIFY_SOCKET`
    is set.
- **Chromium configuration & hardware-decode updates**:
  - `CHROME_EXTRA_ARGS` (extra raw flags appended last) and `CHROME_SCALE`
    (`--force-device-scale-factor`).
  - Unconditional `--no-memcheck` (suppresses RPi Chromium's blocking zenity
    low-memory dialog on ≤512 MB boards) and modern `AcceleratedVideoDecoder`,
    `AcceleratedVideoEncoder`, `AcceleratedVideoDecodeLinuxGL`, and
    `AcceleratedVideoDecodeLinuxZeroCopyGL` feature flags alongside legacy
    VAAPI names.
- **CLI, observability, TUI, and CI**:
  - `kiosk-monitor --status --json` for machine-readable output (masks
    `FRIGATE_PASSWORD` as `***`).
  - Global `--config PATH` and `--debug` CLI pre-pass (accepted before or
    after any subcommand).
  - Automatic copy-truncate log rotation on `/tmp/kiosk-monitor-vlc-<id>.log`
    using `LOG_MAX_BYTES` / `LOG_ROTATE_KEEP`.
  - Additional `--doctor` checks: `~/.config/labwc/rc.xml` XML validation,
    branded `google-chrome` warning (`--load-extension` removed in Chrome 137+),
    `wlopm` check when blanking is configured, X11 dual-display
    `wmctrl`/`import`/`maim` checks, and `no-window` reporting.
  - TUI additions: `GUI_USER` menu item, Frigate auth / frameless chrome /
    `System` dark mode, memory/schedule/display-blanking controls, and
    terminal-fit dialog sizing with `--scrolltext`.
  - CI checks for `shellcheck` on `tests/*.sh`, `bash -n` on
    `kiosk-monitor.conf.sample`, embedded Python AST syntax verification, and
    a `verify` gate in `.github/workflows/release.yml` before uploading release
    assets; bumped `actions/checkout` to `v7.0.1` and
    `softprops/action-gh-release` to `v3.0.5`.

### Changed

- Default `URL` updated to `http://frigate.local:5000/#birdseye`; `README.md`,
  `docs/frigate-kiosk-guide.md`, `kiosk-monitor.conf.sample`, `usage()`, and
  `kiosk-monitor.bash-completion` synced with all current flags and options.
- Frigate theme persistence now writes valid JSON
  (`{"theme":"dark"|"light"|"system","colorScheme":"theme-..."}`) to
  `localStorage["frigate-ui-theme"]`, matching Frigate 0.14–0.18+'s
  `ThemeProvider`.
- Cold-boot `CHROME_VIA_JSMPEG=auto` recovery: when the startup `/api/config`
  probe fails before the network or Frigate is up, the watchdog now re-probes
  on first target reachability and relaunches immediately with
  `force-jsmpeg.js` if `birdseye.restream: true`, rather than remaining latched
  off until an MSE freeze occurs.
- `force-jsmpeg.js` anchors `/api/config` matching so subpaths such as
  `/api/config/save` are untouched and preserves `XMLHttpRequest` readyState
  constants (`UNSENT`–`DONE`).
- Restart-storm backoff is now non-blocking per instance
  (`INSTANCE_BACKOFF_UNTIL`, surfaced as `backoff` in `--status`) instead of
  blocking the watchdog loop with `sleep 300`, so a flapping display never
  stalls supervision of the second display.
- `DEVTOOLS_REMOTE_PORT` automatically offsets per instance (`port + id - 1`)
  in dual-Chrome setups so both instances do not collide on one debugging port.
- `write_waiting_page()` writes atomically inside the instance profile
  directory (avoiding Debian 13 `fs.protected_regular=2` conflicts in `/tmp`)
  and escapes `</` in embedded URLs.
- `write_effective_config_file()` sets mode `0640` on `kiosk-monitor.conf`
  when `FRIGATE_PASSWORD` is configured.
- `ensure_apt_dependencies()` gates X11 helper packages (`x11-apps`,
  `x11-xserver-utils`, `wmctrl`) on X11 hosts so stock Wayland trixie installs
  do not pull unnecessary X11 packages.
- Deferred `main_init()` to `--run`, `--doctor`, and `--status` so
  non-runtime commands (`--version`, `--help`, `--configure`, `--reconfig`) are
  not aborted by an invalid `MODE` or `MODE2`.

### Fixed

- **labwc `rc.xml` XML corruption and `labnag` error banner** (surfaced on
  labwc 0.9.3+ / 0.20.2): `reload_labwc_window_rules()` previously prepended
  `<!-- kiosk-monitor: relayout-nudge: ... -->` to line 1 ahead of
  `<?xml version="1.0" encoding="UTF-8"?>`, causing libxml2 to reject
  `~/.config/labwc/rc.xml` and discard all kiosk window rules. Relayout-nudge
  comments are now appended at EOF after `</labwc_config>`, validated via
  Python's `xml.etree.ElementTree`, and installed atomically; already-broken
  managed `rc.xml` files auto-heal on startup, `--update`, and reload,
  dismissing stale `labnag` overlays. Also fixed root-run `0600` temp-file
  permissions in `ensure_labwc_window_rules()`.
- **labwc `skipTaskbar="yes"` blinding `zwlr_foreign_toplevel` probes**: once
  `rc.xml` parsed cleanly on labwc 0.20.2, `skipTaskbar="yes"` caused labwc
  to omit `zwlr_foreign_toplevel_handle_v1` handles for kiosk windows
  (per `labwc-config(5)`), blinding `wlrctl toplevel waitfor` and
  `WAYLAND_PLACEMENT_VERIFY` and triggering false `no-window` restart loops on
  healthy fullscreen VLC displays. Removed `skipTaskbar="yes"` from managed
  `<windowRule>` entries (keeping `serverDecoration="no"` and
  `skipWindowSwitcher="yes"`) and stripped legacy `skipTaskbar="yes"` lines
  during `--update` auto-healing.
- Chromium waiting-page launch bug: eliminated `$()` command substitution
  around `resolve_chrome_launch_url()` via `RESOLVED_LAUNCH_URL` so
  `INSTANCE_ON_WAITING_PAGE` persists in the parent shell and `log_instance`
  output cannot corrupt the launch URL.
- Piped `curl ... | sudo bash -s -- --install` now falls back to
  `download_component` when `BASH_SOURCE[0]` is empty, and
  `--install --chrome-via-jsmpeg` (and `--no-` / `--auto-`) persists
  `CHROME_VIA_JSMPEG` into `kiosk-monitor.conf`.
- Validated `SIGHUP` config reload (`reload_instances()` validates the updated
  config in a subshell before stopping running instances and resets defaults
  cleanly) and idempotent `FRIGATE_DARK_MODE=None` / `FRIGATE_THEME=None|Default`
  opt-outs across repeated initialization passes.
- Watchdog and probe correctness: `CLEAN_RESET` expiry via
  `INSTANCE_HEALTHY_SINCE`, counter resets on HDMI hotplug resume, closing
  lock FD 200 (`200>&-`) on launched Chromium/VLC/sync children,
  `health_check_instance()` HTTP code formatting, `probe_rtsp_url()` requiring
  `video` metadata in `ffprobe` stdout, `hash_ppm()` header parsing,
  `wayland_probe_toplevel_outputs()` edge cases, `apply_display_overrides()`
  X11 rotation/`--rate` and Wayland ±100 mHz refresh tolerance,
  `refresh_outputs()` 90°/270° dimension swap, and `derive_match_pattern()`
  stripping `?query`, `#hash`, and `user:pass@`.
- `--doctor` `set -e` early abort on invalid runtime config;
  `--discover-streams` query/fragment stripping, HTTPS default port `443`,
  Docker-remap warning exemption for ports `80`/`443`/`5000`/`8971`, and
  masked `*` `go2rtc.rtsp.password` handling.
- TUI Cancel/ESC clobbering across input fields, `systemctl` error handling
  under `set -e`, X11 output probing, and ASCII `>=` rendering.
- Reference `kiosk-monitor.service` invalid `%i` placeholders (replaced with
  `<desktop-user>` / `/run/user/1000`), ShellCheck 0.12.0 `SC2337` warnings,
  missing-argument `shift` crashes, `--remove --purge` leaving
  `kiosk-monitor.conf.sample`, `--update --gui-user` persistence,
  `vlc_binary()` `PATH` fallback, `status_self()` default `LOG` display, and
  `chromium_distro_features()` comment and binary filtering.

### Removed

- Dead, unimplemented `PREWARM_ENABLED`, `PREWARM_PATHS`, `PREWARM_MAX_FILES`,
  and `PREWARM_SLICE_SIZE` config keys, TUI toggle, and documentation.
- Unused `ENV_FILE`, `wait_for_wayland_ready()` wrapper, and pre-trixie shims
  (`wayfire`/`labwc-pi`/`pi` fallbacks).
- Obsolete Chromium flags (`--disable-infobars`, `--disable-translate`,
  `TranslateUI`, `UseOzonePlatform`) and obsolete `frigate-ui-color-scheme`
  localStorage writes.
- Non-existent `dependencies`/`github-actions` labels in `.github/dependabot.yml`.

## [6.14.0] — 2026-07-31

### Added

- Real health checks for VLC RTSP sources: every watchdog tick now probes
  each vlc instance's `rtsp://` URL with ffprobe (`HEALTH_RTSP`, default
  `auto` = on when ffprobe is installed). A server that accepts TCP but never
  delivers a stream — e.g. a Frigate `birdseye` restream whose Frigate
  backend has died while go2rtc keeps relaying the direct camera feeds —
  now counts as a health failure, is logged every tick, and restarts the
  instance after `HEALTH_RETRIES` consecutive failures. Probe failures are
  only counted while the instance's window is *not* confirmed mapped: the
  probe opens its own tcp-transport RTSP session, so a session-capped
  camera or a deliberately-UDP source could otherwise fail probes forever
  while VLC plays fine — a visibly working feed is never restarted on
  probe evidence alone, and a truly dead source has no window anyway.
- No-window detection: the wlr-foreign-toplevel placement probe now also
  reports when a vlc instance has *no* window on any output (VLC alive in
  `--loop` retry against a dead stream never maps a surface, so the screen
  shows bare desktop). Probe-confirmed absence for `WAYLAND_NO_WINDOW_TICKS`
  (default 4) consecutive ticks past the map grace restarts the instance.
  The probe now runs for single-instance setups too.
- `--status` reports live runtime health from a per-tick watchdog snapshot
  (`/dev/shm/kiosk-monitor.state`): per-instance verdict (`healthy`,
  `no-window`, `source-unreachable`, `wrong-output`, `stalling`,
  `output-disconnected`, `process-down`), window mapped/absent, actual vs
  target output, and health/stall counters — instead of only config and
  systemd unit state, which read "all fine" through a dead-source outage
  with the desktop on screen.
- `--doctor` probes each vlc instance's rtsp stream for real and reports an
  error when the source is unreachable or delivers no video.
- New knobs: `HEALTH_RTSP` (auto|true|false), `WAIT_FOR_RTSP_TIMEOUT`
  (default 60), `WAYLAND_NO_WINDOW_TICKS` (default 4), `STATE_FILE`.

### Fixed

- The startup "waiting for `rtsp://…`" gate was dead code —
  `wait_for_url_ready_instance` returned immediately for vlc instances, so
  a stream that was already down at boot launched VLC into a silent
  connect-retry loop with nothing on screen and nothing in the log. The
  gate now really probes rtsp sources, bounded by `WAIT_FOR_RTSP_TIMEOUT`
  so one dead source can't hold the other instance's launch hostage.
- The URL-gate timeout now uses a wall-clock deadline instead of counting
  sleep iterations, which under-counted whenever a single probe took
  several seconds (a "60s" cap could stretch toward 13 minutes).
  `WAIT_FOR_RTSP_TIMEOUT=0` disables the gate rather than meaning "wait
  forever" — the cap exists precisely so one dead stream can't hold the
  other instance's launch hostage.
- `HEALTH_TOTAL_TIMEOUT` and `HEALTH_INTERVAL` are sanitized at config
  load: both now feed arithmetic expansions, where a non-numeric value
  would abort the watchdog outright (previously a bad value only made
  curl error and carry on).
- `--status` verdicts only flip on persistent evidence (a counter at half
  its restart threshold) — a single flaky probe or one static frame on an
  idle camera no longer flags a healthy feed — and the snapshot reader
  can't abort `--status` mid-output if the watchdog removes the file
  between the existence check and the reads. Snapshot write failures log
  a one-time warning instead of failing silently.
- A 13-hour incident on a production dual-VLC kiosk motivated all of the
  above: the birdseye source died at the server, VLC-1 retried
  `Failed to connect` every ~5s with no window while the big screen showed
  wallpaper, and process liveness, the first-frame-gated stall hash (reset
  every minute by the desktop clock regardless), placement verification's
  benefit-of-the-doubt on missing windows, and a config-only `--status`
  all reported healthy.

## [6.13.0] — 2026-07-08

### Added

- Wayland window-placement verification: a pure-stdlib probe speaks the
  compositor's `zwlr_foreign_toplevel_manager_v1` protocol directly to read
  back which HDMI each VLC window is actually on, closing the loop on the
  cursor-placement + window-rule nudging that previously just hoped placement
  stuck. The watchdog now detects a fullscreen VLC confirmed sitting on the
  wrong output and restarts it after a cheap correction attempt (cursor warp
  + rule nudge) fails to fix it in one tick.
- New `WAYLAND_PLACEMENT_VERIFY` (default `auto`) and
  `WAYLAND_PLACEMENT_BAD_TICKS` (default `2`) knobs.
- `--doctor` reports each vlc instance's actual vs. configured output when
  the probe is available.

### Fixed

- Dual-VLC feeds could silently swap or stack onto a single output after an
  RTSP-triggered surface remap and stay wrong indefinitely — the surface
  remaps under wherever the cursor last parked (the primary output), and
  labwc's `MoveToOutput` is a no-op on fullscreen windows so nothing could
  move it back. The per-output screen-hash stall detector didn't catch it
  either: the desktop taskbar clock on the wrongly-empty output changes every
  minute, which reset the "screen unchanged" counter before it could fire.

## [6.12.4] — 2026-07-06

### Fixed

- Removed stale static version text from the script banner so `--version`,
  `--doctor`, and the source all report from the single `SCRIPT_VERSION`
  value.
- Updated the sample config, TUI help, and Frigate guide to describe the
  current Wayland dual-display routing model: fullscreen windows are placed
  via `wlrctl` cursor placement, while labwc window rules remain as decoration
  handling and a non-fullscreen backup.
- Runtime command checks are now session-specific. X11 fallback startup no
  longer fails early because Wayland-only tools such as `grim` or `wlr-randr`
  are missing.

### Added

- Documented `WAYLAND_MAP_TIMEOUT` in the README and sample config.
- `--doctor` now checks Wayland/X11 session-specific tools and warns when
  `wlrctl` is missing for dual-output Wayland cursor routing.

## [6.12.3] — 2026-06-17

### Fixed

- Dual-display routing of a **fullscreen** VLC actually works now. 6.12.1's
  relayout-nudge could not move the second VLC: labwc's `MoveToOutput` action
  is **a no-op on fullscreen windows** (per labwc-actions docs), so the title
  window-rule never relocated a `--fullscreen` VLC and the second display sat
  on the desktop. Confirmed on a 4K + 1600×900 rig where the camera feed
  stayed stranded on the desktop regardless of how many times the rule was
  re-applied.
- Fix: route fullscreen windows by **placement** instead of by moving them.
  The managed `rc.xml` now sets `<placement><policy>cursor</policy></placement>`,
  and before launching each instance the watchdog warps the pointer onto that
  instance's output (`warp_cursor_to_output`, via `wlrctl`), so the surface
  maps fullscreen on the correct HDMI. The cursor is parked in the primary
  output's corner once placement settles. Wayland + multi-output only; opt out
  with `WAYLAND_CURSOR_ROUTING=false`. The `MoveToOutput` rules are kept as a
  backup for non-fullscreen windows.
- Serialized placement so multiple instances can't pile onto one screen. Each
  launch now blocks (via `wlrctl toplevel waitfor`, bounded by
  `WAYLAND_MAP_TIMEOUT`) until its window has mapped under the cursor before the
  next instance's cursor warp. Without this, a slow-mapping window (HEVC
  keyframe wait, software-decode spin-up) mapped only after the cursor had moved
  on, landing on the next instance's output — both feeds on one screen, the
  other left on the desktop.

### Added

- `WAYLAND_CURSOR_ROUTING` (default `auto`) — place fullscreen windows on their
  output via cursor warping (`auto` = on for multi-output Wayland with `wlrctl`
  present; `true`/`false` to force).
- `WAYLAND_MAP_TIMEOUT` (default `25`) — max seconds to wait for an instance's
  window to map before launching the next one.
- `wlrctl` is now installed by `--install`/`--update` (Wayland cursor routing).
- `tests/test_cursor_routing.sh` — coverage for the cursor-routing gating,
  pointer-target geometry, and the map-wait serialization.

## [6.12.1] — 2026-06-17

### Fixed

- Dual-VLC Wayland routing race on a late-mapping stream: with two VLC
  instances (one per HDMI), the smaller display could be left showing the
  desktop while its feed's window stacked on the other output. VLC sets its
  `xdg_toplevel` title *after* its surface maps, so labwc's title-match
  window rule misses the initial map and only routes the window on a
  relayout-nudge (the v6.11.2 fix). An **HEVC** camera makes this worse: VLC
  can't create its surface until the first keyframe carrying VPS/SPS/PPS
  arrives (observed `hevc: Waiting for VPS/SPS/PPS` ×36 before the surface
  appeared), so the surface maps *seconds after* launch — after the launch-time
  nudge — and a post-nudge surface lands on the default output, stranding its
  display on the desktop until the next restart.
- Fix: re-assert labwc window-rule routing after launch instead of only once.
  `relaunch_all_instances` now runs a short blocking "settle"
  (`wayland_settle_reroute`) that re-nudges `WAYLAND_REROUTE_SETTLE_TICKS`
  times at `WAYLAND_REROUTE_SETTLE_INTERVAL`s spacing, and the watchdog loop
  re-nudges once per tick for `WAYLAND_REROUTE_GRACE` seconds after each
  (re)launch. Wayland + multi-output only; no-op on X11 (wmctrl already
  re-routes every tick). For an HEVC sub-camera, pairing with the lower-GOP
  sub-stream makes the surface map fast enough that the launch-time nudge
  catches it outright.

### Added

- `WAYLAND_REROUTE_GRACE` (default `60`) — seconds after each (re)launch during
  which the watchdog re-asserts labwc routing each tick; `0` disables.
- `WAYLAND_REROUTE_SETTLE_TICKS` (default `3`) / `WAYLAND_REROUTE_SETTLE_INTERVAL`
  (default `4`) — count/spacing of the post-launch settle re-nudges.
- `tests/test_wayland_reroute.sh` — coverage for the settle helper's gating and
  re-nudge counts.

## [6.12.0] — 2026-06-17

### Fixed

- Intermittent "feed drops to the bare desktop for minutes, then recovers on
  its own" on a dual-display kiosk, even though the HDMI link never physically
  dropped (no kernel hotplug event). Root cause was a false-negative in the
  watchdog's output detection: `refresh_outputs` cleared `OUTPUTS_NAMES` up
  front, so a single transient `wlr-randr`/`python3` failure (an IPC hiccup, or
  a compositor reload provoked by the relaunch-time labwc SIGHUP) left the list
  empty. The caller (`refresh_outputs || true`) read that as "every output
  disconnected", so `instance_output_present` returned false and the instance
  was paused — VLC killed, desktop wallpaper shown — until a later poll happened
  to succeed. There was no debounce (one bad tick paused) and no cap on how long
  the paused state could persist.
- Fix, three complementary layers:
  - `refresh_outputs` (both the wlr-randr and xrandr paths) is now
    non-destructive on failure: it builds into locals and only commits to
    `OUTPUTS_NAMES`/`OUTPUT_GEOMETRY` on a trustworthy, non-empty reading. A
    transient poll failure returns non-zero and leaves the last-known-good list
    intact instead of blanking it.
  - `instance_output_present` consults the kernel's DRM connector status
    (`/sys/class/drm/card*-<output>/status`) as ground truth when wlr-randr
    doesn't list the output. If the connector still reads `connected`, the
    output is treated as present — a compositor/wlr-randr stall can no longer
    fake a disconnect. No-op when output and DRM connector names differ.
  - The pause gate is debounced via the new `OUTPUT_MISS_GRACE` (default 3):
    the requested output must read absent on that many consecutive ticks
    (≈ `OUTPUT_MISS_GRACE` × `HEALTH_INTERVAL` seconds) before the instance is
    paused. The instance keeps running normally during the grace window.
- Intermittent "grey screen, then footage returns" on a VLC RTSP feed. A
  restreamed Frigate birdseye (go2rtc re-encode) delivers frames with an uneven
  cadence — during idle stretches the producer emits few/no frames, so VLC's
  PCR arrives "late" and it keeps growing `pts_delay` (the default
  `--clock-jitter` window is 5000ms) until it loses the reference clock and
  stops painting. The output shows a solid grey until frames resume. VLC logged
  the signature repeatedly: `ES_OUT_SET_(GROUP_)PCR is called too late
  (pts_delay increased to …)`, `buffer deadlock prevented`,
  `no reference clock`, `Could not get display date for timestamp 0`.
- Fix: live-stream hardening is now applied automatically (see *Added* /
  `VLC_RTSP_HARDENING`). For `rtsp/rtsps/rtmp/rtmps/udp` URLs the launcher now
  passes `--clock-jitter=0` (disables the `pts_delay` runaway),
  `--clock-synchro=0` (free-run on VLC's own clock instead of periodically
  resetting to the stream's RTCP reference clock — that reset is what flashes
  the screen grey; verified against a structurally-clean source that `ffmpeg`
  decodes for 60s with zero discontinuities while VLC still loses its reference
  clock ~once a minute), `--rtsp-tcp` for `rtsp/rtsps` (reliable transport;
  go2rtc serves `rtsp+tcp`), and a default `--network-caching` jitter buffer.
  All overridable. Optionally pair with the Frigate-side
  `birdseye.idle_heartbeat_fps` (a small non-zero value) to keep frames flowing
  during idle.

### Changed

- `VLC_STALL_RETRIES` default raised from 6 to 20. A live RTSP camera/mosaic
  (e.g. Frigate birdseye at low motion) legitimately renders byte-identical
  frames for long stretches; at 6 ticks (~3 min) the screen-hash watchdog
  mistook that for a wedged decoder and restart-looped VLC, flicking the screen
  to the desktop roughly once a day. 20 ticks (~10 min of truly unchanging
  output) still catches a genuinely frozen decoder while no longer firing on
  idle cameras. Pair with Frigate birdseye `mode: continuous` to eliminate the
  static-frame condition at the source.
- VLC live streams now default to a 1500ms network cache
  (`VLC_NETWORK_CACHING_DEFAULT`) when `VLC_NETWORK_CACHING` is unset. An
  explicit `VLC_NETWORK_CACHING` still takes precedence, and anything in
  `VLC_EXTRA_ARGS` is appended last and overrides the hardening defaults.

### Added

- `OUTPUT_MISS_GRACE` config knob (default 3) — consecutive missed output polls
  required before pausing an instance whose display is reported gone.
- `VLC_RTSP_HARDENING` (default `auto`) — apply VLC live-stream hardening for
  `rtsp/rtsps/rtmp/rtmps/udp` URLs (`auto`), always (`true`), or never
  (`false`).
- `VLC_CLOCK_JITTER` (default `0`) — VLC `--clock-jitter` value applied by the
  hardening; `0` disables the `pts_delay` growth that ends in a grey-out.
- `VLC_CLOCK_SYNCHRO` (default `0`) — VLC `--clock-synchro` value applied by the
  hardening; `0` free-runs on VLC's own clock (no grey clock-reset), `-1`
  restores VLC's default, `1` forces synchronization on.
- `VLC_NETWORK_CACHING_DEFAULT` (default `1500`) — network cache used for live
  streams when `VLC_NETWORK_CACHING` is unset.
- `tests/test_output_presence.sh` — regression coverage for the non-destructive
  `refresh_outputs` and the `instance_output_present` DRM-status fallback.
- `tests/test_vlc_flags.sh` — coverage for the VLC live-stream hardening flag
  builder (auto-detection by URL scheme, override precedence, opt-out).

## [6.11.2] — 2026-05-12

### Fixed

- vlc+vlc dual-display window routing. v6.11.1's `reload_labwc_window_rules`
  sent a bare SIGHUP to labwc — but labwc 0.9.x only re-evaluates window
  rules against already-mapped surfaces when it detects rc.xml has
  *changed*. A bare SIGHUP on unchanged content is a no-op. Result: with
  two VLC instances on a single Pi 5 (one per HDMI), both VLC windows
  could end up stacked on HDMI-A-1 with HDMI-A-2 stuck on the desktop
  wallpaper — vlc-2's late-arriving `xdg_toplevel.set_title` meant the
  initial-map rule check found an empty title and the window stayed on
  the default output.
- Fix: `reload_labwc_window_rules` now rewrites rc.xml with a fresh
  `<!-- kiosk-monitor: relayout-nudge: TIMESTAMP -->` line *before*
  SIGHUP, so labwc sees the file as changed and re-applies all
  `windowRule` actions against currently-mapped surfaces. The rule body
  is unchanged — only the nudge comment differs — so the rewrite is
  idempotent. Empirically verified on the viewport3 Pi 5: 5/5
  consecutive `systemctl restart kiosk-monitor` cycles with vlc+vlc
  now place each VLC on its target output, with continuous video
  observed on both displays.
- Added a second `reload_labwc_window_rules` call at the end of
  `relaunch_all_instances` — runs after every instance has had its
  per-launch `VLC_LAUNCH_DELAY` settle, catching the dual-VLC case
  where the first VLC's late-arriving title can land its window on the
  second VLC's target output. The per-instance call inside
  `launch_vlc_instance` continues to handle single-VLC watchdog
  restarts.

### Changed

- `reload_labwc_window_rules` rewrites rc.xml via a single
  `printf | grep -v | as_gui tee` pipeline instead of two `sed -i`
  invocations. The pipeline is portable across BSD and GNU sed (the
  script targets Linux but the test suite runs on macOS) and avoids a
  brief window where rc.xml exists without the new marker between the
  two prior sed-delete-then-sed-insert calls.
- Added `KIOSK_LABWC_RC_XML` env-var override on `reload_labwc_window_rules`
  for test-only path injection. Defaults to the production path
  (`/home/$GUI_USER/.config/labwc/rc.xml`); unused outside tests.

### Added

- `tests/test_labwc_reload.sh` — 11 assertions covering the v6.11.2 fix:
  X11 short-circuit (no file/SIGHUP touch), missing rc.xml (SIGHUP still
  fires), unmanaged rc.xml (no marker → file untouched), managed rc.xml
  (relayout-nudge inserted at top), idempotency (N calls → exactly ONE
  marker, file size bounded), fresh timestamps across calls, and
  pkill-invocation shape (SIGHUP, -u GUI_USER, -x labwc). Catches both
  the v6.11.1 regression (bare SIGHUP) and future marker-accumulation
  bugs in the dedupe path.

### Validated

- Full 5-config dual-display test matrix on the viewport3 Pi 5 with two
  physically distinct monitors (Dell S2421HGF + Hisense): chrome+vlc,
  chrome+chrome, vlc+vlc (3/3 restart stress-test BOTH-LIVE),
  single-display chrome (HDMI-A-2 wallpaper untouched), single-display
  vlc (HDMI-A-2 wallpaper untouched). All five PASS.

## [6.11.1] — 2026-05-12

### Fixed

- Dual-display labwc window-routing race. VLC's xdg_toplevel sometimes
  maps before `xdg_toplevel.set_title("kiosk-monitor-vlc-N")` arrives,
  so labwc's `<windowRule title="…">` evaluates at map time and misses
  — leaving VLC on the default output (HDMI-A-1) and covering the
  Chromium kiosk. Surfaced on the viewport3 Pi 5 after a stress
  sequence of rapid service restarts: most launches routed correctly,
  one in ~5 raced and landed VLC on the wrong display.
- Fix: after `VLC_LAUNCH_DELAY` (default 3 s) elapses — by which time
  the title is reliably set — `launch_vlc_instance` SIGHUPs labwc to
  re-evaluate window rules against the now-titled surface. New helper
  `reload_labwc_window_rules` keeps the SIGHUP behind a Wayland guard
  so X11 sessions are a no-op. Stale "VLC runs under Xwayland" comment
  in `ensure_labwc_window_rules` updated to reflect the actual
  Wayland-native path.

## [6.11.0] — 2026-05-11

Closes the longest-running issue in this project: the Frigate Birdseye
freeze on Chromium kiosks (#1). v6.11 is built on a definitive
re-diagnosis via Chromium DevTools Protocol Media-domain instrumentation
and an empirical pass through every plausible recipe on a live
Frigate 0.17.1 instance. Root cause and two viable remediation paths
are baked into code, docs, and the `--doctor` / `--discover-streams`
advisory output.

### Root cause (re-confirmed)

The freeze symptom (page alive, Birdseye video frozen, sidebar
animations still moving) was previously attributed to libva-i965 +
VAAPI quirks (v6.8.7). The CDP Media-domain trace shows the actual
mechanism: Chromium 147's `ChunkDemuxer` reports `DEMUXER_UNDERFLOW` in
a ~1 Hz loop while the `SourceBuffer` still holds data ahead of
`currentTime`. The demuxer can't feed the decoder from its own buffered
range, the pipeline wedges, and the renderer stays stuck on the last
decoded frame. Reproduced on hardware as different as Pi 5 V3D
(Wayland, no libva) and Haswell i965 (X11). This rules out a
VAAPI-stack origin; the bug is in Chromium's MSE pipeline against the
fmp4 stream go2rtc emits when Frigate runs with `birdseye.restream: true`.

### Added

- **`CHROME_VIA_JSMPEG` config knob (tristate: `auto` / `true` /
  `false`; default `auto`; `--chrome-via-jsmpeg`,
  `--no-chrome-via-jsmpeg`, `--auto-chrome-via-jsmpeg` install flags).**
  When effectively `true` AND a chrome instance points at a Frigate
  Birdseye URL, the existing kiosk-monitor Chromium extension grows a
  second content-script entry — `force-jsmpeg.js`, running in
  `world: "MAIN"` at `document_start` — that intercepts the page's
  `fetch()` and `XMLHttpRequest` responses for `/api/config` and
  rewrites `birdseye.restream` to `false` before Frigate's React app
  reads it. Frigate's `LiveBirdseyeView.tsx` then takes its
  `restream === false → "jsmpeg"` branch, mounting Frigate's own
  JSMpeg canvas player. MSE is never invoked, so the chunk-demuxer
  freeze can't trigger. Server-side config is untouched —
  `rtsp://host:8554/birdseye` keeps working for VLC/HomeKit in
  parallel.
- **Auto-detect (`CHROME_VIA_JSMPEG=auto`, the default).** During
  `prepare_runtime_state` (so also on SIGHUP reload), kiosk-monitor
  probes each chrome+birdseye instance's Frigate `/api/config` for
  `birdseye.restream`. If any matching Frigate reports `restream:true`,
  the shim auto-enables; if all report `false`, the shim stays off
  (Frigate's WebUI picks JSMpeg natively at that setting, no freeze
  risk); if probes fail, the shim stays off and the doctor warns the
  operator to investigate. `--doctor` distinguishes all four outcomes
  with context-aware messages. Operator can override with
  `CHROME_VIA_JSMPEG=true|false` to skip the probe.
- **Freeze-detection auto-recovery.** Reactive safety net for the
  cases the startup probe can't see: the operator flipped Frigate to
  `birdseye.restream:true` *after* the watchdog started, or the
  startup probe failed (network blip, Frigate cold-boot) and we
  defaulted to off. When the existing screen-freeze watchdog detects
  a stalled chrome+birdseye instance, kiosk-monitor re-probes Frigate
  `/api/config`; if `restream:true` is now observed, it flips
  `CHROME_VIA_JSMPEG="true"` in-memory (the operator's on-disk config
  isn't touched) and the imminent chrome relaunch regenerates the
  extension with the force-jsmpeg.js shim active. `--doctor` reports
  this with a distinct `freeze-auto-recover` reason. Explicit
  `CHROME_VIA_JSMPEG=false` (operator opt-out) is always respected —
  the freeze still triggers a normal restart but the shim is never
  auto-enabled against the operator's setting.
- Empirically verified end-to-end against a live Frigate
  0.17.1-416a9b7 running on the Pi 5 viewport3 fleet:
    * With `birdseye.restream: true` server-side and
      `CHROME_VIA_JSMPEG=auto` on kiosk-monitor, auto-detect logs
      "enabling JSMpeg shim", the page mounts a single 1920×1080
      `<canvas>` and the JSMpeg player paints frames from
      `/live/jsmpeg/birdseye`. Doctor reports "extension JSMpeg shim
      active — MSE chunk-demuxer freeze bypassed".
    * With `birdseye.restream: false` (the older recipe), auto-detect
      logs "WebUI picks JSMpeg natively, no freeze risk" and the
      doctor reports OK without any shim.
    * With the flag explicitly off and `restream:true`, the same page
      mounts `<video>` (MSE) and freezes as before — the doctor warns
      the operator.
- `is_frigate_birdseye_url()` now also matches the `#birdseye` hash
  route (Frigate's React WebUI uses that natively). The previous
  `?birdseye` and `&birdseye` matchers are retained.
- `--remote-allow-origins=*` is now passed automatically whenever
  `DEVTOOLS_REMOTE_PORT` is set. Chromium 147 enforces remote origin
  allow-listing by default, breaking DevTools CDP attach without it.
  Discovered during the v6.11 diagnostic work.
- TUI gains a "Chrome → JSMpeg (bypass MSE)" toggle under the Frigate
  helper menu, with the current state surfaced on the main-menu
  summary line. `--status` also reports `chrome-via-jsmpeg`.
- TUI gains a "Run read-only diagnostic checks (--doctor)" entry on the
  main menu. Forks the same `--doctor` the CLI runs and shows the
  output in a whiptail msgbox so operators don't have to drop to a
  shell to read the resolved CHROME_VIA_JSMPEG state, the screen-output
  map, the validate-config breadcrumbs, etc. If the TUI has unsaved
  edits when invoked, it offers to Save first so the probe reflects
  what would actually run on the next service restart.
- `--discover-streams` now reads `birdseye.enabled` and
  `birdseye.restream` from Frigate's `/api/config` and emits a NOTE
  guiding the operator to one of the two viable paths
  (`restream: false` for chrome-only, or `CHROME_VIA_JSMPEG=true` for
  chrome + VLC).

### Changed

- `--doctor` chrome-on-Frigate-Birdseye check rewritten. Was scoped to
  legacy i965 VAAPI hardware and recommended VLC + RTSP as the
  primary remediation. Now fires on `chrome + Frigate Birdseye`
  regardless of hardware (it's a Chromium MSE issue, not a VAAPI one)
  and recommends the two viable fixes by name. When
  `CHROME_VIA_JSMPEG=true` is already set on a matching instance, the
  check reports OK instead of warning.

### Fixed

- Removed the i965 → `--disable-features=UseChromeOSDirectVideoDecoder`
  conditional introduced in v6.8.7. Live testing on Pi 5 V3D showed
  forcing that disable made the freeze *faster*, and
  `--disable-accelerated-video-decode` made the renderer stop at the
  first frame. The original v6.8.7 reasoning was based on the
  now-disproven VAAPI hypothesis.

### Docs

- New "Have both Chrome AND VLC on /birdseye?" section in the Frigate
  kiosk guide, with the two viable recipes side-by-side and the two
  dead-end approaches documented (so the next operator who tries the
  obvious "manual `go2rtc.streams.birdseye-rtsp` entry" finds an
  explanation of why it can't work without patching Frigate's source).
- README updated with the new flag and recipe summary.

### Tests

- New `tests/test_jsmpeg.sh` (28 cases): force-jsmpeg.js generation
  (fetch+XHR overrides, /api/config scope, restream rewrite, MIT
  attribution preserved), manifest assembly (world:MAIN entry, two-
  entry case when autofill is also on, match pattern carry-through),
  and auto-resolver behaviour (operator-set passthrough, restream:true
  → enable, restream:false → no-op, probe failure handling, mixed-
  target precedence). The auto-resolver tests use a `curl` shim to
  serve canned Frigate responses, so they run offline.
- `tests/test_discover_streams.sh` extended (now 49 cases): three new
  cases covering the birdseye-restream NOTE, plus a fresh fixture
  (`frigate-api-config-birdseye-restream-false.json`).
- `tests/test_url_detection.sh` extended (now 22 cases) for the new
  `#birdseye` hash-route matcher.
- `tests/lib.sh` `load_function` extractor made brace+heredoc-aware so
  larger functions (notably ensure_frigate_extension, which emits CSS
  and JSON heredocs with single-"}" lines) can be loaded for testing.
  Previously the extractor exited on the first heredoc-internal "}".
- Freeze-detection auto-recovery tests (9 cases): the no-op gates
  (non-chrome, non-birdseye, already-true, operator-set-false), the
  flip cases (Frigate now restream:true; startup probe failed but
  Frigate now reachable), and the safe-no-flip cases (Frigate still
  restream:false, Frigate unreachable).
- Total harness: 151 cases across 8 files (up from 99 in v6.10.3).

## [6.10.3] — 2026-05-10

### Added
- TUI integration for `--discover-streams`. Main menu gains a
  "Discover Frigate / go2rtc RTSP streams" entry; choosing it walks
  the operator through:
    1. Frigate (or go2rtc) URL prompt — defaulting to whatever HTTP
       URL is already configured on either instance.
    2. Optional RTSP port override (for Dockerised Frigate where
       external port ≠ go2rtc internal `:8554`).
    3. Probe via `discover_frigate_streams`. Full output (banner,
       port source, Docker port-mapping NOTE, credentials NOTE,
       stream list) is shown in a whiptail msgbox so the operator
       sees the same diagnostic context they'd see at the command
       line.
    4. On success, radiolist of discovered RTSP URLs.
    5. Instance picker (1 / 2 / cancel) that sets `MODE=vlc` + URL
       on the chosen instance and marks the TUI dirty so the
       standard Apply / Save flows write the change to
       `kiosk-monitor.conf`.
  Nothing irreversible without confirmation; cancel paths return
  to the main menu without mutating state. Surfaced via four new
  structural tests (function declared, menu entry present,
  dispatch case branch, delegation to `discover_frigate_streams`).
  Total harness: 103 cases.

## [6.10.2] — 2026-05-10

### Added
- `--discover-streams` now extracts `go2rtc.rtsp.username` and
  `go2rtc.rtsp.password` from Frigate's `/api/config` and embeds
  them (percent-encoded) in the suggested RTSP URLs. Without this,
  the operator copies a stream URL that fails to authenticate
  against Frigate's go2rtc when auth is configured. Live-tested
  against the viewport3 fleet's production Frigate where
  `URL2="rtsp://admin:123456@.../birdseye"` was the working URL —
  v6.10.2 now produces that shape automatically.
- New NOTE in the discovery output when credentials are embedded,
  reminding the operator that `kiosk-monitor.conf` is sensitive
  (root-owned but stores credentials in plaintext).
- `tests/fixtures/frigate-api-config-with-rtsp-auth.json` +
  three new test cases (credentials embedded, NOTE printed,
  no-creds output unchanged). 99 cases total in the harness.

## [6.10.1] — 2026-05-10

Surfaced by live-testing v6.10.0 against the production Frigate
served by the Pi 5 viewport3 fleet — and the production setup the
issue #1 reporter is on.

### Added
- `--discover-streams` now probes `<url>/api/go2rtc/streams` *first*
  (before `/api/config` and `/api/streams`). This is the
  Frigate-proxied go2rtc runtime-streams endpoint. It surfaces
  streams that Frigate auto-generates from its config but never
  writes to the static `go2rtc.streams` block — most importantly,
  Birdseye when `birdseye.restream: true` triggers an internal
  ffmpeg pipeline. v6.10.0 against a real Frigate reported
  "no streams configured" even though `rtsp://host/birdseye` was a
  working stream; v6.10.1 reports `rtsp://host:8554/birdseye`
  correctly.
- `--discover-streams URL --rtsp-port N` flag override. For
  Dockerised Frigate the externally-reachable RTSP port is typically
  mapped (e.g. `:30060` external → `:8554` internal) and differs
  from the `go2rtc.rtsp.listen` value reported by Frigate's
  `/api/config`. The override lets operators paste the correct
  external port without editing Frigate's config.
- Docker port-mapping NOTE in the discovery output. Fires when:
  Frigate web is on a non-default port (i.e. not `:5000` —
  signalling Docker port-mapping is in play), AND the RTSP port we
  found via `go2rtc.rtsp.listen` is the default `:8554`, AND
  `--rtsp-port` wasn't passed. Tells the operator how to find the
  external mapped port (`docker compose port frigate 8554`) so they
  don't try a `rtsp://host:8554` URL that the host firewall rejects.

### Changed
- Discovery output now annotates the RTSP port with its source —
  one of `--rtsp-port override`, `go2rtc.rtsp.listen in Frigate
  config (internal)`, or `default (go2rtc)` — so the operator can
  tell at a glance whether the suggested URL is likely to work
  externally.
- Detection banner specifies which probe matched, e.g.
  `Frigate detected at host:5000 (via /api/go2rtc/streams)` vs
  `Frigate detected at host:5000 (via /api/config; /api/go2rtc/streams unavailable)`.
- Empty-streams hint adds a pointer to `birdseye.restream: true`
  for users who want Birdseye exposed.

### Fixed
- `set -u` gotcha: `cfg_body` was only assigned in the
  frigate-proxy branch but referenced unconditionally afterwards.
  Now declared with an explicit `=""` default.

### Tests
- `tests/test_discover_streams.sh` expanded from 10 to 15 cases.
  New fixtures `frigate-api-go2rtc-streams.json` and
  `frigate-api-go2rtc-streams-birdseye-only.json` cover the
  frigate-proxy probe path including the issue-#1 "auto-generated
  Birdseye only" shape. Total harness: 95 cases.

## [6.10.0] — 2026-05-10

Minor bump because of the new user-facing subcommand. No breaking
changes; all existing flags / behaviour preserved.

### Added
- `kiosk-monitor --discover-streams URL` subcommand: probes a Frigate
  or go2rtc HTTP endpoint and prints the actual RTSP stream URLs
  available, plus a copy-pasteable `MODE=vlc` / `URL=…` snippet for
  `kiosk-monitor.conf`. Probes `<url>/api/config` first (Frigate's
  config endpoint — yields `go2rtc.streams` + `go2rtc.rtsp.listen`
  for the port); falls back to `<url>/api/streams` (standalone
  go2rtc). RTSP port is parsed from `go2rtc.rtsp.listen` (handles
  `:8554`, `tcp://:8554`, `0.0.0.0:8554`); defaults to `8554` when
  unset. Exit codes: 0 = streams found, 1 = endpoint unreachable or
  empty, 2 = usage error.
- `--doctor` auto-discovery: when the VLC + HTTP-URL guard fires
  (instance with `MODE=vlc` pointed at an HTTP web page that doesn't
  look like a media stream), the doctor now follows up by running
  `discover_frigate_streams` against the URL inline. Operator sees
  the actual RTSP candidates underneath the warning, not a generic
  `rtsp://<frigate>:8554/birdseye` placeholder. Each unique URL is
  probed at most once per `--doctor` invocation. `validate_runtime_config`
  itself stays synchronous so script startup doesn't hang on a slow
  Frigate.
- `tests/test_discover_streams.sh` with 10 cases driven by a curl
  shim and four JSON fixtures (`frigate-api-config.json` default,
  `…-rtsp-tcp` for the `tcp://0.0.0.0:9999` listen form,
  `…-no-streams` for empty go2rtc.streams, `go2rtc-api-streams.json`
  for the standalone-go2rtc path). Covers: Frigate path with
  default + alternate RTSP port, sorted output, copy-paste snippet
  shape, empty-streams hint, go2rtc-direct fallback, unreachable
  host error, missing-URL usage error, trailing-slash robustness.
  Total harness: 83 cases.

### Changed
- `--help` text and the top-of-file usage block document the new
  subcommand. `kiosk-monitor.bash-completion` includes
  `--discover-streams` in the action list.

## [6.9.3] — 2026-05-10

### Fixed
- `--doctor` summary line now reflects warnings + errors emitted by
  `validate_runtime_config`. Before this fix, `Config warning:` /
  `Config error:` lines from the validator printed straight to stderr
  without ever touching the doctor's `$warnings` / `$errors`
  counters, so the final `Doctor summary: N error(s), M warning(s)`
  reported 0 / 0 even when validate had flagged real issues. Surfaced
  by [issue #1](https://github.com/extremeshok/kiosk-monitor/issues/1)
  reporter on v6.9.2: their `--doctor` correctly printed two
  `Config warning:` lines from v6.9.0's MODE=vlc + HTTP-URL guard but
  the summary said "0 error(s), 0 warning(s)". `_doctor_check_runtime_config`
  now captures validate's stderr, re-emits each `Config warning:` /
  `Config error:` line through `doctor_warn` / `doctor_error` (which
  count toward the summary), and passes non-classified lines through
  verbatim. New `tests/test_doctor_accounting.sh` (4 cases) replays
  the reporter's exact misconfig from a fixture and asserts the
  summary line now counts the validator's findings.

## [6.9.2] — 2026-05-10

### Added
- VLC / Chromium connect-grace gate: the watchdog's stall counter no
  longer ticks toward the freeze threshold until it has observed a
  hash transition (evidence the player rendered something different
  from its initial frame). Protects against the failure mode where a
  player pointed at an unreachable stream sits on a uniform black
  window and the kiosk restart-loops a player that's working as
  designed but waiting on the network. Implemented via new per-instance
  `INSTANCE_FIRST_FRAME_SEEN` state, reset in `setup_instances` and
  `record_restart_instance`. Diagnostic log lines on debug level when
  the gate engages and when stall ticks are suppressed.
- `tests/test_connect_grace.sh`: 9 cases that replay the watchdog
  stall-detection branch as a standalone tick function and verify
  the state machine's behaviour across uniform-frame runs, hash
  transitions, mid-stall recovery, delayed-connect scenarios, and
  structural state-array declarations.

### Fixed
- Shellcheck SC2218 forward-reference (error level): v6.9.1 introduced
  `prepare_runtime_state`, `relaunch_all_instances`, and
  `reload_instances` after their first call sites. Moved the three
  definitions to live above the inline startup block.
- Shellcheck SC2086 at `set -- $geo` in `resolve_output_geometry`:
  intentional word-splitting of a single space-separated string,
  annotated with rationale + `# shellcheck disable=SC2086`.
- Shellcheck SC2015 in the TUI quit-confirm shortcut: rewrote
  `A && B || C` as explicit if/else for unambiguous semantics.

### Changed
- CI workflow now runs the bash test harness (`tests/run.sh`) on every
  push and PR, in addition to the existing `bash -n` + `shellcheck`
  steps.
- `CONTRIBUTING.md` documents the test harness, the local check
  recipe, and the verified-platform matrix.

## [6.9.1] — 2026-05-10

Structural refactor (Groups B + C from the post-v6.9.0 audit). No
user-visible behaviour change — the freeze-investigation behaviour
from v6.8.x is preserved exactly; this pass cleans up the script's
internal organisation.

### Added
- `main_init()` consolidates the post-config-load setup
  (`apply_frigate_smart_defaults`, `FRIGATE_BIRDSEYE_AUTO_FILL` fixup,
  `normalize_config_values`, MODE/MODE2 sanity checks) into one
  function defined and invoked after every helper has been declared.
  Eliminates the function-ordering trap that bit v6.8.8.
- `prepare_runtime_state()` and `relaunch_all_instances()` extract
  the post-config-load setup sequence and instance-relaunch loop that
  were duplicated between the inline `--run` startup block and
  `reload_instances`. Both call sites now reduce to two-line
  orchestration.
- `build_chrome_flags()` (passes the flags array via bash 4.3+
  nameref) and `resolve_chrome_launch_url()` extract the 100-line
  flag-array construction and 20-line URL/waiting-page selection out
  of `launch_chrome_instance`, which shrinks from 160 lines to 51.
- `_doctor_check_*` decomposition: the 129-line `doctor_self`
  monolith is now nine named check functions (`_doctor_check_config_file`,
  `_doctor_check_runtime_config`, `_doctor_check_required_commands`,
  `_doctor_check_chromium_binary`, `_doctor_check_vlc_binary`,
  `_doctor_check_desktop_user`, `_doctor_check_graphical_session`,
  `_doctor_check_outputs_and_mapping`, `_doctor_check_i965_birdseye_footgun`)
  plus a 25-line orchestrator. `doctor_ok / doctor_warn /
  doctor_error` remain defined inside `doctor_self`; the extracted
  checks see them via bash dynamic scoping.
- `tests/` directory with a minimal pure-bash test harness:
  `tests/lib.sh` (assertions + `load_function` + `run_kiosk`),
  `tests/run.sh` (aggregating runner), `tests/fixtures/` (distro
  Chromium + minimal kiosk-monitor configs), and four test files
  covering URL detection, JS-string escaping, Chromium feature-list
  merging, and subprocess integration. 48 cases at v6.9.1.

## [6.9.0] — 2026-05-10

Group A correctness pass. Three small low-risk fixes from the
v6.8.x freeze investigation.

### Added
- `js_escape()` helper next to `regex_escape` — escapes a value for
  splicing into a JS double-quoted string literal. Replaces five
  duplicated `sed -e 's/\\/\\\\/g' -e 's/"/\\"/g'` pipelines in
  `ensure_frigate_extension` and `write_waiting_page`.
- `_url_looks_like_media_for_vlc` heuristic and `_validate_instance_url`
  helper inside `validate_runtime_config`: when `MODE=vlc` and `URL`
  is `http(s)://something-that-doesn't-look-like-media`, the validator
  emits a warning naming the failure mode (VLC sits idle, watchdog
  declares it frozen, restart-loops) and points users at the right
  URL shape. Catches the issue #1 reporter's mis-config where they
  swapped `MODE=vlc` but left `URL` pointed at Frigate's HTML page.

### Fixed
- Shellcheck SC2020 in `merge_chromium_features`: replaced
  `tr ',[:space:]' '\n\n'` (implementation-defined when source/dest
  char-class lengths differ — GNU/BSD pad, BusyBox doesn't) with
  `awk -v RS='[,[:space:]]+'` for unambiguous splitting across all
  tr variants. Was a real cross-platform risk for Alpine, OpenWrt,
  and other minimal distros.

## [6.8.9] — 2026-05-09

### Removed
- `FRIGATE_LIVE_MODE` and `FRIGATE_LIVE_STORAGE_KEY` config vars,
  `apply_frigate_live_mode_default` resolver, and the live-mode
  localStorage seed in the helper extension JS (introduced in v6.8.8).
  Verified against a live Frigate instance that Birdseye's player
  choice is hardcoded server-side from `birdseye.restream` config —
  there's no client-side localStorage override for it. The seed wrote
  keys Frigate doesn't read. Replacing with documentation honesty.

### Added
- `--doctor` warning that fires when `chromium_vaapi_uses_legacy_i965`
  returns true *and* any instance has `MODE=chrome` on a Frigate
  Birdseye URL. Recommends `MODE=vlc` with the go2rtc RTSP stream as
  the workaround that actually works on the affected hardware combo
  (Sandy Bridge through Coffee Lake Intel iGPUs hitting the upstream
  Chromium-MSE freeze in issue #1). Also notes the Frigate-side
  alternative (`birdseye.restream: false`) for users who need to
  keep the web UI.

## [6.8.8] — 2026-05-09 (superseded by v6.8.9)

Attempted to pre-seed Frigate's "Preferred Live Mode" via localStorage
from the helper extension. The model was wrong for current Frigate;
fully reverted in v6.8.9. Listed for completeness; no users should
deploy this version.

## [6.8.7] — 2026-05-09

### Added
- `chromium_vaapi_uses_legacy_i965` detector: parses `vainfo` output
  for `Intel i965 driver`, falls back to checking
  `/usr/lib/x86_64-linux-gnu/dri/i965_drv_video.so` presence when
  libva-utils isn't installed. Cached on first call.
- `UseChromeOSDirectVideoDecoder` is now added to the merged disable-
  features list **only** on hardware where libva loaded the legacy
  i965 driver (Sandy Bridge through Coffee Lake Intel iGPUs).
  Newer iHD / Mesa-VAAPI installs keep Chromium's preferred direct
  decoder path.

### Changed
- v6.8.6 had blanket-disabled the feature for everyone; v6.8.7 gates
  it on the i965 detector.

## [6.8.5] — 2026-05-08

### Added
- `--autoplay-policy=no-user-gesture-required`: addresses the issue
  #1 symptom where MSE-backed `<video>` stalls after buffer underruns
  and Chromium's autoplay policy refuses to resume without a user
  gesture (visible as "page alive, sidebar GIFs animating, only the
  video grid frozen").
- `MediaSessionService` and `HardwareMediaKeyHandling` added to the
  merged disable-features list — defensive, prevents two kiosks
  pointed at the same stream from fighting over the active media
  session.

## [6.8.4] — 2026-05-08

### Fixed
- v6.8.3's `merge_chromium_features` correctly merges the distro's
  `--enable-features=` / `--disable-features=` from `/etc/chromium.d/*`
  with kiosk-monitor's additions. Reporter's `ps` output confirms
  the merged enable list now contains `VaapiVideoDecoder`,
  `VaapiVideoEncoder`, `VaapiVideoDecodeLinuxGL`, and
  `UseChromeOSDirectVideoDecoder` alongside `OverlayScrollbar` and
  `UseOzonePlatform` — Chromium 147 reports `Video Decode: Hardware
  accelerated` in `chrome://gpu`.

## [6.8.3] — 2026-05-08

Three fixes addressing the freeze symptom in
[#1](https://github.com/extremeshok/kiosk-monitor/issues/1):

### Added
- Helper to read the distro Chromium wrapper's feature flags
  (`/etc/chromium.d/*.conf`, `/etc/chromium-browser/default`,
  `/etc/chromium*/customizations/*`, `~/.config/chromium-flags.conf`)
  and merge them with kiosk-monitor's additions before launch.
  Chromium's command-line parser is last-wins on repeated switches,
  so a bare `--enable-features=…` of our own would silently strip
  the distro's VAAPI enablement.
- Kiosk-mode background-throttling triplet:
  `--disable-background-timer-throttling`,
  `--disable-renderer-backgrounding`,
  `--disable-backgrounding-occluded-windows`. Plus
  `IntensiveWakeUpThrottling`, `BackForwardCache`, and
  `CalculateNativeWinOcclusion` in the merged disable-features
  list. Keeps JS timers and video pumps responsive when the
  compositor's occlusion detection misfires on multi-monitor X11.
- `capture_output_hash` X11 path now crops to the per-output
  rectangle. Tries `import -window root -crop` (ImageMagick), then
  `maim -g`, falling back to `xwd -root` when neither crop tool is
  installed. Closes the long-standing comment that admitted any
  motion on either display reset the freeze counter on multi-monitor
  X11.

## [6.8.2] — 2026-05-07

### Fixed
- Dropped `--width`, `--height`, `--video-x`, `--video-y` from the
  VLC launch flags. They didn't size the window — they enforced the
  video output buffer dimensions, which suppressed VLC's autoscale
  and rendered a 1080p RTSP source at native size in the top-left
  quadrant of a 4K display. Window placement is already handled
  post-launch by labwc rules + `route_window_to_output_x11` /
  wmctrl. Verified on a 4K Hisense TV with 1080p RTSP mosaic
  filling 3840×2160.

## [6.8.1] — 2026-04-24

### Fixed
- Frigate-helper extension JS had `setAll(THEME_ALIASES, DARK)` /
  `setAll(COLOR_ALIASES, THEME)` — wrote "dark" into theme keys
  and the theme name into colour keys. Swapped to the correct
  `setAll(THEME_ALIASES, THEME)` / `setAll(COLOR_ALIASES, DARK)`.
- Various kiosk-hardening fixes (config quoting via `quote_config_value`,
  `WAIT_FOR_URL` gating of the waiting-page launch, labwc-rules
  handling for single-instance configs that pin OUTPUT explicitly,
  `--doctor` subcommand introduced).

## [6.8.0] — 2026-04-23

### Added
- Interactive service-management submenu in the TUI (install, enable
  on boot, start, stop, restart, tail logs).
- Dual-display Wayland verified end-to-end on labwc.

## [6.7.0] — 2026-03-21

### Added
- Dual-display X11 routing via wmctrl (drop fullscreen → move/resize
  to target output rect → re-add fullscreen), reasserted on every
  health-check tick to catch VLC's `--loop` window recreation.

## [6.6.0] — 2026-03-15

### Added
- "Waiting for target" page replaces silent URL wait. Chromium
  launches a local HTML page that polls the configured URL and
  navigates to it as soon as it responds.

## Older

See the git log for v6.0.0 → v6.5.0 release notes (TUI, --run
subcommand, X11 fallback support, smart Wayland wait, etc.).
