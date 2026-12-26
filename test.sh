#!/bin/bash
# Tests the checking code using a temporary folder and three small disk images.
# Everything it makes is removed at the end.
set -euo pipefail
cd "$(dirname "$0")"

WORK="$(mktemp -d /tmp/externalcheck-test.XXXXXX)"
WORK="$(cd "$WORK" && pwd -P)"     # /tmp is a link on a Mac
cleanup() {
    cd /
    for name in apfs exfat; do
        hdiutil detach -quiet -force "$WORK/$name" 2>/dev/null || true
    done
    # Stop here rather than delete through a disk image that is still attached.
    if mount | grep -qF "$WORK/"; then
        echo "Could not detach a test disk image. Left in place: $WORK"
        return
    fi
    rm -rf "$WORK"
}
trap cleanup EXIT

echo "Building the tests..."
swiftc -O -swift-version 5 -target "$(uname -m)-apple-macos13.0" \
    Checksums.swift ChecksumLists.swift CheckEngine.swift DriveFiles.swift Records.swift Summary.swift Volume.swift \
    DiskUse.swift Edits.swift SelfTest/Regressions.swift SelfTest/RandomUse.swift \
    SelfTest/main.swift -o "$WORK/selftest"

mkdir "$WORK/apfs" "$WORK/exfat" "$WORK/files"
hdiutil create -quiet -size 200m -fs APFS -volname ExternalCheckTest "$WORK/apfs.dmg"
hdiutil create -quiet -size 200m -fs ExFAT -volname EXTCHECK "$WORK/exfat.dmg"
hdiutil create -quiet -size 50m -fs APFS -volname ExternalCheckTest "$WORK/other.dmg"

# Unplugs a test drive, plugs it back in, or puts a different one in its place.
cat > "$WORK/drive.sh" <<'SCRIPT'
set -e
case "$1" in
    detach) hdiutil detach -quiet -force "$2" ;;
    attach) hdiutil attach -quiet -nobrowse -mountpoint "$2" "$2.dmg" ;;
    other)  hdiutil attach -quiet -nobrowse -mountpoint "$2" "$(dirname "$2")/other.dmg" ;;
esac
SCRIPT
bash "$WORK/drive.sh" attach "$WORK/apfs"
bash "$WORK/drive.sh" attach "$WORK/exfat"

"$WORK/selftest" "$WORK/files" "$WORK/drive.sh" "$WORK/apfs" "$WORK/exfat"
