#!/bin/bash
# 用本机 theos 工具链把 SwapTune 的两个产品编出来（roothide / arm64e）。
set -e
cd "$(dirname "$0")"
TC=/home/user/theos/toolchain/linux/iphone/bin
SDK=/home/user/theos/sdks/iPhoneOS16.5.sdk
OUT=build
mkdir -p $OUT

DEFS=(-DAPELIN_PACKAGE_ID='"dev.pear.swaptune"' -DAPELIN_VERSION='"0.6.8"' -DAPELIN_BUILD_ID='"st210"' -DAPELIN_BOOTSTRAP_ROOTHIDE=1)
COMMON=(-target arm64-apple-ios15.0.0 -arch arm64 -isysroot "$SDK" -fobjc-arc -O2
        -fno-objc-arc-exceptions -I Sources -Wall -Wno-unused-parameter)

echo "== tool"
$TC/clang "${COMMON[@]}" "${DEFS[@]}" Sources/*.m \
    -framework Foundation -o $OUT/swaptune

echo "== prefs"
$TC/clang "${COMMON[@]}" "${DEFS[@]}" -I /home/user/theos/vendor/include \
    -bundle Sources/Prefs/*.m Sources/STStore.m \
    -framework Foundation -framework UIKit -framework Preferences \
    -F"$SDK/System/Library/PrivateFrameworks" -o $OUT/SwapTunePrefs

echo "== sign"
$TC/ldid -S"Packaging/Tool.entitlements" $OUT/swaptune
$TC/ldid -S $OUT/SwapTunePrefs

echo "== done"
ls -l $OUT
