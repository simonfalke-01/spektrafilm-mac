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

    /// Preserve the camera's local calendar day, including when the photographer travels.
    static func captureTime(_ url: URL) -> String {
        if let src = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
           let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
           let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any] {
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
