import CoreGraphics
import CoreImage
import Foundation
import ImageIO

let outDir = URL(fileURLWithPath: "build/test-output")
try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
var failures = 0
func check(_ ok: Bool, _ what: String) {
    print(ok ? "PASS" : "FAIL", what)
    if !ok { failures += 1 }
}

struct Pixels {
    var w: Int, h: Int, v: [UInt16]
    subscript(x: Int, y: Int) -> SIMD3<Int> {
        let i = (y * w + x) * 4
        return SIMD3(Int(v[i]), Int(v[i + 1]), Int(v[i + 2]))
    }
}

func makeCG(_ p: Pixels, _ space: CGColorSpace) -> CGImage {
    let data = p.v.withUnsafeBytes { Data($0) }
    return CGImage(width: p.w, height: p.h, bitsPerComponent: 16, bitsPerPixel: 64, bytesPerRow: p.w * 8,
                   space: space,
                   bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder16Little.rawValue),
                   provider: CGDataProvider(data: data as CFData)!, decode: nil, shouldInterpolate: false,
                   intent: .defaultIntent)!
}

func writeHLG(_ p: Pixels, _ name: String, space: CFString = CGColorSpace.itur_2100_HLG, orientation: Int = 1) throws -> URL {
    let cs = CGColorSpace(name: space)!
    let ci = CIImage(cgImage: makeCG(p, cs)).settingProperties([
        kCGImagePropertyOrientation: orientation,
        kCGImagePropertyExifDictionary: [kCGImagePropertyExifFNumber: 2.8]])
    let url = outDir.appendingPathComponent(name)
    let q = CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String)
    try CIContext(options: [.workingColorSpace: cs]).heif10Representation(of: ci, colorSpace: cs, options: [q: 1.0]).write(to: url)
    return url
}

func read16(_ image: CGImage) -> Pixels {
    var v = [UInt16](repeating: 0, count: image.width * image.height * 4)
    let ctx = CGContext(data: &v, width: image.width, height: image.height, bitsPerComponent: 16,
                        bytesPerRow: image.width * 8, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                        bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder16Little.rawValue)!
    ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    return Pixels(w: image.width, h: image.height, v: v)
}

func hlg(_ e: Double) -> Double {
    let a = 0.17883277, b = 1 - 4 * a, c = 0.5 - a * log(4 * a)
    return e <= 1 / 12 ? sqrt(3 * e) : a * log(12 * e - b) + c
}

func load(_ url: URL) -> (CGImage, [CFString: Any]) {
    let s = CGImageSourceCreateWithURL(url as CFURL, nil)!
    return (CGImageSourceCreateImageAtIndex(s, 0, nil)!, CGImageSourceCopyPropertiesAtIndex(s, 0, nil) as! [CFString: Any])
}

