#!/usr/bin/env bash
# Tests for chromium_distro_features, merge_chromium_features, and modern
# Chromium flag assembly in build_chrome_flags.
#
# Bare cmdline --enable-features=... is last-wins, so without merging we'd
# silently strip the distro's VAAPI enablement on Debian/Raspberry Pi OS.

# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
load_functions chromium_distro_features merge_chromium_features build_chrome_flags

# chromium_distro_features greps a fixed list of system paths. To run
# it against our fixture, override the function's file-glob with a
# shim that points at tests/fixtures/distro-chromium.conf only.
chromium_distro_features() {
  local kind=$1
  local switch="--${kind}-features="
  local combined="" features path
  local -a paths=( "$FIXTURES_DIR/distro-chromium.conf" )
  for path in "${paths[@]}"; do
    [ -r "$path" ] || continue
    while IFS= read -r features; do
      [ -n "$features" ] || continue
      combined+="${combined:+,}$features"
    done < <(
      sed -e '/^[[:space:]]*#/d' "$path" 2>/dev/null \
        | grep -hoE -- "${switch}[\"']?[A-Za-z0-9_,/\\-]+" 2>/dev/null \
        | sed -e "s|^${switch}||" -e "s|^[\"']||" -e "s|[\"']\$||"
    )
  done
  printf '%s\n' "$combined"
}

test_case "distro_features enable: parses distro VAAPI list"
assert_eq "VaapiVideoDecoder,VaapiVideoEncoder,VaapiVideoDecodeLinuxGL,UseChromeOSDirectVideoDecoder" \
  "$(chromium_distro_features enable)"

test_case "distro_features disable: parses distro disable list"
assert_eq "TFLiteLanguageDetectionEnabled,GlobalVaapiLock" \
  "$(chromium_distro_features disable)"

test_case "merge_chromium_features enable: distro + modern flags, deduped"
out=$(merge_chromium_features enable OverlayScrollbar AcceleratedVideoDecoder VaapiVideoDecoder)
assert_eq "VaapiVideoDecoder,VaapiVideoEncoder,VaapiVideoDecodeLinuxGL,UseChromeOSDirectVideoDecoder,OverlayScrollbar,AcceleratedVideoDecoder" "$out"

test_case "merge_chromium_features disable: distro + user, deduped"
out=$(merge_chromium_features disable Translate ChromeWhatsNewUI GlobalVaapiLock)
assert_eq "TFLiteLanguageDetectionEnabled,GlobalVaapiLock,Translate,ChromeWhatsNewUI" "$out"

test_case "merge_chromium_features: empty user input → distro only"
out=$(merge_chromium_features enable)
assert_eq "VaapiVideoDecoder,VaapiVideoEncoder,VaapiVideoDecodeLinuxGL,UseChromeOSDirectVideoDecoder" "$out"

test_case "merge_chromium_features: dedups across user args"
out=$(merge_chromium_features enable Foo Foo Bar Foo)
assert_match '(^|,)Foo(,|$)' "$out"
assert_eq "1" "$(printf '%s' "$out" | tr ',' '\n' | grep -c '^Foo$')"

test_case "merge_chromium_features: tolerates whitespace in user args"
out=$(merge_chromium_features enable "  Foo  Bar  ")
assert_match 'Foo' "$out"
assert_match 'Bar' "$out"
assert_match 'VaapiVideoDecoder' "$out"

# ---- build_chrome_flags modern Chromium flags -------------------------

# shellcheck disable=SC2034 # consumed by build_chrome_flags
declare -A INSTANCE_CLASS=( [1]="kiosk-monitor-chrome-1" )
# shellcheck disable=SC2034 # consumed by build_chrome_flags
SESSION_TYPE="wayland"
# shellcheck disable=SC2034 # consumed by build_chrome_flags
DEVTOOLS_AUTO_OPEN="false"
# shellcheck disable=SC2034 # consumed by build_chrome_flags
DEVTOOLS_REMOTE_PORT=""
# shellcheck disable=SC2034 # consumed by build_chrome_flags
IGNORE_TLS_ERRORS="false"
# shellcheck disable=SC2034 # consumed by build_chrome_flags
CHROME_SCALE=""
# shellcheck disable=SC2034 # consumed by build_chrome_flags
CHROME_EXTRA_ARGS=""
ensure_frigate_extension() { return 1; }

