#!/bin/zsh
# 编译并打包成 WeReply.app
#   ./build.sh            自己用：有开发者证书就用它签名，重新编译后录屏权限不会失效
#   RELEASE=1 ./build.sh  发给别人：同时支持 Apple 芯片和 Intel，不带个人签名信息
set -e
cd "${0:A:h}"
APP="WeReply.app"; VERSION=0.7.0; MIN=14.0
TMP=$(mktemp -d); OUT="$PWD"
cp -R Sources "$TMP/"; cd "$TMP" # 先在临时目录打包，避免改动正在运行的应用
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$OUT/AppIcon.icns" "$APP/Contents/Resources/"
ARCHS=($(uname -m)); [ -n "$RELEASE" ] && ARCHS=(arm64 x86_64)
PIDS=(); for a in $ARCHS; do swiftc -O -swift-version 5 -target $a-apple-macos$MIN -o "bin-$a" Sources/*.swift & PIDS+=($!); done
for p in $PIDS; do wait $p; done
lipo -create -output "$APP/Contents/MacOS/WeReply" bin-*
cat > "$APP/Contents/Info.plist" <<P
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>local.wereply.demo</string>
<key>CFBundleName</key><string>WeReply</string>
<key>CFBundleExecutable</key><string>WeReply</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>$VERSION</string>
<key>LSMinimumSystemVersion</key><string>$MIN</string>
<key>NSHighResolutionCapable</key><true/>
<key>NSAppTransportSecurity</key><dict><key>NSAllowsLocalNetworking</key><true/></dict>
</dict></plist>
P
ID=-; DEST="$OUT"
if [ -n "$RELEASE" ]; then DEST="$OUT/dist"; mkdir -p "$DEST"
else ID=$(security find-identity -v -p codesigning | awk '/[0-9]+\)/{print $2; exit}'); fi
codesign --force --sign "${ID:--}" "$APP"
rm -rf "${DEST:?}/${APP:?}"; mv "$APP" "$DEST/"; cd "$OUT"; rm -rf "${TMP:?}"
echo "完成：$DEST/$APP"
