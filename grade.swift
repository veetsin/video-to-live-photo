// 自动调色:看几帧画面,给整段视频算一张 3D LUT(整段用同一张,所以不会闪),套到每一帧上。
// ponytail: 一张管到底,适合几秒的片段;几分钟、水色变化大的长片会顾此失彼,真有需要再分段算
import AVFoundation
import CoreImage
import Vision
import simd

final class Look {
    // 关掉色彩管理:LUT 的输入输出都是视频里存的原始数值
    fileprivate static let context = CIContext(options: [.workingColorSpace: NSNull(), .outputColorSpace: NSNull(), .cacheIntermediates: false])
    static let decode: [String: Any] = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange]

    // 水把蓝光折得比绿光多、红光折得少,越靠边三层颜色错开得越多:白边镶上蓝边,小鱼镶上彩边。把红、蓝两层挪回去。
    // 只挪虚化过的那一份:相机拼颜色时,最细的细节是照着绿抄的,本来就在原位,跟着挪反而会让小白点一边橙一边蓝
    private static let align = CIKernel(source: """
        kernel vec4 align(sampler image, sampler soft, vec2 middle, vec2 slip) {
            vec2 d = destCoord() - middle, e = d * length(d);
            vec4 c = sample(image, samplerCoord(image)), here = sample(soft, samplerCoord(soft));
            c.r += sample(soft, samplerTransform(soft, middle + d + slip.x * e)).r - here.r;
            c.b += sample(soft, samplerTransform(soft, middle + d + slip.y * e)).b - here.b;
            return c;
        }
        """)
    // 视频压缩在平坦的水里留下的色块,补颜色时会被放大。没有细节的地方先把颜色抹匀,亮度不动。同样亮、不同色的边缘算细节,不然鱼的颜色会晕到水里
    private static let calm = CIColorKernel(source: """
        kernel vec4 calm(__sample c, __sample around) {
            float d = dot(c.rgb - around.rgb, vec3(0.2126, 0.7152, 0.0722));
            return vec4(mix(around.rgb + d, c.rgb, smoothstep(0.008, 0.016, distance(c.rgb, around.rgb))), 1.0);
        }
        """)
    // 局部对比:亮度和周围拉开一点,主体更立体。暗部不动,幅度封顶,不出光晕
    private static let depth = CIColorKernel(source: """
        kernel vec4 depth(__sample c, __sample around) {
            vec3 luma = vec3(0.2126, 0.7152, 0.0722);
            float y = dot(c.rgb, luma), d = clamp(y - dot(around.rgb, luma), -0.3, 0.3);
            return vec4(c.rgb + 0.15 * d / (1.0 + 6.0 * abs(d)) * smoothstep(0.02, 0.15, y), 1.0);
        }
        """)
    private let cube = CIFilter(name: "CIColorCube")!
    private let deepen: Bool, slip: RGB

    /// 不需要调色的画面返回 nil:HDR,以及看不出是水下、也不是 D-Log M 的
    init?(for asset: AVAsset) {
        guard let track = asset.tracks(withMediaType: .video).first, !track.hasMediaCharacteristic(.containsHDRVideo),
              let format = track.formatDescriptions.first else { return nil }
        let bits = CMFormatDescriptionGetExtension(format as! CMFormatDescription, extensionKey: "BitsPerComponent" as CFString) as? Int ?? 8
        let frames = Frame.sample(asset, track.timeRange)
        guard !frames.isEmpty, let grade = Grade(frames, deep: bits > 8) else { return nil }
        cube.setValue(Look.size, forKey: "inputCubeDimension")
        cube.setValue(grade.cube(Look.size), forKey: "inputCubeData")
        deepen = grade.wet > 0.5
        slip = Frame.slip(frames)
    }
    private static let size = 64

    func apply(to sample: CMSampleBuffer) -> CMSampleBuffer {
        guard let source = CMSampleBufferGetImageBuffer(sample) else { return sample }
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, CVPixelBufferGetWidth(source), CVPixelBufferGetHeight(source), CVPixelBufferGetPixelFormatType(source),
                            [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer)
        guard let buffer else { return sample }
        CVBufferPropagateAttachments(source, buffer)
        var image = CIImage(cvPixelBuffer: source, options: [.colorSpace: NSNull()])
        let half = hypot(image.extent.width, image.extent.height) / 2
        func soft(_ image: CIImage, _ radius: Double) -> CIImage { image.clampedToExtent().applyingGaussianBlur(sigma: radius * image.extent.width) }
        if deepen, slip.z > 0, let aligned = Look.align?.apply(extent: image.extent, roiCallback: { $1.insetBy(dx: -0.02 * half, dy: -0.02 * half) }, arguments: [
            image, soft(image, 0.001), CIVector(x: image.extent.midX, y: image.extent.midY), CIVector(x: slip.x / half, y: slip.z / half)]) { image = aligned }
        func blend(_ kernel: CIColorKernel?, _ image: CIImage, _ radius: Double) -> CIImage {
            deepen ? kernel?.apply(extent: image.extent, arguments: [image, soft(image, radius).cropped(to: image.extent)]) ?? image : image
        }
        cube.setValue(blend(Look.calm, image, 0.005), forKey: kCIInputImageKey)
        let result = blend(Look.depth, cube.outputImage!, 0.03)
        Look.context.render(result, to: buffer, bounds: image.extent, colorSpace: nil)
        var timing = CMSampleTimingInfo(), format: CMFormatDescription?, graded: CMSampleBuffer?
        CMSampleBufferGetSampleTimingInfo(sample, at: 0, timingInfoOut: &timing)
        CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: buffer, formatDescriptionOut: &format)
        CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: buffer, formatDescription: format!, sampleTiming: &timing, sampleBufferOut: &graded)
        return graded ?? sample
    }
}

// MARK: - 取样

private typealias RGB = SIMD3<Double>

/// 一帧缩小图。fine 是抽样的原始像素,用来定黑白场;coarse(每格平均 4×4)用来分析颜色,每格还记着细节多少、在画面里多高;
/// sums 是量三层颜色错开多少用的几个和,画面分四块各记各的
private struct Frame {
    var fine: [RGB] = [], coarse: [RGB] = [], texture: [Double] = [], height: [Double] = [], sums = [RGB](repeating: RGB(), count: 24)
    var picture: CGImage?

