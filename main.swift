// 界面:双击选视频,或把视频拖到图标上 → 转换 → 存进「照片」。
import AppKit
import AVFoundation
import Photos
import UniformTypeIdentifiers

/// 怎么转。video 和 side 会记住:拖到图标上时没有窗口可选,就按上次选的。
/// 也能在命令行给:open -a "Video to Live Photo" 视频 --args -video YES -side 1080
private struct Options {
    var grade = true
    var video = UserDefaults.standard.bool(forKey: "video")  // 只存成视频,不做成实况照片
    var side = UserDefaults.standard.integer(forKey: "side")  // 短边最多多少像素,0 是不缩小
}

private let sizes: [(side: Int, name: String, saves: String)] = [(0, "清晰度不变", ""), (1440, "缩小到 2K", "(文件小四成)"), (1080, "缩小到 1080p", "(文件小三分之二)")]
private let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("video-to-live-photo")

/// 转换一个视频并存进图库,返回有没有调色。中间文件用完即删,原视频不动。
private func addToPhotos(_ video: URL, _ options: Options, progress: (Double) -> Void) throws -> Bool {
    let dir = scratch.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let look = options.grade ? Look(for: AVURLAsset(url: video)) : nil
    let (photo, movie) = try makeLivePhoto(
        from: video, in: dir, look: look, live: !options.video,
        side: options.side > 0 ? CGFloat(max(options.side, 240)) : .infinity, progress: progress)  // 240:手滑填了个极小的数,也不至于缩没了
    try PHPhotoLibrary.shared().performChangesAndWait {
        let request = PHAssetCreationRequest.forAsset()
        if let photo { request.addResource(with: .photo, fileURL: photo, options: nil) }
        request.addResource(with: photo == nil ? .video : .pairedVideo, fileURL: movie, options: nil)
    }
    return look != nil
}

final class App: NSObject, NSApplicationDelegate {
    private let queue = DispatchQueue(label: "convert")
    private var batches = 0  // 还没处理完的批次,归零就退出

    // 拖到图标上,或右键「打开方式」(比 didFinishLaunching 先到)
    func application(_ application: NSApplication, open urls: [URL]) { start(urls, Options()) }

    // 双击打开
    func applicationDidFinishLaunching(_ notification: Notification) {
        if batches > 0 { return }
        let panel = NSOpenPanel()
        panel.message = "选择要转换的视频(可多选)"
        panel.prompt = "转换"
        panel.allowedContentTypes = [.movie]
        panel.allowsMultipleSelection = true
        let grade = NSButton(checkboxWithTitle: "自动调色(水下和大疆 D-Log M;普通 10-bit、别的牌子的 Log 请去掉勾)", target: nil, action: nil)
        grade.state = .on
        var options = Options()
        let kind = NSPopUpButton(), size = NSPopUpButton()
        kind.addItems(withTitles: ["做成实况照片", "只存成视频(不做实况照片)"])
        size.addItems(withTitles: sizes.map { $0.name + $0.saves })
        kind.selectItem(at: options.video ? 1 : 0)
        size.selectItem(at: sizes.firstIndex { $0.side == options.side } ?? 0)
        let views = NSStackView(views: [grade, NSStackView(views: [kind, size])])
        views.orientation = .vertical
        views.alignment = .leading
        views.edgeInsets = NSEdgeInsets(top: 10, left: 14, bottom: 10, right: 14)
        views.frame.size = views.fittingSize
        panel.accessoryView = views
        panel.isAccessoryViewDisclosed = true
        NSApp.activate(ignoringOtherApps: true)
        if panel.runModal() == .OK {
            options = Options(grade: grade.state == .on, video: kind.indexOfSelectedItem == 1, side: sizes[size.indexOfSelectedItem].side)
            UserDefaults.standard.set(options.video, forKey: "video")
            UserDefaults.standard.set(options.side, forKey: "side")
            start(panel.urls, options)
        }
        if batches == 0 { NSApp.terminate(nil) }
    }

    private func start(_ videos: [URL], _ options: Options) {
        batches += 1
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
            self.queue.async {
                if status == .authorized { convert(videos, options) } else { askForAccess() }
                DispatchQueue.main.async {
                    self.batches -= 1
                    if self.batches == 0 { NSApp.terminate(nil) }
                }
            }
        }
    }
}

