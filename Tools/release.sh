#!/bin/zsh
# Builds a signed, notarized "dist/Cross Process-<version>.dmg" that opens
# without warnings on any Mac. Then Tools/publish.sh puts it on GitHub.
#
#     Tools/release.sh
#
# Needs, all kept out of this repository:
#   - a "Developer ID Application" certificate in the login keychain
#   - notarization credentials saved once, under the name below:
#       xcrun notarytool store-credentials cross-process-notary --apple-id <Apple ID> --team-id <team ID>
# The version and build number are set in Tools/build_app.sh.
set -euo pipefail
cd "${0:A:h}/.."

notary_profile=cross-process-notary
app=".build/Cross Process.app"
work=.build/release-work

identity=$(security find-identity -v -p codesigning | awk -F'"' '/Developer ID Application/ { print $2; exit }')
[[ -n $identity ]] || { echo "No Developer ID Application certificate in the keychain." >&2; exit 1; }
echo "==> Signing as $identity"

rm -rf $work; mkdir -p $work dist

echo "==> Building the app"
SIGN_IDENTITY=$identity Tools/build_app.sh
codesign --verify --deep --strict --verbose=2 $app
version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' $app/Contents/Info.plist)
build=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' $app/Contents/Info.plist)
echo "==> Cross Process $version ($build)"

echo "==> Notarizing the app"
ditto -c -k --keepParent $app $work/app.zip
xcrun notarytool submit $work/app.zip --keychain-profile $notary_profile --wait
xcrun stapler staple $app

echo "==> Building the DMG"
Tools/make_dmg.sh
dmg="dist/Cross Process-$version.dmg"
mv -f ".build/Cross Process.dmg" $dmg

echo "==> Signing and notarizing the DMG"
codesign --sign "$identity" --timestamp $dmg
xcrun notarytool submit $dmg --keychain-profile $notary_profile --wait
xcrun stapler staple $dmg

echo "==> What Gatekeeper will say on another Mac"
spctl --assess --type open --context context:primary-signature --verbose=2 $dmg
spctl --assess --type execute --verbose=2 $app
echo "==> Done: $dmg"
