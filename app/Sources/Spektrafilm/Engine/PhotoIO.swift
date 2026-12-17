import AppKit
import CoreImage
import SpektraEngine
import UniformTypeIdentifiers

extension ColorSpaceOption {
    var space: CGColorSpace {
        let name: CFString
        switch self {
        case .sRGB: name = CGColorSpace.sRGB
        case .displayP3: name = CGColorSpace.displayP3
        case .dciP3: name = CGColorSpace.dcip3
        case .adobeRGB: name = CGColorSpace.adobeRGB1998
        case .proPhoto: name = CGColorSpace.rommrgb
        case .rec2020: name = CGColorSpace.itur_2020
        case .aces:
            // ACES2065-1 uses AP0 primaries and the D60 white point.
            return CGColorSpace(calibratedRGBWhitePoint: [0.952646,1,1.008825], blackPoint: nil, gamma: [1,1,1],
                matrix: [0.9525524,0.34396645,0, 0,0.7281661,0, 0.00009368,-0.07213255,1.008825])!
        case .davinci, .vGamut:
            // Log-encoded for grading: tagged with the gamut's primaries, the values passed through as written.
            let space = try! Tables.load().colourSpaces[rawValue]!
            let m = space.rgbToXYZ, white = space.whitepoint
            return CGColorSpace(calibratedRGBWhitePoint: [CGFloat(white.x / white.y), 1, CGFloat((1 - white.x - white.y) / white.y)],
                                blackPoint: nil, gamma: [1, 1, 1],
                                matrix: (0..<3).flatMap { column in (0..<3).map { CGFloat(m[$0][column]) } })!
        }
        return CGColorSpace(name: name)!
    }
}

extension SourceSettings {
    /// The photo as the engine takes it: a RAW developed linearly, with no tone curve. With
    /// `forDisplay`, a RAW is developed as the system shows it instead (its standard contrast and
    /// exposure), for the original the canvas compares against; white balance and lens correction
    /// are the same either way, so the two line up.
    func decode(_ url: URL, lens info: LensInfo?, gpu: GPU, forDisplay: Bool = false, previewEdge: Float? = nil) throws -> CIImage {
        if url.isRawImage {
            guard let raw = CIRAWFilter(imageURL: url) else { throw PipelineError.invalid("Unsupported RAW image") }
            if let previewEdge {
                raw.isDraftModeEnabled = true
                raw.scaleFactor = min(1, previewEdge / Float(max(raw.nativeSize.width, raw.nativeSize.height)))
            }
            if !forDisplay {
                raw.boostAmount = 0
                raw.shadowBias = 0
                raw.baselineExposure = 0
                raw.isGamutMappingEnabled = false
                if raw.isLocalToneMapSupported { raw.localToneMapAmount = 0 }
            }
            if raw.isLensCorrectionSupported { raw.isLensCorrectionEnabled = false }
            switch whiteBalance {
            case .asShot: break
            case .daylight: raw.neutralTemperature = 5500; raw.neutralTint = 0
            case .tungsten: raw.neutralTemperature = 3200; raw.neutralTint = 0
            case .custom: raw.neutralTemperature = Float(temperature); raw.neutralTint = Float((tint-1)*100)
            }
            guard let image = raw.outputImage, !image.extent.isEmpty else { throw PipelineError.invalid("RAW decode failed") }
            if lens.enabled, let info { return try NativeLens.correct(image, info: info, settings: lens, gpu: gpu) }
            return image
        }
        guard inputColorSpace != nil || inputIsLinear != nil else { return try RGBImage.decode(contentsOf: url) }
        guard let src = CGImageSourceCreateWithURL(url as CFURL,nil), let cg = CGImageSourceCreateImageAtIndex(src,0,nil) else {
            throw PipelineError.invalid("Cannot decode image")
        }
        let embedded = cg.colorSpace ?? ColorSpaceOption.sRGB.space
        let profile = inputColorSpace?.space ?? embedded
        let linear = inputIsLinear ?? cg.bitmapInfo.contains(.floatComponents)
        let space = linear ? CGColorSpaceCreateLinearized(profile) ?? profile : profile
        guard let image = CIImage(contentsOf: url, options: [.applyOrientationProperty:true, .colorSpace:space]) else {
            throw PipelineError.invalid("Cannot apply input profile")
        }
        return image
    }
}

