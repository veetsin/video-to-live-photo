// 视频 → 一张封面 + 一段 MOV,两者带相同的标识,「照片」就会把它们认成一张实况照片。也可以只要那段 MOV。
import AVFoundation
import ImageIO
import UniformTypeIdentifiers
import VideoToolbox

struct Failure: LocalizedError {
    let errorDescription: String?
    init(_ text: String) { errorDescription = text }
}
private let unsupported = Failure("macOS 不支持它的画面或声音编码,先用别的软件转成 H.264 + AAC 的 mp4")

/// 在 dir 里生成一对文件;live 是 false 就只要视频,不做封面。给了 look 就逐帧调色,短边比 side 长就缩小到 side,这两种都要重新编码;
/// 否则画面原样复制。声音总是原样复制。dir 必须是空的。progress 在转换的线程上收到 0 到 1 的进度。
func makeLivePhoto(from video: URL, in dir: URL, look: Look? = nil, live: Bool = true, side: CGFloat = .infinity,
                   progress: (Double) -> Void = { _ in }) throws -> (photo: URL?, movie: URL) {
    let asset = AVURLAsset(url: video)
    guard asset.duration.seconds > 0, !asset.tracks(withMediaType: .video).isEmpty else {
        throw Failure("读不出画面,文件可能损坏或不是视频")
    }
    let id = live ? UUID().uuidString : nil
    let middle = CMTimeMultiplyByRatio(asset.duration, multiplier: 1, divisor: 2)
    let base = dir.appendingPathComponent(video.deletingPathExtension().lastPathComponent)
    let movie = base.appendingPathExtension("mov")
    try writeMovie(asset, look: look, side: side, stillAt: middle, id: id, to: movie, progress: progress)
    let photo = try id.map { try writePhoto(AVURLAsset(url: movie), at: middle, id: $0, to: base) }  // 从成品里取,和视频一个颜色、一样大
    return (photo, movie)
}

private func writePhoto(_ asset: AVAsset, at time: CMTime, id: String, to base: URL) throws -> URL {
    let generator = AVAssetImageGenerator(asset: asset)
    generator.appliesPreferredTrackTransform = true
    generator.requestedTimeToleranceBefore = .zero
    generator.requestedTimeToleranceAfter = .zero
    var frame = try? generator.copyCGImage(at: time, actualTime: nil)
    if frame == nil {  // 正中间那一刻没有画面(比如声音比画面长),就取最近的一帧
        generator.requestedTimeToleranceBefore = .positiveInfinity
        generator.requestedTimeToleranceAfter = .positiveInfinity
        frame = try? generator.copyCGImage(at: time, actualTime: nil)
    }
    guard let frame else { throw unsupported }

    let properties: [CFString: Any] = [
        kCGImagePropertyMakerAppleDictionary: ["17": id],  // 17 = 实况照片标识
        kCGImageDestinationLossyCompressionQuality: 0.95,
    ]
    for type in [UTType.heic, .jpeg] {  // 和 iPhone 一样用 HEIC;部分老 Mac 不能编码 HEIC,退回 JPEG
        let url = base.appendingPathExtension(for: type)
        guard let file = CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil) else { continue }
        CGImageDestinationAddImage(file, frame, properties as CFDictionary)
        if CGImageDestinationFinalize(file) { return url }
    }
    throw Failure("封面写入失败,磁盘可能满了")
}

