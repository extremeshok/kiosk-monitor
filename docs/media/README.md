# kiosk-monitor media guide

Visual documentation for the interactive configuration TUI.
This file is the asset inventory plus the refresh checklist.

## Current assets

1. `docs/media/main-menu.png`
   Top-level configuration menu (`v6.18.0`). Shows Quick-Start Presets,
   both instances, Frigate helper, Home Assistant / MQTT, Alerts (Webhook),
   timing, profile/logging, remote config sync, service state, Discover
   Streams, `--doctor`, and the save/apply actions.

2. `docs/media/service-menu.png`
   The **Service** submenu — status / install / enable at boot / start /
   stop / restart / view logs — all from inside the TUI. No CLI needed
   after first launch.

3. `docs/media/instance-edit.png`
   The **Instance 1** editor (mode, URL, `URL_LIST` playlist, rotation
   interval, output, resolution, rotation). Same screen is reused for
   instance 2.

4. `docs/media/frigate-menu.png`
   The **Frigate helper** submenu — dark mode, colour theme, Birdseye
   auto-fill, frameless UI (`FRIGATE_HIDE_CHROME`), *Chrome → JSMpeg
   (bypass MSE)* tristate (`auto` / `true` / `false`), Frigate auth
   (`:8971`), TLS setting, Birdseye grid size, and auto-size margin.

5. `docs/media/kiosk-monitor-demo.gif`
   Short animation that cycles through main menu → service submenu →
   instance editor → Frigate helper. Used as the hero animation in the
   README.

6. `docs/media/record-tui.sh`
   Helper script for re-recording the asciinema flow. Not required for
   PNG refresh (see below), kept for future cast-based captures.

## README placement

- Hero section: `docs/media/kiosk-monitor-demo.gif`
- Quick-tour section: `main-menu.png`, `service-menu.png`
- Configuration detail: `instance-edit.png`, `frigate-menu.png`

## Refresh guidance

Capture screenshots on the target Raspberry Pi itself — the rendering
is authentic labwc + lxterminal + whiptail.

### Prereqs (one-off, on the Pi)

```bash
sudo apt install wtype grim lxterminal whiptail
```

### Step-by-step capture procedure

1. **Stop the kiosk so the desktop is visible:**
   ```bash
   sudo systemctl stop kiosk-monitor
   ```

2. **Write a readable lxterminal profile** (16pt Monospace, no chrome):
   ```bash
   mkdir -p ~/.config/lxterminal
   cat > ~/.config/lxterminal/lxterminal.conf <<'CFG'
   [general]
   fontname=Monospace 16
   hidescrollbar=true
   hidemenubar=true
   geometry_columns=110
   geometry_rows=32
   CFG
   ```

3. **Prime sudo (TUI requires root):**
   ```bash
   sudo -v
   ```

4. **Create a clean placeholder config and launch the TUI on the Pi desktop** (uses `--config /tmp/demo.conf` so your live `/etc/kiosk-monitor/kiosk-monitor.conf`, private LAN IPs, and credentials stay untouched):
   ```bash
   cat > /tmp/demo.conf <<'CFG'
   MODE="chrome"
   URL="http://frigate.local:5000/#birdseye"
   OUTPUT="HDMI-A-1"
   MODE2="vlc"
   URL2="rtsp://frigate.local:8554/front_door"
   OUTPUT2="HDMI-A-2"
   CHROME_VIA_JSMPEG="auto"
   FRIGATE_HIDE_CHROME="true"
   DISPLAY_OFF_AT="23:00"
   DISPLAY_ON_AT="06:30"
   INSTANCE_MAX_MEM_MB="1536"
   MQTT_HOST="homeassistant.local"
   CFG

   export XDG_RUNTIME_DIR=/run/user/$(id -u)
   export WAYLAND_DISPLAY=wayland-0
   lxterminal --geometry=110x32 --command='sudo kiosk-monitor --config /tmp/demo.conf --configure' &
   sleep 4
   ```

