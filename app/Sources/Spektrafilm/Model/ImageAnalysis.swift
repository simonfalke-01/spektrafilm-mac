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

    static func sampleSize(width: Int, height: Int) -> (width: Int, height: Int) {
        let scale = min(1, 512 / Double(max(width, height)))
        return (max(1, Int(Double(width) * scale)), max(1, Int(Double(height) * scale)))
    }

    /// Analyses a downsampled copy of the image in Display P3 (no mask allocations).
    static func analyse(_ image: CGImage) -> Histogram? {
        let (width, height) = sampleSize(width: image.width, height: image.height)
        guard let space = CGColorSpace(name: CGColorSpace.displayP3),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                      space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        context.interpolationQuality = .low
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let data = context.data?.bindMemory(to: UInt8.self, capacity: width * height * 4) else { return nil }

        var r = [Double](repeating: 0, count: binCount), g = r, b = r, l = r
        var shadows = 0, highlights = 0
        for i in 0..<(width * height) {
            let o = i * 4
            let pr = Int(data[o]), pg = Int(data[o + 1]), pb = Int(data[o + 2])
            r[pr] += 1
            g[pg] += 1
            b[pb] += 1
            let luma = (pr * 2126 + pg * 7152 + pb * 722) / 10000
            l[min(luma, 255)] += 1
            if pr == 0 || pg == 0 || pb == 0 { shadows += 1 }
            if pr == 255 || pg == 255 || pb == 255 { highlights += 1 }
        }
        return normalized(r, g, b, l, shadows: shadows, highlights: highlights, count: width * height)
    }

    // The live Metal path and the settled Core Graphics path use the same
    // histogram scaling, luminance weights and clipping thresholds.
    static func normalized(_ r: [Double], _ g: [Double], _ b: [Double], _ l: [Double],
                           shadows: Int, highlights: Int, count: Int) -> Histogram {
        let interior = [r, g, b].flatMap { $0.dropFirst(2).dropLast(2) }.sorted(by: >)
        let tallest = interior.first ?? 1
        let reference = max(1, interior.isEmpty ? 1 : interior[min(interior.count - 1, interior.count / 100)], tallest / 9)
        func normalised(_ v: [Double]) -> [Double] { v.map { min(($0 / reference).squareRoot(), 1) } }
        let total = Double(count)
        let clipThreshold = Double(max(1, Int(total * 0.0002)))
        return Histogram(
            red: normalised(r), green: normalised(g), blue: normalised(b), luminance: normalised(l),
            shadowsClipped: Double(shadows) / total, highlightsClipped: Double(highlights) / total,
            shadowChannels: ClippedChannels(red: r[0] >= clipThreshold, green: g[0] >= clipThreshold, blue: b[0] >= clipThreshold),
            highlightChannels: ClippedChannels(red: r[255] >= clipThreshold, green: g[255] >= clipThreshold, blue: b[255] >= clipThreshold)
        )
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
