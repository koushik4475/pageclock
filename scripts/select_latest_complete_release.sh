#!/usr/bin/env bash
set -euo pipefail

if [[ $# -ne 2 ]]; then
  echo "usage: select_latest_complete_release.sh RELEASES_JSON LATEST_STABLE_PUBLISHED_AT" >&2
  exit 2
fi

RELEASES_JSON="$1"
LATEST_PUBLISHED_AT="$2"

if [[ ! -s "$RELEASES_JSON" || -z "$LATEST_PUBLISHED_AT" ]]; then
  echo "Release list or latest stable publication date is missing." >&2
  exit 1
fi

jq -er --arg latest_published_at "$LATEST_PUBLISHED_AT" '
  [
    .[]
    | select(.draft == false and .prerelease == false)
    | select((.published_at // "") <= $latest_published_at)
    | . as $release
    | select(($release.tag_name // "") | test("^v[0-9]+\\.[0-9]+\\.[0-9]+\\+[1-9][0-9]*$"))
    | select(any($release.assets[]?;
        .name == ("PageClock-" + $release.tag_name + ".apk")
        and .state == "uploaded"
        and (.browser_download_url // "") != ""))
    | select(any($release.assets[]?;
        .name == ("PageClock-" + $release.tag_name + ".apk.sha256")
        and .state == "uploaded"
        and (.browser_download_url // "") != ""))
  ]
  | sort_by(.published_at)
  | .[-1] // error("No stable release with a complete APK and checksum pair was found.")
  | . as $release
  | [
      $release.tag_name,
      ($release.assets
        | map(select(.name == ("PageClock-" + $release.tag_name + ".apk") and .state == "uploaded"))
        | first | .browser_download_url),
      ($release.assets
        | map(select(.name == ("PageClock-" + $release.tag_name + ".apk.sha256") and .state == "uploaded"))
        | first | .browser_download_url),
      ($release.assets
        | map(select(.name == ("PageClock-" + $release.tag_name + ".apk") and .state == "uploaded"))
        | first | (.digest // ""))
    ]
  | @tsv
' "$RELEASES_JSON"