    static func sample(_ asset: AVAsset, _ range: CMTimeRange) -> [Frame] {  // range 是画面的长度,声音可能更长
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true  // 竖着拍的也要知道哪边是上
        generator.requestedTimeToleranceBefore = .zero  // 不设的话只给关键帧,短视频里几张会是同一张
        generator.requestedTimeToleranceAfter = .zero
        return [0.08, 0.29, 0.5, 0.71, 0.92].compactMap {
            (try? generator.copyCGImage(at: range.start + CMTimeMultiplyByFloat64(range.duration, multiplier: $0), actualTime: nil)).map {
                Frame($0, shrink: max(Int((Double(max($0.width, $0.height)) / 384).rounded()), 1))  // 自己缩小:让系统缩,macOS 15 会把颜色糊掉一半,量不出三层颜色错开了多少
            }
        }
    }

    /// 红、蓝两层沿半径挪多少,才和绿的对得最齐(最小二乘;角上挪的距离,以半条对角线为 1)。水下拍的,蓝 0.006 到 0.012,红是它的一半、反方向;水上拍的是 0
    static func slip(_ frames: [Frame]) -> RGB {
        func measure(_ quarters: Range<Int>) -> (move: RGB, share: Double, detail: Double) {
            let s = (0..<6).map { k in frames.reduce(RGB()) { sum, f in quarters.reduce(sum) { $0 + f.sums[$1 * 6 + k] } } }
            let room: RGB = s[0] - s[1] * s[1] / s[2], pull: RGB = s[3] - s[1] * s[4] / s[2], rest: RGB = s[5] - s[4] * s[4] / s[2]
            guard room.min() > 0, rest.z > 0 else { return (RGB(), 0, 0) }  // 没有细节可量
            let follow: RGB = (s[4] - s[1] * pull / room) / s[2]  // 红、蓝的细节有多像绿的
            // 蓝光自己也散开了,小图里量到的偏多;全挪会反过来镶黄边
            return (-0.75 * pull / room / simd_max(follow, RGB(repeating: 0.1)), pull.z * pull.z / (room.z * rest.z), s[2].y)
        }
        let all = measure(0..<4)  // share:蓝和绿的差别里,挪一挪就能消掉的占多少。太少的、细节太少的,是凑巧
        guard all.move.z > 0 else { return RGB() }
        // 裁过的片子,镜头中心不在画面正中,四个角要挪的不一样。对不上就不挪
        let least = (0..<4).map { measure($0..<$0 + 1) }.filter { $0.detail > 0.1 * all.detail }.map(\.move.z).min() ?? 0
        let blue = min(all.move.z, 0.015) * ramp(all.share, 0.08, 0.18) * ramp(all.detail, 0.2, 1.5) * ramp(least / all.move.z, 0.2, 0.7)
        return RGB(simd_clamp(all.move.x, -blue, 0), 0, blue)
    }

    /// 系统自带的识图觉得这是水下的把握,0 到 1。认不了就当没看见
    var underwater: Double {
        let request = VNClassifyImageRequest()
        guard let picture, (try? VNImageRequestHandler(cgImage: picture).perform([request])) != nil else { return 0 }
        return Double(request.results?.first { $0.identifier == "underwater" }?.confidence ?? 0)
    }

    init(_ image: CGImage, shrink n: Int = 1) {
        picture = image
        let width = max(image.width / n, 1), height = max(image.height / n, 1), w = max(width / 4, 1), h = max(height / 4, 1)
        var raw = [SIMD4<Float>](repeating: SIMD4(), count: image.width * image.height)
        Look.context.render(CIImage(cgImage: image, options: [.colorSpace: NSNull()]), toBitmap: &raw, rowBytes: image.width * 16,
                            bounds: CGRect(x: 0, y: 0, width: image.width, height: image.height), format: .RGBAf, colorSpace: nil)
        let all = (0..<width * height).map { i -> RGB in
            var sum = SIMD4<Float>(), count: Float = 0
            for y in (i / width * n)..<min(i / width * n + n, image.height) { for x in (i % width * n)..<min(i % width * n + n, image.width) { sum += raw[y * image.width + x]; count += 1 } }
            return simd_clamp(RGB(Double(sum.x), Double(sum.y), Double(sum.z)) / Double(count), RGB(), RGB(repeating: 1))
        }
        // 全黑的帧、横屏放进竖屏留下的黑边不算画面,不然白天会被当成夜潜。黑边旁边两三行是缩小时混出来的,也不要。
        // 黑边是全黑的;夜里没照到灯的水再暗也不到全黑,不能裁
        let lit = all.indices.filter { all[$0].max() > 0.05 }, xs = lit.map { $0 % width }, ys = lit.map { $0 / width }
        guard let left = xs.min(), let top = ys.min(), let right = xs.max(), let bottom = ys.max() else { return }
        if right - left + 1 < width || bottom - top + 1 < height, all.contains(where: { $0.max() < 0.01 }) {
            let inside = CGRect(x: left * n, y: top * n, width: (right - left + 1) * n, height: (bottom - top + 1) * n).insetBy(dx: Double(3 * n), dy: Double(3 * n))
            if let picture = image.cropping(to: inside) { self = Frame(picture, shrink: n) }
            sums = sums.map { _ in RGB() }  // 有黑边的不对齐:贴着黑边的地方会采到黑,镶出一条黄线
            return
        }
        func soft(_ n: Int) -> [RGB] {
            all.indices.map { i in
                let x = i % width, y = i / width
                var sum = RGB()
                for v in y - n...y + n { for u in x - n...x + n { sum += all[min(max(v, 0), height - 1) * width + min(max(u, 0), width - 1)] } }
                return sum / Double((2 * n + 1) * (2 * n + 1))
            }
        }
        let sharp = zip(soft(1), soft(3)).map { $0 - $1 }
        for i in sharp.indices where abs(sharp[i].y) > 0.02 {  // 没有细节的地方只剩噪点
            let x = i % width, y = i / width, dx = Double(x) + 0.5 - Double(width) / 2, dy = Double(y) + 0.5 - Double(height) / 2
            guard min(x, y, width - 1 - x, height - 1 - y) > 3 else { continue }
            let across = (sharp[i + 1].y - sharp[i - 1].y) * dx, down = (sharp[i + width].y - sharp[i - width].y) * dy
            let c = sharp[i], g = RGB(repeating: c.y), move = RGB(repeating: (across + down) * hypot(dx, dy) / hypot(Double(width), Double(height)))
            let quarter = (x < width / 2 ? 0 : 1) + (y < height / 2 ? 0 : 2)
            for (k, v) in [move * move, move * g, g * g, c * move, c * g, c * c].enumerated() { sums[quarter * 6 + k] += v }
        }
        fine = stride(from: 0, to: all.count, by: 17).map { all[$0] }
        coarse = (0..<w * h).map { i in
            var sum = RGB(), n = 0.0
            for y in (i / w * 4)..<min(i / w * 4 + 4, height) { for x in (i % w * 4)..<min(i % w * 4 + 4, width) { sum += all[y * width + x]; n += 1 } }
            return sum / n
        }
        self.height = (0..<w * h).map { 1 - Double($0 / w) / Double(max(h - 1, 1)) }
        let y = coarse.map(luma)
        let sides = [(-1, 0), (1, 0), (0, -1), (0, 1)], box = sides + [(0, 0), (-1, -1), (-1, 1), (1, -1), (1, 1)]
        func near(_ v: [Double], _ i: Int, _ d: (Int, Int)) -> Double { v[min(max(i / w + d.1, 0), h - 1) * w + min(max(i % w + d.0, 0), w - 1)] }
        let edges = y.indices.map { i in sides.reduce(0.0) { $0 + abs(y[i] - near(y, i, $1)) } }
        texture = y.indices.map { i in ramp(box.reduce(0.0) { $0 + near(edges, i, $1) } / 9 / (y[i] + 0.08), 0.03, 0.16) }
    }
}

