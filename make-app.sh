#!/bin/zsh
# Builds build/fastdesk.app.
#
#   ./make-app.sh                      ad-hoc signature: works, but macOS asks for the Screen
#                                      Recording and Accessibility permissions again after each build
#   SIGN_ID="Apple Development: ..." ./make-app.sh
#                                      signed with your certificate: permissions survive rebuilds
#                                      (list yours with: security find-identity -v -p codesigning)
set -e
cd "${0:A:h}"
swift build -c release
app=build/fastdesk.app
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp .build/release/fastdesk "$app/Contents/MacOS/fastdesk"
cp Resources/Info.plist "$app/Contents/Info.plist"
cp Resources/fastdesk.icns "$app/Contents/Resources/fastdesk.icns"
codesign --force --sign "${SIGN_ID:--}" "$app"
# Without metadata files: `unzip` would write them into the bundle and break the signature.
ditto -c -k --norsrc --noextattr --keepParent "$app" build/fastdesk-app.zip
echo "built $app and build/fastdesk-app.zip"
