#!/bin/bash
# Usage: build-app.sh [destination folder, default: build]
# Signs with SIGN_IDENTITY, else the first Apple Development certificate in the keychain,
# else ad hoc (macOS then forgets permissions on every rebuild).
set -euo pipefail
cd "$(dirname "$0")/.."
destination=${1:-build}
swift build -c release --product LogiMap

# Assemble outside the project: synced folders add file attributes that codesign rejects.
staging=$(mktemp -d)
trap 'rm -rf "$staging"' EXIT
app=$staging/LogiMap.app
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$(swift build -c release --show-bin-path)/LogiMap" "$app/Contents/MacOS/"
cp Resources/Info.plist "$app/Contents/"
cp Resources/AppIcon.icns "$app/Contents/Resources/"
xattr -cr "$app"

identity=${SIGN_IDENTITY:-$(security find-identity -v -p codesigning | awk '/"Apple Development/ {print $2; exit}')}
codesign --force --sign "${identity:--}" "$app"
codesign --verify --strict "$app"
[ -n "$identity" ] && echo "Signed with your certificate" || echo "Signed ad hoc (no valid certificate found)"

mkdir -p "$destination"
rm -rf "$destination/LogiMap.app"
ditto "$app" "$destination/LogiMap.app"
echo "Built $destination/LogiMap.app"