let hues: [SIMD3<Double>] = [[1, 0, 0], [0, 1, 0], [0, 0, 1], [0, 1, 1], [1, 0, 1], [1, 1, 0]]
var chart = Pixels(w: 2048, h: 768, v: [])
for y in 0..<chart.h { for x in 0..<chart.w {
    let t = Double(x) / Double(chart.w - 1)
    let c = y < 384 ? SIMD3(repeating: t) : hues[min((y - 384) / 64, 5)] * t
    for k in 0..<3 { chart.v.append(UInt16(c[k] * 65535)) }
    chart.v.append(65535)
} }
do {
    let url = try writeHLG(chart, "chart.hif")
    let (src, _) = load(url)
    check(src.bitsPerComponent >= 10 && CGColorSpaceIsHLGBased(src.colorSpace!), "test file really is 10-bit HLG")
    let out = try HLGConverter.convert(url)
    let p = read16(out.cgImage16()!)
    let ramp = (0..<p.w).map { p[$0, 100].y }
    let back = stride(from: 8, to: p.w - 8, by: 8).filter { ramp[$0] < ramp[$0 - 8] }
    check(back.isEmpty, "gray ramp never reverses \(back.prefix(5))")
    check(ramp[0] < 200, "black stays black (\(ramp[0]))")
    let flatTop = ramp.filter { $0 >= 65535 }.count
    check(flatTop < 24, "highlights do not clip (\(flatTop) of 2048 columns at maximum)")
    let white75 = Double(ramp[p.w * 3 / 4]) / 65535
    check(white75 > 0.8 && white75 < 0.95, "HLG reference white is bright, with headroom (\(white75))")
    check(ramp[p.w - 1] > 64000, "HLG peak reaches white (\(ramp[p.w - 1]))")
    let tint = (0..<p.w).map { let c = p[$0, 100]; return c.max() - c.min() }.max()!
    check(tint < 700, "grays stay neutral (max tint \(tint) / 65535)")
    for (i, name) in ["red", "green", "blue", "cyan", "magenta", "yellow"].enumerated() {
        let row = (0..<p.w).map { p[$0, 384 + i * 64 + 32].max() }
        let clipped = row.filter { $0 >= 65535 }.count
        check(clipped < 24, "saturated \(name) keeps gradation (\(clipped) columns at maximum)")
    }
    for f in OutputFormat.allCases {
        let u = outDir.appendingPathComponent("chart").appendingPathExtension(f.type.preferredFilenameExtension!)
        try out.write(to: u, format: f)
        let (img, props) = load(u)
        let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any]
        check(img.colorSpace?.name == CGColorSpace.sRGB && img.bitsPerComponent == (f == .jpeg ? 8 : 16)
              && img.width == 2048 && img.height == 768,
              "\(f.rawValue): sRGB profile, depth \(img.bitsPerComponent), full resolution")
        check((exif?[kCGImagePropertyExifFNumber] as? Double) == 2.8, "\(f.rawValue): camera metadata kept")
    }
}

do {
    var p = Pixels(w: 512, h: 256, v: [UInt16](repeating: 12000, count: 512 * 256 * 4))
    for y in 0..<64 { for x in 0..<64 { for k in 0..<3 { p.v[(y * 512 + x) * 4 + k] = 45000 } } }
    let out = try HLGConverter.convert(writeHLG(p, "rotated.hif", orientation: 6))
    let r = read16(out.cgImage16()!)
    check(r.w == 256 && r.h == 512 && r[240, 16].x > 30000 && r[16, 16].x < 20000, "rotation is applied")
}

