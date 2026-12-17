import CoreImage
import Foundation
import ImageIO

enum CatalogMetadata {
    /// Lightroom records where the image's original top edge lies after orientation.
    static func orientation(_ code: String) -> CGImagePropertyOrientation? {
        switch code {
        case "AB": .up
        case "BC": .right
        case "CD": .down
        case "DA": .left
        case "BA": .upMirrored
        case "CB": .rightMirrored
        case "DC": .downMirrored
        case "AD": .leftMirrored
        default: nil
        }
    }

    static func embedded(_ source: CGImageSource) -> CGImagePropertyOrientation {
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        return (properties?[kCGImagePropertyOrientation] as? UInt32)
            .flatMap(CGImagePropertyOrientation.init(rawValue:)) ?? .up
    }

    /// ImageIO and the editor already apply EXIF. Replace that transform only when Lightroom differs.
    static func oriented(_ image: CIImage, from embedded: CGImagePropertyOrientation,
                         to catalog: CGImagePropertyOrientation?) -> CIImage {
        guard let catalog, catalog != embedded else { return image }
        let inverse: CGImagePropertyOrientation = switch embedded {
        case .right: .left
        case .left: .right
        default: embedded
        }
        return image.oriented(inverse).oriented(catalog)
    }

    static func aspect(width: Int, height: Int, orientation: CGImagePropertyOrientation?) -> Double {
        guard width > 0, height > 0 else { return 1 }
        let aspect = Double(width) / Double(height)
        return (orientation?.rawValue ?? 1) >= 5 ? 1 / aspect : aspect
    }

    static func metadata(_ url: URL) -> (stamp: String, aspect: Double) {
        var properties = [CFString: Any]()
        if let src = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) {
            properties = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] ?? [:]
        }
        let orientation = (properties[kCGImagePropertyOrientation] as? UInt32).flatMap(CGImagePropertyOrientation.init(rawValue:))
        return (captureTime(url, properties), aspect(width: properties[kCGImagePropertyPixelWidth] as? Int ?? 0,
            height: properties[kCGImagePropertyPixelHeight] as? Int ?? 0, orientation: orientation))
    }

    /// Preserve the camera's local calendar day, including when the photographer travels.
    private static func captureTime(_ url: URL, _ props: [CFString: Any]) -> String {
        if let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any] {
            for key in [kCGImagePropertyExifDateTimeOriginal, kCGImagePropertyExifDateTimeDigitized] {
                if let stamp = exif[key] as? String, stamp.count >= 19, !stamp.hasPrefix("0000") {
                    return stamp.prefix(10).replacingOccurrences(of: ":", with: "-") + "T" + stamp.dropFirst(11)
                }
            }
        }
        guard let date = try? url.resourceValues(forKeys: [.creationDateKey]).creationDate else { return "" }
        return Date.ISO8601FormatStyle(timeZone: .current).format(date)
    }
}
