#!/usr/bin/env bash
# Tests for URL-classification and pattern-derivation helpers:
#   - is_frigate_birdseye_url
#   - is_frigate_url
#   - derive_match_pattern
#   - _url_looks_like_media_for_vlc

# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
load_functions \
  _url_is_safe_arg \
  _frigate_extract_origin \
  _frigate_api_get \
  _frigate_verify_origin \
  is_frigate_birdseye_url \
  is_frigate_url \
  derive_match_pattern \
  _url_looks_like_media_for_vlc

TMPDIR=$(mktemp -d)
trap 'rm -rf "$TMPDIR"; _summary' EXIT
CURL_LOG="$TMPDIR/curl.log"
: > "$CURL_LOG"

cat >"$TMPDIR/curl" <<EOF
#!/usr/bin/env bash
url=\${@: -1}
printf '%s\n' "\$*" >> "$CURL_LOG"
has_w=0
for arg in "\$@"; do
  [ "\$arg" = "-w" ] && has_w=1
done
case "\$url" in
  # Verified Frigate origins
  http://192.168.3.92:30059/api/version)         printf '0.18.2-cfa08c5\n' ;;
  http://my-frigate.lan:30059/api/version)       printf '0.17.1\n' ;;
  http://192.168.1.50:5000/api/version)          printf '0.16.0\n' ;;
  https://192.168.1.50:8971/api/auth/first_time_login) printf '{"admin_first_time_login":false}\n' ;;
  http://frigate-cfg-only.lan:5000/api/config)   printf '{"birdseye":{"enabled":true}}\n' ;;
  # Non-Frigate apps (Blue Iris UI3, Grafana, generic :5000, auth-gated :8971, blog)
  http://blueiris.lan:81/*)                      printf '<html><title>Blue Iris UI3</title></html>\n' ;;
  http://grafana.local:3000/*)                   exit 22 ;;
  http://synology.lan:5000/*)                    printf '<html>DSM</html>\n' ;;
  http://frigate-blog.lan:8080/*)                printf '<html>Blog</html>\n' ;;
  https://other-app.lan:8971/*)
    [ "\$has_w" -eq 1 ] && { printf '401'; exit 0; }
    exit 22 ;;
  *) exit 22 ;;
esac
EOF
chmod +x "$TMPDIR/curl"
export PATH="$TMPDIR:$PATH"
declare -A _FRIGATE_ORIGIN_CACHE=()

# ---- is_frigate_birdseye_url ------------------------------------------

test_case "is_frigate_birdseye_url: no query → no-match"
assert_fails "plain root" is_frigate_birdseye_url "http://192.168.3.92:30059/"

test_case "is_frigate_birdseye_url: ?Birdseye (capitalized)"
assert_succeeds "capitalized Birdseye query" is_frigate_birdseye_url "http://192.168.1.194:30059/?Birdseye"

test_case "is_frigate_birdseye_url: ?birdseye (lowercase)"
assert_succeeds "lowercase birdseye query" is_frigate_birdseye_url "http://192.168.1.194:30059/?birdseye"

test_case "is_frigate_birdseye_url: ?birdseye=value"
assert_succeeds "birdseye with value" is_frigate_birdseye_url "http://example.com/?birdseye=1"

test_case "is_frigate_birdseye_url: &birdseye after another param"
assert_succeeds "amp-birdseye" is_frigate_birdseye_url "http://example.com/foo?bar=1&birdseye"

test_case "is_frigate_birdseye_url: API path is not Birdseye"
assert_fails "api/config" is_frigate_birdseye_url "http://192.168.3.92:30059/api/config"

test_case "is_frigate_birdseye_url: live-mode query is not Birdseye"
assert_fails "live=jsmpeg" is_frigate_birdseye_url "http://192.168.3.92:30059/?live=jsmpeg"

test_case "is_frigate_birdseye_url: #birdseye hash-route (Frigate's native form)"
assert_succeeds "hash birdseye" is_frigate_birdseye_url "http://192.168.3.92:30059/#birdseye"

test_case "is_frigate_birdseye_url: #birdseye/sub path"
assert_succeeds "hash birdseye sub" is_frigate_birdseye_url "http://192.168.3.92:30059/#birdseye/grid"

