# Zero-SSH Provisioning with Raspberry Pi Imager & `cloud-init`

Turn freshly flashed **Raspberry Pi OS trixie (Debian 13) 64-bit Desktop** SD cards into fully configured, self-healing kiosks on first boot — without ever plugging in a keyboard or logging in over SSH.

---

## How it works on Raspberry Pi OS trixie

Raspberry Pi OS trixie ships with **`cloud-init`** enabled out of the box using the **NoCloud** datasource on the FAT32 boot partition (`bootfs`, mounted at `/boot/firmware` once booted):

- `user-data` — YAML beginning with `#cloud-config` (hostname, desktop user, files written to `/etc/kiosk-monitor/`, and first-boot `runcmd` install).
- `network-config` — optional Wi-Fi or static-IP configuration written by Raspberry Pi Imager (or added manually for batch flashing).

Because `kiosk-monitor --install` preserves any pre-existing `/etc/kiosk-monitor/kiosk-monitor.conf` and its systemd service waits cleanly for the `labwc` Wayland desktop session to finish starting (`wait_for_gui_session` / `wait_for_display_ready`), provisioning via `cloud-init` works reliably on cold boot with zero race conditions.

---

## Step-by-step workflow (Raspberry Pi Imager)

1. Open **Raspberry Pi Imager** and select **Raspberry Pi OS (64-bit)** (Desktop, trixie).
2. Open **OS Customisation** and configure your **hostname**, **desktop user** (for example `pi`), **password / SSH key** (optional), **Wi-Fi**, and **locale/timezone**.
3. Write the image to your SD card or NVMe drive.
4. Re-insert or mount the `bootfs` FAT32 partition on your workstation:
   - **Recommended (merge with Imager's `user-data`):** Open the `user-data` file Imager generated on `bootfs` and **append** the `write_files:` and `runcmd:` sections from one of the examples below. Keep Imager's existing `#cloud-config` header, `hostname:`, and `users:` sections intact so you do not lose your desktop user or locale settings.
   - **Standalone (batch flashing):** If you are generating `user-data` from scratch without Imager Customisation, include `hostname:`, `users:` (with a password hash or `ssh_authorized_keys`), and `network-config` (see [Optional standalone `network-config`](#optional-standalone-network-config-wi-fi) below).
5. Safely eject, insert into the Raspberry Pi, connect HDMI and network, and power on.

First boot typically takes 60–120 seconds while `cloud-init` installs `kiosk-monitor` and brings up `labwc`, after which your configured kiosk appears automatically.

---

## Installing from a `.deb` release vs. latest `main`

Every `runcmd` block below works with either installation method:

### Option A: `.deb` release package (recommended for fleets)

Installs `/usr/local/bin/kiosk-monitor`, `/etc/bash_completion.d/kiosk-monitor`, `/etc/kiosk-monitor/kiosk-monitor.conf.sample`, and `man kiosk-monitor` via `apt-get`, automatically resolving helper packages (`wlrctl`, `whiptail`, etc.) from the stable versionless latest release URL:

```yaml
runcmd:
  - raspi-config nonint do_boot_behaviour B4
  - curl -fsSL --retry 5 --retry-delay 5 -o /tmp/kiosk-monitor.deb "https://github.com/extremeshok/kiosk-monitor/releases/latest/download/kiosk-monitor-all.deb"
  - apt-get update -qq
  - DEBIAN_FRONTEND=noninteractive apt-get install -y /tmp/kiosk-monitor.deb
  - rm -f /tmp/kiosk-monitor.deb
  - kiosk-monitor --install --gui-user pi --no-interactive --skip-apt
```

*(To pin an exact release across a fleet instead of tracking the latest release, substitute a specific `vX.Y.Z` tag URL from [GitHub Releases](https://github.com/extremeshok/kiosk-monitor/releases), e.g. `https://github.com/extremeshok/kiosk-monitor/releases/download/v6.18.0/kiosk-monitor-v6.18.0-all.deb`, and verify it against `SHA256SUMS`.)*

### Option B: Upstream installer (tracks latest `main`)

```yaml
runcmd:
  - raspi-config nonint do_boot_behaviour B4
  - sh -c 'curl -fsSL https://raw.githubusercontent.com/extremeshok/kiosk-monitor/main/kiosk-monitor.sh | bash -s -- --install --gui-user pi --no-interactive'
```

> **Note:** Replace `--gui-user pi` and `GUI_USER="pi"` in every example below if you chose a different desktop username in Raspberry Pi Imager. Passing `--gui-user` explicitly ensures unattended installation succeeds even before the graphical user logs in. `raspi-config nonint do_boot_behaviour B4` guarantees Desktop Autologin to Wayland (`labwc`).

---

## Ready-to-paste `user-data` examples

Each example below is valid `#cloud-config` YAML. If Raspberry Pi Imager already wrote a `user-data` file on `bootfs`, append only the `write_files:` and `runcmd:` keys to that file (do not duplicate `#cloud-config`).

### 1. Frigate NVR Birdseye Kiosk

Launches Frigate Birdseye edge-to-edge in Chromium with automatic JSMpeg MSE-freeze protection (`CHROME_VIA_JSMPEG=auto`), frameless UI (`FRIGATE_HIDE_CHROME=true`), RSS leak protection, and a clean 04:00 daily recycle:

```yaml
#cloud-config
write_files:
  - path: /etc/kiosk-monitor/kiosk-monitor.conf
    owner: root:root
    permissions: "0644"
    content: |
      GUI_USER="pi"
      MODE="chrome"
      URL="http://frigate.local:5000/#birdseye"
      OUTPUT="HDMI-A-1"

      CHROME_VIA_JSMPEG=auto
      FRIGATE_HIDE_CHROME=true
      INSTANCE_MAX_MEM_MB=1536
      RESTART_SCHEDULE="04:00"

runcmd:
  - raspi-config nonint do_boot_behaviour B4
  - curl -fsSL --retry 5 --retry-delay 5 -o /tmp/kiosk-monitor.deb "https://github.com/extremeshok/kiosk-monitor/releases/latest/download/kiosk-monitor-all.deb"
  - apt-get update -qq
  - DEBIAN_FRONTEND=noninteractive apt-get install -y /tmp/kiosk-monitor.deb
  - rm -f /tmp/kiosk-monitor.deb
  - kiosk-monitor --install --gui-user pi --no-interactive --skip-apt
```

<details>
<summary><strong>Variant: Authenticated Frigate HTTPS (:8971) with self-signed certificate</strong></summary>

Add a dedicated credentials file (`0640 root:pi`) so credentials stay out of `kiosk-monitor.conf`:

```yaml
#cloud-config
write_files:
  - path: /etc/kiosk-monitor/frigate.cred
    owner: root:root
    permissions: "0600"
    content: |
      FRIGATE_USER="kiosk"
      FRIGATE_PASSWORD="CHANGE_ME_READONLY_PASSWORD"

  - path: /etc/kiosk-monitor/kiosk-monitor.conf
    owner: root:root
    permissions: "0644"
    content: |
      GUI_USER="pi"
      MODE="chrome"
      URL="https://frigate.local:8971/#birdseye"
      OUTPUT="HDMI-A-1"

      IGNORE_TLS_ERRORS=true
      FRIGATE_CREDENTIALS_FILE="/etc/kiosk-monitor/frigate.cred"
      CHROME_VIA_JSMPEG=auto
      FRIGATE_HIDE_CHROME=true
      INSTANCE_MAX_MEM_MB=1536
      RESTART_SCHEDULE="04:00"

runcmd:
  - raspi-config nonint do_boot_behaviour B4
  - chown root:pi /etc/kiosk-monitor/frigate.cred
  - chmod 0640 /etc/kiosk-monitor/frigate.cred
  - curl -fsSL --retry 5 --retry-delay 5 -o /tmp/kiosk-monitor.deb "https://github.com/extremeshok/kiosk-monitor/releases/latest/download/kiosk-monitor-all.deb"
  - apt-get update -qq
  - DEBIAN_FRONTEND=noninteractive apt-get install -y /tmp/kiosk-monitor.deb
  - rm -f /tmp/kiosk-monitor.deb
  - kiosk-monitor --install --gui-user pi --no-interactive --skip-apt
```

</details>

---

### 2. Home Assistant Wall Dashboard

Full-screen Lovelace wall panel with 115% display scaling, overnight screen power-off via `wlopm` (layout-safe on Wayland, no false watchdog alarms), RSS guard, and a 04:00 daily recycle:

```yaml
#cloud-config
write_files:
  - path: /etc/kiosk-monitor/kiosk-monitor.conf
    owner: root:root
    permissions: "0644"
    content: |
      GUI_USER="pi"
      MODE="chrome"
      URL="http://homeassistant.local:8123/lovelace/wall-panel?kiosk"
      OUTPUT="HDMI-A-1"

      CHROME_SCALE="1.15"
      HEALTH_ACCEPT_AUTH_REQUIRED=true
      DISPLAY_OFF_AT="23:00"
      DISPLAY_ON_AT="06:30"
      INSTANCE_MAX_MEM_MB=1536
      RESTART_SCHEDULE="04:00"

runcmd:
  - raspi-config nonint do_boot_behaviour B4
  - curl -fsSL --retry 5 --retry-delay 5 -o /tmp/kiosk-monitor.deb "https://github.com/extremeshok/kiosk-monitor/releases/latest/download/kiosk-monitor-all.deb"
  - apt-get update -qq
  - DEBIAN_FRONTEND=noninteractive apt-get install -y /tmp/kiosk-monitor.deb
  - rm -f /tmp/kiosk-monitor.deb
  - kiosk-monitor --install --gui-user pi --no-interactive --skip-apt
```

*(For Home Assistant authentication options and live JSON health sensors, see [docs/home-assistant-guide.md](home-assistant-guide.md).)*

---

### 3. Dual-HDMI RTSP Camera Wall

Drives two independent hardware-decoded VLC RTSP streams across `HDMI-A-1` and `HDMI-A-2` with RTSP-over-TCP hardening, clock-loss prevention, `ffprobe` dead-stream probing, and Wayland output-placement verification:

```yaml
#cloud-config
write_files:
  - path: /etc/kiosk-monitor/kiosk-monitor.conf
    owner: root:root
    permissions: "0640"
    content: |
      GUI_USER="pi"

      MODE="vlc"
      URL="rtsp://viewer:CHANGE_ME@192.168.1.50:554/h264Preview_01_main"
      OUTPUT="HDMI-A-1"

      MODE2="vlc"
      URL2="rtsp://viewer:CHANGE_ME@192.168.1.51:554/h264Preview_01_main"
      OUTPUT2="HDMI-A-2"

      VLC_LOOP=true
      VLC_NO_AUDIO=true
      VLC_RTSP_HARDENING=auto
      HEALTH_RTSP=auto
      RESTART_SCHEDULE="04:00"

runcmd:
  - raspi-config nonint do_boot_behaviour B4
  - chown root:pi /etc/kiosk-monitor/kiosk-monitor.conf
  - chmod 0640 /etc/kiosk-monitor/kiosk-monitor.conf
  - curl -fsSL --retry 5 --retry-delay 5 -o /tmp/kiosk-monitor.deb "https://github.com/extremeshok/kiosk-monitor/releases/latest/download/kiosk-monitor-all.deb"
  - apt-get update -qq
  - DEBIAN_FRONTEND=noninteractive apt-get install -y /tmp/kiosk-monitor.deb
  - rm -f /tmp/kiosk-monitor.deb
  - kiosk-monitor --install --gui-user pi --no-interactive --skip-apt
```

*(Because RTSP credentials appear in `URL`/`URL2`, setting `kiosk-monitor.conf` to `0640 root:pi` keeps passwords unreadable to other local accounts. To mix a Chromium dashboard on `HDMI-A-1` with a VLC RTSP feed on `HDMI-A-2`, set `MODE="chrome"` and `URL="http://frigate.local:5000/#birdseye"`.)*

---

### 4. Fleet Remote Config (`{hostname}` Auto-Provisioning)

Flash dozens of SD cards with the **exact same `user-data` template** — changing only each Pi's `hostname` in Raspberry Pi Imager (for example `lobby-pi-01`, `cafeteria-pi-02`, `dock-pi-03`). On boot, each Pi expands `{hostname}` locally, pulls its allowlisted display/playlist/schedule config over HTTPS with ETag conditional caching, and caches validated snapshots for offline reboots:

```yaml
#cloud-config
write_files:
  - path: /etc/kiosk-monitor/remote.auth
    owner: root:root
    permissions: "0600"
    content: |
      Authorization: Bearer CHANGE_ME_READONLY_FLEET_TOKEN

  - path: /etc/kiosk-monitor/kiosk-monitor.conf
    owner: root:root
    permissions: "0644"
    content: |
      GUI_USER="pi"

      # Local fallback used only if the config server is unreachable on very first boot
      MODE="chrome"
      URL="https://signage.example.com/fallback"
      OUTPUT="HDMI-A-1"

      # Pull-based fleet overlay ({hostname} expands from `hostname -s`)
      REMOTE_CONFIG_URL="https://config.example.com/kiosks/{hostname}.conf"
      REMOTE_CONFIG_INTERVAL=300
      REMOTE_CONFIG_AUTH_FILE="/etc/kiosk-monitor/remote.auth"
      REMOTE_CONFIG_ALLOW_INSECURE_HTTP=false

      PROFILE_TMPFS=true
      STALL_RETRIES=0
      INSTANCE_MAX_MEM_MB=1536
      RESTART_SCHEDULE="04:00"

runcmd:
  - raspi-config nonint do_boot_behaviour B4
  - chown root:pi /etc/kiosk-monitor/remote.auth
  - chmod 0640 /etc/kiosk-monitor/remote.auth
  - curl -fsSL --retry 5 --retry-delay 5 -o /tmp/kiosk-monitor.deb "https://github.com/extremeshok/kiosk-monitor/releases/latest/download/kiosk-monitor-all.deb"
  - apt-get update -qq
  - DEBIAN_FRONTEND=noninteractive apt-get install -y /tmp/kiosk-monitor.deb
  - rm -f /tmp/kiosk-monitor.deb
  - kiosk-monitor --install --gui-user pi --no-interactive --skip-apt
```

*(For remote payload formats — strict `KEY=VALUE` or flat JSON — SHA-256 pinning, and the 39-key allowlist security model, see [docs/remote-config-signage.md](remote-config-signage.md).)*

---

## Optional: Standalone `network-config` (Wi-Fi)

If you batch-flash SD cards from a script without Raspberry Pi Imager's OS Customisation dialog, place a `network-config` file alongside `user-data` on `bootfs` (Ethernet works automatically via DHCP without this file):

```yaml
version: 2
wifis:
  wlan0:
    dhcp4: true
    regulatory-domain: "US"
    access-points:
      "YOUR_WIFI_SSID":
        password: "YOUR_WIFI_PASSWORD"
```

---

## Verifying first boot & troubleshooting

If a display does not appear within 2 minutes of first power-on (or if you want to verify provisioning remotely), connect via SSH (if enabled in Imager) or attach a keyboard and run:

```bash
# Confirm cloud-init finished cleanly (or inspect any runcmd error)
cloud-init status --wait
sudo tail -n 80 /var/log/cloud-init-output.log

# Inspect live kiosk health, outputs, and remote-config sync status
kiosk-monitor --status
sudo kiosk-monitor --doctor

# Check recent watchdog journal logs
kiosk-monitor --logs --no-follow --lines 100
```

Common first-boot gotchas:

- **Merged `user-data` lost the desktop user:** Never overwrite Imager's `user-data` blindly if you rely on Imager's `users:` block — append `write_files:` and `runcmd:` to the existing file, and ensure `#cloud-config` appears only on line 1.
- **Permission denied on `remote.auth` or `frigate.cred`:** `kiosk-monitor.service` runs as the desktop user (`GUI_USER`), not `root`. Keep secret files `0640 root:<GUI_USER>` (or `0600 <GUI_USER>:<GUI_USER>`). Setting ownership inside `runcmd` (after `cloud-init` creates users) avoids user-ordering issues.
- **No network during `runcmd`:** On slow Wi-Fi or DHCP networks, `curl` can run before the link is ready. Using `curl --retry 10 --retry-delay 5 --retry-all-errors` in `runcmd` makes first-boot downloads resilient to slow Wi-Fi association.
- **Screen shows desktop login prompt instead of kiosk:** Verify Desktop Autologin is enabled (`sudo raspi-config nonint do_boot_behaviour B4 && sudo reboot`).

---

## Security notes

- Treat SD-card `user-data` files containing Wi-Fi PSKs, NVR passwords, or fleet Bearer tokens as secrets — never commit populated `user-data` templates to a public repository.
- Issue **read-only**, scoped tokens for `REMOTE_CONFIG_AUTH_FILE` and `FRIGATE_CREDENTIALS_FILE`.
- Keep `REMOTE_CONFIG_ALLOW_INSECURE_HTTP=false` (default) so fleet overlays require HTTPS with strict TLS verification, and consider pinning `REMOTE_CONFIG_SHA256` for immutable deployments.
- For high-assurance fleets, download `SHA256SUMS` alongside the `.deb` release asset in `runcmd` and verify it with `sha256sum -c` before calling `apt-get install`.
