#!/bin/zsh
# Publishes the DMG that Tools/release.sh built: a GitHub Release v<version>
# holding CrossProcess.dmg, then the update feed (appcast.xml on main)
# pointing at it, which is what every copy of the app checks.
#
#     RELEASE_NOTES=$'First change\nSecond change' Tools/publish.sh
#
# A change a line, with or without a leading "- "; they're listed on the
# GitHub Release and in Sparkle's update window. Needs Sparkle's signing key
# in the login keychain (account cross-process) and `gh` signed in.
set -euo pipefail
cd "${0:A:h}/.."

repo=andrewlakata/cross-process
name="Cross Process"
# The download's name: no space, which GitHub would turn into a dot.
asset=CrossProcess.dmg
app=".build/$name.app"
sign_update=.build/artifacts/sparkle/Sparkle/bin/sign_update

version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' $app/Contents/Info.plist)
build=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' $app/Contents/Info.plist)
minimum=$(/usr/libexec/PlistBuddy -c 'Print :LSMinimumSystemVersion' $app/Contents/Info.plist)
tag=v$version
source="dist/$name-$version.dmg"
[[ -f $source ]] || { echo "No $source: run Tools/release.sh first." >&2; exit 1; }
[[ -x $sign_update ]] || { echo "No $sign_update: run swift package resolve." >&2; exit 1; }
xcrun stapler validate -q $source || { echo "$source isn't notarized: run Tools/release.sh." >&2; exit 1; }
if gh release view $tag --repo $repo >/dev/null 2>&1; then
    echo "Release $tag already exists. Raise the version and build number in Tools/build_app.sh first." >&2
    exit 1
fi
[[ ${RELEASE_NOTES:-} != *']]>'* ]] || { echo "RELEASE_NOTES can't contain ]]>." >&2; exit 1; }

echo "==> $name $version ($build)"
# Always this name, so …/releases/latest/download/CrossProcess.dmg works.
work=.build/publish; rm -rf $work; mkdir -p $work
dmg=$work/$asset
cp $source $dmg

echo "==> Signing the update for Sparkle"
signature=$($sign_update --account cross-process $dmg)

# One change a line. A line may come with its own list marker ("- ", "* "
# or "• "); it's dropped, since the notes below add their own. Blank lines
# are skipped.
changes=()
for line in "${(@f)${RELEASE_NOTES:-}}"; do
    [[ $line =~ '^[[:space:]]*((-|[*]|•)[[:space:]]+)?(.*[^[:space:]])[[:space:]]*$' ]] || continue
    changes+=("$match[3]")
done
notes="$name $version"
description=""
if (( ${#changes} )); then
    notes=$(printf -- '- %s\n' "${changes[@]}")
    description="
      <description><![CDATA[<ul>$(printf '<li>%s</li>' "${changes[@]}")</ul>]]></description>"
fi

echo "==> Creating GitHub Release $tag"
gh release create $tag $dmg --repo $repo --title "$name $version" --notes "$notes"
url="https://github.com/$repo/releases/download/$tag/$asset"

echo "==> Publishing the update feed"
cat > appcast.xml <<XML
<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <title>$name</title>
    <item>
      <title>Version $version</title>
      <pubDate>$(LC_ALL=C date -u "+%a, %d %b %Y %H:%M:%S +0000")</pubDate>
      <sparkle:version>$build</sparkle:version>
      <sparkle:shortVersionString>$version</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>$minimum</sparkle:minimumSystemVersion>
      <link>https://github.com/$repo/releases/tag/$tag</link>$description
      <enclosure url="$url" $signature type="application/octet-stream"/>
    </item>
  </channel>
</rss>
XML
git add appcast.xml
git commit -q -m "Publish update feed for $name $version"
git push -q
echo "==> Done: https://github.com/$repo/releases/tag/$tag"
