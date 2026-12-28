#!/bin/bash
# 端到端验收:照 README 装一遍,真转两个视频(一个普通、一个青绿的假水下),确认照片图库里多了两张实况照片,水下那张调过色。
# 会改系统权限库、往图库里塞东西,所以只准在 CI 的一次性虚拟机上跑。
[ "${CI:-}" = true ] || { echo "只能在 CI 上跑"; exit 1; }
set -euo pipefail
app="Video to Live Photo"
library="$HOME/Pictures/Photos Library.photoslibrary"
mkdir -p shots "$HOME/Pictures"  # 真实的 Mac 都有「图片」文件夹,CI 的虚拟机没有

# 代替人点一次「允许」
sqlite3 "$HOME/Library/Application Support/com.apple.TCC/TCC.db" \
  "INSERT OR REPLACE INTO access(service,client,client_type,auth_value,auth_reason,auth_version,flags)
   VALUES('kTCCServicePhotosAdd','io.github.veetsin.video-to-live-photo',0,2,3,1,0)"

# 安装脚本会自动打开 App,这时应该停在选视频的窗口
./install.sh "file://$PWD/app.zip"
sleep 8
screencapture -x shots/1-panel.png
pkill -x video-to-live-photo

# 相当于把视频拖到图标上。全新图库里系统可能把第一张存成两份,所以按 UUID 数
count() { sqlite3 "file:$library/database/Photos.sqlite?mode=ro" 'SELECT count(DISTINCT ZUUID) FROM ZASSET WHERE ZKINDSUBTYPE = 2' 2>/dev/null || echo 0; }
before="$(count)"
open -a "$app" sample.mp4 sample-underwater.mp4
for _ in $(seq 90); do
  [ "$(count)" -ge $((before + 2)) ] && break
  sleep 1
done
sleep 10
screencapture -x shots/2-done.png
find "$library/originals" -type f
echo "图库里的实况照片:转换前 $before,转换后 $(count)"
[ "$(count)" -ge $((before + 2)) ]

# 封面缩成 1 个像素看平均颜色:原片的红只有绿的三分之一,调过色就不该再这样
covers="$(find "$library/originals" -type f ! -name '*.mov')"
[ "$(wc -l <<<"$covers")" -ge 2 ]
while read -r photo; do
  sips -z 1 1 -s format bmp "$photo" --out pixel.bmp >/dev/null
  read -r blue green red _ <<<"$(tail -c 4 pixel.bmp | od -An -tu1)"
  echo "$(basename "$photo") 平均颜色:红 $red 绿 $green 蓝 $blue"
  [ $((red * 2)) -gt "$green" ]
done <<<"$covers"
