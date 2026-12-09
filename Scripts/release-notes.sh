#!/bin/bash
set -euo pipefail
project_dir="$(cd "$(dirname "$0")/.." && pwd)"
version="${1:?Usage: release-notes.sh VERSION}"
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "Invalid version" >&2; exit 1; }
awk -v header="## [$version]" '
  index($0, header) == 1 { found = 1; next }
  found && /^## / { exit }
  found { print }
  END { if (!found) exit 1 }
' "$project_dir/CHANGELOG.md"
cat <<'NOTES'

### Install

Already on 1.3.0 or newer? VPN Keeper installs this update by itself (Settings → Updates).

First install, or updating from 1.2.x: choose `arm64` for Apple Silicon or `x86_64` for Intel, extract the ZIP, and move **VPN Keeper.app** to Applications. macOS 13+ and Cisco Secure Client / AnyConnect are required.

Builds are signed with the project's own "VPN Keeper Release" certificate, without Apple Developer ID or notarization: on first launch open the app from Finder with right-click → Open. Keep macOS protections enabled.

Choose **Always Allow** in the Keychain prompt once. Updates keep the same signer, so the grant survives them.

All release assets are built in CI. They contain no user profiles, QR exports, passwords, or Keychain data. `.sig` files are Ed25519 signatures checked by in-app updates; `.sha256` files provide download integrity checks.
NOTES
