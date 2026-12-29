#!/bin/bash
# 从源码打包(Apple 芯片 + Intel 通用)。产物在 build/ 里。普通使用不需要跑这个,见 README。
set -euo pipefail
cd "$(dirname "$0")"
app="build/Video to Live Photo.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp Info.plist "$app/Contents/"
cp AppIcon.icns *.cube dlogm-dctl-MIT.txt "$app/Contents/Resources/"
for arch in arm64 x86_64; do
  swiftc -O -target "$arch-apple-macos12" ${SWIFTFLAGS:-} convert.swift grade.swift main.swift -o "build/$arch"
done
lipo -create build/arm64 build/x86_64 -output "$app/Contents/MacOS/video-to-live-photo"
codesign --force --sign - "$app"
ditto -ck --keepParent "$app" build/app.zip
