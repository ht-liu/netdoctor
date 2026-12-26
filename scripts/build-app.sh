#!/bin/zsh
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP_NAME="NetDoctor"
BUNDLE_ID="local.netdoctor.app.fix17"
VERSION="1.17.0"
SCRATCH="$ROOT/.build/netdoctor-package"
APP_DIR="$ROOT/dist/$APP_NAME.app"
CONTENTS="$APP_DIR/Contents"

swift build -c release --package-path "$ROOT" --scratch-path "$SCRATCH"
BUILD_DIR="$(swift build -c release --package-path "$ROOT" --scratch-path "$SCRATCH" --show-bin-path)"

rm -rf "$APP_DIR"
mkdir -p "$CONTENTS/MacOS" "$CONTENTS/Resources"
cp "$BUILD_DIR/NetDoctorApp" "$CONTENTS/MacOS/$APP_NAME"
cp "$BUILD_DIR/netdoctor-cli" "$CONTENTS/MacOS/netdoctor-cli"
cp "$ROOT/Resources/AppIcon.icns" "$CONTENTS/Resources/AppIcon.icns"

"$CONTENTS/MacOS/$APP_NAME" >/tmp/netdoctor-app-smoke.log 2>&1 &
SMOKE_PID=$!
sleep 1
if ! kill -0 "$SMOKE_PID" 2>/dev/null; then
    echo "打包失败：App 启动后立即退出" >&2
    cat /tmp/netdoctor-app-smoke.log >&2
    exit 1
fi
kill "$SMOKE_PID" 2>/dev/null || true
wait "$SMOKE_PID" 2>/dev/null || true

cat > "$CONTENTS/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>zh_CN</string>
    <key>CFBundleDisplayName</key>
    <string>NetDoctor 网络诊断</string>
    <key>CFBundleExecutable</key>
    <string>$APP_NAME</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>$BUNDLE_ID</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>$APP_NAME</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>$VERSION</string>
    <key>CFBundleVersion</key>
    <string>$VERSION</string>
    <key>LSMinimumSystemVersion</key>
    <string>15.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSPrincipalClass</key>
    <string>NSApplication</string>
    <key>NSLocationWhenInUseUsageDescription</key>
    <string>用于读取当前 Wi-Fi 名称；不读取或上传定位信息。</string>
    <key>NSLocationUsageDescription</key>
    <string>用于读取当前 Wi-Fi 名称；不读取或上传定位信息。</string>
    <key>NSLocationAlwaysAndWhenInUseUsageDescription</key>
    <string>用于读取当前 Wi-Fi 名称；不读取或上传定位信息。</string>
</dict>
</plist>
PLIST

codesign --force --deep --sign - --timestamp=none "$APP_DIR"
codesign --verify --deep --strict --verbose=2 "$APP_DIR"

echo "APP=$APP_DIR"
echo "SIZE=$(du -sh "$APP_DIR" | awk '{print $1}')"
