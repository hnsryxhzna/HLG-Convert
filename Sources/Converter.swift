import CoreGraphics
import CoreImage
import Foundation
import ImageIO
import UniformTypeIdentifiers
import simd

enum ConversionError: LocalizedError {
    case unreadable
    case notHLG(String)
    case renderFailed
    case writeFailed

    var errorDescription: String? {
        switch self {
        case .unreadable:
            return "This file could not be decoded as an image."
        case .notHLG(let found):
            return "This image does not use an HLG color profile (found: \(found)). Only Rec. ITU-R BT.2100 HLG images can be converted."
        case .renderFailed:
            return "The image could not be processed."
        case .writeFailed:
            return "The converted image could not be saved."
        }
    }
}

enum OutputFormat: String, CaseIterable, Identifiable {
    case png = "PNG (16-bit, lossless)"
    case tiff = "TIFF (16-bit, lossless)"
    case jpeg = "JPEG (8-bit, best quality)"

    var id: String { rawValue }
    var type: UTType {
        switch self {
        case .png: return .png
        case .tiff: return .tiff
        case .jpeg: return .jpeg
        }
    }
}

final class ConvertedImage: @unchecked Sendable {
    let width: Int
    let height: Int
    fileprivate let pixels: Data
    fileprivate let metadata: [CFString: Any]

    fileprivate init(width: Int, height: Int, pixels: Data, metadata: [CFString: Any]) {
        self.width = width
        self.height = height
        self.pixels = pixels
        self.metadata = metadata
    }

    private static let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!

