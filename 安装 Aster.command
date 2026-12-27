#!/bin/zsh
# 双击运行：编译 -> 装配 -> 安装 Aster，并在桌面生成安装包。编译失败时不会动已安装的版本。
set -euo pipefail
ROOT="$(cd "$(dirname "$0")" && pwd)"
SUPPORT="$HOME/Library/Application Support/Aster"
LOG="$ROOT/编译日志.txt"
VERSION="$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$ROOT/build/Info.plist")"

if ! xcode-select -p >/dev/null 2>&1 || ! xcrun --find swiftc >/dev/null 2>&1; then
  echo "还缺苹果的编译工具。请在弹出的窗口里点「安装」，装完后再双击一次本文件。"
  xcode-select --install 2>/dev/null || true
  exit 1
fi

echo "1/4 正在编译 Aster $VERSION（大约一两分钟）…"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
: > "$LOG"
build() {
  xcrun swiftc -swift-version 5 -O -target "$1-apple-macos14.0" \
    -framework Cocoa -framework WebKit -framework Network -framework EventKit -framework Security \
    "$ROOT/source/AsterApp.swift" -o "$WORK/Aster-$1" 2> "$WORK/$1.txt"
}
build arm64 & A=$!
build x86_64 & B=$!
OK=1; wait $A || OK=0
INTEL=1; wait $B || INTEL=0
cat "$WORK/arm64.txt" >> "$LOG"
if [ $OK = 0 ]; then
  grep "error:" "$LOG" || true
  echo "编译没通过，已安装的 Aster 没有改动。请把「编译日志.txt」发给 Claude。"
  exit 1
fi
if [ $INTEL = 1 ]; then
  lipo -create "$WORK/Aster-arm64" "$WORK/Aster-x86_64" -output "$WORK/Aster"
else
  cat "$WORK/x86_64.txt" >> "$LOG"
  cp "$WORK/Aster-arm64" "$WORK/Aster"
  echo "    （Intel 版没编出来，这次只做 Apple 芯片版）"
fi

echo "2/4 正在装配…"
APP="$WORK/Aster.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$ROOT/build/Info.plist" "$APP/Contents/Info.plist"
cp "$ROOT/build/"shoulder-*.png "$APP/Contents/Resources/"
cp "$ROOT/source/灵犀-灵动岛.html" "$APP/Contents/Resources/island.html"
cp -R "$ROOT/source/集成" "$APP/Contents/Resources/集成"
cp "$WORK/Aster" "$APP/Contents/MacOS/Aster"
printf 'APPL????' > "$APP/Contents/PkgInfo"
if ! iconutil -c icns "$ROOT/design/Aster.iconset" -o "$APP/Contents/Resources/Aster.icns" 2>/dev/null; then
  cp "$ROOT/design/Aster.icns" "$APP/Contents/Resources/Aster.icns"
fi
find "$APP" -name .DS_Store -delete
chmod -R u+rwX,go+rX "$APP"
chmod 755 "$APP/Contents/MacOS/Aster"
xattr -cr "$APP"
# 签名里写明按应用编号认身份，以后更新时系统不必把它当成新应用、重新要一遍权限
codesign --force --sign - --identifier com.aster.island \
  --requirements '=designated => identifier "com.aster.island"' "$APP" 2>> "$LOG"
codesign --verify --strict "$APP"

echo "3/4 正在安装…"
pkill -f '/Aster.app/Contents/MacOS/Aster' 2>/dev/null || true
for i in {1..25}; do pgrep -f '/Aster.app/Contents/MacOS/Aster' >/dev/null || break; sleep 0.2; done
if [ -w /Applications ]; then TARGET="/Applications/Aster.app"
else mkdir -p "$HOME/Applications"; TARGET="$HOME/Applications/Aster.app"; fi
BACKUP="$SUPPORT/backup-$(date +%Y%m%d-%H%M%S)"
mkdir -p "$BACKUP"
if [ -d "$TARGET" ]; then mv "$TARGET" "$BACKUP/Aster.app"; fi
cp -R "$APP" "$TARGET"
touch "$TARGET"
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$TARGET" 2>/dev/null || true
open "$TARGET"

echo "4/4 正在制作安装包…"
DMG="$HOME/Desktop/Aster-$VERSION.dmg"
make_dmg() {
  local STAGE="$WORK/dmg" MNT="$WORK/mnt"
  mkdir -p "$STAGE" "$MNT" &&
  cp -R "$APP" "$STAGE/Aster.app" &&
  ln -s /Applications "$STAGE/应用程序" &&
  cp "$ROOT/使用说明.txt" "$STAGE/使用说明.txt" && chmod 644 "$STAGE/使用说明.txt" &&
  cp "$APP/Contents/Resources/Aster.icns" "$STAGE/.VolumeIcon.icns" &&
  { hdiutil create -quiet -volname "Aster $VERSION" -srcfolder "$STAGE" -fs HFS+ -format UDRW -ov "$WORK/rw.dmg" ||
    hdiutil create -quiet -volname "Aster $VERSION" -srcfolder "$STAGE" -fs APFS -format UDRW -ov "$WORK/rw.dmg"; } &&
  hdiutil attach -quiet -nobrowse -noautoopen -mountpoint "$MNT" "$WORK/rw.dmg" || return 1
  # 让装载后的磁盘显示 Aster 的图标
  xattr -wx com.apple.FinderInfo 0000000000000000040000000000000000000000000000000000000000000000 "$MNT" 2>/dev/null || true
  hdiutil detach -quiet "$MNT" || { sleep 2; hdiutil detach -quiet -force "$MNT"; } || return 1
  hdiutil convert -quiet "$WORK/rw.dmg" -format UDZO -imagekey zlib-level=9 -ov -o "$DMG" && hdiutil verify -quiet "$DMG"
}
if make_dmg 2>> "$LOG"; then DMGNOTE="安装包：$DMG"; else DMGNOTE="安装包这次没做成，不影响使用，原因在「编译日志.txt」。"; fi

{
  echo ""
  echo "—— 装好的版本 ——"
  echo "时间 $(date '+%Y-%m-%d %H:%M:%S')，版本 $VERSION，支持 $(lipo -archs "$TARGET/Contents/MacOS/Aster")"
  codesign -d -r- "$TARGET" 2>&1 | grep designated || true
  shasum -a 256 "$TARGET/Contents/Resources/island.html" "$ROOT/source/灵犀-灵动岛.html" "$TARGET/Contents/Resources/Aster.icns"
  [ -f "$DMG" ] && ls -l "$DMG"
} >> "$LOG" 2>&1 || true
echo ""
echo "装好了：$TARGET"
echo "$DMGNOTE"
echo "旧版本备份在：$BACKUP"
