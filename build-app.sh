#!/bin/bash
# Собирает LxPilot.app из Swift-пакета. Нужны macOS 26+ и Xcode 26+ (Swift 6.2+).
#
#   ./build-app.sh                  под архитектуру этого Mac → build/LxPilot.app
#   ARCH=arm64 ./build-app.sh       под заданную архитектуру (релизы собираются только под arm64)
#   VERSION=0.2.0 BUILD=42 ...      версия в Info.plist (по умолчанию — как в Resources/Info.plist)
#   OUT=dist ./build-app.sh         другой каталог вместо build/
set -euo pipefail
cd "$(dirname "$0")"

ARCH_FLAGS=()
if [ -n "${ARCH:-}" ]; then ARCH_FLAGS=(--arch "$ARCH"); fi

if [ "${LXPILOT_PRIVATE:-0}" = 1 ]; then ARCH_FLAGS+=(-Xswiftc -DLXPILOT_PRIVATE); fi
swift build -c release ${ARCH_FLAGS[@]+"${ARCH_FLAGS[@]}"}
BIN_DIR="$(swift build -c release ${ARCH_FLAGS[@]+"${ARCH_FLAGS[@]}"} --show-bin-path)"

APP="${OUT:-build}/LxPilot.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN_DIR/LxPilot" "$APP/Contents/MacOS/LxPilot"
cp Resources/Info.plist "$APP/Contents/Info.plist"
for lang in en ru fr; do
    mkdir -p "$APP/Contents/Resources/$lang.lproj"
    cp "Resources/$lang.lproj/InfoPlist.strings" "$APP/Contents/Resources/$lang.lproj/"
done
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"   # пересборка иконки: swift Tools/make-icon.swift

if [ "${LXPILOT_PRIVATE:-0}" = 1 ]; then
    /usr/libexec/PlistBuddy -c "Add :NSLocalNetworkUsageDescription string LxPilot обращается к домашнему роутеру LxWrt для чтения списка правил и проверки защиты." "$APP/Contents/Info.plist"
    cp Tools/GuardService/{session,controller,filter}.sh "$APP/Contents/Resources/"
    swiftc -O -swift-version 6 -target "${ARCH:-$(uname -m)}-apple-macosx26.0" Tools/GuardDNS/main.swift -o "$APP/Contents/MacOS/LxGuardDNS"
    swiftc -O -swift-version 6 -target "${ARCH:-$(uname -m)}-apple-macosx26.0" -parse-as-library \
        -DLXPILOT_PRIVATE -package-name lxpilot -I "$BIN_DIR" -L "$BIN_DIR" -lLxPilotCore \
        Sources/LxPilot/System/{Shell,VPNOnlyHomeCheck}.swift Tools/GuardService/home_check.swift \
        -o "$APP/Contents/MacOS/LxGuardHome"
    codesign --force --sign - "$APP/Contents/MacOS/LxGuardHome"
    codesign --force --sign - "$APP/Contents/MacOS/LxGuardDNS"
fi

if [ -n "${VERSION:-}" ]; then
    /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $VERSION" "$APP/Contents/Info.plist"
fi
if [ -n "${BUILD:-}" ]; then
    /usr/libexec/PlistBuddy -c "Set :CFBundleVersion $BUILD" "$APP/Contents/Info.plist"
fi

# Ad-hoc подпись: Developer ID у проекта нет, поэтому скачанную сборку Gatekeeper спросит отдельно (см. README).
codesign --force --sign - "$APP"

echo "Готово: $(pwd)/$APP"
echo "Запуск: open \"$APP\""
