#!/bin/zsh
# Builds build/fastdesk.app and build/fastdesk-app.zip.
#
#   ./make-app.sh
#       Ad-hoc signature. Works, but macOS asks for the Screen Recording and Accessibility
#       permissions again after each build, and blocks a copy downloaded with a browser.
#
#   SIGN_ID="Developer ID Application: Your Name (TEAMID)" ./make-app.sh
#       Signed with your certificate: permissions survive rebuilds.
#       List yours with: security find-identity -v -p codesigning
#
#   SIGN_ID="Developer ID Application: ..." NOTARY_PROFILE=name ./make-app.sh
#       Also notarized by Apple, so a downloaded copy opens with the normal "are you sure?".
#       Needs a Developer ID certificate and a stored login:
#       xcrun notarytool store-credentials name --apple-id you@example.com --team-id TEAMID
#       Also writes build/fastdesk-macos-arm64.tar.gz, the command-line build.
set -e
cd "${0:A:h}"
swift build -c release
app=build/fastdesk.app
zip=build/fastdesk-app.zip
rm -rf "$app" "$zip"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp .build/release/fastdesk "$app/Contents/MacOS/fastdesk"
cp Resources/Info.plist "$app/Contents/Info.plist"
cp Resources/fastdesk.icns "$app/Contents/Resources/fastdesk.icns"

if [[ -n "$SIGN_ID" ]]; then
  # Hardened runtime and a timestamp are what notarization requires.
  codesign --force --options runtime --timestamp --sign "$SIGN_ID" "$app"
else
  codesign --force --sign - "$app"
fi

# Zipped without metadata files: `unzip` would write them into the bundle and break the signature.
pack() { ditto -c -k --norsrc --noextattr --keepParent "$app" "$zip" }
pack

if [[ -n "$NOTARY_PROFILE" ]]; then
  [[ -n "$SIGN_ID" ]] || { echo "NOTARY_PROFILE needs SIGN_ID"; exit 1 }
  xcrun notarytool submit "$zip" --keychain-profile "$NOTARY_PROFILE" --wait
  # Attach Apple's ticket to the app, so it opens without asking Apple, then zip that.
  # stapler ships with Xcode only, not with the command line tools.
  env -u DEVELOPER_DIR xcrun stapler staple "$app"
  pack

  # The command-line build: same binary, signed under its own name. A bare binary cannot carry
  # the ticket, so macOS looks it up online the first time.
  cli=build/cli/fastdesk
  rm -rf build/cli
  mkdir -p "$cli"
  cp .build/release/fastdesk fastdesk-host.command README.md "$cli/"
  codesign --force --options runtime --timestamp --identifier io.github.ruleking.fastdesk.cli --sign "$SIGN_ID" "$cli/fastdesk"
  ditto -c -k --norsrc --noextattr --keepParent "$cli" build/cli.zip
  xcrun notarytool submit build/cli.zip --keychain-profile "$NOTARY_PROFILE" --wait
  COPYFILE_DISABLE=1 tar czf build/fastdesk-macos-arm64.tar.gz -C build/cli fastdesk
  rm -f build/cli.zip
fi
echo "built $app and $zip"