// MARK: - 调色

/// 海水像一层有颜色的雾,再加一片滤镜。先在场景光里去雾、把滤镜抵消掉一部分,再交给大疆官方 LUT,最后只收颜色,不加颜色。
/// 每段视频自己量:雾多浓、红还剩多少、偏绿还是偏蓝、有没有开阔水面、是不是夜潜。没有「绿水」「蓝水」几种模式,都是渐变的。
private struct Grade {
    private(set) var wet = 0.0                                 // 1 = 水下;0 = 陆地,只套大疆 LUT
    private let stock: Stock                                   // D-Log M 还是普通画面
    private var flat = 0.0, night = 0.0                        // 画面多灰;是不是夜潜
    private var veil = RGB(), noise = 0.0                      // 雾的颜色;比这还暗的地方颜色不可信
    private var red = 0.0, blue = 0.0                          // 红、蓝补多少(对数)
    private var hold = (r: 0.0, b: 0.0), seaRed = 0.0          // 海水的红、蓝要少补多少;它补之前的 ln(红/绿)
    private var guess = 0.0, least = 0.0, free = 0.0           // 红快没了,多大程度靠推断;红最少少到哪;红是真的(没怎么补)
    private var own = 0.0                                      // 1 = 相机自己已经把颜色调平了:白平衡只补一半,主要是去雾、拉层次、带水色
    private var neutral = (r: 0.0, b: 0.0)                     // 主体的白平衡:补之前的 ln(红/绿),补之后的 ln(蓝/绿)
    private var turn = 0.0, strength = 1.0                     // 开阔水面的色相转多少、浓多少
    private var sea = (x: -1.0, y: 0.05, light: 1.0)           // 它自己的 ln(红/绿)、ln(蓝/绿)和亮度
    private var green = 0.0                                    // 水原来有多绿:1 = 绿水,0 = 蓝水
    private var surface = 0.0                                  // 1 = 抬头拍到了阳光透下来的亮水面
    private var area = 0.0, line = -4.0, level = 0.5           // 开阔水面占多少;隔着水的灰东西,红、蓝往水色变的比例;成品里水面多亮
    private var close = 0.0                                    // 1 = 凑近了拍,看不见开阔水面(夜潜不算)
    private var tint = 0.0                                     // 水色比这还淡的,当它是灰的
    private var milky = 0.0                                    // 水多白:1 = 白茫茫的,最暗的地方也是亮的
    private var exposure = 1.0, pivot = 0.0, contrast = 1.0    // 曝光;中间调的位置;它以上的反差

