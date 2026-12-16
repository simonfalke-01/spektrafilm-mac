import CoreImage
import Foundation
import ImageIO
import SpektraEngine
import UniformTypeIdentifiers

/// Passes a finished scan to the Lightroom Classic plug-in and reads back its Develop render.
enum LightroomPostRenderer {
    fileprivate enum ExportProfile: String {
        case sRGB, adobeRGB = "AdobeRGB", proPhoto = "ProPhotoRGB"

        init(output: ColorSpaceOption, linear: Bool) {
            switch (output, linear) {
            case (.sRGB, false): self = .sRGB
            case (.adobeRGB, false): self = .adobeRGB
            default: self = .proPhoto
            }
        }

        func matches(_ name: String) -> Bool {
            let normalized = name.lowercased().filter(\.isLetter)
            switch self {
            case .sRGB: return normalized.hasPrefix("srgb") || normalized.contains("standardrgb")
            case .adobeRGB: return normalized.contains("adobergb")
            case .proPhoto: return normalized.contains("prophoto") || normalized.contains("romm")
            }
        }
    }

    static let folder = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/Spektrafilm/Lightroom Render", isDirectory: true)
    private static let modules = FileManager.default.homeDirectoryForCurrentUser
        .appending(path: "Library/Application Support/Adobe/Lightroom/Modules", directoryHint: .isDirectory)
    private static let pluginName = "SpektrafilmRender.lrplugin"
    private static let setupMessage = "Open the dedicated Spektrafilm Render catalog in Lightroom Classic and enable the Spektrafilm Render plug-in."

    static var pluginInstalled: Bool {
        FileManager.default.fileExists(atPath: modules.appending(path: pluginName).appending(path: "Info.lua").path)
    }

    static var scratchCatalog: URL? {
        let name = "Spektrafilm Render.lrcat"
        return [folder.appending(path: name), folder.appending(path: "Spektrafilm Render").appending(path: name)]
            .first { FileManager.default.fileExists(atPath: $0.path) }
    }

