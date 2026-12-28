// 界面:双击选视频,或把视频拖到图标上 → 转换 → 存进「照片」。
import AppKit
import Photos
import UniformTypeIdentifiers

/// 转换一个视频并存进图库。中间文件用完即删,原视频不动。
private func addToPhotos(_ video: URL) throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let (photo, movie) = try makeLivePhoto(from: video, in: dir)
    try PHPhotoLibrary.shared().performChangesAndWait {
        let request = PHAssetCreationRequest.forAsset()
        request.addResource(with: .photo, fileURL: photo, options: nil)
        request.addResource(with: .pairedVideo, fileURL: movie, options: nil)
    }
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
        NSApp.activate(ignoringOtherApps: true)
        if panel.runModal() == .OK { start(panel.urls) }
        if batches == 0 { NSApp.terminate(nil) }
    }

    private func start(_ videos: [URL]) {
        batches += 1
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
            self.queue.async {
                var failures: [String] = []
                for video in videos where status == .authorized {
                    do { try addToPhotos(video) } catch {
                        failures.append("\(video.lastPathComponent):\(error.localizedDescription)")
                    }
                }
                DispatchQueue.main.async {
                    if status == .authorized { self.report(videos.count - failures.count, failures) } else { self.askForAccess() }
                    self.batches -= 1
                    if self.batches == 0 { NSApp.terminate(nil) }
                }
            }
        }
    }

    private func report(_ done: Int, _ failures: [String]) {
        var text: [String] = []
        if done > 0 { text.append("已经在「照片」App 里了。\n\n传到 iPhone:开了 iCloud 照片会自动同步;没开就在「照片」里选中它们,点共享 → 隔空投送。") }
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

    /// 弹窗;点了 action 按钮返回 true
    private func ask(_ title: String, _ text: String, _ action: String?) -> Bool {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        if let action { alert.addButton(withTitle: action) }
        alert.addButton(withTitle: "好")
        NSApp.activate(ignoringOtherApps: true)
        return alert.runModal() == .alertFirstButtonReturn && action != nil
    }
}

let app = App()
NSApplication.shared.delegate = app
NSApplication.shared.run()