    init?(_ frames: [Frame], deep: Bool) {
        let px = frames.flatMap(\.coarse), detail = frames.flatMap(\.texture), up = frames.flatMap(\.height), fine = frames.flatMap(\.fine)
        guard !px.isEmpty else { return nil }  // 整段全黑
        let y = px.map(luma), y50 = percentile(y, 50)
        let cool = mean(px.map { $0.x < min($0.y, $0.z) ? 1 : 0 })
        // ponytail: 剪过的大疆视频里没有 log 标记,只能看画面:D-Log M 没有死黑。猜错了有「自动调色」的勾可以去掉。深水里红本来就会到 0,那就只看绿和蓝
        let redless = cool > 0.9 && percentile(fine.map(\.y), 1) > 0.06
        // 微信传的会被压成 8-bit。又淡又灰、没有死黑死白,识图也说在水下的,照样当 D-Log M
        lazy var sight = frames.map(\.underwater).max() ?? 0
        let pale = saturation(px) < 0.5 && percentile(fine.map { $0.min() }, 1) > 0.05 && percentile(fine.map { $0.max() }, 99) < 0.9
        let log = (deep || pale && sight > 0.4) && mean(fine.filter { $0.max() > 0.15 }.map { min(redless ? 1 : $0.x, $0.y, $0.z) < 0.02 ? 1 : 0 }) < 0.015
        stock = log ? .log : .plain
        // 水下的特征:连亮的地方都缺红。天空和海面虽然也蓝,但云、浪花、船是白的
        let warmth = px.map { $0.x / max($0.y, $0.z, 0.02) }
        let lit = percentile(warmth, 80, y.map { $0 * $0 * $0 + 1e-12 })
        // 夜潜:画面暗,看得清的地方又偏绿。没照到灯的水只有噪点,颜色不算数;偏蓝的是傍晚;亮处太缺红的是白天从洞里往外拍
        let seen = mean(px, y.map { ramp($0, 0.045, 0.075) + 1e-9 }) + RGB(repeating: 1e-6)
        // 灯照亮的珊瑚占满画面时没那么暗,所以绿得明确、又不像白天水下的,亮一点也算
        let lean = Foundation.log(seen.y / seen.x), sure = log ? ramp(lean, 0.05, 0.10) * ramp(lit, 0.72, 0.82) : 0
        let dark = (1 - ramp(y50 - 0.10 * sure, 0.19, 0.29)) * (1 - ramp(percentile(y, 10) - 0.07 * sure, 0.09, 0.16)) * (log ? ramp(lit, 0.42, 0.58) : 1)
            * (1 - ramp(Foundation.log(seen.z / seen.y), 0, 0.1))
        night = dark * ramp(lean, -0.02, 0.03)
        if log {
            // 浅的浑绿水里红还在,但最暗的地方都又亮又绿;陆地上的雾再大也是灰的。草和树叶缺的是蓝。红绿蓝要取自同一批最暗的格子:蓝天缺红、黄土缺蓝,分开取就凑成绿的了
            let dim = percentile(y, 3), low = mean(px, y.map { $0 <= dim ? 1 : 0 }) + RGB(repeating: 1e-6)
            let murky = ramp(low.y, 0.29, 0.39) * (1 - ramp(low.x / low.y, 0.80, 0.92)) * ramp(low.z / low.y, 0.55, 0.62) * (1 - ramp(low.z / low.y, 0.95, 1)) * (1 - ramp(low.x / low.z, 1.2, 1.35))
            wet = max(1 - ramp(lit, 0.72, 0.82), ramp(cool, 0.90, 0.95) * (1 - ramp(lit, 0.80, 0.83)), murky, night)
            if wet < 1 {  // 相机的自动白平衡把水色拉平了,光看颜色认不出来,让系统的识图再看一眼
                let sure = ramp(sight, 0.2, 0.4)
                (own, night, wet) = (sure * (1 - wet), max(night, sure * dark), max(wet, sure))
            }
            flat = 1 - ramp(saturation(px), 0.65, 0.90)
        } else {  // 普通画面和成品,只碰明显偏青偏绿的
            wet = percentile(warmth, 90) < 0.72 && cool > 0.93 ? 1 : 0
        }
        guard max(wet, flat) > 0.15 else { return nil }
        guard wet > 0 else { return }

        let light = px.map { stock.curve[$0] }, spots = fine.map { stock.curve[$0] }
        let darkest = RGB(percentile(light.map(\.x), 1), percentile(light.map(\.y), 1), percentile(light.map(\.z), 1))
        let before = px.map { oklab(stock.show($0)) }, polar = before.map(Polar.init)
        // 成品的黑、中间调、白各该多亮
        let shade = percentile(fine.map { oklab(stock.show($0)).x }, 1)
        milky = ramp(shade, 0.35, 0.55)
        let black = mix(interp(shade, [0.1, 0.2, 0.4, 0.55], [0.20, 0.25, 0.27, 0.29]), 0.08, night)  // 好照片里最暗的地方也看得见东西,不压死
        let middle = mix(interp(y50, [0.05, 0.12, 0.2, 0.26, 0.35, 0.5, 0.7], [0.23, 0.34, 0.42, 0.47, 0.53, 0.61, 0.70]),
                         interp(y50, [0.05, 0.12, 0.2, 0.3], [0.13, 0.20, 0.31, 0.44]), night)
        let white = stock.code(interp(y50, [0.1, 0.3, 0.6], [0.805, 0.865, 0.905]))

        // 抬头拍到的水面是灯,不是主体:量主体、定水色都不算它,不然人和鱼会又暗又灰蓝
        let typical = max(percentile(light.map(luma), 50), 1e-6)  // 水面比画面一般的亮度亮好几倍
        let lack = light.map { -Foundation.log(max($0.x, 1e-6) / max($0.y, 1e-6)) }, blind = ramp(percentile(lack, 50), 0.5, 1)
        let rest = px.indices.map { i -> Double in
            guard log else { return 1 }  // 普通画面亮的地方早就过曝,认不准,照旧
            let air = px[i].max() < 0.97 ? blind * (1 - ramp(lack[i], 0.05, 0.3)) : 0  // 整幅缺红,这里亮却不缺:半水半空拍到的天、云、船,不是水面。死白的看不出颜色(多半是太阳),照水面算
            return 1 - (1 - night) * (1 - air) * ramp(luma(light[i]) / typical, 2.5, 5) * ramp(up[i], 0.35, 0.65)
        }
        surface = ramp(1 - mean(rest), 0.002, 0.02)

        // 几个量互相影响,所以边调边看。固定 12 轮:多数片子已经稳定;拍到亮水面的,水色还在慢慢变淡,改轮数会改样子
        var fog = 0.6, twist = 0.1, push = 1.0, alone = 0.0
        let densest = mix(0.9, 0.6, own)
        for _ in 0..<12 {
            veil = darkest * fog
            let clean = light.map { simd_max($0 - veil, RGB()) }, Y = clean.map(luma), top = max(percentile(Y, 98), 1e-6), average = mean(Y, rest)
            let floor = 0.02 * average + 1e-4, e = floor * (1 - 0.75 * surface)  // 垫一点底,暗处的噪点才不会算出离谱的颜色。抬头拍的人背着光,红只剩绿的二十分之一,垫多了会把红估高、补少,脸就发蓝
            noise = 0.05 * floor
            let r = clean.map { Foundation.log(($0.x + e) / ($0.y + e)) }, b = clean.map { Foundation.log(($0.z + e) / ($0.y + e)) }
            let steady = clean.map { Foundation.log(($0.x + floor) / ($0.y + floor)) }  // 海水的红差不多没了,垫少了只剩噪点:拿它和主体比,照旧垫

            // 白平衡看被照亮的主体,不看水:白天是有细节的地方,夜里是灯照亮的地方。先找出不太缺红的那些,再从里面取又亮又普通的(沙、白肚皮)
            let bright = Y.map { min($0, top) }, subject = px.indices.map { rest[$0] * bright[$0] * (0.08 + mix(detail[$0], bright[$0] / top, night)) }
            let near = percentile(r, 65 - 15 * night, subject)
            let lit = zip(subject, r).map { $0 * ramp($1 - near, -0.45, -0.10) + 1e-9 }, r0 = percentile(r, 50, lit)
            let b0 = simd_clamp(percentile(b, 50, lit), -1.2, 1.2)  // 比这还黄、还蓝的,是黄鱼、蓝鱼自己的颜色,不是水染的

            // 红还能不能信:相邻两格之间,红该跟着绿一起变亮变暗,不跟就只剩噪点了。不能拿整幅画面比:越远绿越亮、红越少,本来就是反的
            let greens = clean.map { Foundation.log($0.y + e) }, reds = clean.map { Foundation.log($0.x + 0.2 * e) }
            let steps = px.indices.dropLast().filter { up[$0] == up[$0 + 1] }.map { (w: subject[$0], g: greens[$0 + 1] - greens[$0], r: reds[$0 + 1] - reds[$0]) }
            let follow = steps.reduce(0) { $0 + $1.w * $1.g * $1.r } / (steps.reduce(0) { $0 + $1.w * $1.g * $1.g } + 1e-9)
            guess = max(0.85 * ramp(1 - follow, 0.2, 0.8), 0.85 * ramp(-r0, 0.9, 3.4), 0.45 * night)

            blue = -b0 * (b0 < 0 ? 0.9 - 0.18 * night * (1 - ramp(-r0, 0.4, 0.8)) : 0.45)
            if blue > 0 {  // 最亮的白已经不缺蓝,就少补一点
                let from = percentile(Y, 93), to = percentile(Y, 99)
                blue = mix(blue, min(blue, max(0.03 - percentile(b, 60, Y.map { $0 * ramp($0, from, to) + 1e-12 }), 0)), 0.5 + 0.5 * night)
            }
            let calm = ramp(b0, 0, 0.25) * ramp(-r0, 0.4, 0.9) * (1 - ramp(-r0, 1.4, 1.9)) * (1 - night)  // 清澈的蓝水本来就好看,只调一半
            blue *= 1 - 0.6 * calm
            let left = b0 + blue
            neutral = (r0, max(left, 0))
            red = (simd_clamp(-r0, -0.2, 3) - (left > 0 ? 0.85 : 0.5) * left) * (1 - 0.5 * calm)
            free = 1 - ramp(red, 0.25, 0.7)
            red += 0.09 * (1 - free)  // 红缺得多的,这样估出来总是略少,沙子会发绿
            blue -= 0.05 * close * (1 - free)  // 好照片里,近处的东西平均都略偏黄,不是正灰

            // 有没有阳光透下来的亮水面
            let usual = percentile(Y, 75, px.indices.map { rest[$0] * bright[$0] * detail[$0] + 1e-9 })
            let glow = px.indices.map { max(1 - rest[$0], (1 - detail[$0]) * ramp(up[$0], 0.3, 0.7) * ramp(Y[$0], 0.6 * usual, 1.3 * usual) * ramp(b[$0], -0.10, 0.15)) }
            let sun = ramp(mean(glow), 0.01, 0.06) * (1 - night)
            let share = 1 - 0.5 * own  // 相机拉平的常常差一点:只补一半,全补会发粉
            (red, blue, free) = (red * share, blue * share, mix(free, 1, own))
            neutral.b = mix(neutral.b, max(b0 + blue, 0), own)

            // 开阔的水:没有细节、靠上、比主体更缺红。绿的往蓝带一点,蓝的基本不动
            var open = px.indices.map { i -> Double in
                let p = polar[i], color = ramp(p.h, 140, 165) * (1 - ramp(p.h, 275, 300)) * ramp(p.c, 0.015, 0.05) * ramp(p.l, 0.12, 0.30)
                return (1 - detail[i]) * color * max(ramp(r0 - r[i], 0.10, 0.45), sun)
            }
            // 亮,但和海水一样缺红的,是礁石后面、洞口外面的海水,不是水面。除了水面就看不见海水的,没有水色可调,硬调白鱼会发蓝
            let aqua = px.indices.map { max(rest[$0], ramp(r0 - r[$0], 0.2, 0.5)) }
            let seen = mix(1, ramp(mean(zip(aqua, detail).map { $0 * (1 - $1) }), 0.08, 0.2), surface)
            area = seen * ramp(mean(open, up.map { ramp($0, 0.7, 0.8) }), 0.2, 0.45)
            for i in open.indices { open[i] = open[i] * (0.15 + 0.85 * ramp(up[i], 0.25, 0.6)) + 1e-9 }
            guard log || Polar(mean(before, open)).h < 225 else { return nil }  // 普通画面,水已经是蓝的:本来就好看,或者是调好的成品,别动
            for i in open.indices { open[i] *= aqua[i] }
            let own = Polar(mean(before, open)), full = interp(own.h, [170, 200, 232], [0.081, 0.089, 0.102])
            alone = ramp(own.h, 215, 235) * (1 - ramp(mean(detail, bright), 0.12, 0.27)) * (1 - ramp(percentile(steady, 50, lit) - mean(steady, open), 0.1, 0.5)) * (1 - night)
            let hue = mix(interp(own.h, [160, 180, 195, 210, 225, 240, 255], [231, 233, 234, 235, 237, 243, 250]), 232, night)
            let chroma = mix(max(min(simd_clamp(own.c, 0.85 * full, full), 1.4 * own.c), 0.72 * own.c * ramp(own.h, 228, 238)), 0.02, night)
            green = 1 - ramp(own.h, 190, 225)
            (turn, strength) = (twist * area, 1 + (push - 1) * area)
            close = (1 - area) * (1 - night)
            (least, tint) = (mix(0.25, 2, area), mix(0.14, 0.12, close))
            seaRed = mean(r, open)
            // 有阳光就给海水少补点红,不然它会发灰。普通画面的红常常已经到 0,分不出海水和主体,只好都少补,少到亮水面不会变成米色
            let shine = zip(Y, glow).map { $0 * $1 + 1e-12 }
            let extra = log ? seen * (mean(steady, open) + red + 0.8) : red + percentile(r, 90, shine) + 0.6 - 0.6 * max(percentile(b, 50, shine) + blue, 0)
            hold = (sun * (1 - free) * max(extra, 0), sun * min(blue, 0))
            line = max(min(seaRed + red - hold.r, -0.25) / max(mean(b, open) + blue - hold.b, 0.05), -4)
            sea.light = mean(clean.map(\.y), open)
            let water = light.map(balance)
            (sea.x, sea.y) = (simd_clamp(mean(water.map(\.x), open), -2, -0.25), mean(water.map(\.y), open))

            let after = light.map { luma(clear($0)) }, median = max(percentile(after, 50), 1e-6)
            // 亮水面可以白掉一些,主体才亮得起来;礁石后面亮着的海水不行
            let high = mix(percentile(spots.map { luma(clear($0)) }, 99.5), max(percentile(after, 99, rest), percentile(after, 90, aqua)), 0.5 * surface)
            let target = stock.code(middle - 0.015 * ramp(own.h, 205, 225) * (1 - night))  // 蓝水深一点才好看
            exposure = simd_clamp(min(stock.curve.light(target) / median, 1.6 * stock.curve.light(white) / high), 0.2, 8)
            pivot = stock.curve.code(median * exposure)
            contrast = 0.97 * simd_clamp((white - pivot) / max(stock.curve.code(high * exposure) - pivot, 0.02), 0.7, mix(mix(1.2, 1.4, milky), 1.06, night))

            let now = Polar(mean(light.map { oklab(stock.show(expose($0))) }, open)), dark = percentile(spots.map { oklab(stock.show(expose($0))).x }, 1)
            level = max(now.l, 0.45)
            twist = simd_clamp(twist + 0.01 * remainder(hue - now.h, 360), -0.35, 0.35)
            push = simd_clamp(push * simd_clamp(chroma / max(now.c, 0.01), 0.5, 2).squareRoot(), 0.3, 1.6)
            fog = simd_clamp(fog + 1.2 * (dark - black), 0, densest)
        }
        flat = max(flat, 0.6 * wet)
        wet *= 1 - alone  // 清澈蓝水里几乎没有主体(剪影、逆光):没有东西可以校准,只套大疆 LUT;本来就艳的只套六成,套满了蓝得刺眼
    }

