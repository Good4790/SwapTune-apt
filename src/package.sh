#!/bin/bash
# 把编好的两个产品装成 roothide 可装的 deb。
set -e
cd "$(dirname "$0")"
NAME=dev.pear.swaptune
VERSION=0.6.8
ARCH=iphoneos-arm64e
PKG=pkg
DEB=../${NAME}_${VERSION}_st210_icons_merged_${ARCH}.deb

rm -rf "$PKG"
mkdir -p "$PKG/DEBIAN" \
         "$PKG/usr/bin" \
         "$PKG/Library/LaunchDaemons" \
         "$PKG/Library/PreferenceBundles/SwapTunePrefs.bundle" \
         "$PKG/Library/PreferenceLoader/Preferences"

install -m 0755 build/swaptune "$PKG/usr/bin/swaptune"
install -m 0755 build/SwapTunePrefs "$PKG/Library/PreferenceBundles/SwapTunePrefs.bundle/SwapTunePrefs"
install -m 0644 Resources/Info.plist Resources/Root.plist \
    Resources/icon.png Resources/icon@2x.png Resources/icon@3x.png \
    "$PKG/Library/PreferenceBundles/SwapTunePrefs.bundle/"
install -m 0644 Packaging/prefs-entry.plist \
    "$PKG/Library/PreferenceLoader/Preferences/SwapTunePrefs.plist"

# The packager fills the prefix: an empty prefix is the bootstrap root itself,
# /rootfs is where roothide keeps the read-only system for the log path.
sed -e 's|@PREFIX@||g' -e 's|@ROOTFS@|/rootfs|g' \
    Packaging/dev.pear.swaptune.apply.plist \
    > "$PKG/Library/LaunchDaemons/dev.pear.swaptune.apply.plist"
chmod 0644 "$PKG/Library/LaunchDaemons/dev.pear.swaptune.apply.plist"

# postinst: the author's daemon reload, then the one-time fold of the two files
# an earlier build kept apart into the merged settings file.
sed -e 's|@PREFIX@||g' -e 's|@ROOTFS@|/rootfs|g' \
    Packaging/postinst > "$PKG/DEBIAN/postinst"
python3 - "$PKG/DEBIAN/postinst" <<'PY'
import sys
path = sys.argv[1]
text = open(path).read()
addition = '''
# Everything the pane stores now lives in one file. Fold the protect.json and
# status.json an earlier build kept apart into it (idempotent; those files stay
# where they are, so a rollback still finds them).
if [ -x /usr/bin/swaptune ]; then
    /usr/bin/swaptune store >/dev/null 2>&1 || true
fi
'''
text = text.replace('exit 0', addition.lstrip('\n') + '\nexit 0', 1)
open(path, 'w').write(text)
PY
chmod 0755 "$PKG/DEBIAN/postinst"
sed -e 's|@PREFIX@||g' -e 's|@ROOTFS@|/rootfs|g' \
    Packaging/prerm > "$PKG/DEBIAN/prerm"
chmod 0755 "$PKG/DEBIAN/prerm"

SIZE=$(du -sk --exclude=DEBIAN "$PKG" | cut -f1)
cat > "$PKG/DEBIAN/control" <<EOF
Package: $NAME
Version: $VERSION
Architecture: $ARCH
Description: 读写 iOS 的 memorystatus 与 swap 内核参数：能写的走 sysctl，写不动的直接改内核变量；越狱重启后由守护进程自动重新套用，并可给指定 App 提高内存优先级。
Name: SwapTune
Author: Wei
Maintainer: Wei
Section: Utilities
Depends: firmware (>= 15.0), preferenceloader
Installed-Size: $SIZE
EOF
chmod 0644 "$PKG/DEBIAN/control"

rm -f "$DEB"
dpkg-deb --root-owner-group -Zgzip -b "$PKG" "$DEB"
dpkg-deb -I "$DEB"
echo "== $DEB $(stat -c%s "$DEB") bytes"
