# Turn a Raspberry Pi into a dedicated Frigate kiosk

*Camera wall on one screen, live stream on the other — auto-recovering,
survives reboots, built for Frigate 0.14–0.18.x, no daily babysitting.*

![kiosk-monitor TUI](media/kiosk-monitor-demo.gif)

If you run **Frigate** (0.14 through 0.18.x+) and you want a wall-mounted
display that Just Shows The Cameras, this is for you. `kiosk-monitor` runs
on a Raspberry Pi (stock **Raspberry Pi OS trixie 64-bit Desktop**),
launches Chromium in fullscreen pointed at your Frigate Birdseye or
camera-group view, and keeps it alive — across camera dropouts, Frigate
restarts, memory leaks, network blips, power outages, and HDMI hot-plugs.

On a Pi with two monitors, you can run the **Birdseye web UI on one
screen and a live RTSP stream on the other** — the same Pi, the same
service, two kiosks.

## Why not just set kiosk mode in Chromium?

Because kiosks in the wild fail in ways that aren't visible from the
browser:

- Frigate restarts → Chromium shows `ERR_CONNECTION_REFUSED` and stays
  stuck there until someone physically power-cycles the monitor.
- RTSP stream drops → VLC's video window disappears or re-opens on the
  wrong display.
- Cold boot → the Pi's Wayland compositor isn't ready when Chromium
  tries to open, so you get a black screen until someone logs in.
- Long-running Chromium sessions leak GPU/renderer memory → the kernel
  OOM-killer locks up the Pi until a hard reboot.
- Authenticated Frigate (`:8971`) expires its JWT cookie → Chromium lands
  on `/login`, and signing in manually redirects to `/` instead of
  `/#birdseye`.
- The browser process *crashes silently* → you only find out when
  someone walks past and notices nothing is on the wall.

`kiosk-monitor` is the watchdog layer that catches all of those:

- **Per-display freeze detection** — if Chromium or VLC shows an
  identical frame for N ticks, it gets restarted. Each monitor is
  checked against its own pixels, so a hang on one display never
  restarts the other.
- **URL & RTSP health checks** — probes HTTP/HTTPS targets (and VLC
  RTSP streams with `ffprobe`) every 30 s; after N failures, restarts
  only the affected instance.
- **"Waiting for target" page** — if Frigate isn't reachable on
  startup, Chromium shows a local page with a spinner and retry
  counter, then auto-navigates as soon as Frigate responds. No more
  blank black screens when the NVR boots slowly.
- **Memory guard & daily recycle** — restarts a leaking Chromium instance
  at `INSTANCE_MAX_MEM_MB` before OOM, or recycles cleanly on a
  `RESTART_SCHEDULE`.
- **Desktop readiness** — waits for the Wayland compositor (`labwc` on
  stock Pi OS trixie) to be up before launching anything.
- **Non-blocking per-instance storm protection** — if one display keeps
  flapping, only that instance backs off for 5 minutes while the second
  display stays supervised normally.

## What it looks like on a dual-monitor rig

- HDMI-A-1 (1920×1080): **Chromium fullscreen** on
  `http://frigate.local:5000/#birdseye` (or
  `https://frigate.local:8971/#birdseye` with auth) using the built-in
  Frigate helper for auto-sizing, frameless kiosk chrome hiding, dark
  high-contrast theming, and JSMpeg freeze bypass.
- HDMI-A-2 (1600×900): **VLC fullscreen** on an RTSP camera or Birdseye
  stream, hardened against clock-reset grey screens and auto-reconnecting
  with `--loop`.
- Both survive Frigate restarts, network blips, and unplug/replug
  events.
- A single `systemd` unit supervises both. Config reloads with
  `sudo systemctl reload kiosk-monitor` — no reboot.

## Install in 60 seconds

One command:

