// 自动调色:看几帧画面,给整段视频算一张 3D LUT(整段用同一张,所以不会闪),套到每一帧上。
// ponytail: 一张管到底,适合几秒的片段;几分钟、水色变化大的长片会顾此失彼,真有需要再分段算
import AVFoundation
import CoreImage
import simd

final class Look {
    // 关掉色彩管理:LUT 的输入输出都是视频里存的原始数值
    fileprivate static let context = CIContext(options: [.workingColorSpace: NSNull(), .outputColorSpace: NSNull(), .cacheIntermediates: false])
    static let decode: [String: Any] = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange]

    // 局部对比:亮度和周围拉开一点,主体更立体。暗部不动,幅度封顶,不出光晕
    private static let depth = CIColorKernel(source: """
        kernel vec4 depth(__sample c, __sample around) {
            vec3 luma = vec3(0.2126, 0.7152, 0.0722);
            float y = dot(c.rgb, luma), d = clamp(y - dot(around.rgb, luma), -0.3, 0.3);
            return vec4(c.rgb + 0.22 * d / (1.0 + 6.0 * abs(d)) * smoothstep(0.02, 0.15, y), 1.0);
        }
        """)
    private let cube = CIFilter(name: "CIColorCube")!
    private let deepen: Bool

    /// 不需要调色的画面(HDR、普通视频、已经调好的)返回 nil
    /// ponytail: 大疆没在剪过的视频里留下 log 标记,陆地画面只能靠饱和度猜;猜错了有「自动调色」的勾可以去掉
    init?(for asset: AVAsset) {
        guard let track = asset.tracks(withMediaType: .video).first, !track.hasMediaCharacteristic(.containsHDRVideo),
              let format = track.formatDescriptions.first else { return nil }
        let bits = CMFormatDescriptionGetExtension(format as! CMFormatDescription, extensionKey: "BitsPerComponent" as CFString) as? Int ?? 8
        let frames = Frame.sample(asset)
        guard !frames.isEmpty, let grade = Grade(frames, log: bits > 8) else { return nil }
        cube.setValue(Look.size, forKey: "inputCubeDimension")
        cube.setValue(grade.cube(Look.size), forKey: "inputCubeData")
        deepen = grade.wet > 0.5
    }
    private static let size = 64

    func apply(to sample: CMSampleBuffer) -> CMSampleBuffer {
        guard let source = CMSampleBufferGetImageBuffer(sample) else { return sample }
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, CVPixelBufferGetWidth(source), CVPixelBufferGetHeight(source), CVPixelBufferGetPixelFormatType(source),
                            [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer)
        guard let buffer else { return sample }
        CVBufferPropagateAttachments(source, buffer)
        let image = CIImage(cvPixelBuffer: source, options: [.colorSpace: NSNull()])
        cube.setValue(image, forKey: kCIInputImageKey)
        var result = cube.outputImage!
        if deepen, let depth = Look.depth {
            let around = result.clampedToExtent().applyingGaussianBlur(sigma: 0.03 * image.extent.width).cropped(to: image.extent)
            result = depth.apply(extent: image.extent, arguments: [result, around]) ?? result
        }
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

/// 一帧缩小图。fine 用来定黑白场,coarse(再缩 4 倍)用来分析颜色,texture 是 coarse 每格的细节多少
private struct Frame {
    var fine: [RGB] = [], coarse: [RGB] = [], texture: [Double] = []

    static func sample(_ asset: AVAsset) -> [Frame] {
        let generator = AVAssetImageGenerator(asset: asset)
        generator.maximumSize = CGSize(width: 384, height: 384)
        generator.requestedTimeToleranceBefore = .zero  // 不设的话只给关键帧,短视频里几张会是同一张
        generator.requestedTimeToleranceAfter = .zero
        return [0.08, 0.29, 0.5, 0.71, 0.92].compactMap {
            (try? generator.copyCGImage(at: CMTimeMultiplyByFloat64(asset.duration, multiplier: $0), actualTime: nil)).map(Frame.init)
        }
    }

    init(_ image: CGImage) {
        let width = image.width, height = image.height, w = max(width / 4, 1), h = max(height / 4, 1)
        var raw = [Float](repeating: 0, count: width * height * 4)
        Look.context.render(CIImage(cgImage: image, options: [.colorSpace: NSNull()]), toBitmap: &raw, rowBytes: width * 16,
                            bounds: CGRect(x: 0, y: 0, width: width, height: height), format: .RGBAf, colorSpace: nil)
        fine = (0..<width * height).map { simd_clamp(RGB(Double(raw[$0 * 4]), Double(raw[$0 * 4 + 1]), Double(raw[$0 * 4 + 2])), RGB(repeating: 0), RGB(repeating: 1)) }
        coarse = (0..<w * h).map { i in
            var sum = RGB(), n = 0.0
            for y in (i / w * 4)..<min(i / w * 4 + 4, height) { for x in (i % w * 4)..<min(i % w * 4 + 4, width) { sum += fine[y * width + x]; n += 1 } }
            return sum / n
        }
        let y = coarse.map(luma)
        let sides = [(-1, 0), (1, 0), (0, -1), (0, 1)], box = sides + [(0, 0), (-1, -1), (-1, 1), (1, -1), (1, 1)]
        func near(_ v: [Double], _ i: Int, _ d: (Int, Int)) -> Double { v[min(max(i / w + d.1, 0), h - 1) * w + min(max(i % w + d.0, 0), w - 1)] }
        let edges = y.indices.map { i in sides.reduce(0.0) { $0 + abs(y[i] - near(y, i, $1)) } }
        texture = y.indices.map { i in ramp(box.reduce(0.0) { $0 + near(edges, i, $1) } / 9 / (y[i] + 0.08), 0.03, 0.16) }
    }
}

// MARK: - 调色

/// 思路和调色师一样:去雾 → 以被照亮的主体(不是水)为准校正白平衡,把缺掉的红从绿里补回来 → 定黑白场和反差 →
/// 水转成干净的蓝,珊瑚、沙子、皮肤回到暖色 → 收住过头的颜色。所有判断都是渐变的,没有硬切换。
private struct Grade {
    private(set) var wet = 0.0                                        // 1 = 水下;0 = 陆地,只做 D-Log M 还原
    private var flat = 0.0, night = 0.0, cast = 0.0, dead = 0.0       // 画面多灰、多暗、多偏色、红色死透的程度
    private var veil = RGB(), red = 1.0, borrow = 0.0, blue = 1.0     // 去雾、红增益、从绿借给红的比例、蓝增益
    private var low = 0.0, slope = 1.0, black = 0.0, gamma = 1.0      // 明暗曲线
    private var water = 230.0, waterChroma = 0.1, target = 233.0      // 水现在的颜色、要调成的颜色
    private var open = 0.0, deep = 0.0                                // 开阔水域多少;水本来有多蓝(清澈的外海保留深蓝)

    init?(_ frames: [Frame], log: Bool) {
        let px = frames.flatMap(\.coarse), detail = frames.flatMap(\.texture), y = px.map(luma)
        let y1 = percentile(y, 1), y50 = percentile(y, 50)
        // 水下的特征:没有一处是中性或暖色,或者大半个画面红色都没了
        let warmth = px.map { $0.x / max($0.y, $0.z, 0.02) }, warmest = percentile(warmth, 90)
        let cool = mean(px.map { $0.x < min($0.y, $0.z) ? 1 : 0 })
        if log {
            night = (1 - ramp(y50, 0.19, 0.29)) * (1 - ramp(percentile(y, 10), 0.09, 0.16)) * ramp(cool, 0.05, 0.2)
            wet = max(1 - ramp(warmest, 0.86, 1.02), ramp(mean(warmth.map { $0 < 0.5 ? 1 : 0 }), 0.45, 0.7), night)
            flat = 1 - ramp(percentile(px.map { ($0.max() - $0.min()) / max($0.max(), 0.02) }, 95), 0.40, 0.70)
        } else {  // 8-bit 多半是普通视频,只碰明显偏青偏绿的
            wet = warmest < 0.72 && cool > 0.93 ? 1 : 0
        }
        guard max(wet, flat) > 0.15 else { return nil }

        // 去雾,再按细节多少分出主体和开阔水域
        var light = px.map(linear)
        veil = 0.6 * RGB(percentile(light.map(\.x), 1), percentile(light.map(\.y), 1), percentile(light.map(\.z), 1))
        light = light.map { simd_max($0 - veil, RGB()) }
        let Y = light.map(luma), average = mean(Y), e = 0.02 * average + 1e-4, bright = percentile(Y, 98)
        let r = light.map { Foundation.log(($0.x + e) / ($0.y + e)) }, b = light.map { Foundation.log(($0.z + e) / ($0.y + e)) }
        let subject = zip(Y, detail).map { min($0, bright) * (0.08 + $1) }
        let r0 = max(percentile(r, 65, subject), percentile(r, 95, subject) - 0.6)
        let b0 = percentile(b, 50, zip(r, subject).map { $1 * exp(-pow(($0 - r0) / 0.35, 2)) })

        // 白平衡:红色先加增益(封顶,免得放大噪点),不够的从绿里借
        red = exp(min(max(-r0, -0.15), 1.7) * (1 - 0.35 * night))
        borrow = min(max(1 - red * exp(r0), 0), interp(b0, [0, 0.7], [0.6, 0.12])) * (1 - 0.6 * night)
        blue = exp(interp(b0, [-2, -0.8, 0, 1.2], [0.95, 0.62, 0, -0.7]) * (1 - 0.8 * ramp(r0, -0.1, 0.5)) * (1 - 0.1 * night))
        // 阳光透下来的亮水面可以变白,不能变米色
        let glow = (0..<px.count).map { (1 - detail[$0]) * ramp(b[$0], -0.3, 0.05) * ramp(Y[$0], 0.1 * average, 0.5 * average) }
        let sky = ramp(mean(glow), 0.04, 0.18), rs = percentile(r, 97, zip(Y, glow).map { $0 * $1 + 1e-9 })
        let limit = pow(1 / max((red * exp(rs) + borrow) / 0.65, 1), ramp(-rs, 0.5, 1) * sky)
        red *= limit
        borrow *= limit
        if blue < 1 { blue = pow(blue, 1 - sky) }
        cast = ramp(red, 1, 2.5)
        dead = ramp(-r0, 2.4, 3.4)

        // 明暗:黑场、白场、中间调各有目标,反差有上限
        let lab = light.map { oklab(balance($0)) }, middle = percentile(lab.map(\.x), 50)
        let fine = frames.flatMap(\.fine).map { oklab(balance(simd_max(linear($0) - veil, RGB()))).x }
        low = percentile(fine, 0.5)
        let high = max(percentile(fine, 99.7), 0.62 - 0.17 * night)
        let floor = interp(y1, [0.02, 0.06, 0.12, 0.25, 0.45], [0.10, 0.14, 0.165, 0.19, 0.22]) * (1 - 0.4 * night)
        let top = interp(y50, [0.1, 0.3, 0.6], [0.82, 0.88, 0.91])
        let mid = night * interp(y50, [0.05, 0.12, 0.2, 0.3], [0.10, 0.18, 0.29, 0.42])
            + (1 - night) * interp(y50, [0.05, 0.12, 0.2, 0.26, 0.35, 0.5, 0.7], [0.20, 0.31, 0.40, 0.45, 0.515, 0.575, 0.64])
        black = floor
        for _ in 0..<4 {
            slope = min((top - black) / max(high - low, 0.05), 1.7)
            gamma = min(max(Foundation.log(mid) / Foundation.log(min(max((middle - low) * slope + black, 0.03), 0.97)), 0.72), 1.3 + 0.2 * night)
            black = pow(floor, 1 / max(gamma, 1))
        }

        // 这段视频自己的水是什么颜色
        let polar = lab.map(Polar.init)
        let sea = (0..<px.count).map { i -> Double in
            let p = polar[i]
            return ramp(p.h, 165, 195) * ramp(-p.h, -300, -275) * ramp(p.c, 0.012, 0.04) * ramp(p.l, 0.2, 0.4) * (1 - detail[i]) + 1e-9
        }
        water = Polar(zip(lab, sea).reduce(RGB()) { $0 + $1.0 * $1.1 }).h
        waterChroma = percentile(polar.map { $0.c * pow(curve($0.l) / max($0.l, 0.12), 0.8) }, 60, sea)
        let source = Polar(zip(px, sea).reduce(RGB()) { $0 + oklab(fromSRGB($1.0)) * $1.1 }).h
        guard log || source < 225 else { return nil }  // 8-bit 而且水已经是蓝的:多半是调好的成品,别动
        target = interp(source, [222, 255], [233, 250])
        deep = ramp(source, 228, 250)
        open = max(ramp(mean(sea), 0.02, 0.14), 0.6 * cast) * (1 - night)
    }

    func cube(_ n: Int) -> Data {
        var cube = [Float](repeating: 1, count: n * n * n * 4)
        for i in 0..<n * n * n {
            let source = RGB(Double(i % n), Double(i / n % n), Double(i / n / n)) / Double(n - 1), light = linear(source)
            var out = source + (display(light) - source) * flat
            if wet > 0 {
                var p = Polar(oklab(balance(simd_max(light - veil, RGB()))))
                let l = curve(p.l)
                p.c *= pow(l / max(p.l, 0.12), 0.8)
                p.l = l
                out += (shape(p).sRGB - out) * wet
            }
            for k in 0..<3 { cube[i * 4 + k] = Float(min(max(out[k], 0), 1)) }
        }
        return cube.withUnsafeBufferPointer { Data(buffer: $0) }
    }

    private func balance(_ c: RGB) -> RGB { RGB(c.x * red + borrow * c.y, c.y, c.z * blue) }

    private func curve(_ l: Double) -> Double {
        var v = (l - low) * slope + black
        v = pow(v < 0.08 ? 0.08 * exp(v / 0.08 - 1) : v, gamma)  // 暗部软着陆
        return v > 0.72 ? 0.72 + 0.24 * tanh((v - 0.72) / 0.24) : v  // 高光慢慢收
    }

    /// 按色相分别处理。色相角度:60 橙、90 黄、140 绿、195 青、235 蓝、300 紫、0 粉
    private func shape(_ p: Polar) -> Polar {
        let l = p.l
        var c = p.c, h = p.h
        // 夜潜:光柱要干净的蓝,被灯照到的动物和礁石要中性,不要青绿
        let ray = ramp(h, 192, 214) * (1 - ramp(c, 0.045, 0.085)), beam = night * ray * (1 - ramp(h, 255, 285))
        let teal = night * ramp(h, 115, 145) * (1 - ramp(h, 235, 265)) * (1 - ray)
        // 水:转到干净的蓝,太淡加浓,太艳收住;红色死透的画面里,沙子上残留的青色压掉
        let sea = ramp(h, 150, 185) * ramp(-h, -305, -280)
        let near = ramp(h, water - 60 + 25 * dead, water - 25 + 17 * dead) * (1 - ramp(h, water + 20, water + 55))
        c *= 1 - 0.6 * sea * (1 - ramp(h, water - 40, water - 12)) * dead
        c *= 1 - 0.55 * ramp(h, max(water + 25, 255), max(water + 60, 290)) * (1 - ramp(h, 330, 350)) * (1 - ramp(c, 0.05, 0.10)) * max(cast, night)
        h += sea * open * min(max(target - water, -25), 45) * 0.85 * (1 - ramp(h, water, water + 90))
        let goal = target + 7 * (1 - ramp(l, 0.25, 0.55))
        h += sea * (goal - h) * (h > goal ? 0.8 : 0.55 + 0.25 * beam)
        let own = max(waterChroma, 0.03), boost = 1 + open * (min(max((0.135 + 0.025 * deep) / own, 0.9), 2.2) - 1)
        c *= (1 + sea * near * ramp(c, max(0.4 * own, 0.018), max(0.9 * own, 0.045)) * (boost - 1)) * (1 + 0.35 * beam)
        let full = 0.118 + 0.03 * deep
        if c > full { c = c * (1 - sea) + sea * (full + (c - full) * 0.4) }
        // 校正带出来的假粉色转成沙色,真的粉红留着
        if h > 300 { h -= 360 }
        let weak = 1 - ramp(c, 0.07, 0.14), trust = 0.35 + 0.65 * cast
        let pink = ramp(h, -65, -35) * ramp(-h, -62, -40), mauve = 1 - 0.5 * ramp(h, -85, -55) * ramp(-h, -20, 30) * weak
        h += pink * (1 - ramp(c, 0.05 + 0.03 * trust, 0.10 + 0.07 * trust)) * (72 - h) * 0.92 * trust
        h += ramp(h, -20, 10) * (1 - ramp(h, 55, 76)) * (1 - ramp(c, 0.05 + 0.03 * cast, 0.09 + 0.04 * cast)) * (76 - h) * 0.75
        c *= (1 - 0.25 * pink * weak) * mauve
        // 发绿的珊瑚、海龟转向橄榄和金色
        let green = ramp(h, 82, 115) * ramp(-h, -178, -150)
        h += (interp(h, [-90, 82, 100, 125, 150, 165, 180, 360], [-90, 82, 90, 100, 114, 138, 180, 360]) - h) * max(0.6, cast, night)
        c *= (1 - 0.5 * cast * exp(-pow((h - 172) / 14, 2))) * (1 - (0.15 + 0.30 * night) * green) * (1 - 0.65 * teal)
        // 暖色:淡的提一点,浓的封顶;高光和暗部褪色,白就是白、黑就是黑
        let warm = 1 - sea, knee = 0.145 - 0.045 * trust
        c *= 1 + (0.65 - 0.35 * night) * warm * exp(-pow(c / 0.075, 2))
        if c > knee { c = c * (1 - warm) + warm * (knee + (c - knee) * 0.6) }
        c *= 1 - ramp(l, 0.68, 0.88) * (1 - sea * max(open, 0.7 * ramp(c, 0.05, 0.10))) * 0.75 * (1 - (1 - 0.5 * trust) * ramp(c, 0.05, 0.10))
        c *= 1 - (0.8 + 0.12 * warm) * (1 - ramp(l, 0.10, 0.32))
        return Polar(l: l, c: c, h: h)
    }
}

// MARK: - 颜色数学

/// OKLab 的极坐标:明度、浓度、色相(度)
private struct Polar {
    var l, c, h: Double
    init(l: Double, c: Double, h: Double) { (self.l, self.c, self.h) = (l, c, h) }
    init(_ lab: RGB) {
        let angle = atan2(lab.z, lab.y) * 180 / .pi
        self.init(l: lab.x, c: hypot(lab.y, lab.z), h: angle < 0 ? angle + 360 : angle)
    }

    /// 超出屏幕能显示的范围时只降浓度,不变色
    var sRGB: RGB {
        let a = h * .pi / 180
        func light(_ k: Double) -> RGB {
            let q = fromLab * RGB(l, c * k * cos(a), c * k * sin(a))
            return fromLMS * (q * q * q)
        }
        var fits = 0.0, over = 1.0, k = 1.0
        for _ in 0..<9 {
            let x = light(k)
            if x.min() >= -0.0005 && x.max() <= 1.0005 {
                fits = k
                if k == 1 { break }
            } else {
                over = k
            }
            k = (fits + over) / 2
        }
        let x = light(fits)
        return RGB(toSRGB(x.x), toSRGB(x.y), toSRGB(x.z))
    }
}

private func matrix(_ a: RGB, _ b: RGB, _ c: RGB) -> simd_double3x3 { simd_double3x3(rows: [a, b, c]) }
private let toLMS = matrix(RGB(0.4122214708, 0.5363325363, 0.0514459929), RGB(0.2119034982, 0.6806995451, 0.1073969566), RGB(0.0883024619, 0.2817188376, 0.6299787005))
private let toLab = matrix(RGB(0.2104542553, 0.7936177850, -0.0040720468), RGB(1.9779984951, -2.4285922050, 0.4505937099), RGB(0.0259040371, 0.7827717662, -0.8086757660))
private let fromLMS = toLMS.inverse, fromLab = toLab.inverse
private func oklab(_ c: RGB) -> RGB {
    let q = toLMS * simd_max(c, RGB())
    return toLab * RGB(cbrt(q.x), cbrt(q.y), cbrt(q.z))
}
private func luma(_ c: RGB) -> Double { simd_dot(c, RGB(0.2126, 0.7152, 0.0722)) }
private func toSRGB(_ x: Double) -> Double { x <= 0.0031308 ? max(x, 0) * 12.92 : 1.055 * pow(min(x, 1), 1 / 2.4) - 0.055 }
private func fromSRGB(_ c: RGB) -> RGB {
    func f(_ x: Double) -> Double { x <= 0.04045 ? x / 12.92 : pow((x + 0.055) / 1.055, 2.4) }
    return RGB(f(c.x), f(c.y), f(c.z))
}

// 大疆 D-Log M 的还原,照着官方 LUT 的效果拟合出来的:原始数值 → 线性光 → 屏幕
private let logCurve = Spline([0, 0.125, 0.25, 0.375, 0.5, 0.625, 0.75, 0.875, 1], [0, 0.0049, 0.0544, 0.1386, 0.2346, 0.3503, 0.5677, 0.8537, 1])
private let screenCurve = Spline([0, 0.036, 0.109, 0.208, 0.33, 0.471, 0.631, 0.808, 1, 1.6], [0, 0.104, 0.262, 0.442, 0.602, 0.716, 0.807, 0.892, 0.96, 1])
private let to709 = matrix(RGB(1.176, -0.116, -0.06), RGB(-0.041, 1.065, -0.024), RGB(-0.037, -0.071, 1.108))
private func linear(_ c: RGB) -> RGB { RGB(logCurve[c.x], logCurve[c.y], logCurve[c.z]) }
private func display(_ light: RGB) -> RGB {
    let c = to709 * light
    return RGB(screenCurve[c.x], screenCurve[c.y], screenCurve[c.z])
}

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
    subscript(_ v: Double) -> Double {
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
private func mean(_ v: [Double]) -> Double { v.reduce(0, +) / Double(v.count) }
private func percentile(_ v: [Double], _ q: Double) -> Double {
    let s = v.sorted(), at = q / 100 * Double(s.count - 1), i = min(Int(at), s.count - 2)
    return s.count < 2 ? s[0] : s[i] + (s[i + 1] - s[i]) * (at - Double(i))
}
private func percentile(_ v: [Double], _ q: Double, _ weight: [Double]) -> Double {
    let order = v.indices.sorted { v[$0] < v[$1] }, goal = q / 100 * weight.reduce(0, +)
    var sum = 0.0
    return v[order.first { sum += weight[$0]; return sum >= goal } ?? order[order.count - 1]]
}
