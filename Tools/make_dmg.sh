#!/bin/zsh
# Packs ".build/Cross Process.app" into ".build/Cross Process.dmg": a small
# window with the app on the left, a shortcut to Applications on the right
# and an arrow between them, so installing is one drag.
#
#     Tools/build_app.sh && Tools/make_dmg.sh
#
# The layout must match Tools/make_dmg_background.swift.
set -euo pipefail
cd "${0:A:h}/.."

app=".build/Cross Process.app"
[[ -d $app ]] || { echo "no $app: run Tools/build_app.sh first" >&2; exit 1; }
volume="Cross Process"
mount="/Volumes/$volume"
[[ ! -e $mount ]] || { echo "$mount is already mounted: eject it first" >&2; exit 1; }
out=".build/Cross Process.dmg"

work=$(mktemp -d "${TMPDIR:-/tmp}/crossprocess-dmg.XXXXXX")
cleanup() {
    [[ -d $mount ]] && hdiutil detach "$mount" -quiet -force 2>/dev/null || true
    rm -rf "$work"
}
trap cleanup EXIT

# What goes on the disk.
stage=$work/stage
mkdir -p $stage/.background
ditto "$app" "$stage/$volume.app"
ln -s /Applications $stage/Applications
swift Tools/make_dmg_background.swift $work/background.png $work/background@2x.png
tiffutil -cathidpicheck $work/background.png $work/background@2x.png -out $stage/.background/background.tiff 2>/dev/null
cp "$app/Contents/Resources/AppIcon.icns" $stage/.VolumeIcon.icns

# A writable image to lay out, then a compressed read-only copy of it.
rw=$work/rw.dmg
size_mb=$(( $(du -sm $stage | cut -f1) + 20 ))
hdiutil create -quiet -srcfolder $stage -volname "$volume" -fs HFS+ -format UDRW -size ${size_mb}m $rw
hdiutil attach -quiet -readwrite -noverify -noautoopen $rw
[[ -d $mount ]] || { echo "the image didn't mount at $mount" >&2; exit 1; }

# The volume shows its own icon.
SetFile -a C "$mount"

# The window: its size, icon view with no toolbar, the background and the
# icons' places, written straight into the volume's .DS_Store.
python3 Tools/make_dsstore.py "$mount" --window 640x400 --icon-size 128 --text-size 13 --color 0.9,0.9,0.91 \
    --background .background/background.tiff "$volume.app=170,190" "Applications=470,190"
rm -rf "$mount/.fseventsd" "$mount/.Trashes"
sync
hdiutil detach -quiet "$mount"

rm -f "$out"
hdiutil convert -quiet $rw -format ULMO -o "$out"
echo "built $out"
