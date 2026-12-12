#!/bin/zsh
set -eu
cd "${0:A:h}"
architectures=("$(uname -m)")
run=false
for arg in "$@"; do
    case "$arg" in
        --universal) architectures=(arm64 x86_64) ;;
        --run) run=true ;;
        *) print -u2 "Unknown option: $arg"; exit 2 ;;
    esac
done

build_dir="$(mktemp -d)"
trap 'rm -rf "$build_dir"' EXIT
for arch in "${architectures[@]}"; do
    xcrun swiftc -module-cache-path "${TMPDIR:-/tmp}/baymac-swift-modules" \
        -target "$arch-apple-macosx11.0" -O Sources/*.swift -o "$build_dir/Baymac-$arch"
done

rm -rf Baymac.app
mkdir -p Baymac.app/Contents/MacOS Baymac.app/Contents/Resources
cp Info.plist Baymac.app/Contents/Info.plist
if [[ -n "${BAYMAC_RELEASE_BUILD:-}" ]]; then
    plist=Baymac.app/Contents/Info.plist
    /usr/libexec/PlistBuddy -c "Set :CFBundleVersion $BAYMAC_RELEASE_BUILD" "$plist"
    /usr/libexec/PlistBuddy -c "Add :BaymacReleaseBuild string $BAYMAC_RELEASE_BUILD" "$plist"
    /usr/libexec/PlistBuddy -c "Add :BaymacGitHubRepository string $BAYMAC_RELEASE_REPOSITORY" "$plist"
fi
cp Resources/Baymac.icns Resources/MenuBarIcon.png Resources/MenuBarIconBusy.png Resources/Welcome.png Baymac.app/Contents/Resources/
xcrun lipo -create "$build_dir"/Baymac-* -output Baymac.app/Contents/MacOS/Baymac
# Drop local symbols; they only help debuggers and add about a third to the binary.
xcrun strip -x Baymac.app/Contents/MacOS/Baymac
# Sign with a stable identity when there is one, so macOS keeps Baymac's permissions across builds.
# make-signing-certificate.sh creates it. Without one, the build is ad hoc signed.
identity="${BAYMAC_SIGN_IDENTITY:-}"
if [[ -z "$identity" ]]; then
    identity="$(security find-certificate -c "Baymac Self-Signed" -Z 2>/dev/null | awk '/SHA-1 hash:/ { print $3; exit }')"
fi
if [[ -z "$identity" ]]; then
    print -u2 "No Baymac signing certificate; signing ad hoc. macOS will ask for permissions again after each build."
fi
sign_args=(--force --sign "${identity:--}")
if [[ -n "${BAYMAC_NOTARY_PROFILE:-}" ]]; then
    sign_args+=(--timestamp --options runtime)
fi
codesign "${sign_args[@]}" Baymac.app
codesign --verify --strict Baymac.app
if $run; then
    open Baymac.app
fi
