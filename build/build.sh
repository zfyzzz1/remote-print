#!/usr/bin/env bash
# 一键构建「远程打印」App（主程序 + ShareExt + LocalPrintExt）→ ldid 签名 → 打包成 远程打印.ipa
# 用法：  bash build/build.sh          （在任意目录执行都可以）
# 产物：  build/远程打印.ipa
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"       # .../build
SRC="$ROOT/RemotePrint"
SDK="$ROOT/iPhoneOS16.5.sdk"
ZIG="$ROOT/zigpkg/ziglang/zig"
LDID="$ROOT/tools/ldid"

CC_OPTS=(-target aarch64-ios.14.0 -isysroot "$SDK" -I "$SDK/usr/include" -L "$SDK/usr/lib"
         -F "$SDK/System/Library/Frameworks" -fobjc-arc -O2 -w -Wl,-headerpad,0x1000
         -framework UIKit -framework Foundation -framework UniformTypeIdentifiers
         -framework CoreGraphics -framework QuartzCore)

cd "$SRC"

echo "[1/5] compile RemotePrint (main app)"
"$ZIG" cc "${CC_OPTS[@]}" -o RemotePrint.unsigned main.m
echo "[2/5] compile ShareExt"
"$ZIG" cc "${CC_OPTS[@]}" -Wl,-e,_NSExtensionMain -o ShareExt.unsigned ShareExt.m
echo "[3/5] compile LocalPrintExt"
"$ZIG" cc "${CC_OPTS[@]}" -Wl,-e,_NSExtensionMain -o LocalPrintExt.unsigned LocalPrintExt.m

echo "[4/5] ldid sign (ent.plist)"
cp RemotePrint.unsigned     RemotePrint     && "$LDID" -Sent.plist RemotePrint
cp ShareExt.unsigned        ShareExt        && "$LDID" -Sent.plist ShareExt
cp LocalPrintExt.unsigned   LocalPrintExt   && "$LDID" -Sent.plist LocalPrintExt

echo "[5/5] package ipa"
cd "$ROOT"
rm -rf Payload
mkdir -p Payload/RemotePrint.app/PlugIns/ShareExt.appex Payload/RemotePrint.app/PlugIns/LocalPrint.appex
cp RemotePrint/RemotePrint RemotePrint/Info.plist RemotePrint/AppIcon*.png RemotePrint/bg.jpg RemotePrint/bg_blur.jpg Payload/RemotePrint.app/
printf 'APPL????' > Payload/RemotePrint.app/PkgInfo
cp RemotePrint/ShareExt         Payload/RemotePrint.app/PlugIns/ShareExt.appex/ShareExt
cp RemotePrint/ShareExt-Info.plist Payload/RemotePrint.app/PlugIns/ShareExt.appex/Info.plist
printf 'XPC!????' > Payload/RemotePrint.app/PlugIns/ShareExt.appex/PkgInfo
cp RemotePrint/LocalPrintExt    Payload/RemotePrint.app/PlugIns/LocalPrint.appex/LocalPrintExt
cp RemotePrint/LocalPrintExt-Info.plist Payload/RemotePrint.app/PlugIns/LocalPrint.appex/Info.plist
printf 'XPC!????' > Payload/RemotePrint.app/PlugIns/LocalPrint.appex/PkgInfo
chmod 755 Payload/RemotePrint.app/RemotePrint \
          Payload/RemotePrint.app/PlugIns/ShareExt.appex/ShareExt \
          Payload/RemotePrint.app/PlugIns/LocalPrint.appex/LocalPrintExt
rm -f 远程打印.ipa
zip -qr 远程打印.ipa Payload
ls -la 远程打印.ipa
echo "BUILD_OK"