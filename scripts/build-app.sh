#!/bin/sh
# Builds dist/Holdfast.app (universal, sandboxed, hardened runtime), checks it, and zips it.
#   HOLDFAST_IDENTITY  codesign identity, ad hoc ("-") by default
#   HOLDFAST_SCRATCH   SwiftPM build folder, .build by default
set -eu
cd "$(dirname "$0")/.."

root=$(pwd -P)
scratch=${HOLDFAST_SCRATCH:-.build}
identity=${HOLDFAST_IDENTITY:--}
app=dist/Holdfast.app
binary=$app/Contents/MacOS/Holdfast
fail() { echo "build-app: $*" >&2; exit 1; }

# The prefix maps keep the builder's folder names out of the binary.
build() {
    swift build -c release --product Holdfast --scratch-path "$scratch" --arch arm64 --arch x86_64 \
        -Xswiftc -gnone -Xswiftc -file-prefix-map -Xswiftc "$root=." -Xcc "-ffile-prefix-map=$root=." "$@"
}
build
products=$(build --show-bin-path)

rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$products/Holdfast" "$binary"
cp Resources/Info.plist "$app/Contents/Info.plist"
cp Resources/Holdfast.icns Resources/PrivacyInfo.xcprivacy LICENSE "$app/Contents/Resources/"
# Removes local symbols and debug entries, which carry build paths.
strip -S -x "$binary"

if [ "$identity" = - ]; then timestamp=--timestamp=none; else timestamp=--timestamp; fi
codesign --force --options runtime "$timestamp" --entitlements Resources/Holdfast.entitlements --sign "$identity" "$app"

codesign --verify --strict --deep --verbose=2 "$app"
archs=$(lipo -archs "$binary")
for arch in arm64 x86_64; do
    case " $archs " in *" $arch "*) ;; *) fail "the binary lacks $arch" ;; esac
done
echo "Architectures: $archs"
entitlements=$(codesign -d --entitlements - --xml "$app" 2>/dev/null | plutil -convert xml1 -o - -)
echo "$entitlements"
case $entitlements in *com.apple.security.app-sandbox*) ;; *) fail "the app is not sandboxed" ;; esac
if echo "$entitlements" | grep -qi network; then fail "a network entitlement is present"; fi
for private in "$HOME" "$root"; do
    if LC_ALL=C grep -q -a -F -- "$private" "$binary"; then fail "the binary contains the path $private"; fi
done

version=$(plutil -extract CFBundleShortVersionString raw Resources/Info.plist)
zip=Holdfast-$version.zip
rm -f "dist/$zip" "dist/$zip.sha256"
# No extended attributes: they can record where files on the build machine came from.
ditto -c -k --norsrc --noextattr --keepParent "$app" "dist/$zip"
(cd dist && shasum -a 256 "$zip" > "$zip.sha256" && shasum -c "$zip.sha256")
ls -l "dist/$zip"
