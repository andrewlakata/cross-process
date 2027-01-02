#!/bin/zsh
# Builds ".build/Cross Process.app": the release binary, Sparkle.framework,
# its Info.plist, the icon and a signature: ad-hoc, or Developer ID for a
# release. The icon comes from Tools/AppIcon.png (square, edge to edge),
# remade whenever it or Tools/make_icon.swift changes, twice over: an
# Assets.car that Xcode's actool compiles, which macOS 26 and later round
# and light themselves, and an .icns already rounded and inset
# (Tools/make_icon.swift) for older macOS, which shows icons as they are.
# That one is Tools/AppIcon-rounded.png, the art's own rounded version,
# when it's there.
#
#     Tools/build_app.sh && open ".build/Cross Process.app"
#     SIGN_IDENTITY="Developer ID Application" Tools/build_app.sh   # what Tools/release.sh does
set -euo pipefail
cd "${0:A:h}/.."

# The version people see, and the build number Sparkle compares: raise the
# build number with every release, or nobody is offered it.
version=0.1.10
build=11
# Sparkle's update feed and the public half of the key that signs updates
# (the private half is in the login keychain, under the account cross-process).
feed=https://raw.githubusercontent.com/andrewlakata/cross-process/main/appcast.xml
public_key=Nd6+UU1C0yNj2N4P3Knx8Wm0fR6NVNt9tm9g070QFdg=
identity=${SIGN_IDENTITY:--}

# The SDK goes to the link as -isysroot. Without it, SwiftPM's link stamps
# the app as built with the SDK of its minimum macOS (14), and macOS 26 and
# later then draw it in their old look instead of Liquid Glass.
sdk_path=$(xcrun --sdk macosx --show-sdk-path)
swift build -c release --product CrossProcess \
    -Xswiftc -Xclang-linker -Xswiftc -isysroot -Xswiftc -Xclang-linker -Xswiftc $sdk_path
sdk=$(vtool -show-build .build/release/CrossProcess | awk '$1 == "sdk" { print $2 }')
[[ ${sdk%%.*} -ge 26 ]] || { echo "built with the macOS $sdk SDK, not 26 or later" >&2; exit 1; }

app=".build/Cross Process.app"
rm -rf $app/Contents/Frameworks
mkdir -p $app/Contents/MacOS $app/Contents/Resources $app/Contents/Frameworks
cp .build/release/CrossProcess $app/Contents/MacOS/CrossProcess
ditto .build/release/Sparkle.framework $app/Contents/Frameworks/Sparkle.framework
# Its XPC services are only for sandboxed apps, and this one isn't.
rm -rf $app/Contents/Frameworks/Sparkle.framework/Versions/B/XPCServices $app/Contents/Frameworks/Sparkle.framework/XPCServices
# Lensfun's lens database, for lens corrections (CC BY-SA 3.0, see its licence beside it).
cp Sources/Lenses/Data/lensfun.json Sources/Lenses/Data/LENSFUN-LICENSE.txt $app/Contents/Resources/
# Sparkle's MIT licence, which has to travel with it.
cp .build/artifacts/sparkle/Sparkle/LICENSE $app/Contents/Resources/SPARKLE-LICENSE.txt

icon=$app/Contents/Resources/AppIcon.icns
art=Tools/AppIcon.png
rounded=Tools/AppIcon-rounded.png
if [[ ! -f $icon || Tools/make_icon.swift -nt $icon || ( -f $art && $art -nt $icon ) || ( -f $rounded && $rounded -nt $icon ) ]]; then
    if [[ -f $art && -f $rounded ]]; then swift Tools/make_icon.swift $icon $art $rounded
    elif [[ -f $art ]]; then swift Tools/make_icon.swift $icon $art
    else swift Tools/make_icon.swift $icon; fi
    rm -rf ${icon:r}.iconset
fi
# The image as an Icon Composer document, one layer, compiled into the
# Assets.car that macOS 26 and later take the icon from (CFBundleIconName).
# Without Xcode's actool, the .icns alone does.
assets=$app/Contents/Resources/Assets.car
if [[ -f $art && ( ! -f $assets || $art -nt $assets || $0 -nt $assets ) ]] && xcrun --find actool >/dev/null 2>&1; then
    # Absolute paths: actool reads relative ones against another folder.
    work=$PWD/.build/icon doc=$PWD/.build/icon/AppIcon.icon
    rm -rf $work && mkdir -p $doc/Assets $work/out
    cp $art $doc/Assets/AppIcon.png
    cat > $doc/icon.json <<'JSON'
{
  "groups" : [
    {
      "layers" : [ { "glass" : false, "image-name" : "AppIcon.png", "name" : "AppIcon" } ],
      "shadow" : { "kind" : "neutral", "opacity" : 0.5 },
      "translucency" : { "enabled" : false, "value" : 0.5 }
    }
  ],
  "supported-platforms" : { "squares" : [ "macOS" ] }
}
JSON
    xcrun actool $doc --compile $work/out --platform macosx --minimum-deployment-target 14.0 \
        --app-icon AppIcon --output-partial-info-plist $work/out/partial.plist >/dev/null
    cp $work/out/Assets.car $assets
fi

cat > $app/Contents/Info.plist <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>app.crossprocess.crossprocess</string>
<key>CFBundleName</key><string>Cross Process</string>
<key>CFBundleDisplayName</key><string>Cross Process</string>
<key>CFBundleExecutable</key><string>CrossProcess</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>CFBundleIconName</key><string>AppIcon</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>$version</string>
<key>CFBundleVersion</key><string>$build</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>NSHighResolutionCapable</key><true/>
<key>NSHumanReadableCopyright</key><string>Free software under the GNU GPL, version 3 or later.</string>
<key>SUFeedURL</key><string>$feed</string>
<key>SUPublicEDKey</key><string>$public_key</string>
<key>SUEnableAutomaticChecks</key><true/>
</dict></plist>
PLIST

# Inside out: Sparkle's helpers, the framework, then the app. A Developer ID
# signature gets the hardened runtime and a timestamp, which notarizing needs.
sign=(codesign --force --sign "$identity")
[[ $identity == - ]] || sign+=(--options runtime --timestamp)
sparkle=$app/Contents/Frameworks/Sparkle.framework
$sign $sparkle/Versions/B/Autoupdate
$sign $sparkle/Versions/B/Updater.app
$sign $sparkle
$sign $app
# So Finder and the Dock pick up a changed icon: their cache goes by the
# bundle's own date, which writing inside it does not change.
touch $app
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f $app
echo "built $app"