test_case "is_frigate_birdseye_url: #birdseye? with query"
assert_succeeds "hash birdseye qs" is_frigate_birdseye_url "http://192.168.3.92:30059/#birdseye?camera=1"

test_case "is_frigate_birdseye_url: #birdwatch (not Birdseye)"
assert_fails "hash birdwatch" is_frigate_birdseye_url "http://192.168.3.92:30059/#birdwatch"

test_case "is_frigate_birdseye_url: /?group=Birdseye camera group"
assert_succeeds "group=Birdseye" is_frigate_birdseye_url "http://frigate.local:5000/?group=Birdseye"

test_case "is_frigate_birdseye_url: /?group=birdseye&foo=1"
assert_succeeds "group=birdseye with extra param" is_frigate_birdseye_url "http://frigate.local:5000/?group=birdseye&foo=1"

test_case "is_frigate_birdseye_url: /?foo=1&group=Birdseye#top"
assert_succeeds "amp group=Birdseye" is_frigate_birdseye_url "http://frigate.local:5000/?foo=1&group=Birdseye#top"

test_case "is_frigate_birdseye_url: /?group=Entrance is NOT Birdseye"
assert_fails "other camera group" is_frigate_birdseye_url "http://frigate.local:5000/?group=Entrance"

# ---- is_frigate_url ---------------------------------------------------

test_case "is_frigate_url: Birdseye patterns match directly without network probing"
: > "$CURL_LOG"
assert_succeeds "birdseye hash route" is_frigate_url "http://192.168.3.92:30059/#birdseye"
assert_succeeds "birdseye query route" is_frigate_url "http://192.168.3.92:30059/?birdseye"
assert_succeeds "birdseye group query" is_frigate_url "http://192.168.3.92:30059/?group=birdseye"
assert_eq "0" "$(wc -l < "$CURL_LOG" | tr -d ' ')"

test_case "is_frigate_url: weak /?group=Entrance matches when origin verifies as Frigate"
_FRIGATE_ORIGIN_CACHE=()
assert_succeeds "verified Frigate camera group" is_frigate_url "http://192.168.3.92:30059/?group=Entrance"
assert_eq "yes" "${_FRIGATE_ORIGIN_CACHE[http://192.168.3.92:30059]:-}"

test_case "is_frigate_url: caches origin verification so repeat checks skip curl"
: > "$CURL_LOG"
assert_succeeds "cached Frigate origin" is_frigate_url "http://192.168.3.92:30059/?group=Driveway"
assert_eq "0" "$(wc -l < "$CURL_LOG" | tr -d ' ')"

test_case "is_frigate_url: weak *frigate*, :5000, :8971 match when origin verifies as Frigate"
_FRIGATE_ORIGIN_CACHE=()
assert_succeeds "verified frigate hostname" is_frigate_url "http://my-frigate.lan:30059/"
assert_succeeds "verified port 5000" is_frigate_url "http://192.168.1.50:5000/"
assert_succeeds "verified port 8971 via first_time_login" is_frigate_url "https://192.168.1.50:8971/"
assert_succeeds "verified port 5000 via /api/config fallback" is_frigate_url "http://frigate-cfg-only.lan:5000/"

test_case "is_frigate_url: rejects Blue Iris UI3 ?group=AllCameras when origin is not Frigate"
_FRIGATE_ORIGIN_CACHE=()
assert_fails "Blue Iris UI3 group" is_frigate_url "http://blueiris.lan:81/ui3.htm?group=AllCameras"
assert_eq "no" "${_FRIGATE_ORIGIN_CACHE[http://blueiris.lan:81]:-}"

