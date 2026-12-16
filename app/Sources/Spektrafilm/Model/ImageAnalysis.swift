import AppKit
import CoreGraphics
import ImageIO

/// Per-channel distribution of the rendered photo plus clipping masks.
struct Histogram: Sendable, Equatable {
    static let binCount = 256

    struct ClippedChannels: Sendable, Equatable {
        let red: Bool
        let green: Bool
        let blue: Bool
        var any: Bool { red || green || blue }
    }

    let red: [Double]
    let green: [Double]
    let blue: [Double]
    let luminance: [Double]
    /// Fraction of pixels with any channel at black or at white.
    let shadowsClipped: Double
    let highlightsClipped: Double
    let shadowChannels: ClippedChannels
    let highlightChannels: ClippedChannels
    let shadowMask: CGImage?
    let highlightMask: CGImage?

    static func == (lhs: Histogram, rhs: Histogram) -> Bool {
        lhs.red == rhs.red && lhs.green == rhs.green && lhs.blue == rhs.blue
    }

    /// Analyses a downsampled copy of the image in Display P3.
    static func analyse(_ image: CGImage) -> Histogram? {
        let scale = min(1, 640 / Double(max(image.width, image.height)))
        let width = max(1, Int(Double(image.width) * scale))
        let height = max(1, Int(Double(image.height) * scale))
        guard let space = CGColorSpace(name: CGColorSpace.displayP3),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                      space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        context.interpolationQuality = .medium
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let data = context.data?.bindMemory(to: UInt8.self, capacity: width * height * 4) else { return nil }

        var r = [Double](repeating: 0, count: binCount), g = r, b = r, l = r
        var shadowPixels = [UInt8](repeating: 0, count: width * height * 4)
        var highlightPixels = shadowPixels
        var shadows = 0, highlights = 0
        var sr = 0, sg = 0, sb = 0
        var hr = 0, hg = 0, hb = 0
        let divisor = 256 / binCount
        for i in 0..<(width * height) {
            let o = i * 4
            let pr = Int(data[o]), pg = Int(data[o + 1]), pb = Int(data[o + 2])
            r[pr / divisor] += 1
            g[pg / divisor] += 1
            b[pb / divisor] += 1
            let luma = (pr * 2126 + pg * 7152 + pb * 722) / 10000
            l[min(luma, 255) / divisor] += 1
            if pr == 0 || pg == 0 || pb == 0 {
                shadows += 1
                if pr == 0 { sr += 1 }
                if pg == 0 { sg += 1 }
                if pb == 0 { sb += 1 }
                shadowPixels[o + 2] = 255; shadowPixels[o + 3] = 255  // blue
            }
            if pr == 255 || pg == 255 || pb == 255 {
                highlights += 1
                if pr == 255 { hr += 1 }
                if pg == 255 { hg += 1 }
                if pb == 255 { hb += 1 }
                highlightPixels[o] = 255; highlightPixels[o + 3] = 255  // red
            }
        }
        // Raw, unsmoothed bins. A photo often piles a large share of its pixels into a few bins
        // (deep shadows at the paper's maximum density, a white sky); scaled linearly to that
        // spike, everything else would flatten into a line. So, as in photo editors' histograms:
        // heights follow the square root of the count, and the scale is set by the tallest
        // bins of the body of the distribution, letting the few taller spikes run off the top.
        let interior = [r, g, b].flatMap { $0.dropFirst(2).dropLast(2) }.sorted(by: >)
        let tallest = interior.first ?? 1
        let reference = max(1, interior.isEmpty ? 1 : interior[min(interior.count - 1, interior.count / 100)], tallest / 9)
        func normalised(_ v: [Double]) -> [Double] { v.map { min(($0 / reference).squareRoot(), 1) } }
        let total = Double(width * height)
        let clipThreshold = max(1, Int(total * 0.0002))
        return Histogram(
            red: normalised(r), green: normalised(g), blue: normalised(b), luminance: normalised(l),
            shadowsClipped: Double(shadows) / total, highlightsClipped: Double(highlights) / total,
            shadowChannels: ClippedChannels(red: sr >= clipThreshold, green: sg >= clipThreshold, blue: sb >= clipThreshold),
            highlightChannels: ClippedChannels(red: hr >= clipThreshold, green: hg >= clipThreshold, blue: hb >= clipThreshold),
            shadowMask: mask(from: shadowPixels, width: width, height: height),
            highlightMask: mask(from: highlightPixels, width: width, height: height)
        )
    }

    private static func mask(from pixels: [UInt8], width: Int, height: Int) -> CGImage? {
        guard let provider = CGDataProvider(data: Data(pixels) as CFData),
              let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                       space: space, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }
}

/// Capture details read from the file's EXIF.
struct ImageInfo: Sendable, Equatable {
    var camera: String?
    var lens: String?
    var iso: Int?
    var exposureTime: Double?
    var aperture: Double?
    var focalLength: Double?
    var pixelWidth: Int?
    var pixelHeight: Int?
    var colorProfile: String?

    static func read(from url: URL) -> ImageInfo {
        var info = ImageInfo()
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        else { return info }
        let exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:]
        let tiff = properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any] ?? [:]
        info.camera = (tiff[kCGImagePropertyTIFFModel] as? String)?.trimmingCharacters(in: .whitespaces)
        info.lens = exif[kCGImagePropertyExifLensModel] as? String
        info.iso = (exif[kCGImagePropertyExifISOSpeedRatings] as? [Int])?.first
        info.exposureTime = exif[kCGImagePropertyExifExposureTime] as? Double
        info.aperture = exif[kCGImagePropertyExifFNumber] as? Double
        info.focalLength = exif[kCGImagePropertyExifFocalLength] as? Double
        info.pixelWidth = properties[kCGImagePropertyPixelWidth] as? Int
        info.pixelHeight = properties[kCGImagePropertyPixelHeight] as? Int
        info.colorProfile = properties[kCGImagePropertyProfileName] as? String
        return info
    }

    var exposureSummary: [String] {
        var parts: [String] = []
        if let iso { parts.append("ISO \(iso)") }
        if let exposureTime {
            parts.append(exposureTime >= 1 ? "\(exposureTime.formatted(.number.precision(.fractionLength(0...1)))) s"
                                            : "1/\(Int((1 / exposureTime).rounded())) s")
        }
        if let aperture { parts.append("f/\(aperture.formatted(.number.precision(.fractionLength(0...1))))") }
        if let focalLength { parts.append("\(Int(focalLength.rounded())) mm") }
        return parts
    }

    var dimensions: String? {
        guard let pixelWidth, let pixelHeight else { return nil }
        let megapixels = Double(pixelWidth * pixelHeight) / 1_000_000
        return "\(pixelWidth) × \(pixelHeight)  \(megapixels.formatted(.number.precision(.fractionLength(1)))) MP"
    }
}