    func cube(_ n: Int) -> Data {
        var cube = [Float](repeating: 1, count: n * n * n * 4)
        for i in 0..<n * n * n {
            let source = RGB(Double(i % n), Double(i / n % n), Double(i / n / n)) / Double(n - 1)
            var out = stock.show(source)
            if wet > 0 { out += (finish(stock.show(expose(stock.curve[source]))) - out) * wet }
            out = source + (out - source) * max(wet, flat)
            for k in 0..<3 { cube[i * 4 + k] = Float(simd_clamp(out[k], 0, 1)) }
        }
        return cube.withUnsafeBufferPointer { Data(buffer: $0) }
    }

    /// 去雾和白平衡,在场景光里做。x = ln(红/绿),y = ln(蓝/绿)
    private func balance(_ light: RGB) -> (x: Double, y: Double, green: Double) {
        let c = simd_max(light - veil, RGB()) + noise
        let r = Foundation.log(c.x / c.y), watery = stock.lut == nil ? 1 : 1 - ramp(r - seaRed, 0.3, 0.9)  // 隔的水越少,红剩得越多:海水之间多半差不到 0.4,近处的脸差 0.7 以上
        var x = r + red - hold.r * watery, y = Foundation.log(c.z / c.y) + blue - hold.b * watery
        let shot = (x: x, y: y)
        // 比主体还不缺红、又偏蓝的,是粉色紫色的东西。红补过头会变成假的紫红,收一收;红本来就是真的(不用怎么补),少收。夜里红补得多的,那是灯前的水,不收
        let pink = ramp(r - neutral.r, 0, 0.3) * ramp(y - neutral.b, 0, 0.1) * (1 - 0.5 * free) * (1 - night * (1 - free))
        y += (neutral.b - y) * pink
        if x > 0 { x *= 1 - 0.7 * pink }
        // 这种蓝绿比例的东西通常有多红:偏黄的带点红(不带就成了芥末色);偏蓝的,要么本来就蓝,要么是隔着水的灰东西,越远越像水,颜色才有远近
        let z = y > 0 ? y * y * y / (y * y + tint * tint) : y, usual = z < 0 ? min(-0.32 * z + 0.08 * (1 - night) * ramp(-z, 0, 0.1), 0.3) : mix(-0.3 * z - 4.5 * z * z, z * line, area)
        x = max(x, usual - mix(0.25, least, ramp(y, -0.4, -0.1)))
        var lean = guess
        if usual > x {  // 看得见水、红又还在的时候,偏青的多半是远,不是缺红:少补一点,远处才有水色。比水暗的黄绿东西除外,那是珊瑚
            let coral = ramp(y, -0.5, -0.25) * (1 - ramp(y, -0.05, 0.08)) * (1 - ramp(c.y / sea.light, 0.6, 1.05))
            lean = max(guess * mix(1, ramp(guess, 0.25, 0.65), area), 0.7 * area * (1 - milky) * coral)
        }
        x = mix(x, max(usual, -3), lean)
        let most = 0.03 + 0.2 * ramp(-y, 0, 0.3) - max(y, 0)  // 水里很少有更红的东西了,再红就发假
        let real = ramp(r - neutral.r, 1.6, 2.4) * ramp(light.x, 0.015, 0.04)  // 除非相机真的拍到了:比主体红得多,又不是暗处的噪点。橙色面镜、红气管。只是离得近、少隔点水的(海龟的鳍)没这么红
        x -= 0.7 * (1 - 0.6 * real) * 0.06 * log1p(exp((x - most) / 0.06))
        let hint = tint * (1 - (0.5 - 0.1 * close) * (1 - night) * ramp(-y, 0, 0.1)), color = x * x + y * y, keep = color / (color + hint * hint)  // 只带一点点颜色的,当它是灰的:沙、手、白肚皮。远处珊瑚的一点黄留着,全收掉会显得发粉
        return (mix(x * keep, shot.x, 0.7 * own), mix(y * keep, shot.y, 0.7 * own), c.y)
    }

