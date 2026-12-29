#!/bin/bash
# 在 macOS（本机 Xcode 或 GitHub Actions）上把 SwapTune 编成 arm64e 并打出 deb。
#
# 为什么必须在 macOS 上编：面板由 Preferences（平台二进制、arm64e 进程）dlopen，
# 它只接受 arm64e。arm64e 的 ptrauth ABI（pacibsp / 签名指针 / __AUTH 段）只有
# Apple 的 clang 会生成；Linux 上的 theos 工具链和上游 LLVM 都不行，编出来是
# "arm64 代码 + arm64e 头"，装上去 Preferences 报 incompatible architecture。
set -euo pipefail
cd "$(dirname "$0")/.."

SDK="$(xcrun --sdk iphoneos --show-sdk-path)"
CLANG="xcrun --sdk iphoneos clang"
OUT=build
rm -rf "$OUT" && mkdir -p "$OUT"

DEFS=(-DAPELIN_PACKAGE_ID='"dev.pear.swaptune"'
      -DAPELIN_VERSION='"0.6.8"'
      -DAPELIN_BUILD_ID='"st210"'
      -DAPELIN_BOOTSTRAP_ROOTHIDE=1)
COMMON=(-target arm64e-apple-ios15.0 -arch arm64e -isysroot "$SDK"
        -fobjc-arc -O2 -I src/Sources -I vendor -Wall
        -Wno-unused-parameter -Wno-nullability-completeness)

echo "== tool (swaptune)"
$CLANG "${COMMON[@]}" "${DEFS[@]}" src/Sources/*.m \
    -framework Foundation -o "$OUT/swaptune"

echo "== prefs (SwapTunePrefs.bundle)"
$CLANG "${COMMON[@]}" "${DEFS[@]}" -bundle \
    src/Sources/Prefs/*.m src/Sources/STStore.m \
    -framework Foundation -framework UIKit -framework Preferences \
    -F"$SDK/System/Library/PrivateFrameworks" -o "$OUT/SwapTunePrefs"

echo "== sign"
# 临时（ad-hoc）签名 + 工具需要的 entitlements；越狱环境认这种签名。
/usr/bin/codesign --force --sign - --entitlements src/Packaging/Tool.entitlements "$OUT/swaptune"
/usr/bin/codesign --force --sign - "$OUT/SwapTunePrefs"

echo "== check arch"
for f in "$OUT/swaptune" "$OUT/SwapTunePrefs"; do
    /usr/bin/lipo -info "$f"
done

echo "== package"
python3 macbuild/pack.py "$OUT"

echo "== done"
ls -l *.deb