```bash
curl -fsSL https://raw.githubusercontent.com/extremeshok/kiosk-monitor/main/kiosk-monitor.sh \
  | sudo bash -s -- --install \
      --mode chrome --url 'http://frigate.local:5000/#birdseye' --output HDMI-A-1 \
      --mode2 vlc   --url2 'rtsp://user:pass@frigate.local:8554/cam1' --output2 HDMI-A-2
```

That's it. The installer:

1. Detects the desktop user (or take `--gui-user NAME`).
2. Writes `/etc/kiosk-monitor/kiosk-monitor.conf` and a systemd unit.
3. Enables + starts the service.

From then on:

```bash
sudo kiosk-monitor                             # interactive TUI (see below)
sudo kiosk-monitor --logs                      # tail journalctl for the service
kiosk-monitor --status                         # print current instance state + live RSS
kiosk-monitor --status --json                  # machine-readable JSON (Home Assistant / scripts)
sudo kiosk-monitor --doctor                    # read-only Frigate, labwc, and stream diagnostics
kiosk-monitor --discover-streams http://frigate.local:5000
                                               # print WebUI views + RTSP stream URLs
sudo kiosk-monitor --update                    # pull the latest release
```

## Frigate WebUI URL Cheat Sheet (0.14–0.18.x)

Frigate 0.14–0.18+ uses client-side React routing (`Live.tsx`) where exact
URL shape and casing matter:

| What you want | Correct URL | Notes |
| --- | --- | --- |
| **Dedicated Birdseye view** | `http://frigate.local:5000/#birdseye` | Must be lowercase `#birdseye`. Triggers Birdseye smart defaults and JSMpeg bypass automatically. |
| **Camera group dashboard** | `http://frigate.local:5000/?group=Entrance` | Matches a named group from Frigate's `camera_groups`. `/?group=Birdseye` also triggers Birdseye smart defaults. |
| **Single camera live view** | `http://frigate.local:5000/#front_door` | Uses the camera's exact name from `config.yml`. |
| **Authenticated HTTPS (0.14+)** | `https://frigate.local:8971/#birdseye` | Same hash/query routes on port `8971` (HTTP/2 enabled in Frigate 0.18+). See the [Authenticated HTTPS](#frigate-authenticated-https-port-8971) section below. |

> **Watch out for URL traps:**
> - **`/?Birdseye` or `/?birdseye`** — **not a Frigate 0.14–0.18 route.** Frigate ignores this query string and falls back to the default **All Cameras** dashboard (or whichever group was last saved in IndexedDB).
> - **`/#Birdseye`** (capital `B`) — Frigate's hash check is case-sensitive; use lowercase `/#birdseye`.
> - **`/birdseye`** (path without `#`) — hits Frigate's catch-all route and redirects straight to `/` (**All Cameras**), decoding every camera stream at once and easily pinning a kiosk CPU to 100%.

Not sure of your exact group or camera names? Run:

```bash
kiosk-monitor --discover-streams http://frigate.local:5000
```

It queries your Frigate server and prints copy-pasteable **Frigate WebUI
views** (`/#birdseye`, `/?group=<Name>`, `/#<camera>`) alongside all
available **RTSP streams**. `kiosk-monitor --doctor` also catches
`/?Birdseye`, `/#Birdseye`, and `/birdseye` URL traps automatically and
lists your server's real group names.

## The interactive menu

Run `sudo kiosk-monitor` from a terminal on the Pi and you get a
menu-driven editor for everything — no config-file hand-editing needed:

![Main menu](media/main-menu.png)

Each row is a category. `instance1` and `instance2` drive the two
displays; `frigate` covers Birdseye auto-fill, frameless chrome hiding,
theme, auth, and `CHROME_VIA_JSMPEG`; `discover` lets you pick either a
discovered Frigate WebUI view (`MODE=chrome`) or RTSP stream (`MODE=vlc`)
directly into an instance; `timing` covers health checks, memory guards,
and schedules; `service` manages the systemd unit itself (install, enable
on boot, start, stop, restart, tail logs):

![Service submenu](media/service-menu.png)

The instance editor is where most users spend their time — mode (chrome
or vlc), URL, which HDMI output, forced resolution and rotation if the
monitor misidentifies itself:

![Instance editor](media/instance-edit.png)

And Frigate-specific knobs that make the Birdseye grid fill the display
properly:

![Frigate helper menu](media/frigate-menu.png)

When you save changes, the TUI offers to **apply them** in place —
it saves to `/etc/kiosk-monitor/kiosk-monitor.conf` and restarts the
service so the new config is live without leaving the menu.

## Frigate-specific smart defaults, theming & frameless mode

If a Chrome instance `URL` targets Birdseye (`/#birdseye`,
`/?group=birdseye`, or legacy `/?birdseye`), the Frigate helper turns on
automatically for that instance (scoped per instance so a non-Frigate
second Chrome display is never modified):

| Setting | Smart default | What it does |
| --- | --- | --- |
| `FRIGATE_BIRDSEYE_AUTO_FILL` | `true` | Scales both dedicated `/#birdseye` (`#player-container`) and camera-group `/?group=...` (`.react-grid-layout.grid-layout`) views to fill the display. |
| `FRIGATE_DARK_MODE` | `Dark` | Sets `theme` in Frigate's theme storage (`Light`, `Dark`, `System`, or `None`). |
| `FRIGATE_THEME` | `High Contrast` | Sets `colorScheme` (`Default`, `Blue`, `Green`, `Nord`, `Red`, `High Contrast`, or `None`). |
| `FRIGATE_BIRDSEYE_WIDTH/HEIGHT` | auto from monitor res | No manual pixel math per display; set explicit integers to pin. |
| `FRIGATE_BIRDSEYE_MARGIN` | `80` | Leaves room for Frigate's sidebar and statusbar (automatically `0` when `FRIGATE_HIDE_CHROME=true`). |

Set any of those to `None` (or `false` for `FRIGATE_BIRDSEYE_AUTO_FILL`)
to explicitly opt out, or pin a specific value.

### Frameless edge-to-edge wall monitors (`FRIGATE_HIDE_CHROME`)

For wall displays where nobody interacts with Frigate's navigation bar,
set:

```ini
FRIGATE_HIDE_CHROME=true
```

This injects CSS that hides Frigate's desktop sidebar, bottom statusbar,
and dedicated-view Back/PiP top toolbar, sets the container background to
black, and zeroes out the auto-fill margin so the live video fills the
display edge-to-edge.

### Theme persistence on Frigate 0.14–0.18.x

Frigate's `ThemeProvider` reads a single `localStorage` key
(`frigate-ui-theme`, configurable via `FRIGATE_THEME_STORAGE_KEY`)
containing a JSON object:

```json
{"theme":"dark","colorScheme":"theme-high-contrast"}
```

`kiosk-monitor`'s extension writes valid JSON in this exact format before
Frigate hydrates, supporting `FRIGATE_DARK_MODE="Light"`, `"Dark"`, and
`"System"` (which tracks `prefers-color-scheme`), plus all built-in
Frigate color schemes (`theme-default`, `theme-blue`, `theme-green`,
`theme-nord`, `theme-red`, `theme-high-contrast`).

## Frigate Authenticated HTTPS (port 8971)

Since Frigate 0.14, the default external interface is **HTTPS on port
`8971`** with authentication enabled and an auto-generated self-signed
TLS certificate (while port `5000` remains the unauthenticated internal
HTTP port). In **Frigate 0.18.0+**, port `8971` also enables **HTTP/2**,
eliminating HTTP/1.1's 6-connection-per-origin browser limit when viewing
camera-group dashboards with many live streams.

`kiosk-monitor` supports authenticated `:8971` end-to-end across
Chromium auto-login, watchdog health checks, `CHROME_VIA_JSMPEG=auto`
probing, `--discover-streams`, and `--doctor`:

1. **Store credentials in a `0600` file (recommended)** so secrets stay
   out of `/etc/kiosk-monitor/kiosk-monitor.conf`:

   ```bash
   sudo install -m 0600 -o <GUI_USER> -g <GUI_USER> /dev/null /etc/kiosk-monitor/frigate.creds
   sudo tee /etc/kiosk-monitor/frigate.creds >/dev/null <<'EOF'
   FRIGATE_USER="kiosk"
   FRIGATE_PASSWORD="your-strong-password"
   EOF
   ```

   Then reference it in `/etc/kiosk-monitor/kiosk-monitor.conf`:

   ```ini
   MODE="chrome"
   URL="https://frigate.local:8971/#birdseye"
   FRIGATE_CREDENTIALS_FILE="/etc/kiosk-monitor/frigate.creds"
   IGNORE_TLS_ERRORS=true
   ```

   Alternatively, you can set `FRIGATE_USER` and `FRIGATE_PASSWORD`
   directly in `kiosk-monitor.conf` (keep the file mode `0640`
   `root:<GUI_USER>` — `--reconfig` and the TUI apply `0640`
   automatically, and `--doctor` warns if the file is world-readable).

2. **TLS certificates (`IGNORE_TLS_ERRORS`)**: Frigate generates a
   self-signed cert on `:8971` by default. Setting
   `IGNORE_TLS_ERRORS=true` passes `--ignore-certificate-errors` to
   Chromium and `-k` to `curl` probes. If you have a local CA or reverse
   proxy with a trusted certificate, leave `IGNORE_TLS_ERRORS=false` and
   install your CA cert into the Pi's system trust store instead.

3. **Discover streams & views over authenticated HTTPS**:

   ```bash
   kiosk-monitor --discover-streams https://frigate.local:8971 \
     --user kiosk --password 'your-strong-password' --insecure
   ```

   (If `FRIGATE_CREDENTIALS_FILE` / `FRIGATE_USER` / `IGNORE_TLS_ERRORS`
   are already in `kiosk-monitor.conf`, `--discover-streams` picks them
   up automatically.)

4. **How browser auto-login works**: whenever Frigate redirects Chromium
   to `/login` (on initial boot or after a JWT session expires), the
   extension posts to `/api/login` with `X-CSRF-TOKEN: 1` and redirects
   directly back to your configured `URL` — **preserving `/#birdseye` or
   `/?group=...`** (Frigate's own login form redirects to `/` and drops
   the route). Retries are capped at 3 attempts per 5 minutes in
   `sessionStorage` so a typo in credentials can never trigger Frigate's
   `failed_login_rate_limit`, and the extension directory/script are
   locked down to `0700`/`0600` owned by `GUI_USER`.

5. **Frigate 0.17+ user role requirement for Birdseye**: Frigate 0.17+
   hides Birdseye unless the logged-in user has access to **all cameras**
   (`hasFullCameraAccess`). Create your kiosk user with the built-in
   **`viewer`** role (unrestricted) or `admin` — a custom role restricted
   to a subset of cameras cannot view `/#birdseye`. `kiosk-monitor
   --doctor` probes `/api/profile` and warns immediately if the kiosk
   account has a camera-restricted role on a Birdseye URL.

### When Birdseye freezes after a few minutes on Chromium

Symptom: the camera grid stops updating after 1–2 minutes, but the
sidebar thumbnails keep animating and the page is otherwise alive.
Clicking another view in the UI revives the stream for a few tens of
seconds before it freezes again.

This is [issue #1](https://github.com/extremeshok/kiosk-monitor/issues/1).
CDP Media-domain analysis traced the root cause to Chromium's MSE
`ChunkDemuxer` cycling on `DEMUXER_UNDERFLOW` against the fmp4 stream
Frigate's go2rtc emits when `birdseye.restream: true` — reproduced on
both Pi 5 V3D (Wayland, no libva) and Intel i965 (X11), proving it's a
Chromium MSE pipeline issue rather than a GPU driver quirk.

You have three viable recipes, depending on which other clients you
need to keep working.

#### Recipe A — chrome-only kiosks: `birdseye.restream: false`

Simplest path. Edit Frigate's `config.yml`:

```yaml
birdseye:
  restream: false
```

Restart Frigate. Frigate's WebUI auto-selects its JSMpeg
canvas-over-WebSocket player for Birdseye when `restream` is false,
which doesn't touch Chromium's MSE pipeline at all. **Trade-off:**
the RTSP endpoint `rtsp://host:8554/birdseye` disappears. Per-camera
RTSP streams (`rtsp://host:8554/<camera_name>`) are unaffected.

#### Recipe B — keep RTSP and Chrome both working: `CHROME_VIA_JSMPEG=auto` (default)

Keep Frigate at `birdseye.restream: true` so VLC/HomeKit/etc. can still
pull `rtsp://host:8554/birdseye`. **Out of the box, `kiosk-monitor`
already handles this**: `CHROME_VIA_JSMPEG=auto` (the default) probes
each chrome+birdseye instance's Frigate `/api/config` at startup (using
your configured auth/TLS settings if on `:8971`), sees `restream: true`,
and automatically enables the extension's MSE-bypass shim. You can verify
with `kiosk-monitor --doctor`:

> `[ok] Chromium + Frigate Birdseye: extension JSMpeg shim active (CHROME_VIA_JSMPEG=true) — MSE chunk-demuxer freeze bypassed`

To force the shim on regardless of Frigate's setting, set
`CHROME_VIA_JSMPEG=true` (or pass `--chrome-via-jsmpeg` at install, or
toggle it from the TUI under *Frigate helper*). To opt out of the
auto-detect probe entirely, set `CHROME_VIA_JSMPEG=false` and use Recipe
A.

**Cold-boot & freeze auto-recovery:**
- **Cold-boot re-probe:** if the Pi boots faster than the network or
  Frigate, the startup probe fails while Chromium sits on the waiting
  page. The moment Frigate first responds to a health probe,
  `kiosk-monitor` immediately re-probes `/api/config`; if
  `birdseye.restream: true` is observed, it enables `force-jsmpeg.js`
  and relaunches Chromium right away instead of waiting for an MSE
  freeze.
- **Freeze auto-recovery:** if `birdseye.restream` is flipped to `true`
  on Frigate after startup and Chromium stalls for `STALL_RETRIES` ticks,
  the watchdog re-probes `/api/config`, enables the shim in memory, and
  regenerates the extension on the imminent restart. Operator-set
  `CHROME_VIA_JSMPEG=false` is always respected.

When active on a Birdseye view (`/#birdseye`, `/?group=birdseye`, or
legacy `/?birdseye`), `force-jsmpeg.js` runs in `world: "MAIN"` at
`document_start`, intercepts exact `/api/config` XHR (Frigate's axios
client) and `fetch` responses (leaving `/api/config/save` and other
subpaths untouched), and rewrites `birdseye.restream` to `false` before
Frigate's React app reads it. Frigate's `LiveBirdseyeView` and
`DraggableGridLayout` then mount Frigate's native JSMpeg `<canvas>`
player against `/live/jsmpeg/birdseye` (`ws://` or `wss://`). Chromium's
MSE pipeline is never invoked — the freeze can't happen. You keep the
full Frigate WebUI (camera labels, sidebar, click-to-zoom) while VLC can
pull `rtsp://.../birdseye` in parallel.

Verified end-to-end on Pi 5 against Frigate 0.17–0.18.x: with
`birdseye.restream: true` server-side and `CHROME_VIA_JSMPEG=auto`, the
page mounts a single 1920×1080 `<canvas>` painting live frames and zero
`<video>` elements while VLC simultaneously plays
`rtsp://.../birdseye`.

**Caveat:** `/api/config` responses seen by that browser session have
`birdseye.restream` rewritten to `false`. For a dedicated wall kiosk
that's invisible; if you also edit Frigate settings from the same
browser session, prefer Recipe A.

#### Recipe C — VLC instead of Chrome

If you don't need Frigate's WebUI chrome (camera labels, sidebar,
click-to-zoom) and just want the camera wall, point VLC at the RTSP
stream directly:

```ini
MODE="vlc"
URL="rtsp://frigate.local:8554/birdseye"
# or, if go2rtc is Docker-mapped to a non-standard port:
# URL="rtsp://frigate.local:30060/birdseye"
```

Run `kiosk-monitor --discover-streams http://frigate.local:5000` (or
`--rtsp-port N` for Docker-mapped ports) to print copy-pasteable RTSP
URLs and a ready-to-use `kiosk-monitor.conf` snippet.

#### When the VLC camera wall flashes grey, then footage returns

The restreamed birdseye (a go2rtc `libx264 -tune zerolatency` re-encode
of `/tmp/cache/birdseye`) delivers frames with an uneven cadence. VLC's
PCR arrives "late", it grows `pts_delay` (default `--clock-jitter` is
5000 ms), and periodically **resets its reference clock** to the
stream's RTCP clock — flashing the display solid grey until it re-locks.
The tell in `/tmp/kiosk-monitor-vlc-<id>.log`:

```
ES_OUT_SET_(GROUP_)PCR is called too late (pts_delay increased to … ms)
buffer deadlock prevented
Timestamp conversion failed … no reference clock
Could not get display date for timestamp 0
```

`kiosk-monitor` hardens live-stream URLs automatically
(`VLC_RTSP_HARDENING=auto`): `--clock-jitter=0`, `--clock-synchro=0`
(free-run on VLC's own clock — eliminates the grey clock-reset flash),
`--rtsp-tcp`, and a 1500 ms `--network-caching` jitter buffer. All
overridable via `VLC_EXTRA_ARGS`; set `VLC_CLOCK_SYNCHRO=-1` to restore
VLC's default if the slight added latency matters on your setup.

**Source-side complement (Frigate 0.17+):** set
`birdseye.idle_heartbeat_fps` to a small non-zero value in Frigate's
`config.yml` so the stream keeps emitting frames during idle periods and
never goes silent:

```yaml
birdseye:
  enabled: true
  mode: continuous
  restream: true
  idle_heartbeat_fps: 1.0
```

(`birdseye.idle_heartbeat_fps` was introduced in Frigate 0.17.0; range
`0.0–10.0`. `--doctor` warns automatically if you run VLC on RTSP
birdseye while Frigate still has `idle_heartbeat_fps: 0`.)

#### When Birdseye turns green/pink (YUV420p FIFO desync)

With `birdseye.restream: true`, Frigate writes headerless raw `yuv420p`
frames (`3.11 MB` at 1080p, far larger than Linux's 64 KiB pipe buffer)
into `/tmp/cache/birdseye` and `go2rtc` reads them with `ffmpeg`. If a
reader disconnects mid-frame and another client reconnects before
Frigate hits `BrokenPipeError` and recreates the FIFO, `go2rtc` locks
onto a shifted byte offset: luma (`Y`) bytes land in the chroma planes
(`U`/`V`), turning the entire wall neon green and pink with a ghosted
middle band.

`kiosk-monitor` detects this automatically (`CORRUPT_DETECT=auto`,
`CORRUPT_RETRIES=3`) inside the existing per-tick PPM capture — catching
both dual-polarity YUV desyncs and BT.601/BT.709 zero-buffer green
screens while requiring 2×2-quadrant spread so natural lawns, stuck
IR-cut cameras, or a single broken tile never false-positive.

- **Single kiosk on RTSP:** after `CORRUPT_RETRIES` hits, `kiosk-monitor`
  fires a `corrupt_stream` alert webhook (if configured) and performs a
  non-blocking 3 s stop/relaunch flush so `go2rtc` drops the producer and
  Frigate recreates `/tmp/cache/birdseye`. If corruption persists across
  restarts, restart cooldowns escalate (`5 min → 15 min → 30 min`) while
  holding the verdict at `corrupt-video` so displays never flicker to the
  desktop every few minutes.
- **Multiple kiosks sharing one Frigate `/birdseye` RTSP stream:**
  restarting one Pi leaves the other Pi subscribed, so `go2rtc`'s
  consumer refcount never hits `0` and the wedged producer stays alive.
  Deploy [`contrib/frigate-birdseye-watchdog.sh`](../contrib/frigate-birdseye-watchdog.sh)
  on the Frigate host (e.g., via root `cron` every minute or a systemd
  timer, stored on a persistent dataset on TrueNAS SCALE):

  ```bash
  # Example root crontab entry (checks every minute, 15-min cooldown,
  # 3 s s6 go2rtc recycle with zero Frigate downtime or lost recordings):
  * * * * * /path/to/frigate-birdseye-watchdog.sh --container frigate
  ```

  Test safely first with `--dry-run`. For Podman, Kubernetes, or custom
  setups, pass `--recovery-cmd "..."` (or switch viewports to
  `MODE="chrome"` with `CHROME_VIA_JSMPEG=true`, which uses Frigate's
  private JSMpeg pipe instead of `/tmp/cache/birdseye`).

#### Why the obvious "manual go2rtc.streams entry" doesn't work

If you keep `birdseye.restream: false` and add a manual
`go2rtc.streams.birdseye-rtsp` entry, it will produce no frames:
Frigate's `output/birdseye.py` only creates the `/tmp/cache/birdseye`
named pipe when `birdseye.restream: true`. Recipe B above is the working
"have both Chrome and VLC" path.

#### Why simply deleting `window.MediaSource` doesn't help on Frigate 0.17–0.18+

When `MediaSource` is absent, Frigate's `LiveBirdseyeView.tsx` falls back
to **WebRTC**, not JSMpeg — and WebRTC ICE negotiation frequently fails
on isolated LANs. Recipe B takes Frigate's explicit
`config.birdseye.restream === false → "jsmpeg"` branch by patching the
WebUI's view of `/api/config` instead.

## Diagnostics with `--doctor`

Run `sudo kiosk-monitor --doctor` anytime to inspect your Frigate + Pi
setup read-only. For Frigate targets, `--doctor` checks:

- **Live Frigate summary** — probes `/api/version` and `/api/config` and
  prints version, auth state, birdseye mode/resolution/`restream`/
  `idle_heartbeat_fps`, camera count, and group count.
- **URL trap detection** — flags `/?Birdseye`, `/?birdseye`,
  `/#Birdseye` (wrong case), and `/birdseye`, printing your server's
  actual group names so you can fix the URL in seconds.
- **Auth & TLS health** — distinguishes HTTP `401` (suggesting
  `FRIGATE_USER`/`FRIGATE_PASSWORD`/`FRIGATE_CREDENTIALS_FILE` or port
  `5000`) from TLS verification errors (suggesting
  `IGNORE_TLS_ERRORS=true` or installing your CA cert), checks whether
  `kiosk-monitor.conf` is world-readable when `FRIGATE_PASSWORD` is set
  inline, and warns if a Frigate 0.17+ user has a camera-restricted role
  on Birdseye.
- **JSMpeg & manifest parity** — confirms `CHROME_VIA_JSMPEG` resolution
  and verifies the on-disk `frigate-helper/manifest.json` includes
  `force-jsmpeg.js` when active.
- **Browser & compositor hygiene** — warns if `CHROMIUM_BIN` points at
  branded `google-chrome` (which removed `--load-extension` in v137),
  validates `~/.config/labwc/rc.xml` XML syntax, checks `wlopm` when
  display blanking is scheduled, and probes VLC RTSP streams for live
  video metadata.

## Hardening 24/7 wall displays (memory, recycles & night blanking)

Long-running Chromium camera walls can gradually accumulate GPU/renderer
memory over days or weeks. `kiosk-monitor` includes built-in safeguards
so the Pi stays responsive indefinitely:

```ini
# Restart only the leaking Chromium instance if its process-tree RSS hits 1500 MiB
INSTANCE_MAX_MEM_MB=1500

# Optional systemd cgroup backstop (adds MemoryMax=2G + OOMPolicy=continue on --install/--update)
SERVICE_MEMORY_MAX="2G"

# Clean daily recycle at 04:00 local time (instance 2 staggers +60s; no storm-backoff penalty)
RESTART_SCHEDULE="04:00"

# Optional overnight display blanking via wlopm (Wayland) or DPMS (X11)
DISPLAY_OFF_AT="23:00"
DISPLAY_ON_AT="06:30"
```

- **`INSTANCE_MAX_MEM_MB`** walks each instance's `/proc` process tree
  every watchdog tick and cleanly restarts only the instance that crosses
  the threshold (leaving SSH and a second display untouched). Live RSS is
  reported in `kiosk-monitor --status` and `kiosk-monitor --status --json`.
- **`RESTART_SCHEDULE`** recycles each instance once per day at the
  configured 24h local `HH:MM` (skipping freshly started processes under
  5 minutes old, staggering instance 2 by 60 seconds, and never tripping
  restart-storm backoff).
- **`DISPLAY_OFF_AT` / `DISPLAY_ON_AT`** powers each output off and back
  on cleanly using `wlopm --off/--on <OUTPUT>` on Wayland (preserving
  dual-display layout) or `xset dpms force off/on` on X11. While blanked,
  false output-miss, no-window, and freeze alarms are suppressed,
  `--status` reports `display-off`, and power is automatically restored
  if the service stops.
- **`CHROME_SCALE`** (e.g. `CHROME_SCALE="1.25"`) scales UI text and
  camera labels cleanly on 4K TVs without changing output resolution.

## Supervisor details (skip unless you care)

- Built-in health loop runs every `HEALTH_INTERVAL` seconds (default
  30 s). Screen freeze checks start after `SCREEN_DELAY` seconds
  (default 120 s) to skip the legitimate black screen during launch.
- Log rotation: both `/dev/shm/kiosk.log` and
  `/tmp/kiosk-monitor-vlc-<id>.log` are copy-truncated when they exceed
  `LOG_MAX_BYTES` (default 2 MiB). Journald sees every watchdog line too.
- Profile can live in tmpfs for SD-card longevity (`PROFILE_TMPFS=true`).
- Tailscale-aware: if `tailscaled.service` is enabled, the kiosk-monitor
  unit gets `Requires=` on it so the VPN is up before Chromium tries
  to resolve a `*.ts.net` Frigate URL.
- Home Assistant / script monitoring: run `kiosk-monitor --status --json`
  for structured JSON with service state, per-instance verdict, window
  mapping, health/stall counters, and RSS MiB (`FRIGATE_PASSWORD` is
  masked as `"***"`).

## Dual-display tested end-to-end

Dual-display is tested on **both labwc Wayland and X11**. On Wayland
fullscreen windows are placed on the requested output by moving the
pointer there before each launch (`wlrctl` + labwc placement policy
`cursor`); labwc window rules are still written (validated as XML and
auto-healed if ever corrupted) for decoration/window-switcher behavior and as a
backup for non-fullscreen windows. That placement is then verified, not
assumed: `WAYLAND_PLACEMENT_VERIFY` (default `auto`) reads back each VLC
window's actual output via the compositor's `wlr-foreign-toplevel`
protocol, so a surface that remaps onto the wrong HDMI after an RTSP
hiccup (or disappears entirely) gets caught and the affected instance
restarted instead of leaving a display stranded on the desktop. On X11
each instance is positioned directly via `--window-position` /
`--window-size` and re-verified via `wmctrl` on every health-check tick.

## One-line uninstall

```bash
sudo kiosk-monitor --remove --purge    # also drops /etc/kiosk-monitor
```

## Source + issues

GitHub: <https://github.com/extremeshok/kiosk-monitor>

If something doesn't work on your Pi model or your Frigate setup,
file an issue with:
- `kiosk-monitor --version`
- `kiosk-monitor --status`
- `sudo kiosk-monitor --doctor`
- `sudo kiosk-monitor --logs --lines 200 --no-follow`
