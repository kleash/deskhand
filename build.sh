#!/bin/bash
# Builds bin/Deskhand.app (universal: arm64 + x86_64, macOS 13+) and bin/deskhand, a symlink to the binary inside it.
# Signs with the Keychain's "Developer ID Application" identity when there is one (DESKHAND_SIGN_IDENTITY picks
# another), else ad hoc. A stable identity keeps the Screen Recording grant across rebuilds; ad hoc loses it.
set -euo pipefail
cd "$(dirname "$0")"
app=bin/Deskhand.app
rm -rf "$app" bin/deskhand
mkdir -p "$app/Contents/MacOS" bin/.obj
for arch in arm64 x86_64; do
    swiftc -O -target $arch-apple-macos13.0 -module-name deskhand -o bin/.obj/deskhand-$arch Sources/*.swift
done
lipo -create -output "$app/Contents/MacOS/deskhand" bin/.obj/deskhand-arm64 bin/.obj/deskhand-x86_64
version=$(sed -n 's/^let version = "\(.*\)"/\1/p' Sources/main.swift)
cat >"$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>io.github.kleash.deskhand</string>
<key>CFBundleName</key><string>Deskhand</string>
<key>CFBundleExecutable</key><string>deskhand</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>$version</string>
<key>CFBundleVersion</key><string>$version</string>
<key>LSUIElement</key><true/>
<key>LSMinimumSystemVersion</key><string>13.0</string>
</dict></plist>
PLIST
identity=${DESKHAND_SIGN_IDENTITY:-$(security find-identity -v -p codesigning | sed -n 's/.*"\(Developer ID Application: [^"]*\)".*/\1/p' | head -n 1)}
codesign --force --options runtime --timestamp=none --sign "${identity:--}" "$app"
ln -s Deskhand.app/Contents/MacOS/deskhand bin/deskhand
echo "Built $app (${identity:-ad hoc}) and bin/deskhand"
