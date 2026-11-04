#!/bin/bash
# Makes deskhand's release from one staging folder (dist/stage) that is both a Claude Code plugin and a Gemini CLI
# extension: Deskhand.app signed with the Developer ID, notarized and stapled, packed as
#   dist/deskhand-<version>.zip    the Claude Code plugin (.claude-plugin/marketplace.json points at it)
#   dist/darwin.deskhand.tar.gz    the Gemini CLI extension (the asset name Gemini looks for on macOS)
#   dist/SHA256SUMS
# then rewrites .claude-plugin/marketplace.json with the zip's URL and sha256. It never publishes: it prints the
# gh command.
#   scripts/release.sh                 notarize with the notarytool profile $DESKHAND_NOTARY_PROFILE (default airscp-notary)
#   scripts/release.sh --no-notarize   the same without notarizing: for local checks, never for a release
set -euo pipefail
cd "$(dirname "$0")/.."

notarize=true
case "${1:-}" in
    "") ;;
    --no-notarize) notarize=false ;;
    *) echo "usage: $0 [--no-notarize]" >&2; exit 2 ;;
esac
version=$(sed -n 's/^let version = "\(.*\)"/\1/p' Sources/main.swift)
app=bin/Deskhand.app
stage=dist/stage
zip=dist/deskhand-$version.zip
tgz=dist/darwin.deskhand.tar.gz
url=https://github.com/kleash/deskhand/releases/download/v$version/deskhand-$version.zip

./build.sh
identity=${DESKHAND_SIGN_IDENTITY:-$(security find-identity -v -p codesigning \
    | sed -n 's/.*"\(Developer ID Application: [^"]*\)".*/\1/p' | head -n 1)}
if [ -n "$identity" ]; then
    # build.sh signs without a secure timestamp (fast, offline); notarization requires one.
    codesign --force --options runtime --timestamp --sign "$identity" "$app"
elif $notarize; then
    echo "No \"Developer ID Application\" identity in the Keychain: notarization needs one." >&2
    exit 1
fi
codesign --verify --strict --verbose=2 "$app"

rm -rf dist
mkdir -p dist
if $notarize; then
    notary=(--keychain-profile "${DESKHAND_NOTARY_PROFILE:-airscp-notary}")
    ditto -c -k --keepParent "$app" dist/notarize.zip
    echo "Notarizing (a few minutes)..."
    result=$(xcrun notarytool submit dist/notarize.zip "${notary[@]}" --wait --output-format json)
    echo "$result"
    if ! grep -Eq '"status" *: *"Accepted"' <<< "$result"; then
        id=$(sed -n 's/.*"id" *: *"\([^"]*\)".*/\1/p' <<< "$result")
        [ -n "$id" ] && xcrun notarytool log "$id" "${notary[@]}" >&2
        echo "Notarization wasn't accepted (Apple's log above)." >&2
        exit 1
    fi
    rm dist/notarize.zip
    xcrun stapler staple "$app"
    xcrun stapler validate "$app"
    spctl --assess --type execute --verbose=4 "$app"
fi

mkdir -p "$stage"
ditto "$app" "$stage/Deskhand.app"
cp -R packaging/. "$stage"
cp -R skills LICENSE README.md "$stage"
sed -i '' "s/@VERSION@/$version/" "$stage/.claude-plugin/plugin.json" "$stage/gemini-extension.json"

# No AppleDouble (._*) entries: an extractor other than Apple's would write them into the app and break its seal.
ditto -c -k --norsrc --noextattr --noqtn --noacl "$stage" "$zip"
COPYFILE_DISABLE=1 tar -czf "$tgz" -C "$stage" .
(cd dist && shasum -a 256 "$(basename "$zip")" "$(basename "$tgz")" > SHA256SUMS)
sha=$(shasum -a 256 "$zip" | cut -d' ' -f1)
sed -i '' -e "s|\"url\": \"[^\"]*\"|\"url\": \"$url\"|" -e "s|\"sha256\": \"[^\"]*\"|\"sha256\": \"$sha\"|" \
    .claude-plugin/marketplace.json

state="notarized and stapled"
$notarize || state="NOT notarized (local checks only, never release this)"
echo
echo "Built $zip and $tgz: $state. .claude-plugin/marketplace.json now points at $url (sha256 $sha)."
echo "Release it:"
echo "  gh release create v$version $zip $tgz dist/SHA256SUMS --title \"deskhand $version\" --notes-file <notes>"
echo "Then commit and push .claude-plugin/marketplace.json: Claude Code users get the new version only after that."
