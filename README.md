# 视频转实况照片 · Video to Live Photo

把视频变成 iPhone 的**实况照片**,水下和 D-Log M 这类灰蒙蒙的画面**自动调好色**。在 Mac 上用,免费,全程本机处理,不上传。

*Turn videos into iPhone Live Photos on your Mac, with automatic colour grading for underwater and D-Log M footage: paste the line below into Terminal, then drop videos onto the app.*

## 1. 安装

按 `⌘ 空格`,输入「终端」回车,粘贴下面这行,再回车:

```bash
curl -fsSL https://raw.githubusercontent.com/veetsin/video-to-live-photo/main/install.sh | bash
```

装好会自动打开。以后想升级,再跑一次这行就行(升级后会重新问一次照片权限,照样点**允许**)。需要 macOS 12 或更新(在 15 和 26 上实测过),Intel 和 Apple 芯片都可以。

## 2. 转换

**双击** App 选视频(可以多选),或者把视频**拖到** App 图标上。

第一次会问能不能添加到「照片」,点**允许**。每个视频要几秒,程序坞的图标上有进度。弹窗提示完成后,实况照片就在「照片」App 里了。原视频不会动。

## 3. 传到 iPhone

- 开了 iCloud 照片:自动同步,什么都不用做。
- 没开:在「照片」里选中 → 共享 → 隔空投送。

## 常见问题

**自动调色会调什么?** 只调水下视频和灰蒙蒙的大疆 D-Log M 视频,见[下面](#自动调色怎么调)。HDR 视频原样保留;普通的 8-bit 视频也是,除非是明显发青发绿的水下画面。

**视频已经调过色(包括这个 App 转出来的),或者不喜欢自动调的?** 双击打开 App 选视频,在选择窗口里去掉「自动调色」的勾。用普通色彩模式拍的 **10-bit** 视频也请去掉:剪过的视频里没有 D-Log M 的标记,只能看画面猜,这种容易猜错。

**画质有损失吗?** 没调色的原样复制,没有损失。调了色的必须重新编码,用 10-bit HEVC,目标码率不低于原视频。

**多长的视频合适?** 3 秒左右最像 iPhone 自己拍的。更长也能转,不会裁剪;只想要其中一段,先用 QuickTime 剪好(`⌘T`)。别用剪映之类的软件重新导出:多半会变成 8-bit,就认不出 D-Log M 了。

**能当会动的锁屏壁纸吗?** 不保证。苹果对动态壁纸有[没公开的要求](https://developer.apple.com/forums/thread/798044)。

**第一次点了「不允许」?** 到 系统设置 › 隐私与安全性 › 照片,允许 Video to Live Photo,再试一次。

**第一次转换出现两张一样的?** 从没打开过「照片」的 Mac 上,系统新建图库时可能多存一份。两张都删掉,再转一次就好。

**为什么要用终端装?** 这个 App 没有付费的苹果开发者签名,用浏览器下载会被 macOS 拦下,用上面这行装就不会。[安装脚本](install.sh)很短,可以先看再跑。

**怎么卸载?** 把「应用程序」里的 Video to Live Photo 拖进废纸篓。

## 自动调色怎么调

认出来的 10-bit D-Log M 画面都会套**大疆官方的 LUT**(Osmo Action 6 的那个;别的大疆机型也能用,颜色会有一点出入)。但 LUT 只负责变回正常画面,不管水。水每次都不一样,所以套之前先量这段视频的水,缺什么补什么:

| 拍的时候 | 怎么调 |
|---|---|
| 水偏绿 | 红和蓝一起补,把绿罩子去掉,海水转回蓝色 |
| 水发白、浑浊 | 主要是去雾,远处留一点朦胧 |
| 水又清又蓝 | 本来就好看,只补一半;几乎只剩剪影的不校色,只轻轻套 LUT |
| 深,红色快没了 | 补到沙子和白肚皮不偏色为止,不硬造红和橙 |
| 夜潜打灯 | 按灯照到的地方校准,背景保持黑 |
| 陆地上的 D-Log M | 只套 LUT |

海水的浓淡参考了维基共享资源上近 60 张精选水下照片:越亮的地方颜色越淡。

这几种情况之间是平滑过渡的,不是几个滤镜里挑一个。整段视频用同一套调色,所以不会闪;几分钟的长片、中途水色变化大时会不够准。画面里几乎只有海水、没有主体时,海水可能发灰或颜色不均匀。

## 从源码打包

装好 Xcode 命令行工具,运行 `./build.sh`。

## 用到的别人的东西

- [`DJI OSMO Action 6 D-LogM to Rec.709 LUT-11.17.cube`](https://www.dji.com/osmo-action-6/downloads):大疆官网的原文件,一个字节没改(SHA-256 `1972eb9b05699ba19d4aaa67aaa5fb00b46935c60ba9219183289f79e044cbb2`)。版权归大疆,这个 App 不是大疆出品,和大疆没有关系。
- D-Log M 的曲线数据来自 [jens-krause/dlogm-dctl](https://github.com/jens-krause/dlogm-dctl),Copyright (c) 2026 Jens Krause,MIT 许可([原文](dlogm-dctl-MIT.txt))。
