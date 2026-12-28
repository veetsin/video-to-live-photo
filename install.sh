#!/bin/bash
# 安装:curl -fsSL https://raw.githubusercontent.com/veetsin/video-to-live-photo/main/install.sh | bash
{
set -euo pipefail
url="${1:-https://github.com/veetsin/video-to-live-photo/releases/latest/download/app.zip}"
app="Video to Live Photo.app"
dir=/Applications
[ -w "$dir" ] || { dir="$HOME/Applications"; mkdir -p "$dir"; }  # 不是管理员账户就装到自己的文件夹

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
echo "正在下载…"
curl -fsSL "$url" -o "$tmp/app.zip"
ditto -xk "$tmp/app.zip" "$tmp"
rm -rf "${dir:?}/$app"
mv "$tmp/$app" "$dir/"
echo "✅ 装好了:$dir/$app"
open "$dir/$app"
}