do {
    let sdr = outDir.appendingPathComponent("sdr.heic")
    let gray = Pixels(w: 64, h: 64, v: [UInt16](repeating: 30000, count: 64 * 64 * 4))
    try CIContext().writeHEIFRepresentation(of: CIImage(cgImage: makeCG(gray, CGColorSpace(name: CGColorSpace.sRGB)!)),
                                            to: sdr, format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
    do { _ = try HLGConverter.convert(sdr); check(false, "non-HLG file is refused") }
    catch ConversionError.notHLG { check(true, "non-HLG file is refused") }
}

do {
    let linear = CGColorSpace(name: CGColorSpace.linearDisplayP3)!
    let c = CGColor(colorSpace: linear, components: [0.30, 0.16, 0.08, 1])!
    var got: [SIMD3<Int>] = []
    let to2020 = c.converted(to: CGColorSpace(name: CGColorSpace.extendedLinearITUR_2020)!, intent: .relativeColorimetric, options: nil)!
    for (space, comps) in [(CGColorSpace.displayP3_HLG, c.components!), (CGColorSpace.itur_2100_HLG, to2020.components!)] {
        let px = comps.prefix(3).map { UInt16(hlg(Double($0) * 0.4) * 65535) } + [65535]
        let p = Pixels(w: 128, h: 128, v: Array(repeating: px, count: 128 * 128).flatMap { $0 })
        got.append(read16(try HLGConverter.convert(writeHLG(p, "p3.hif", space: space)).cgImage16()!)[64, 64])
    }
    let d = (0..<3).map { abs(got[0][$0] - got[1][$0]) }.max()!
    check(d < 900, "P3 and BT.2020 primaries agree (max difference \(d) / 65535)")
}

do {
    let sky = SIMD3(0.9, 1.3, 2.0)
    let m = [[0.627404, 0.329283, 0.043313], [0.069097, 0.919540, 0.011362], [0.016391, 0.088013, 0.895595]]
    let r = m.map { ($0[0] * sky.x + $0[1] * sky.y + $0[2] * sky.z) * 0.203 }
    let y = 0.2627 * r[0] + 0.678 * r[1] + 0.0593 * r[2]
    let px = r.map { UInt16(hlg($0 * pow(y, -1 / 6.0)) * 65535) } + [65535]
    let p = Pixels(w: 128, h: 128, v: Array(repeating: px, count: 128 * 128).flatMap { $0 })
    let out = read16(try HLGConverter.convert(writeHLG(p, "sky.hif")).cgImage16()!)[64, 64]
    let ratio = pow((Double(out.x) / 65535 + 0.055) / 1.055, 2.4) / pow((Double(out.z) / 65535 + 0.055) / 1.055, 2.4)
    check(abs(ratio - 0.45) < 0.03, "bright colors keep their saturation (red/blue \(ratio), expected 0.45)")
}

for (n, path) in CommandLine.arguments.dropFirst().enumerated() {
    for boost in [1.0, 4.0] {
        let (img, _) = load(URL(fileURLWithPath: path))
        let s = read16(img)
        var p = Pixels(w: s.w, h: s.h, v: s.v)
        let m: [[Double]] = [[0.627404, 0.329283, 0.043313], [0.069097, 0.919540, 0.011362], [0.016391, 0.088013, 0.895595]]
        DispatchQueue.concurrentPerform(iterations: 1) { _ in
            for i in 0..<(s.w * s.h) {
                var c = SIMD3<Double>.zero
                for k in 0..<3 {
                    let e = Double(s.v[i * 4 + k]) / 65535
                    c[k] = e <= 0.04045 ? e / 12.92 : pow((e + 0.055) / 1.055, 2.4)
                }
                let top = c.max()
                c *= 1 + (boost - 1) * top * top * top
                let r = m.map { ($0[0] * c.x + $0[1] * c.y + $0[2] * c.z) * 203 / 1000 }
                let y = 0.2627 * r[0] + 0.678 * r[1] + 0.0593 * r[2]
                let inv = y > 0 ? pow(y, -1 / 6.0) : 0
                for k in 0..<3 { p.v[i * 4 + k] = UInt16(min(max(hlg(max(r[k] * inv, 0)), 0), 1) * 65535) }
            }
        }
        let url = try writeHLG(p, "photo\(n)-boost\(Int(boost)).hif")
        let t = Date()
        let out = try HLGConverter.convert(url)
        let secs = Date().timeIntervalSince(t)
        try out.write(to: url.deletingPathExtension().appendingPathExtension("jpg"), format: .jpeg)
        let r = read16(out.cgImage16()!)
        var clip = 0, err = 0.0
        for i in 0..<(r.w * r.h) {
            if max(r.v[i * 4], r.v[i * 4 + 1], r.v[i * 4 + 2]) >= 65535 { clip += 1 }
            err += abs(Double(r.v[i * 4 + 1]) - Double(s.v[i * 4 + 1])) / 65535
        }
        let mean = err / Double(r.w * r.h)
        print(String(format: "%dx%d boost %.0f: %.2fs, clipped %.4f%%, mean change vs SDR original %.4f",
                     r.w, r.h, boost, secs, 100 * Double(clip) / Double(r.w * r.h), mean))
        check(Double(clip) < 0.001 * Double(r.w * r.h), "photo highlights do not clip")
    }
}
print(failures == 0 ? "ALL PASSED" : "\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
