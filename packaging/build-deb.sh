#!/usr/bin/env bash
# Build a Debian/Raspberry Pi OS .deb package for kiosk-monitor.
# Usage:
#   packaging/build-deb.sh [--version VER] [--out-dir DIR] [--output FILE] [--stage-only DIR]

set -Eeuo pipefail
umask 022

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO_ROOT=$(cd "$SCRIPT_DIR/.." && pwd)

VERSION_ARG=""
OUT_DIR=""
OUTPUT_FILE=""
STAGE_ONLY_DIR=""
TMP_STAGE=""

usage() {
  cat <<'EOF'
Usage: packaging/build-deb.sh [OPTIONS]

Build a Debian .deb package for kiosk-monitor.

Options:
  --version VER      Override package version (default: SCRIPT_VERSION in kiosk-monitor.sh)
  --out-dir DIR      Output directory for kiosk-monitor_<version>_all.deb (default: ./dist)
  --output FILE      Write the .deb to this exact path (overrides --out-dir filename)
  --stage-only DIR   Populate the staging tree in DIR without invoking dpkg-deb
  -h, --help         Show this help and exit
EOF
}

cleanup() {
  if [ -n "${TMP_STAGE:-}" ] && [ -d "$TMP_STAGE" ]; then
    rm -rf "$TMP_STAGE"
  fi
}
trap cleanup EXIT

while [ "$#" -gt 0 ]; do
  case "$1" in
    --version)
      shift
      [ "$#" -gt 0 ] || { echo "Error: --version requires a value" >&2; exit 1; }
      VERSION_ARG="$1"
      ;;
    --version=*)
      VERSION_ARG="${1#--version=}"
      ;;
    --out-dir)
      shift
      [ "$#" -gt 0 ] || { echo "Error: --out-dir requires a value" >&2; exit 1; }
      OUT_DIR="$1"
      ;;
    --out-dir=*)
      OUT_DIR="${1#--out-dir=}"
      ;;
    --output)
      shift
      [ "$#" -gt 0 ] || { echo "Error: --output requires a value" >&2; exit 1; }
      OUTPUT_FILE="$1"
      ;;
    --output=*)
      OUTPUT_FILE="${1#--output=}"
      ;;
    --stage-only)
      shift
      [ "$#" -gt 0 ] || { echo "Error: --stage-only requires a directory path" >&2; exit 1; }
      STAGE_ONLY_DIR="$1"
      ;;
    --stage-only=*)
      STAGE_ONLY_DIR="${1#--stage-only=}"
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      printf 'Error: unknown option: %s\n' "$1" >&2
      usage >&2
      exit 1
      ;;
  esac
  shift
done

required_files=(
  "$REPO_ROOT/kiosk-monitor.sh"
  "$REPO_ROOT/kiosk-monitor.conf.sample"
  "$REPO_ROOT/kiosk-monitor.bash-completion"
  "$REPO_ROOT/packaging/kiosk-monitor.1"
  "$REPO_ROOT/README.md"
  "$REPO_ROOT/CHANGELOG.md"
  "$REPO_ROOT/LICENSE"
)
for req in "${required_files[@]}"; do
  if [ ! -f "$req" ]; then
    printf 'Error: missing required source file: %s\n' "$req" >&2
    exit 1
  fi
done

if [ -n "$VERSION_ARG" ]; then
  RAW_VERSION="$VERSION_ARG"
else
  RAW_VERSION=$(sed -n 's/^SCRIPT_VERSION="\([^"]*\)".*/\1/p' "$REPO_ROOT/kiosk-monitor.sh" | head -n 1)
fi

if [ -z "$RAW_VERSION" ]; then
  echo "Error: unable to determine SCRIPT_VERSION from kiosk-monitor.sh" >&2
  exit 1
fi

# Strip optional leading 'v' tag prefix and convert prerelease hyphens
# (-rc, -beta, -alpha) to Debian tilde (~) so prereleases sort before final.
DEB_VERSION="${RAW_VERSION#v}"
DEB_VERSION=$(printf '%s' "$DEB_VERSION" | sed -E 's/-(rc|beta|alpha)/~\1/i')

if ! [[ "$DEB_VERSION" =~ ^[0-9][A-Za-z0-9.+~:-]*$ ]]; then
  printf 'Error: invalid Debian package version: %s\n' "$DEB_VERSION" >&2
  exit 1