test_case "is_frigate_url: rejects Grafana ?group=ops and non-Frigate :5000 / :8971 / hostname"
_FRIGATE_ORIGIN_CACHE=()
# Ensure configured Frigate credentials are never POSTed to unverified origins.
# shellcheck disable=SC2034 # tested against _frigate_verify_origin
FRIGATE_USER="admin"
# shellcheck disable=SC2034 # tested against _frigate_verify_origin
FRIGATE_PASSWORD="do-not-leak-password"
: > "$CURL_LOG"
assert_fails "Grafana with ?group=" is_frigate_url "http://grafana.local:3000/d/abc?group=ops"
assert_fails "non-Frigate port 5000" is_frigate_url "http://synology.lan:5000/"
assert_fails "non-Frigate port 8971 (HTTP 401)" is_frigate_url "https://other-app.lan:8971/"
assert_fails "non-Frigate hostname containing frigate" is_frigate_url "http://frigate-blog.lan:8080/"
assert_no_match '/api/login' "$(cat "$CURL_LOG")"
unset FRIGATE_USER FRIGATE_PASSWORD

test_case "is_frigate_url: rejects non-Frigate HTTP dashboard"
assert_fails "grafana" is_frigate_url "http://grafana.local:3000/d/abc"

test_case "is_frigate_url: rejects RTSP URL even with frigate hostname"
assert_fails "rtsp scheme" is_frigate_url "rtsp://frigate.local:8554/birdseye"

test_case "is_frigate_url: rejects empty string"
assert_fails "empty" is_frigate_url ""

# ---- derive_match_pattern ---------------------------------------------

test_case "derive_match_pattern: strips path and #fragment"
assert_eq "http://frigate.local:5000/*" "$(derive_match_pattern "http://frigate.local:5000/#birdseye")"

test_case "derive_match_pattern: strips ?query when no slash precedes ?"
assert_eq "http://frigate.local:5000/*" "$(derive_match_pattern "http://frigate.local:5000?group=Birdseye")"

test_case "derive_match_pattern: strips #fragment when no slash precedes #"
assert_eq "http://frigate.local:5000/*" "$(derive_match_pattern "http://frigate.local:5000#birdseye")"

test_case "derive_match_pattern: strips user:pass@ credentials (including @ in password)"
assert_eq "https://frigate.local:8971/*" "$(derive_match_pattern "https://viewer:s3cr@t@frigate.local:8971/#birdseye")"

test_case "derive_match_pattern: defaults missing scheme to http://"
assert_eq "http://frigate.local:5000/*" "$(derive_match_pattern "frigate.local:5000/#birdseye")"

test_case "derive_match_pattern: empty input falls back to http://*/*"
assert_eq "http://*/*" "$(derive_match_pattern "")"

# ---- _url_looks_like_media_for_vlc ------------------------------------

test_case "vlc-media: HTML root is NOT media"
assert_fails "plain root" _url_looks_like_media_for_vlc "http://192.168.3.92:30059/"

test_case "vlc-media: Frigate ?Birdseye URL is NOT media"
assert_fails "frigate birdseye web ui" _url_looks_like_media_for_vlc "http://192.168.1.194:30059/?Birdseye"

test_case "vlc-media: API path is NOT media"
assert_fails "api/config" _url_looks_like_media_for_vlc "http://192.168.3.92:30059/api/config"

test_case "vlc-media: .mp4 extension is media"
assert_succeeds ".mp4" _url_looks_like_media_for_vlc "http://example.com/video.mp4"

test_case "vlc-media: .MP4 case-insensitive"
assert_succeeds "uppercase ext" _url_looks_like_media_for_vlc "https://example.com/foo.MP4?token=abc"

test_case "vlc-media: .m3u8 manifest is media"
assert_succeeds ".m3u8" _url_looks_like_media_for_vlc "http://example.com/playlist.m3u8"

test_case "vlc-media: .mpd manifest is media"
assert_succeeds ".mpd (DASH)" _url_looks_like_media_for_vlc "http://example.com/manifest.mpd"

test_case "vlc-media: ?stream= query is media"
assert_succeeds "?stream=" _url_looks_like_media_for_vlc "http://example.com/cam?stream=main"

test_case "vlc-media: /live/ path segment is media"
assert_succeeds "/live/" _url_looks_like_media_for_vlc "http://example.com/path/live/stream"

test_case "vlc-media: ?format=mp4 query is media"
assert_succeeds "?format=mp4" _url_looks_like_media_for_vlc "http://example.com/api?format=mp4&token=xyz"

test_case "vlc-media: ?live=cam1 query is media"
assert_succeeds "?live=" _url_looks_like_media_for_vlc "https://example.com/api/play?live=cam1"