    static func installPlugin(
        bundledPlugin: URL? = Bundle.main.resourceURL?.appending(path: pluginName),
        in modules: URL = modules, renderFolder: URL = folder
    ) throws {
        let fm = FileManager.default
        guard let bundledPlugin, fm.fileExists(atPath: bundledPlugin.appending(path: "Info.lua").path),
              fm.fileExists(atPath: bundledPlugin.appending(path: "Worker.lua").path) else {
            throw PipelineError.invalid("The Lightroom plug-in is missing from this Spektrafilm build.")
        }
        try privateDirectory(renderFolder, with: fm)
        try fm.createDirectory(at: modules, withIntermediateDirectories: true)
        let destination = modules.appending(path: pluginName)
        let info = try? destination.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        if info?.isSymbolicLink == true || (info != nil && info?.isDirectory != true) {
            throw PipelineError.invalid("Another item occupies the Spektrafilm Render plug-in path.")
        }
        if info?.isDirectory == true, fm.contentsEqual(atPath: bundledPlugin.path, andPath: destination.path) { return }

        let staging = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                 appropriateFor: modules, create: true)
        defer { try? fm.removeItem(at: staging) }
        let copy = staging.appending(path: pluginName)
        try fm.copyItem(at: bundledPlugin, to: copy)
        if info?.isDirectory == true {
            _ = try fm.replaceItemAt(destination, withItemAt: copy)
        } else {
            try fm.moveItem(at: copy, to: destination)
        }
    }

    static var isReady: Bool {
        let status = folder.appendingPathComponent("worker.status")
        guard scratchCatalog != nil,
              let modified = try? status.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
              abs(modified.timeIntervalSinceNow) < 10 else { return false }
        return (try? String(contentsOf: status, encoding: .utf8)) == "ready"
    }

    struct PendingJob: Sendable {
        let directory: URL
        let width: Int
        let height: Int
        let output: ColorSpaceOption
        let linear: Bool
        fileprivate let profile: ExportProfile
        let timeout: TimeInterval
    }

    static func submitJob(_ image: RGBImage, adjustments: [String: LightroomValue], output: ColorSpaceOption,
                          linear: Bool, pipeline: FilmPipeline) throws -> PendingJob {
        try Task.checkCancellation()
        let fm = FileManager.default
        let jobs = folder.appendingPathComponent("Jobs", isDirectory: true)
        try privateDirectory(folder, with: fm)
        try privateDirectory(jobs, with: fm)

        guard isReady else { throw PipelineError.invalid(setupMessage) }

        let job = jobs.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: job, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        do {
            let input = job.appendingPathComponent("Scan.tif")
            try image.writePhoto(input, format: .tiff16, space: .proPhoto, linear: false, metadata: nil, pipeline: pipeline)
            try Task.checkCancellation()
            let color = ExportProfile(output: output, linear: linear)
            let timeout: TimeInterval = 90
            let expires = Int(Date().addingTimeInterval(timeout).timeIntervalSince1970)
            let request = try requestData(adjustments, color: color, expires: expires)
            try request.write(to: job.appendingPathComponent("request"), options: .atomic)
            return PendingJob(directory: job, width: image.width, height: image.height,
                              output: output, linear: linear, profile: color, timeout: timeout)
        } catch {
            try? fm.removeItem(at: job)
            throw error
        }
    }

    /// Waits asynchronously off the NativeRenderer actor so live preview frames are never blocked.
    static func awaitJob(_ pending: PendingJob) async throws -> RGBImage {
        let fm = FileManager.default
        defer { try? fm.removeItem(at: pending.directory) }
        let reply = pending.directory.appendingPathComponent("reply")
        let timer = ContinuousClock.now.advanced(by: .seconds(pending.timeout))
        while ContinuousClock.now < timer {
            try Task.checkCancellation()
            if fm.fileExists(atPath: reply.path) {
                let status = try String(contentsOf: reply, encoding: .utf8)
                guard status == "OK" else {
                    throw PipelineError.invalid("Lightroom Classic: " + String(status.prefix(2000)))
                }
                return try readTIFF(at: pending.directory.appendingPathComponent("Result.tif"),
                                    profile: pending.profile, width: pending.width, height: pending.height)
            }
            try await Task.sleep(for: .milliseconds(30))
        }
        throw PipelineError.invalid("Lightroom Classic did not return a render within 90 seconds. " + setupMessage)
    }

    static func render(_ image: RGBImage, adjustments: [String: LightroomValue], output: ColorSpaceOption,
                       linear: Bool, pipeline: FilmPipeline) throws -> RGBImage {
        let pending = try submitJob(image, adjustments: adjustments, output: output, linear: linear, pipeline: pipeline)
        let fm = FileManager.default
        defer { try? fm.removeItem(at: pending.directory) }
        let reply = pending.directory.appendingPathComponent("reply")
        let timer = ContinuousClock.now.advanced(by: .seconds(pending.timeout))
        while ContinuousClock.now < timer {
            try Task.checkCancellation()
            if fm.fileExists(atPath: reply.path) {
                let status = try String(contentsOf: reply, encoding: .utf8)
                guard status == "OK" else {
                    throw PipelineError.invalid("Lightroom Classic: " + String(status.prefix(2000)))
                }
                let rendered = try readTIFF(at: pending.directory.appendingPathComponent("Result.tif"),
                                            profile: pending.profile, width: pending.width, height: pending.height)
                if !linear, output == .sRGB || output == .adobeRGB || output == .proPhoto {
                    return rendered
                }
                return try convertProPhoto(rendered, output: output, linear: linear, pipeline: pipeline)
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        throw PipelineError.invalid("Lightroom Classic did not return a render within 90 seconds. " + setupMessage)
    }

    static func convertProPhoto(_ image: RGBImage, output: ColorSpaceOption,
                                linear: Bool, pipeline: FilmPipeline) throws -> RGBImage {
        if output == .proPhoto && !linear { return image }
        var conversion = Parameters()
        conversion.workflow.route = "input"
        conversion.io.inputColorSpace = ColorSpaceOption.proPhoto.rawValue
        conversion.io.inputCctfDecoding = true
        conversion.io.outputColorSpace = output.rawValue
        conversion.io.outputCctfEncoding = !linear
        return try pipeline.process(image, parameters: conversion, digested: true)
    }

    private static func privateDirectory(_ url: URL, with fm: FileManager) throws {
        try fm.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let info = try fm.attributesOfItem(atPath: url.path)
        guard info[.type] as? FileAttributeType == .typeDirectory,
              (info[.ownerAccountID] as? NSNumber)?.uint32Value == getuid(),
              let mode = (info[.posixPermissions] as? NSNumber)?.intValue, mode & 0o077 == 0
        else { throw PipelineError.invalid("The Lightroom bridge needs a private folder at \(url.path).") }
    }

    /// A data-only record format. Settings never become Lua source or paths.
    private static func requestData(_ settings: [String: LightroomValue], color: ExportProfile, expires: Int) throws -> Data {
        var lines = ["SPEKTRAFILM-1", color.rawValue, String(expires)]
        for (key, value) in settings.sorted(by: { $0.key < $1.key }) {
            guard key.range(of: "^[A-Za-z][A-Za-z0-9_]*$", options: .regularExpression) != nil else {
                throw PipelineError.invalid("Invalid Lightroom setting name: \(key)")
            }
            switch value {
            case let .number(number):
                guard number.isFinite else { throw PipelineError.invalid("Invalid Lightroom value for \(key)") }
                lines.append("\(key)\tn\t\(number)")
            case let .text(string):
                let hex = string.utf8.map { String(format: "%02x", $0) }.joined()
                lines.append("\(key)\ts\t\(hex)")
            case let .integers(values):
                lines.append("\(key)\ta\t" + values.map(String.init).joined(separator: ","))
            case let .boolean(flag):
                lines.append("\(key)\tb\t" + (flag ? "1" : "0"))
            }
        }
        let data = Data(lines.joined(separator: "\n").utf8)
        guard data.count <= 65_536 else { throw PipelineError.invalid("Lightroom grade settings are too large.") }
        return data
    }

    private static func readTIFF(at url: URL, profile: ExportProfile, width: Int, height: Int) throws -> RGBImage {
        let file = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard file.isRegularFile == true, file.isSymbolicLink != true,
              let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              CGImageSourceGetType(source) as String? == UTType.tiff.identifier,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              (properties[kCGImagePropertyOrientation] as? Int ?? 1) == 1,
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              image.bitsPerComponent == 16, image.width == width, image.height == height,
              let space = image.colorSpace, space.model == .rgb,
              [properties[kCGImagePropertyProfileName] as? String, space.name as String?]
                  .compactMap({ $0 }).contains(where: profile.matches)
        else { throw PipelineError.invalid("Lightroom Classic returned an unexpected TIFF size, bit depth, or colour profile.") }

        // Keep Lightroom’s encoded sample values. Conversion is only needed for output spaces
        // outside Lightroom’s native TIFF export options or when the caller asks for linear values.
        let context = CIContext(options: [.workingColorSpace: NSNull(), .workingFormat: CIFormat.RGBAf,
                                          .cacheIntermediates: false])
        let sourceImage = CIImage(cgImage: image, options: [.colorSpace: NSNull()])
        var rgba = [Float](repeating: 0, count: width * height * 4)
        context.render(sourceImage, toBitmap: &rgba, rowBytes: width * 16, bounds: sourceImage.extent,
                       format: .RGBAf, colorSpace: nil)
        var rgb = [Float](repeating: 0, count: width * height * 3)
        for i in 0..<(width * height) {
            rgb[i * 3] = rgba[i * 4]
            rgb[i * 3 + 1] = rgba[i * 4 + 1]
            rgb[i * 3 + 2] = rgba[i * 4 + 2]
        }
        return RGBImage(width: width, height: height, pixels: rgb)
    }
}