private func writeMovie(_ asset: AVAsset, look: Look?, side: CGFloat, stillAt: CMTime, id: String?, to url: URL, progress: (Double) -> Void) throws {
    let reader = try AVAssetReader(asset: asset)
    let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
    if let id { writer.metadata = [metadata("com.apple.quicktime.content.identifier", id as NSString, type: "UTF-8")] }

    // 画面 + 第一条音轨
    var pipes: [(from: AVAssetReaderTrackOutput, to: AVAssetWriterInput)] = []
    for type in [AVMediaType.video, .audio] {
        guard let track = asset.tracks(withMediaType: type).first, let format = track.formatDescriptions.first else { continue }
        let scale = min(side / min(track.naturalSize.width, track.naturalSize.height), 1)  // 只缩小,不放大
        let encode = type == .video && (look != nil || scale < 1)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: encode ? Look.decode : nil)
        let input = encode ? AVAssetWriterInput(mediaType: type, outputSettings: encoding(track, scale: scale, for: writer))
            : AVAssetWriterInput(mediaType: type, outputSettings: nil, sourceFormatHint: (format as! CMFormatDescription))
        if type == .video { input.transform = track.preferredTransform }
        guard reader.canAdd(output), writer.canAdd(input) else { throw unsupported }
        reader.add(output)
        writer.add(input)
        pipes.append((output, input))
    }

    // 标出封面对应视频的哪一刻
    let key = "com.apple.quicktime.still-image-time"
    let spec = [
        kCMMetadataFormatDescriptionMetadataSpecificationKey_Identifier: "mdta/\(key)",
        kCMMetadataFormatDescriptionMetadataSpecificationKey_DataType: "com.apple.metadata.datatype.int8",
    ]
    var format: CMFormatDescription?
    CMMetadataFormatDescriptionCreateWithMetadataSpecifications(
        allocator: nil, metadataType: kCMMetadataFormatType_Boxed,
        metadataSpecifications: [spec] as CFArray, formatDescriptionOut: &format)
    let still = AVAssetWriterInputMetadataAdaptor(
        assetWriterInput: AVAssetWriterInput(mediaType: .metadata, outputSettings: nil, sourceFormatHint: format))
    if id != nil { writer.add(still.assetWriterInput) }

    guard reader.startReading(), writer.startWriting() else { throw reader.error ?? writer.error ?? Failure("视频写入失败") }
    writer.startSession(atSourceTime: .zero)
    if id != nil {
        still.append(AVTimedMetadataGroup(
            items: [metadata(key, 0 as NSNumber, type: "int8")],
            timeRange: CMTimeRange(start: stillAt, duration: CMTime(value: 1, timescale: 15))))
        still.assetWriterInput.markAsFinished()
    }
    let length = asset.duration.seconds

    /// 搬一个样本,没有了或写失败就返回 false。autoreleasepool 不能省:否则每帧几十 MB 的画面要等整段处理完才释放
    func move(_ from: AVAssetReaderTrackOutput, _ to: AVAssetWriterInput) -> Bool {
        autoreleasepool {
            guard var sample = from.copyNextSampleBuffer() else {
                to.markAsFinished()
                return false
            }
            if to.mediaType == .video {
                let time = sample.presentationTimeStamp.seconds
                if time.isFinite { progress(min(max(time / length, 0), 1)) }
                if let look { sample = look.apply(to: sample) }
            }
            return to.append(sample)  // 失败的原因在 writer.error
        }
    }
    while !pipes.isEmpty, writer.status == .writing {
        pipes.removeAll { pipe in
            while pipe.to.isReadyForMoreMediaData { if !move(pipe.from, pipe.to) { return true } }
            return false
        }
        usleep(500)
    }
    if writer.status == .writing, reader.status != .failed {
        let done = DispatchSemaphore(value: 0)
        writer.finishWriting { done.signal() }
        done.wait()
    }
    guard writer.status == .completed else {
        throw Failure("转到一半失败了,文件可能没拷完整,或者磁盘满了(\((reader.error ?? writer.error)?.localizedDescription ?? "原因不明"))")
    }
}

/// 调过色或者要缩小的画面要重新编码:10-bit HEVC,编不了 HEVC 的老 Mac 用 H.264。目标码率不低于原片(缩小了的反过来,不高于原片:不然压得很小的视频会越缩越大),但 4K 封顶 58 Mbps(放大也看不出差别):
/// 再高编码器就标成 HEVC 6.1 级,而 iPhone 12、15 Pro 报给系统的上限是 6.0 级,会被当成放不了的文件。iPhone 自己拍的 4K60 也在 60 以内
private func encoding(_ track: AVAssetTrack, scale: CGFloat, for writer: AVAssetWriter) -> [String: Any] {
    var size = track.naturalSize
    if scale < 1 { size = CGSize(width: (size.width * scale / 2).rounded() * 2, height: (size.height * scale / 2).rounded() * 2) }  // 编码器要偶数
    let fps = track.nominalFrameRate > 0 ? track.nominalFrameRate : 30
    let pixels = Float(size.width * size.height), most: Float = pixels > 16_000_000 ? .infinity : 58_000_000  // 8K 本来就是 6.0 级
    let source = track.estimatedDataRate, usual = 0.15 * pixels * fps  // 大疆 4K60 原片的水平
    let bitRate = min(scale < 1 ? (source > 0 ? min(usual, source) : usual) : max(source, usual), most)
    let hevc: [String: Any] = [
        AVVideoCodecKey: AVVideoCodecType.hevc, AVVideoWidthKey: size.width, AVVideoHeightKey: size.height,
        AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: bitRate, AVVideoProfileLevelKey: kVTProfileLevel_HEVC_Main10_AutoLevel],
    ]
    if writer.canApply(outputSettings: hevc, forMediaType: .video) { return hevc }
    return [
        AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: size.width, AVVideoHeightKey: size.height,
        AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: bitRate],
    ]
}

private func metadata(_ key: String, _ value: NSCopying & NSObjectProtocol, type: String) -> AVMetadataItem {
    let item = AVMutableMetadataItem()
    item.keySpace = .quickTimeMetadata
    item.key = key as NSString
    item.value = value
    item.dataType = "com.apple.metadata.datatype.\(type)"
    return item
}