    /// 再调水色:越接近这段视频里海水自己的颜色,越按海水来调
    private func clear(_ light: RGB) -> RGB {
        var (x, y, bright) = balance(light)
        let water = simd_clamp(x / sea.x, 0, 1), near = strength < 1 ? min(2.5 * water, 1) : water  // 收淡的时候,隔着水的主体一起收,才不会和海水糊成一片
        // 抬头拍时,不比开阔海水暗的水是照到了太阳的,本来就偏青。照深处的蓝去调会发灰发紫:所以多留颜色,蓝封顶,也不拉回灰。水色本来就要收得很淡、加得很浓的不做,不然会多出一块青斑
        let lit = surface * area * ramp(strength, 0.3, 0.7) * (1 - ramp(strength, 0.8, 1.2)) * ramp(bright / sea.light, 0.7, 1.2)
        x *= 1 + (strength - 1) * near + 0.65 * lit * water
        y += turn * water
        // 灰东西隔着水看,颜色总在「灰」到「水色」的一条线上。不在线上的:亮的是白肚皮、沙子,拉回灰;暗的是远处,拉向水色
        let end = (x: min(sea.x * strength, -0.25), y: max(sea.y + turn, 0.05)), bend = expm1(end.y) / -expm1(end.x)
        y -= lit * max(y - 0.7 * min(x, 0) * end.y / end.x, 0)
        let on = (x: Foundation.log(max(1 - expm1(max(y, 0)) / bend, exp(end.x))), y: log1p(-expm1(min(x, 0)) * bend))
        let far = max(1 - ramp(bright / sea.light, 0.6, 1.05), ramp(water, 0.5, 0.9)), cool = far * ramp(y, -0.05, 0.08)
        let pull = 0.8 * (1 - lit * ramp(y, 0.1, 0.3)) * area * (1 - own) * (1 - milky) * (1 - ramp(y, 1.1 * end.y, 1.6 * end.y + 0.1)) * (1 - ramp(x, 0, 0.15))  // 比水还蓝的、偏红的,是它自己的颜色。白茫茫的水里亮的也是远处,分不出来,不动
        let hidden = pull * cool * green * min(pow(simd_clamp(x / end.x, 0.001, 1), -0.4) - 1, 0.8)      // 绿水盖住的远处的蓝,还回来一点
        if y < on.y {  // 偏绿
            x += pull * max(on.x - x, 0) * (1 - far) * ramp(y, -0.2, -0.05)
            y += pull * (on.y - y) * cool
        } else {       // 偏紫
            x += pull * min(on.x - x, 0) * far
            y += pull * (on.y - y) * (1 - far)
        }
        return RGB(exp(max(x * (1 + hidden), -3.5)), 1, exp(min(y * (1 + hidden), 2.2))) * bright
    }