declare -a BUILT_FLAGS=()
build_chrome_flags 1 BUILT_FLAGS "/tmp/test-profile-1" 0 0 1920 1080
joined_flags=" ${BUILT_FLAGS[*]} "

test_case "build_chrome_flags: includes --no-memcheck"
assert_match ' --no-memcheck ' "$joined_flags"

test_case "build_chrome_flags: enables modern AcceleratedVideo* flags"
assert_match 'AcceleratedVideoDecoder' "$joined_flags"
assert_match 'AcceleratedVideoEncoder' "$joined_flags"
assert_match 'AcceleratedVideoDecodeLinuxGL' "$joined_flags"
assert_match 'AcceleratedVideoDecodeLinuxZeroCopyGL' "$joined_flags"

test_case "build_chrome_flags: preserves distro VAAPI flags via merge"
assert_match 'UseChromeOSDirectVideoDecoder' "$joined_flags"
assert_match 'TFLiteLanguageDetectionEnabled' "$joined_flags"

test_case "build_chrome_flags: omits dropped --disable-infobars"
assert_no_match '--disable-infobars' "$joined_flags"

test_case "build_chrome_flags: omits dropped --disable-translate"
assert_no_match '--disable-translate' "$joined_flags"

test_case "build_chrome_flags: omits dropped UseOzonePlatform feature"
assert_no_match 'UseOzonePlatform' "$joined_flags"

test_case "build_chrome_flags: omits dropped TranslateUI feature"
assert_no_match 'TranslateUI' "$joined_flags"

test_case "build_chrome_flags: sets --ozone-platform=wayland on Wayland"
assert_match ' --ozone-platform=wayland ' "$joined_flags"

# ---- missing / commented fixture files --------------------------------

test_case "chromium_distro_features: ignores full-line commented CHROMIUM_FLAGS"
TMP_CONF=$(mktemp)
cat >"$TMP_CONF" <<'CONF'
# CHROMIUM_FLAGS="--enable-features=CommentedOutFlag"
   # CHROMIUM_FLAGS="--disable-features=IndentedCommentFlag"
CHROMIUM_FLAGS="--enable-features=RealActiveFlag"
CONF
chromium_distro_features() {
  local kind=$1
  local switch="--${kind}-features="
  local combined="" features path
  local -a paths=( "$TMP_CONF" )
  for path in "${paths[@]}"; do
    [ -r "$path" ] || continue
    while IFS= read -r features; do
      [ -n "$features" ] || continue
      combined+="${combined:+,}$features"
    done < <(
      sed -e '/^[[:space:]]*#/d' "$path" 2>/dev/null \
        | grep -hoE -- "${switch}[\"']?[A-Za-z0-9_,/-]+" 2>/dev/null \
        | sed -e "s|^${switch}||" -e "s|^[\"']||" -e "s|[\"']\$||"
    )
  done
  printf '%s\n' "$combined"
}
assert_eq "RealActiveFlag" "$(chromium_distro_features enable)"
assert_eq "" "$(chromium_distro_features disable)"
rm -f "$TMP_CONF"

test_case "chromium_distro_features: missing file → empty"
chromium_distro_features() {
  local kind=$1
  local switch="--${kind}-features="
  local combined="" features path
  local -a paths=( "$FIXTURES_DIR/does-not-exist.conf" )
  for path in "${paths[@]}"; do
    [ -r "$path" ] || continue
    while IFS= read -r features; do
      combined+="${combined:+,}$features"
    done < <(grep -hoE -- "${switch}[A-Za-z0-9_,]+" "$path" 2>/dev/null)
  done
  printf '%s\n' "$combined"
}
assert_eq "" "$(chromium_distro_features enable)"

trap _summary EXIT
