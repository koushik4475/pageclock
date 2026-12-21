#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SELECTOR="$ROOT/scripts/select_latest_complete_release.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

cat > "$TMP/incomplete-latest.json" <<'JSON'
[
  {
    "tag_name": "v1.0.2+502",
    "draft": false,
    "prerelease": false,
    "published_at": "2026-12-21T08:00:00Z",
    "assets": []
  },
  {
    "tag_name": "v1.0.1+501",
    "draft": false,
    "prerelease": false,
    "published_at": "2026-12-20T10:00:00Z",
    "assets": [
      {
        "name": "PageClock-v1.0.1+501.apk",
        "state": "uploaded",
        "browser_download_url": "https://example.invalid/PageClock-v1.0.1+501.apk",
        "digest": "sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
      },
      {
        "name": "PageClock-v1.0.1+501.apk.sha256",
        "state": "uploaded",
        "browser_download_url": "https://example.invalid/PageClock-v1.0.1+501.apk.sha256"
      }
    ]
  },
  {
    "tag_name": "v1.0.4+600",
    "draft": true,
    "prerelease": false,
    "published_at": "2026-12-22T10:00:00Z",
    "assets": []
  },
  {
    "tag_name": "v1.0.4-rc.1+601",
    "draft": false,
    "prerelease": true,
    "published_at": "2026-12-22T09:00:00Z",
    "assets": []
  }
]
JSON

expected="$(printf '%s\t%s\t%s\t%s' \
  "v1.0.1+501" \
  "https://example.invalid/PageClock-v1.0.1+501.apk" \
  "https://example.invalid/PageClock-v1.0.1+501.apk.sha256" \
  "sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa")"
actual="$(bash "$SELECTOR" "$TMP/incomplete-latest.json" "2026-12-21T08:00:00Z")"
[[ "$actual" == "$expected" ]] || {
  echo "Incomplete latest release fallback selected the wrong signer baseline." >&2
  echo "Expected: $expected" >&2
  echo "Actual:   $actual" >&2
  exit 1
}

cat > "$TMP/latest-complete.json" <<'JSON'
[
  {
    "tag_name": "v1.0.2+502",
    "draft": false,
    "prerelease": false,
    "published_at": "2026-12-21T08:00:00Z",
    "assets": [
      {
        "name": "PageClock-v1.0.2+502.apk",
        "state": "uploaded",
        "browser_download_url": "https://example.invalid/PageClock-v1.0.2+502.apk",
        "digest": "sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
      },
      {
        "name": "PageClock-v1.0.2+502.apk.sha256",
        "state": "uploaded",
        "browser_download_url": "https://example.invalid/PageClock-v1.0.2+502.apk.sha256"
      }
    ]
  },
  {
    "tag_name": "v1.0.1+501",
    "draft": false,
    "prerelease": false,
    "published_at": "2026-12-20T10:00:00Z",
    "assets": []
  }
]
JSON

actual="$(bash "$SELECTOR" "$TMP/latest-complete.json" "2026-12-21T08:00:00Z")"
[[ "$actual" == "$(printf '%s\t%s\t%s\t%s' \
  "v1.0.2+502" \
  "https://example.invalid/PageClock-v1.0.2+502.apk" \
  "https://example.invalid/PageClock-v1.0.2+502.apk.sha256" \
  "sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb")" ]] || {
  echo "A complete latest release should remain the signer baseline." >&2
  exit 1
}

cat > "$TMP-no-complete-release.json" <<'JSON'
[
  {
    "tag_name": "v1.0.2+502",
    "draft": false,
    "prerelease": false,
    "published_at": "2026-12-21T08:00:00Z",
    "assets": []
  }
]
JSON
if bash "$SELECTOR" "$TMP-no-complete-release.json" "2026-12-21T08:00:00Z" >/dev/null 2>&1; then
  echo "Expected selector to fail when no complete published APK exists." >&2
  exit 1
fi

echo "Latest complete release selector tests passed."