5. **Capture each state** with `grim` and `wtype` for navigation (adjust `HDMI-A-1` to your active output if needed; after closing each submenu, `whiptail` redraws the main menu with cursor at item `0`, `presets`):
   ```bash
   shots=/tmp/tui-shots && mkdir -p "$shots"
   grim -o HDMI-A-1 "$shots/main-menu.png"

   # Navigate to "service" (9 Downs from presets) and snap the submenu.
   for _ in 1 2 3 4 5 6 7 8 9; do wtype -k Down; sleep 0.1; done
   wtype -k Return; sleep 1
   grim -o HDMI-A-1 "$shots/service-menu.png"

   wtype -k Escape; sleep 0.8
   # Main menu redraws at "presets" (index 0); 1 Down reaches "instance1".
   wtype -k Down; sleep 0.1
   wtype -k Return; sleep 1
   grim -o HDMI-A-1 "$shots/instance-edit.png"

   wtype -k Escape; sleep 0.8
   # Main menu redraws at "presets" (index 0); 3 Downs reaches "frigate".
   for _ in 1 2 3; do wtype -k Down; sleep 0.1; done
   wtype -k Return; sleep 1
   grim -o HDMI-A-1 "$shots/frigate-menu.png"
   ```

6. **Clean up and restart the kiosk:**
   ```bash
   pkill lxterminal
   rm -f /tmp/demo.conf
   sudo systemctl start kiosk-monitor
   ```

7. **Crop each PNG** to the terminal region (removes desktop wallpaper):
   ```bash
   # Locally on your workstation, after scp'ing the PNGs:
   for f in main-menu service-menu instance-edit frigate-menu; do
     ffmpeg -y -i $f.png -vf "crop=1620:800:150:160" docs/media/$f.png
   done
   ```

8. **Rebuild the GIF** from the cropped PNGs:
   ```bash
   rm -rf /tmp/gif-frames && mkdir /tmp/gif-frames
   frame=0
   for src in main-menu service-menu main-menu instance-edit main-menu frigate-menu; do
     for _ in $(seq 1 25); do
       cp "docs/media/$src.png" "/tmp/gif-frames/f$(printf '%05d' $frame).png"
       frame=$((frame+1))
     done
   done
   ffmpeg -y -framerate 12 -i /tmp/gif-frames/f%05d.png \
     -vf "scale=900:-1:flags=lanczos,split[a][b];[a]palettegen=max_colors=96[p];[b][p]paletteuse=dither=bayer" \
     docs/media/kiosk-monitor-demo.gif
   ```

## Refresh rules

- Capture real screens from the current TUI — never mock or redraw.
- Keep the lxterminal font at 16pt and geometry at 110x32 so every
  screenshot has the same proportions.
- Do not include personal hostnames, IPs, or camera credentials in the
  captured URLs. Pass `--config /tmp/demo.conf` with clean placeholder
  values (`frigate.local`, `homeassistant.local`) so you never need to
  edit `/etc/kiosk-monitor/kiosk-monitor.conf` on a live deployment.
- Re-run the crop + GIF build so every asset is regenerated consistently.

## v6.18.0 menu layout & refresh notes

The `v6.18.0` main menu (`_tui_main_menu`) has 17 entries in this order
(0-indexed from the top):

0. `presets` — **Quick-Start Presets** (10 templates: NVR / Dashboard / Signage / Fleet)
1. `instance1` — **Instance 1** (including `URL_LIST` playlist & rotation interval)
2. `instance2` — **Instance 2**
3. `frigate` — **Frigate helper** (Dark mode, Colour theme, Birdseye auto-fill, frameless `FRIGATE_HIDE_CHROME`, `CHROME_VIA_JSMPEG`, `:8971` auth, TLS, grid size, margin)
4. `mqtt` — **Home Assistant / MQTT**
5. `alerts` — **Alerts (Webhook)**
6. `timing` — **Timing & restart thresholds**
7. `profile` — **Profile / logging / VLC options**
8. `remote` — **Remote config sync**
9. `service` — **Service**
10. `discover` — **Discover Frigate / go2rtc RTSP streams**
11. `doctor` — **Run read-only diagnostic checks (`--doctor`)**
12. `editor` — **Open config in `$EDITOR`**
13. `reload` — **Reload config file**
14. `apply` — **Save and restart the service**
15. `save` — **Save changes and exit**
16. `quit` — **Discard changes and exit**

Capture tip: always launch with `sudo kiosk-monitor --config /tmp/demo.conf --configure`
so live `/etc/kiosk-monitor/kiosk-monitor.conf` stays untouched and no private
LAN IPs or credentials appear in the terminal. The four PNGs and
`kiosk-monitor-demo.gif` were regenerated for `v6.18.0` using this layout;
if you use the optional `record-tui.sh` asciinema helper instead of `grim`,
update its cursor-down counts to match the 17-entry order above.