    func cgImage16() -> CGImage? {
        let info = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue
                                | CGBitmapInfo.byteOrder16Little.rawValue)
        guard let provider = CGDataProvider(data: pixels as CFData) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 16, bitsPerPixel: 64,
                       bytesPerRow: width * 8, space: Self.sRGB, bitmapInfo: info,
                       provider: provider, decode: nil, shouldInterpolate: true,
                       intent: .relativeColorimetric)
    }

    private func cgImage8() -> CGImage? {
        var out = Data(count: width * height * 4)
        let w = width
        pixels.withUnsafeBytes { (src: UnsafeRawBufferPointer) in
            out.withUnsafeMutableBytes { (dst: UnsafeMutableRawBufferPointer) in
                let s = src.bindMemory(to: UInt16.self).baseAddress!
                let d = dst.bindMemory(to: UInt8.self).baseAddress!
                parallelRows(height) { rows in
                    for y in rows {
                        var rng = UInt32(truncatingIfNeeded: y &* 747_796_405 &+ 2_891_336_453) | 1
                        for i in (y * w)..<((y + 1) * w) {
                            for c in 0..<3 {
                                rng ^= rng << 13; rng ^= rng >> 17; rng ^= rng << 5
                                let v = (Int(s[i * 4 + c]) + Int(rng >> 24)) / 257
                                d[i * 4 + c] = UInt8(min(v, 255))
                            }
                            d[i * 4 + 3] = 255
                        }
                    }
                }
            }
        }
        guard let provider = CGDataProvider(data: out as CFData) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                       bytesPerRow: width * 4, space: Self.sRGB,
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true,
                       intent: .relativeColorimetric)
    }

    func preview(maxDimension: Int) -> CGImage? {
        guard let full = cgImage16() else { return nil }
        let scale = min(1, Double(maxDimension) / Double(max(width, height)))
        let w = max(1, Int(Double(width) * scale)), h = max(1, Int(Double(height) * scale))
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: Self.sRGB,
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(full, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage()
    }

    func write(to url: URL, format: OutputFormat) throws {
        guard let image = format == .jpeg ? cgImage8() : cgImage16() else { throw ConversionError.writeFailed }
        let encoded = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(encoded, format.type.identifier as CFString, 1, nil)
        else { throw ConversionError.writeFailed }
        var props = metadata
        if format == .jpeg { props[kCGImageDestinationLossyCompressionQuality] = 1.0 }
        CGImageDestinationAddImage(dest, image, props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { throw ConversionError.writeFailed }
        try (encoded as Data).write(to: url, options: .atomic)
    }
}

@discardableResult
private func parallelRows<T>(_ count: Int, _ body: (Range<Int>) -> T) -> [T] {
    let bands = min(count, ProcessInfo.processInfo.activeProcessorCount * 4)
    var results = [T?](repeating: nil, count: bands)
    results.withUnsafeMutableBufferPointer { buffer in
        nonisolated(unsafe) let slots = buffer.baseAddress!
        DispatchQueue.concurrentPerform(iterations: bands) { i in
            slots[i] = body((count * i / bands)..<(count * (i + 1) / bands))
        }
    }
    return results.map { $0! }
}

private struct Shoulder {
    let knee: Float
    private let a: Float, b: Float, scale: Float
    private let active: Bool

    init(knee k: Float, peak p: Float) {
        knee = k
        active = p > 1.001
        guard active else { a = 0; b = 0; scale = 1; return }
        a = -k * k * (p - 1) / (k * k - 2 * k + p)
        b = (k * k - 2 * k * p + p) / (p - 1)
        scale = (b + k) * (b + k) / (b - a)
    }

    @inline(__always) func callAsFunction(_ x: Float) -> Float {
        (!active || x <= knee) ? x : scale * (x + a) / (x + b)
    }
}

enum HLGConverter {
    private static let displayScale: Float = 1000 / 203
    private static let knee: Float = 0.25
    private static let localLimit: Float = 1.5
    private static let gamutThreshold: Float = 0.8

    static func convert(_ url: URL) throws -> ConvertedImage {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil), CGImageSourceGetCount(source) > 0
        else { throw ConversionError.unreadable }
        let index = CGImageSourceGetPrimaryImageIndex(source)
        guard let image = CGImageSourceCreateImageAtIndex(source, index, nil)
        else { throw ConversionError.unreadable }
        let space = image.colorSpace
        let name = (space?.name as String?) ?? "unnamed profile"
        guard let space, CGColorSpaceIsHLGBased(space) else {
            throw ConversionError.notHLG(name.replacingOccurrences(of: "kCGColorSpace", with: ""))
        }

        let props = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any] ?? [:]
        let orientation = (props[kCGImagePropertyOrientation] as? NSNumber)?.int32Value ?? 1

        let ci = CIImage(cgImage: image, options: [.colorSpace: NSNull()]).oriented(forExifOrientation: orientation)
        let extent = ci.extent.integral
        let width = Int(extent.width), height = Int(extent.height)
        let context = CIContext(options: [.workingColorSpace: NSNull(), .outputColorSpace: NSNull(),
                                          .workingFormat: CIFormat.RGBAf, .cacheIntermediates: false])
        var pixels = Data(count: width * height * 8)
        pixels.withUnsafeMutableBytes {
            context.render(ci, toBitmap: $0.baseAddress!, rowBytes: width * 8,
                           bounds: extent, format: .RGBA16, colorSpace: nil)
        }
        pixels.withUnsafeMutableBytes {
            toneMap($0.bindMemory(to: UInt16.self).baseAddress!, width: width, height: height,
                    p3: usesP3Primaries(space))
        }
        return ConvertedImage(width: width, height: height, pixels: pixels, metadata: outputMetadata(props))
    }

    private static func outputMetadata(_ props: [CFString: Any]) -> [CFString: Any] {
        var out: [CFString: Any] = [kCGImagePropertyOrientation: 1]
        for key in [kCGImagePropertyExifDictionary, kCGImagePropertyExifAuxDictionary,
                    kCGImagePropertyTIFFDictionary, kCGImagePropertyGPSDictionary,
                    kCGImagePropertyIPTCDictionary, kCGImagePropertyDPIWidth, kCGImagePropertyDPIHeight] {
            out[key] = props[key]
        }
        if var exif = out[kCGImagePropertyExifDictionary] as? [CFString: Any] {
            exif[kCGImagePropertyExifColorSpace] = 1
            exif[kCGImagePropertyExifPixelXDimension] = nil
            exif[kCGImagePropertyExifPixelYDimension] = nil
            exif[kCGImagePropertyExifGamma] = nil
            out[kCGImagePropertyExifDictionary] = exif
        }
        if var tiff = out[kCGImagePropertyTIFFDictionary] as? [CFString: Any] {
            tiff[kCGImagePropertyTIFFOrientation] = 1
            out[kCGImagePropertyTIFFDictionary] = tiff
        }
        return out
    }


    private static let inverseOETF: [Float] = (0...65535).map { code in
        let e = Double(code) / 65535
        let a = 0.17883277, b = 1 - 4 * a, c = 0.5 - a * log(4 * a)
        return Float(e <= 0.5 ? e * e / 3 : (exp((e - c) / a) + b) / 12)
    }

    private static func usesP3Primaries(_ space: CGColorSpace) -> Bool {
        if let name = space.name as String? { return name.contains("P3") }
        guard let icc = space.copyICCData() as Data?, icc.count > 132 else { return false }
        let bytes = [UInt8](icc)
        func u32(_ o: Int) -> Int {
            o + 4 <= bytes.count ? bytes[o..<(o + 4)].reduce(0) { $0 << 8 | Int($1) } : 0
        }
        for i in 0..<min(u32(128), 100) {
            let entry = 132 + i * 12
            guard u32(entry) == 0x63696370 else { continue }
            let primaries = u32(entry + 4) + 8
            return primaries < bytes.count && bytes[primaries] == 12
        }
        return false
    }

    private static func toneMap(_ px: UnsafeMutablePointer<UInt16>, width: Int, height: Int, p3: Bool) {
        let toSRGB = p3
            ? simd_float3x3(SIMD3(1.224940, -0.042057, -0.019638),
                            SIMD3(-0.224940, 1.042057, -0.078636),
                            SIMD3(0, 0, 1.098274))
            : simd_float3x3(SIMD3(1.660491, -0.124550, -0.018151),
                            SIMD3(-0.587641, 1.132900, -0.100579),
                            SIMD3(-0.072850, -0.008349, 1.118730))
        let luma: SIMD3<Float> = p3 ? SIMD3(0.228975, 0.691739, 0.079287) : SIMD3(0.2627, 0.6780, 0.0593)

        inverseOETF.withUnsafeBufferPointer { table in
            let lut = table.baseAddress!

            @inline(__always) func linear(_ i: Int) -> SIMD3<Float> {
                let e = SIMD3(lut[Int(px[i * 4])], lut[Int(px[i * 4 + 1])], lut[Int(px[i * 4 + 2])])
                let y = simd_dot(e, luma)
                guard y > 0 else { return .zero }
                return toSRGB * (e * (powf(y, 0.2) * displayScale))
            }

            let reach = parallelRows(height) { rows -> SIMD3<Float> in
                var r = SIMD3<Float>(repeating: 1)
                for i in (rows.lowerBound * width)..<(rows.upperBound * width) {
                    let c = linear(i), m = c.max()
                    if m > 0.005 { r = simd_max(r, (m - c) / m) }
                }
                return r
            }.reduce(SIMD3<Float>(repeating: 1)) { simd_max($0, $1) }
            let g = (0..<3).map { reach[$0] > 1.001 ? (reach[$0] - gamutThreshold) : 0 }
            let room = 1 - gamutThreshold

            @inline(__always) func squeeze(_ d: Float, _ span: Float) -> Float {
                guard span > 0, d > gamutThreshold else { return min(d, 1) }
                let x = min(d - gamutThreshold, span)
                let s = span * room / (span - room)
                return gamutThreshold + x / (1 + x / s)
            }
            let g0 = g[0], g1 = g[1], g2 = g[2]
            @inline(__always) func inGamut(_ i: Int) -> (rgb: SIMD3<Float>, peak: Float) {
                let c = linear(i), m = c.max()
                guard m > 0 else { return (.zero, 0) }
                let d = (m - c) / m
                return (m * (1 - SIMD3(squeeze(d.x, g0), squeeze(d.y, g1), squeeze(d.z, g2))), m)
            }

            let step = max(1, (max(width, height) + 1499) / 1500)
            let sw = (width + step - 1) / step, sh = (height + step - 1) / step
            var small = [Float](repeating: 0, count: sw * sh)
            let stats = small.withUnsafeMutableBufferPointer { buffer in
                nonisolated(unsafe) let map = buffer.baseAddress!
                return parallelRows(sh) { rows -> (peak: Float, logSum: Double) in
                    var peak: Float = 0, sum = 0.0
                    for sy in rows {
                        let ys = (sy * step)..<min((sy + 1) * step, height)
                        for sx in 0..<sw {
                            let xs = (sx * step)..<min((sx + 1) * step, width)
                            var acc: Float = 0
                            for y in ys { for x in xs {
                                let m = linear(y * width + x).max()
                                peak = max(peak, m)
                                acc += log2f(max(m, 1e-4))
                            } }
                            let mean = acc / Float(ys.count * xs.count)
                            map[sy * sw + sx] = mean
                            sum += Double(mean)
                        }
                    }
                    return (peak, sum)
                }
            }
            let average = Float(stats.reduce(0) { $0 + $1.logSum } / Double(sw * sh))
            let lift = min(max((log2f(0.16) - average) * 0.5, 0), 0.3)
            let exposure = exp2f(lift)
            let peak = max(1, stats.map(\.peak).max()! * exposure)
            let ranked = stride(from: 0, to: small.count, by: 5).map { small[$0] }.sorted()
            let typicalPeak = min(peak, max(1, exp2f(ranked[(ranked.count - 1) * 995 / 1000] + lift)))
            let shoulder = Shoulder(knee: knee, peak: typicalPeak)

            for i in small.indices { small[i] += lift }
            let (ca, cb) = guidedCoefficients(small, sw, sh, radius: 40, epsilon: 0.4)

            @inline(__always) func mapped(_ x: Int, _ y: Int) -> (rgb: SIMD3<Float>, peak: Float) {
                var (c, m) = inGamut(y * width + x)
                guard m > 0 else { return (.zero, 0) }
                c *= exposure; m *= exposure
                let global = shoulder(m)

                let fx = min(max((Float(x) + 0.5) / Float(step) - 0.5, 0), Float(sw - 1))
                let fy = min(max((Float(y) + 0.5) / Float(step) - 0.5, 0), Float(sh - 1))
                let x0 = Int(fx), y0 = Int(fy), x1 = min(x0 + 1, sw - 1), y1 = min(y0 + 1, sh - 1)
                let tx = fx - Float(x0), ty = fy - Float(y0)
                @inline(__always) func sample(_ p: UnsafePointer<Float>) -> Float {
                    let top = p[y0 * sw + x0] * (1 - tx) + p[y0 * sw + x1] * tx
                    let bottom = p[y1 * sw + x0] * (1 - tx) + p[y1 * sw + x1] * tx
                    return top * (1 - ty) + bottom * ty
                }
                let logM = log2f(max(m, 1e-4))
                let base = min(exp2f(sample(ca) * logM + sample(cb)), peak)
                let local = m * shoulder(base) / base
                let ratio = log2f(local / global)
                let out = global * exp2f(localLimit * tanhf(ratio / localLimit))

                let gain = out / m
                let fade = 0.3 * max(0, 0.4 - global / m)
                c *= gain
                return (c + (out - c) * fade, out)
            }

            let top = parallelRows(height) { rows -> Float in
                var t: Float = 0
                for y in rows { for x in 0..<width { t = max(t, mapped(x, y).peak) } }
                return t
            }.max()!
            let limiter = Shoulder(knee: 0.8, peak: top)

            parallelRows(height) { rows in
                for y in rows { for x in 0..<width {
                    var (c, m) = mapped(x, y)
                    if m > 0 { c *= limiter(m) / m }
                    let i = (y * width + x) * 4
                    for k in 0..<3 {
                        let v = min(max(c[k], 0), 1)
                        let e = v <= 0.0031308 ? v * 12.92 : 1.055 * powf(v, 1 / 2.4) - 0.055
                        px[i + k] = UInt16(min(e, 1) * 65535 + 0.5)
                    }
                    px[i + 3] = 65535
                } }
            }
            ca.deallocate(); cb.deallocate()
        }
    }

    private static func guidedCoefficients(_ v: [Float], _ w: Int, _ h: Int, radius: Int, epsilon: Float)
        -> (UnsafePointer<Float>, UnsafePointer<Float>) {
        let mean = boxBlur(v, w, h, radius)
        let meanSq = boxBlur(v.map { $0 * $0 }, w, h, radius)
        var a = v, b = v
        for i in v.indices {
            let variance = max(meanSq[i] - mean[i] * mean[i], 0)
            a[i] = variance / (variance + epsilon)
            b[i] = mean[i] * (1 - a[i])
        }
        func copy(_ x: [Float]) -> UnsafePointer<Float> {
            let p = UnsafeMutablePointer<Float>.allocate(capacity: x.count)
            p.initialize(from: x, count: x.count)
            return UnsafePointer(p)
        }
        return (copy(boxBlur(a, w, h, radius)), copy(boxBlur(b, w, h, radius)))
    }

    private static func boxBlur(_ v: [Float], _ w: Int, _ h: Int, _ r: Int) -> [Float] {
        func pass(_ src: [Float], _ dst: inout [Float], lines: Int, length: Int, line: Int, next: Int) {
            for l in 0..<lines {
                let o = l * line
                var sum = 0.0, n = 0
                for i in 0..<min(r, length) { sum += Double(src[o + i * next]); n += 1 }
                for i in 0..<length {
                    if i + r < length { sum += Double(src[o + (i + r) * next]); n += 1 }
                    if i - r - 1 >= 0 { sum -= Double(src[o + (i - r - 1) * next]); n -= 1 }
                    dst[o + i * next] = Float(sum / Double(n))
                }
            }
        }
        var tmp = v, out = v
        pass(v, &tmp, lines: h, length: w, line: w, next: 1)
        pass(tmp, &out, lines: w, length: h, line: 1, next: w)
        return out
    }
}
