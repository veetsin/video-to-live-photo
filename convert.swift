// 视频 → 一张封面 + 一段 MOV,两者带相同的标识,「照片」就会把它们认成一张实况照片。
import AVFoundation
import ImageIO
import UniformTypeIdentifiers
import VideoToolbox

struct Failure: LocalizedError {
    let errorDescription: String?
    init(_ text: String) { errorDescription = text }
}
private let unsupported = Failure("macOS 不支持它的画面或声音编码,先用别的软件转成 H.264 + AAC 的 mp4")

/// 在 dir 里生成一对文件。给了 look 就逐帧调色(重新编码),否则画面原样复制;声音总是原样复制。dir 必须是空的。
func makeLivePhoto(from video: URL, in dir: URL, look: Look? = nil) throws -> (photo: URL, movie: URL) {
    let asset = AVURLAsset(url: video)
    guard asset.duration.seconds > 0, !asset.tracks(withMediaType: .video).isEmpty else {
        throw Failure("读不出画面,文件可能损坏或不是视频")
    }
    let id = UUID().uuidString
    let middle = CMTimeMultiplyByRatio(asset.duration, multiplier: 1, divisor: 2)
    let base = dir.appendingPathComponent(video.deletingPathExtension().lastPathComponent)
    let movie = base.appendingPathExtension("mov")
    try writeMovie(asset, look: look, stillAt: middle, id: id, to: movie)
    let photo = try writePhoto(AVURLAsset(url: movie), at: middle, id: id, to: base)  // 从成品里取,和视频一个颜色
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

private func writeMovie(_ asset: AVAsset, look: Look?, stillAt: CMTime, id: String, to url: URL) throws {
    let reader = try AVAssetReader(asset: asset)
    let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
    writer.metadata = [metadata("com.apple.quicktime.content.identifier", id as NSString, type: "UTF-8")]

    // 画面 + 第一条音轨
    var pipes: [(from: AVAssetReaderTrackOutput, to: AVAssetWriterInput)] = []
    for type in [AVMediaType.video, .audio] {
        guard let track = asset.tracks(withMediaType: type).first, let format = track.formatDescriptions.first else { continue }
        let grading = type == .video && look != nil
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: grading ? Look.decode : nil)
        let input = grading ? AVAssetWriterInput(mediaType: type, outputSettings: encoding(track, for: writer))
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
    writer.add(still.assetWriterInput)

    guard reader.startReading(), writer.startWriting() else { throw reader.error ?? writer.error ?? Failure("视频写入失败") }
    writer.startSession(atSourceTime: .zero)
    still.append(AVTimedMetadataGroup(
        items: [metadata(key, 0 as NSNumber, type: "int8")],
        timeRange: CMTimeRange(start: stillAt, duration: CMTime(value: 1, timescale: 15))))
    still.assetWriterInput.markAsFinished()

    /// 搬一个样本,没有了或写失败就返回 false。autoreleasepool 不能省:否则每帧几十 MB 的画面要等整段处理完才释放
    func move(_ from: AVAssetReaderTrackOutput, _ to: AVAssetWriterInput) -> Bool {
        autoreleasepool {
            guard var sample = from.copyNextSampleBuffer() else {
                to.markAsFinished()
                return false
            }
            if let look, to.mediaType == .video { sample = look.apply(to: sample) }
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
    guard writer.status == .completed else { throw reader.error ?? writer.error ?? Failure("视频写入失败") }
}

/// 调过色的画面要重新编码:10-bit HEVC,编不了 HEVC 的老 Mac 用 H.264。目标码率不低于原片,但 4K 封顶 58 Mbps(放大也看不出差别):
/// 再高编码器就标成 HEVC 6.1 级,而 iPhone 12、15 Pro 报给系统的上限是 6.0 级,会被当成放不了的文件。iPhone 自己拍的 4K60 也在 60 以内
private func encoding(_ track: AVAssetTrack, for writer: AVAssetWriter) -> [String: Any] {
    let size = track.naturalSize, fps = track.nominalFrameRate > 0 ? track.nominalFrameRate : 30
    let pixels = Float(size.width * size.height), most: Float = pixels > 16_000_000 ? .infinity : 58_000_000  // 8K 本来就是 6.0 级
    let bitRate = min(max(track.estimatedDataRate, 0.15 * pixels * fps), most)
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