private func convert(_ videos: [URL], _ options: Options) {
    var failures: [String] = [], graded = 0
    let busy = ProcessInfo.processInfo.beginActivity(options: .userInitiated, reason: "convert")  // 长片要转好几分钟,别让 Mac 中途睡着
    for (i, video) in videos.enumerated() {
        var shown = -1
        let progress = { (part: Double) in  // 3 秒的片段要几秒,几分钟的长片要几分钟,在程序坞上显示进度
            let percent = Int(part * 100)
            if percent <= shown { return }  // 原样复制时画面不按时间顺序来,别让数字倒着走
            shown = percent
            DispatchQueue.main.async { NSApp.dockTile.badgeLabel = (videos.count > 1 ? "\(i + 1)/\(videos.count) " : "") + "\(percent)%" }
        }
        progress(0)
        do { if try autoreleasepool(invoking: { try addToPhotos(video, options, progress: progress) }) { graded += 1 } } catch {  // 不然几十个 4K 会攒下好几 GB 内存
            failures.append("\(video.lastPathComponent):\(error.localizedDescription)")
        }
    }
    ProcessInfo.processInfo.endActivity(busy)
    DispatchQueue.main.async { NSApp.dockTile.badgeLabel = nil }  // 不然转完了图标上还挂着 98%
    let done = videos.count - failures.count
    var text: [String] = []
    if done > 0 { text.append("已经在「照片」App 里了。\n\n传到 iPhone:开了 iCloud 照片会自动同步;没开就在「照片」里选中它们,点共享 → 隔空投送。") }
    if graded > 0 { text.append("其中 \(graded) 个自动调了色。原视频没有动;想要原色,双击 App 重选一次,去掉「自动调色」的勾。") }
    if options.grade, graded < done { text.append("\(graded > 0 ? "另外 " : "")\(done - graded) 个没有调色:是 HDR,或者看着不像水下、也不像 D-Log M,颜色和原片一样。") }
    if done > 0, options.video || options.side > 0 {  // 拖到图标上的人没看见选项,告诉他这次是按什么转的
        let size = sizes.first { $0.side == options.side }?.name ?? "短边缩小到 \(options.side) 像素"
        let chosen = [options.video ? "只存成视频" : nil, options.side > 0 ? size : nil].compactMap { $0 }
        text.append("这次用的选项:" + chosen.joined(separator: "、") + "。以后拖到图标上也按这个来;要改回去,双击 App,在选视频的窗口下面重选。")
    }
    if !failures.isEmpty { text.append("没成功的:\n" + failures.joined(separator: "\n")) }
    if ask(done == 0 ? "没有转换成功" : options.video ? "存好了 \(done) 个视频(不是实况照片)" : "\(done) 个视频变成了实况照片", text.joined(separator: "\n\n"), done > 0 ? "打开照片" : nil) {
        NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/Photos.app"))
    }
}

private func askForAccess() {
    if ask("需要「照片」的权限", "请在 系统设置 › 隐私与安全性 › 照片 里允许 Video to Live Photo,然后再试一次。", "打开系统设置") {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Photos")!)
    }
}

/// 弹窗,点了 action 按钮返回 true。不用 NSAlert:它创建时要连系统图标服务,在部分 macOS 26 机器上会一直卡住。
private func ask(_ title: String, _ text: String, _ action: String?) -> Bool {
    var answer: CFOptionFlags = 0
    CFUserNotificationDisplayAlert(
        0, kCFUserNotificationPlainAlertLevel, Bundle.main.url(forResource: "AppIcon", withExtension: "icns") as CFURL?, nil, nil,
        title as CFString, text as CFString, (action ?? "好") as CFString, action == nil ? nil : "好" as CFString, nil, &answer)
    return action != nil && answer == kCFUserNotificationDefaultResponse
}

try? FileManager.default.removeItem(at: scratch)  // 上次转到一半就退出的话,半成品还在,长片有好几 GB。ponytail: 同时开两个(open -n)会互相删,正常用法只有一个
let app = App()
NSApplication.shared.delegate = app
NSApplication.shared.run()