fi

if [ -n "$STAGE_ONLY_DIR" ]; then
  mkdir -p "$STAGE_ONLY_DIR"
  STAGE_DIR="$STAGE_ONLY_DIR"
else
  TMP_STAGE=$(mktemp -d)
  STAGE_DIR="$TMP_STAGE/kiosk-monitor_${DEB_VERSION}_all"
  mkdir -p "$STAGE_DIR"
fi

# Install directly to /usr/local/bin/kiosk-monitor so the .deb matches
# kiosk-monitor.sh's INSTALL_DIR, systemd ExecStart, bash-completion, and
# --install/--update paths with a single canonical binary (no /usr/bin vs
# /usr/local/bin shadow-binary conflict).
install -d -m 0755 \
  "$STAGE_DIR/DEBIAN" \
  "$STAGE_DIR/usr/local/bin" \
  "$STAGE_DIR/etc/kiosk-monitor" \
  "$STAGE_DIR/etc/bash_completion.d" \
  "$STAGE_DIR/usr/share/man/man1" \
  "$STAGE_DIR/usr/share/doc/kiosk-monitor"

install -m 0755 "$REPO_ROOT/kiosk-monitor.sh"              "$STAGE_DIR/usr/local/bin/kiosk-monitor"
install -m 0644 "$REPO_ROOT/kiosk-monitor.conf.sample"     "$STAGE_DIR/etc/kiosk-monitor/kiosk-monitor.conf.sample"
install -m 0644 "$REPO_ROOT/kiosk-monitor.bash-completion" "$STAGE_DIR/etc/bash_completion.d/kiosk-monitor"
install -m 0644 "$REPO_ROOT/README.md"                     "$STAGE_DIR/usr/share/doc/kiosk-monitor/README.md"
install -m 0644 "$REPO_ROOT/CHANGELOG.md"                  "$STAGE_DIR/usr/share/doc/kiosk-monitor/CHANGELOG.md"

gzip -9nc "$REPO_ROOT/packaging/kiosk-monitor.1" > "$STAGE_DIR/usr/share/man/man1/kiosk-monitor.1.gz"
chmod 0644 "$STAGE_DIR/usr/share/man/man1/kiosk-monitor.1.gz"

{
  cat <<'EOF'
Format: https://www.debian.org/doc/packaging-manuals/copyright-format/1.0/
Upstream-Name: kiosk-monitor
Upstream-Contact: Adrian Jon Kriel <admin@extremeshok.com>
Source: https://github.com/extremeshok/kiosk-monitor

Files: *
Copyright: 2025 kiosk-monitor contributors
License: MIT
EOF
  sed -e 's/^$/./' -e 's/^/ /' "$REPO_ROOT/LICENSE"
} > "$STAGE_DIR/usr/share/doc/kiosk-monitor/copyright"
chmod 0644 "$STAGE_DIR/usr/share/doc/kiosk-monitor/copyright"

INSTALLED_SIZE=$(du -sk "$STAGE_DIR/usr" "$STAGE_DIR/etc" | awk '{s+=$1} END {print s+0}')

cat > "$STAGE_DIR/DEBIAN/control" <<EOF
Package: kiosk-monitor
Version: $DEB_VERSION
Section: admin
Priority: optional
Architecture: all
Maintainer: Adrian Jon Kriel <admin@extremeshok.com>
Installed-Size: $INSTALLED_SIZE
Depends: bash (>= 5.0), curl, python3
Recommends: chromium, vlc, grim, wlr-randr, wlrctl, whiptail, wlopm
Homepage: https://extremeshok.github.io/kiosk-monitor/
Description: Self-healing Chromium/VLC dual-display kiosk watchdog for Raspberry Pi
 Supervises Chromium and hardware-decoded VLC across one or two HDMI
 displays on Raspberry Pi OS (Wayland labwc and X11 fallback).
 .
 Includes per-output pixel freeze detection, HTTP/RTSP stream health
 probing, Wayland window-placement verification, zero-flicker CDP
 playlist rotation, pull-based remote fleet config sync, RSS memory
 limits, scheduled display power management, multi-NVR stream
 discovery, and an interactive whiptail configuration TUI.
EOF
chmod 0644 "$STAGE_DIR/DEBIAN/control"

