#!/usr/bin/env bash
# Include public fields only. The Pages workflow runs this after app releases too.
set -euo pipefail
repo="repos/rabeeh-ta/baymac"
gh api "$repo" --jq '{stargazers_count}' > "$1/stars.json"
gh api "$repo/releases?per_page=8" --jq '
  [.[] | select(.draft == false and .prerelease == false) |
    {tag_name, html_url, published_at,
     assets: [.assets[] | select(.name == "Baymac.dmg" or .name == "Baymac.apk") | {name, size, browser_download_url}]}]
' > "$1/releases.json"