    /// 曝光和反差。太亮的先保住颜色慢慢收,再过渡到白
    private func expose(_ light: RGB) -> RGB {
        let c = clear(light) * exposure, m = max(c.max(), 1e-6), (from, to) = stock.shoulder
        let t = m > from ? from + (to - from) * tanh((m - from) / (to - from)) : m
        let d = stock.curve.code(c * (t / m) + (RGB(repeating: t) - c * (t / m)) * ramp(m, from, 2.4 * to)) - pivot
        // 暗部放松一点,洞里和背光的脸才有细节;白茫茫的水,中间调往下也拉开
        func gain(_ d: Double) -> Double { mix(0.9, contrast, ramp(d, mix(-0.12, -0.3, milky), mix(0.12, 0, milky))) }
        return pivot + d * RGB(gain(d.x), gain(d.y), gain(d.z))
    }

    /// LUT 之后只收不加:暗部褪到黑白;补出来的橙黄收淡;夜潜里灯光的金黄、海水的青绿也收一收,光束的蓝和灯照出来的红留着
    private func finish(_ c: RGB) -> RGB {
        var p = Polar(oklab(c))
        // 海水越亮越淡,一直很艳就像染的。绿水里的蓝是补出来的,收得更多;过头的蓝往回转一点,免得发紫
        p.h -= 0.8 * max(p.h - mix(246, 232, green), 0) * (1 - ramp(p.h, 265, 295))
        let steps = [0.5, 0.65, 0.75, 0.85, 1], most = mix(interp(p.l, steps, [0.16, 0.15, 0.125, 0.10, 0.05]), interp(p.l, steps, [0.157, 0.14, 0.103, 0.076, 0.039]), green)
        if p.c > 0.7 * most { p.c = mix(p.c, most * (0.7 + 0.3 * tanh((p.c / most - 0.7) / 0.3)), ramp(p.h, 170, 195) * (1 - ramp(p.h, 240, 262))) }
        // 背光的、远处的暗东西,不能比水还蓝
        p.c *= 1 - 0.8 * area * ramp(p.h, 185, 205) * (1 - ramp(p.h, 280, 310)) * (1 - ramp(p.l, 0.12, mix(0.8, 1, green) * level))
        p.c *= 0.15 + 0.85 * ramp(p.l, 0.06, 0.42)
        p.c *= 1 - (0.2 - 0.05 * close) * (1 - free) * (1 - ramp(p.h, 115, 150))
        p.c *= 1 - night * mix(0.6, 0.3, ramp(p.h, 205, 230)) * ramp(p.h, 60, 120) * (1 - ramp(p.h, 320, 350))
        // 最后整体收着点,太艳太亮就假了:越亮的海水收得越多,也压暗一点;红、橙收得比别的颜色多
        let blue = ramp(p.h, 180, 210) * (1 - ramp(p.h, 270, 300)), warm = max(1 - ramp(p.h, 80, 115), ramp(p.h, 325, 350)), bright = blue * ramp(p.l, 0.5, 0.75)
        p.l -= 0.04 * bright * ramp(p.c, 0.02, 0.09)
        p.c *= 1 - 0.15 * bright - 0.18 * warm - 0.1 * (1 - blue) * (1 - warm)
        return p.sRGB
    }
}

/// 视频记录画面的方式:数值 ↔ 场景光,以及怎么变成能看的画面
private struct Stock {
    let curve: Curve, shoulder: (Double, Double), lut: LUT?
    static let plain = Stock(curve: Curve(fromSRGB), shoulder: (0.7, 1), lut: nil)
    // D-Log M 没有公开的公式。这条曲线是 Jens Krause 在 Action 6 上实测的(github.com/jens-krause/dlogm-dctl,MIT),数值 0、1/16 … 1 对应的光
    static let log = Stock(curve: Curve(Spline((0...16).map { Double($0) / 16 }, [0, 0.00708, 0.01818, 0.03763, 0.0676, 0.10545, 0.14895, 0.20063, 0.26461,
        0.34753, 0.45878, 0.61109, 0.81462, 1.08458, 1.47451, 2.08194, 3.0347]).at), shoulder: (1.2, 3), lut: LUT("DJI OSMO Action 6 D-LogM to Rec.709 LUT-11.17")!)

    func show(_ c: RGB) -> RGB { lut?[c] ?? simd_clamp(c, RGB(), RGB(repeating: 1)) }
    /// 灰阶上,成品要这么亮(OKLab 明度),素材该是什么数值
    func code(_ l: Double) -> Double {
        let v = toSRGB(l * l * l)
        guard let lut else { return v }
        let steps = (0...32).map { Double($0) / 32 }
        return interp(v, steps.map { (lut[RGB(repeating: $0)] * RGB(repeating: 1.0 / 3)).sum() }, steps)
    }
}

/// 大疆官方的 LUT 文件,一个字节都没改。来自 dji.com/osmo-action-6/downloads,版权归大疆
private struct LUT {
    private var size = 0, table: [RGB] = []
    init?(_ name: String) {
        guard let url = Bundle.main.url(forResource: name, withExtension: "cube"), let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        for line in text.split(whereSeparator: \.isNewline) {
            let words = line.split(separator: " "), v = words.compactMap { Double($0) }
            if words.first == "LUT_3D_SIZE" { size = Int(v[0]) } else if v.count == 3, words.count == 3 { table.append(RGB(v[0], v[1], v[2])) }
        }
        guard size > 1, table.count == size * size * size else { return nil }
    }
    subscript(_ c: RGB) -> RGB {
        let p = simd_clamp(c, RGB(), RGB(repeating: 1)) * Double(size - 1), i = simd_min(p.rounded(.down), RGB(repeating: Double(size - 2))), f = p - i
        let at = Int(i.x) + size * (Int(i.y) + size * Int(i.z))
        func edge(_ k: Int) -> RGB { table[k] + (table[k + 1] - table[k]) * f.x }
        func face(_ k: Int) -> RGB { edge(k) + (edge(k + size) - edge(k)) * f.y }
        return face(at) + (face(at + size * size) - face(at)) * f.z
    }
}