# Never start an unconfigured service or touch /etc/kiosk-monitor/kiosk-monitor.conf.
# On upgrades of an already-running configured kiosk, try-restart reloads the new binary.
cat > "$STAGE_DIR/DEBIAN/postinst" <<'EOF'
#!/bin/sh
set -e

case "${1:-}" in
    configure)
        if [ -n "${2:-}" ] \
            && [ -f /etc/kiosk-monitor/kiosk-monitor.conf ] \
            && [ -f /etc/systemd/system/kiosk-monitor.service ] \
            && [ -d /run/systemd/system ] \
            && command -v systemctl >/dev/null 2>&1 \
            && systemctl is-active --quiet kiosk-monitor.service 2>/dev/null; then
            systemctl try-restart kiosk-monitor.service || true
        fi

        if [ ! -f /etc/kiosk-monitor/kiosk-monitor.conf ] \
            || [ ! -f /etc/systemd/system/kiosk-monitor.service ]; then
            echo "kiosk-monitor installed to /usr/local/bin/kiosk-monitor."
            echo "Run 'sudo kiosk-monitor --install ...' or 'sudo kiosk-monitor' to configure and enable the service."
        fi
        ;;
esac

exit 0
EOF
chmod 0755 "$STAGE_DIR/DEBIAN/postinst"

cat > "$STAGE_DIR/DEBIAN/prerm" <<'EOF'
#!/bin/sh
set -e

case "${1:-}" in
    remove|deconfigure)
        if command -v systemctl >/dev/null 2>&1; then
            if [ -d /run/systemd/system ] \
                && systemctl is-active --quiet kiosk-monitor.service 2>/dev/null; then
                systemctl stop kiosk-monitor.service || true
            fi
            if [ -f /etc/systemd/system/kiosk-monitor.service ]; then
                systemctl disable kiosk-monitor.service >/dev/null 2>&1 || true
            fi
        fi
        ;;
esac

exit 0
EOF
chmod 0755 "$STAGE_DIR/DEBIAN/prerm"

cat > "$STAGE_DIR/DEBIAN/postrm" <<'EOF'
#!/bin/sh
set -e

case "${1:-}" in
    remove)
        if [ -f /etc/systemd/system/kiosk-monitor.service ]; then
            rm -f /etc/systemd/system/kiosk-monitor.service
            if [ -d /run/systemd/system ] && command -v systemctl >/dev/null 2>&1; then
                systemctl daemon-reload >/dev/null 2>&1 || true
            fi
        fi
        ;;
    purge)
        if [ -f /etc/systemd/system/kiosk-monitor.service ]; then
            rm -f /etc/systemd/system/kiosk-monitor.service
            if [ -d /run/systemd/system ] && command -v systemctl >/dev/null 2>&1; then
                systemctl daemon-reload >/dev/null 2>&1 || true
            fi
        fi
        rm -rf /etc/kiosk-monitor
        ;;
esac

exit 0
EOF
chmod 0755 "$STAGE_DIR/DEBIAN/postrm"

if [ -n "$STAGE_ONLY_DIR" ]; then
  printf 'Staged: %s\n' "$STAGE_DIR"
  exit 0
fi

if ! command -v dpkg-deb >/dev/null 2>&1; then
  echo "Error: dpkg-deb not found. Install dpkg (or pass --stage-only DIR to inspect the staging tree)." >&2
  exit 1
fi

if [ -n "$OUTPUT_FILE" ]; then
  OUTPUT_DEB="$OUTPUT_FILE"
  mkdir -p "$(dirname "$OUTPUT_DEB")"
else
  OUT_DIR="${OUT_DIR:-$REPO_ROOT/dist}"
  mkdir -p "$OUT_DIR"
  OUTPUT_DEB="${OUT_DIR%/}/kiosk-monitor_${DEB_VERSION}_all.deb"
fi

if grep -q -- '--root-owner-group' < <(dpkg-deb --help 2>&1); then
  dpkg-deb --root-owner-group --build "$STAGE_DIR" "$OUTPUT_DEB"
elif command -v fakeroot >/dev/null 2>&1; then
  fakeroot dpkg-deb --build "$STAGE_DIR" "$OUTPUT_DEB"
else
  dpkg-deb --build "$STAGE_DIR" "$OUTPUT_DEB"
fi

printf 'Built: %s\n' "$OUTPUT_DEB"