extension RGBImage {
    func writePhoto(_ url: URL, format: ExportFormat, compression: TIFFCompression = .current,
                    space: ColorSpaceOption, linear: Bool,
                    metadata: URL?, pipeline: FilmPipeline) throws {
        let temporary = url.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).\(format.fileExtension)")
        let fm = FileManager.default
        defer { try? fm.removeItem(at: temporary) }
        let color = linear ? CGColorSpaceCreateLinearized(space.space) ?? space.space : space.space
        if format == .exr {
            let context = CIContext(options: [.workingColorSpace:NSNull(), .outputColorSpace:NSNull()])
            try context.writeOpenEXRRepresentation(of: ciImage, to: temporary, options: [:])
        } else {
            let type: UTType = format == .jpeg ? .jpeg : (format == .png ? .png : .tiff)
            let image = try pipeline.picture(self, bits: format == .tiff16 ? 16 : 8, space: color)
            guard let dest = CGImageDestinationCreateWithURL(temporary as CFURL, type.identifier as CFString,1,nil)
            else { throw PipelineError.invalid("Cannot create export") }
            var properties: [CFString:Any] = [:]
            if let metadata, let src = CGImageSourceCreateWithURL(metadata as CFURL,nil),
               let tags = CGImageSourceCopyPropertiesAtIndex(src,0,nil) as? [CFString:Any] {
                for tag in [kCGImagePropertyExifDictionary,kCGImagePropertyGPSDictionary,kCGImagePropertyIPTCDictionary,kCGImagePropertyTIFFDictionary] {
                    properties[tag] = tags[tag]
                }
                if var exif = properties[kCGImagePropertyExifDictionary] as? [CFString:Any] {
                    exif[kCGImagePropertyExifColorSpace] = nil
                    exif[kCGImagePropertyExifPixelXDimension] = image.width
                    exif[kCGImagePropertyExifPixelYDimension] = image.height
                    properties[kCGImagePropertyExifDictionary] = exif
                }
            }
            var tiff = properties[kCGImagePropertyTIFFDictionary] as? [CFString:Any] ?? [:]
            tiff[kCGImagePropertyTIFFOrientation] = 1
            tiff[kCGImagePropertyTIFFSoftware] = "Spektrafilm Swift"
            if type == .tiff { tiff[kCGImagePropertyTIFFCompression] = compression.tiffTagValue }
            properties[kCGImagePropertyTIFFDictionary] = tiff
            properties[kCGImagePropertyOrientation] = 1
            properties[kCGImageDestinationLossyCompressionQuality] = 0.98
            CGImageDestinationAddImage(dest,image,properties as CFDictionary)
            guard CGImageDestinationFinalize(dest) else { throw PipelineError.invalid("Failed writing photo") }
        }
        if fm.fileExists(atPath: url.path) {
            // Written into the existing file, as Photoshop saves: Lightroom Classic watches the file it
            // handed to Edit In, and a file swapped in its place (a new file at the same path) reaches it
            // only when it happens to read the folder again. The photo is fully encoded first, so a
            // failed render never touches the original.
            let data = try Data(contentsOf: temporary, options: .mappedIfSafe)
            let handle = try FileHandle(forWritingTo: url)
            defer { try? handle.close() }
            try handle.seek(toOffset: 0)
            try handle.write(contentsOf: data)
            try handle.truncate(atOffset: UInt64(data.count))
            try handle.synchronize()
        } else {
            try fm.moveItem(at: temporary, to: url)
        }
    }
}
