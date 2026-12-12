#!/bin/zsh
set -eu
cd "${0:A:h}"
./build.sh --universal
xcrun lipo Baymac.app/Contents/MacOS/Baymac -verify_arch arm64 x86_64
# dmgbuild lays out the installer window (background, icon spot) without scripting Finder.
if ! python3 -c 'import sys; sys.exit(sys.version_info < (3, 10))'; then
    print -u2 "Packaging needs Python 3.10 or later for dmgbuild."
    exit 1
fi
tools="$(mktemp -d)"
trap 'rm -rf "$tools"' EXIT
python3 -m venv "$tools/venv"
"$tools/venv/bin/pip" install --quiet --disable-pip-version-check dmgbuild==1.6.7
mkdir -p dist
rm -f dist/Baymac.dmg
"$tools/venv/bin/dmgbuild" -s dmg-settings.py -D app=Baymac.app Baymac dist/Baymac.dmg
if [[ -n "${BAYMAC_NOTARY_PROFILE:-}" ]]; then
    codesign --force --timestamp --sign "$BAYMAC_SIGN_IDENTITY" dist/Baymac.dmg
    xcrun notarytool submit dist/Baymac.dmg --keychain-profile "$BAYMAC_NOTARY_PROFILE" --wait
    xcrun stapler staple dist/Baymac.dmg
    xcrun stapler validate dist/Baymac.dmg
fi
hdiutil verify dist/Baymac.dmg
# Verify the copy users receive, after dmgbuild has applied the Finder layout.
mount_point="$(mktemp -d)"
hdiutil attach -readonly -noautoopen -nobrowse -mountpoint "$mount_point" dist/Baymac.dmg >/dev/null
{
    codesign --verify --strict "$mount_point/Baymac.app"
} always {
    hdiutil detach -quiet "$mount_point"
    rmdir "$mount_point" 2>/dev/null || true
}