/// 数值 → 光的单调曲线,两个方向都能查
private struct Curve {
    private let table: [Double]
    init(_ f: (Double) -> Double) { table = (0...4096).map { f(Double($0) / 4096) } }
    func light(_ code: Double) -> Double {
        let p = simd_clamp(code, 0, 1) * 4096, i = min(Int(p), 4095)
        return table[i] + (table[i + 1] - table[i]) * (p - Double(i))
    }
    func code(_ light: Double) -> Double {
        var i = 0, step = 2048
        while step > 0 {
            if table[i + step] <= light { i += step }
            step /= 2
        }
        return (Double(i) + simd_clamp((light - table[i]) / (table[i + 1] - table[i]), 0, 1)) / 4096
    }
    subscript(_ c: RGB) -> RGB { RGB(light(c.x), light(c.y), light(c.z)) }
    func code(_ c: RGB) -> RGB { RGB(code(c.x), code(c.y), code(c.z)) }
}

// MARK: - 颜色数学

/// OKLab 的极坐标:明度、浓度、色相(度)
private struct Polar {
    var l, c, h: Double
    init(_ lab: RGB) {
        let angle = atan2(lab.z, lab.y) * 180 / .pi
        (l, c, h) = (lab.x, hypot(lab.y, lab.z), angle < 0 ? angle + 360 : angle)
    }
    var sRGB: RGB {
        let q = fromLab * RGB(l, c * cos(h * .pi / 180), c * sin(h * .pi / 180)), x = fromLMS * (q * q * q)
        return RGB(toSRGB(x.x), toSRGB(x.y), toSRGB(x.z))
    }
}

private func matrix(_ a: RGB, _ b: RGB, _ c: RGB) -> simd_double3x3 { simd_double3x3(rows: [a, b, c]) }
private let toLMS = matrix(RGB(0.4122214708, 0.5363325363, 0.0514459929), RGB(0.2119034982, 0.6806995451, 0.1073969566), RGB(0.0883024619, 0.2817188376, 0.6299787005))
private let toLab = matrix(RGB(0.2104542553, 0.7936177850, -0.0040720468), RGB(1.9779984951, -2.4285922050, 0.4505937099), RGB(0.0259040371, 0.7827717662, -0.8086757660))
private let fromLMS = toLMS.inverse, fromLab = toLab.inverse
private func oklab(_ c: RGB) -> RGB {
    let q = toLMS * RGB(fromSRGB(c.x), fromSRGB(c.y), fromSRGB(c.z))
    return toLab * RGB(cbrt(q.x), cbrt(q.y), cbrt(q.z))
}
private func luma(_ c: RGB) -> Double { simd_dot(c, RGB(0.2126, 0.7152, 0.0722)) }
private func toSRGB(_ x: Double) -> Double { x <= 0.0031308 ? max(x, 0) * 12.92 : 1.055 * pow(min(x, 1), 1 / 2.4) - 0.055 }
private func fromSRGB(_ x: Double) -> Double { x <= 0.04045 ? x / 12.92 : pow((x + 0.055) / 1.055, 2.4) }

/// 过这些点的平滑单调曲线
private struct Spline {
    private let x: [Double], y: [Double]
    private var m: [Double] = []
    init(_ x: [Double], _ y: [Double]) {
        (self.x, self.y) = (x, y)
        let d: [Double] = (1..<x.count).map { (i: Int) -> Double in (y[i] - y[i - 1]) / (x[i] - x[i - 1]) }
        m = [d[0]]
        for i in 1..<d.count { m.append(2 * d[i - 1] * d[i] / (d[i - 1] + d[i])) }
        m.append(d[d.count - 1])
    }
    func at(_ v: Double) -> Double {
        let i = min(max((x.firstIndex { $0 > v } ?? x.count) - 1, 0), x.count - 2), h = x[i + 1] - x[i]
        let t = min(max((v - x[i]) / h, 0), 1), u = 1 - t
        let from: Double = y[i] * (1 + 2 * t) + h * m[i] * t
        let to: Double = y[i + 1] * (3 - 2 * t) - h * m[i + 1] * u
        return u * u * from + t * t * to
    }
}

/// x 从 a 到 b,结果从 0 平滑升到 1
private func ramp(_ x: Double, _ a: Double, _ b: Double) -> Double {
    let t = min(max((x - a) / (b - a), 0), 1)
    return t * t * (3 - 2 * t)
}
private func interp(_ v: Double, _ x: [Double], _ y: [Double]) -> Double {
    guard let i = x.firstIndex(where: { $0 > v }) else { return y[y.count - 1] }
    return i == 0 ? y[0] : y[i - 1] + (y[i] - y[i - 1]) * (v - x[i - 1]) / (x[i] - x[i - 1])
}
private func mix(_ a: Double, _ b: Double, _ t: Double) -> Double { a + (b - a) * t }
private func mean(_ v: [Double]) -> Double { v.reduce(0, +) / Double(v.count) }
private func mean(_ v: [Double], _ weight: [Double]) -> Double { zip(v, weight).reduce(0) { $0 + $1.0 * $1.1 } / weight.reduce(0, +) }
private func mean(_ v: [RGB], _ weight: [Double]) -> RGB { zip(v, weight).reduce(RGB()) { $0 + $1.0 * $1.1 } / weight.reduce(0, +) }
/// 画面里最艳的颜色有多艳(HSV 饱和度,太暗的不算)
private func saturation(_ v: [RGB]) -> Double { percentile(v.filter { $0.max() > 0.15 }.map { ($0.max() - $0.min()) / $0.max() }, 95) }
private func percentile(_ v: [Double], _ q: Double) -> Double {
    guard v.count > 1 else { return v.first ?? 0 }
    let s = v.sorted(), at = q / 100 * Double(s.count - 1), i = min(Int(at), s.count - 2)
    return s[i] + (s[i + 1] - s[i]) * (at - Double(i))
}
private func percentile(_ v: [Double], _ q: Double, _ weight: [Double]) -> Double {
    let order = v.indices.sorted { v[$0] < v[$1] }, goal = q / 100 * weight.reduce(0, +)
    var sum = 0.0
    return v[order.first { sum += weight[$0]; return sum >= goal } ?? order[order.count - 1]]
}
