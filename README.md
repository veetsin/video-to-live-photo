# 视频转实况照片 · Video to Live Photo

把视频变成 iPhone 的**实况照片**。在 Mac 上用,免费,全程本机处理,不上传,不损失画质。

*Turn videos into iPhone Live Photos on your Mac: paste the line below into Terminal, then drop videos onto the app.*

## 1. 安装(只做一次)

按 `⌘ 空格`,输入「终端」回车,粘贴下面这行,再回车:

```bash
curl -fsSL https://raw.githubusercontent.com/veetsin/video-to-live-photo/main/install.sh | bash
```

装好会自动打开。需要 macOS 12 或更新(在 15 和 26 上实测过),Intel 和 Apple 芯片都可以。

## 2. 转换

**双击** App 选视频(可以多选),或者把视频**拖到** App 图标上。

第一次会问能不能添加到「照片」,点**允许**。几秒后,实况照片就在「照片」App 里了。

## 3. 传到 iPhone

- 开了 iCloud 照片:自动同步,什么都不用做。
- 没开:在「照片」里选中 → 共享 → 隔空投送。

## 常见问题

**多长的视频合适?** 3 秒左右最像 iPhone 自己拍的。更长也能转,不会裁剪;只想要其中一段,先用 QuickTime 剪好。

**能当会动的锁屏壁纸吗?** 不保证。苹果对动态壁纸有[没公开的要求](https://developer.apple.com/forums/thread/798044)。

**第一次点了「不允许」?** 到 系统设置 › 隐私与安全性 › 照片,允许 Video to Live Photo,再试一次。

**第一次转换出现两张一样的?** 从没打开过「照片」的 Mac 上,系统新建图库时可能多存一份。两张都删掉,再转一次就好。

**为什么要用终端装?** 这个 App 没有付费的苹果开发者签名,用浏览器下载会被 macOS 拦下,用上面这行装就不会。[安装脚本](install.sh)很短,可以先看再跑。

**怎么卸载?** 把「应用程序」里的 Video to Live Photo 拖进废纸篓。

## 从源码打包

装好 Xcode 命令行工具,运行 `./build.sh`。
