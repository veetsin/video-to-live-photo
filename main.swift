// 界面:双击选视频,或把视频拖到图标上 → 转换 → 存进「照片」。
import AppKit
import AVFoundation
import Photos
import UniformTypeIdentifiers

/// 转换一个视频并存进图库,返回有没有调色。中间文件用完即删,原视频不动。
private func addToPhotos(_ video: URL, grade: Bool) throws -> Bool {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let look = grade ? Look(for: AVURLAsset(url: video)) : nil
    let (photo, movie) = try makeLivePhoto(from: video, in: dir, look: look)
    try PHPhotoLibrary.shared().performChangesAndWait {
        let request = PHAssetCreationRequest.forAsset()
        request.addResource(with: .photo, fileURL: photo, options: nil)
        request.addResource(with: .pairedVideo, fileURL: movie, options: nil)
    }
    return look != nil
}

final class App: NSObject, NSApplicationDelegate {
    private let queue = DispatchQueue(label: "convert")
    private var batches = 0  // 还没处理完的批次,归零就退出

    // 拖到图标上,或右键「打开方式」(比 didFinishLaunching 先到)
    func application(_ application: NSApplication, open urls: [URL]) { start(urls) }

    // 双击打开
    func applicationDidFinishLaunching(_ notification: Notification) {
        if batches > 0 { return }
        let panel = NSOpenPanel()
        panel.message = "选择要变成实况照片的视频(可多选)"
        panel.prompt = "转换"
        panel.allowedContentTypes = [.movie]
        panel.allowsMultipleSelection = true
        let grade = NSButton(checkboxWithTitle: "自动调色(水下和大疆 D-Log M;普通 10-bit、别的牌子的 Log 请去掉勾)", target: nil, action: nil)
        grade.state = .on
        panel.accessoryView = grade
        panel.isAccessoryViewDisclosed = true
        NSApp.activate(ignoringOtherApps: true)
        if panel.runModal() == .OK { start(panel.urls, grade: grade.state == .on) }
        if batches == 0 { NSApp.terminate(nil) }
    }

    private func start(_ videos: [URL], grade: Bool = true) {
        batches += 1
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
            self.queue.async {
                if status == .authorized { convert(videos, grade: grade) } else { askForAccess() }
                DispatchQueue.main.async {
                    self.batches -= 1
                    if self.batches == 0 { NSApp.terminate(nil) }
                }
            }
        }
    }
}

private func convert(_ videos: [URL], grade: Bool) {
    var failures: [String] = [], graded = 0
    for (i, video) in videos.enumerated() {
        DispatchQueue.main.async { NSApp.dockTile.badgeLabel = "\(i + 1)/\(videos.count)" }  // 调色要几秒一个,在程序坞上显示进度
        do { if try autoreleasepool(invoking: { try addToPhotos(video, grade: grade) }) { graded += 1 } } catch {  // 不然几十个 4K 会攒下好几 GB 内存
            failures.append("\(video.lastPathComponent):\(error.localizedDescription)")
        }
    }
    let done = videos.count - failures.count
    var text: [String] = []
    if done > 0 { text.append("已经在「照片」App 里了。\n\n传到 iPhone:开了 iCloud 照片会自动同步;没开就在「照片」里选中它们,点共享 → 隔空投送。") }
    if graded > 0 { text.append("其中 \(graded) 个自动调了色。原视频没有动;想要原色,双击 App 重选一次,去掉「自动调色」的勾。") }
    if !failures.isEmpty { text.append("没成功的:\n" + failures.joined(separator: "\n")) }
    if ask(done > 0 ? "\(done) 个视频变成了实况照片" : "没有转换成功", text.joined(separator: "\n\n"), done > 0 ? "打开照片" : nil) {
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

let app = App()
NSApplication.shared.delegate = app
NSApplication.shared.run()
