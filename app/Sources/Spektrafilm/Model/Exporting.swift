import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// The file formats the engine writes.
enum ExportFormat: String, CaseIterable, Sendable {
    case tiff16, tiff8, jpeg, png, exr
    var fileExtension: String {
        switch self {
        case .tiff16, .tiff8: "tif"
        case .jpeg: "jpg"
        case .png: "png"
        case .exr: "exr"
        }
    }
    var supportsLinear: Bool { self == .tiff16 || self == .exr }
}

enum ExportKind: String, CaseIterable, Identifiable, Sendable {
    case tiff, jpeg, png, exr
    var id: Self { self }
    var label: String {
        switch self {
        case .tiff: "TIFF"
        case .jpeg: "JPEG"
        case .png: "PNG"
        case .exr: "OpenEXR"
        }
    }
    var contentType: UTType {
        switch self {
        case .tiff: .tiff
        case .jpeg: .jpeg
        case .png: .png
        case .exr: UTType("com.ilm.openexr-image") ?? UTType(filenameExtension: "exr") ?? .image
        }
    }
    var depths: [ExportDepth] {
        switch self {
        case .tiff: [.eight, .sixteen]
        case .jpeg, .png: [.eight]
        case .exr: [.float]
        }
    }
}

enum ExportDepth: String, CaseIterable, Identifiable, Sendable {
    case eight, sixteen, float
    var id: Self { self }
    var label: String {
        switch self {
        case .eight: "8 bits/channel"
        case .sixteen: "16 bits/channel"
        case .float: "Floating point"
        }
    }
}

enum TIFFCompression: String, CaseIterable, Identifiable, Sendable {
    case zip, lzw, none
    var id: Self { self }
    var label: String {
        switch self {
        case .zip: "ZIP (Lossless)"
        case .lzw: "LZW (Lossless)"
        case .none: "None"
        }
    }
    /// TIFF Tag 259 compression code (`kCGImagePropertyTIFFCompression`).
    var tiffTagValue: Int {
        switch self {
        case .zip: 8
        case .lzw: 5
        case .none: 1
        }
    }
    static var current: Self {
        UserDefaults.standard.string(forKey: "tiffCompression").flatMap(Self.init(rawValue:)) ?? .zip
    }
}

/// How a photo is written. Remembered between exports.
struct ExportSettings: Equatable, Sendable {
    var kind = ExportKind.tiff
    var depth = ExportDepth.eight
    var compression = TIFFCompression.current
    var colorSpace = ColorSpaceOption.displayP3
    var linear = false
    var includesMetadata = true

    var format: ExportFormat {
        switch kind {
        case .tiff: depth == .eight ? .tiff8 : .tiff16
        case .jpeg: .jpeg
        case .png: .png
        case .exr: .exr
        }
    }
    /// Linear light is a choice only for 16-bit TIFF; OpenEXR is always linear.
    var canChooseLinear: Bool { format == .tiff16 }
    var isLinear: Bool { format == .exr || (canChooseLinear && linear) }

    /// What Lightroom Classic's Edit In expects back: a ProPhoto TIFF with metadata, honoring the user's
    /// configured round-trip bit depth (default 8-bit for compact ~60 MB files) and lossless TIFF compression.
    static var lightroom: ExportSettings {
        let depth = UserDefaults.standard.string(forKey: "lightroom.saveDepth").flatMap(ExportDepth.init(rawValue:))
        let resolvedDepth: ExportDepth = depth == .sixteen ? .sixteen : .eight
        return ExportSettings(
            kind: .tiff,
            depth: resolvedDepth,
            compression: .current,
            colorSpace: .proPhoto,
            linear: false,
            includesMetadata: true
        )
    }

    static var remembered: ExportSettings {
        let defaults = UserDefaults.standard
        var settings = ExportSettings()
        switch ExportFormat(rawValue: defaults.string(forKey: "export.format") ?? "") {
        case .tiff16: (settings.kind, settings.depth) = (.tiff, .sixteen)
        case .jpeg: (settings.kind, settings.depth) = (.jpeg, .eight)
        case .png: (settings.kind, settings.depth) = (.png, .eight)
        case .exr: (settings.kind, settings.depth) = (.exr, .float)
        case .tiff8, nil: (settings.kind, settings.depth) = (.tiff, .eight)
        }
        settings.compression = defaults.string(forKey: "export.compression").flatMap(TIFFCompression.init(rawValue:)) ?? .current
        if let space = ColorSpaceOption(rawValue: defaults.string(forKey: "export.colorSpace") ?? "") { settings.colorSpace = space }
        settings.linear = defaults.bool(forKey: "export.linear")
        settings.includesMetadata = defaults.object(forKey: "export.metadata") as? Bool ?? true
        return settings
    }

    func remember() {
        let defaults = UserDefaults.standard
        defaults.set(format.rawValue, forKey: "export.format")
        defaults.set(compression.rawValue, forKey: "export.compression")
        defaults.set(colorSpace.rawValue, forKey: "export.colorSpace")
        defaults.set(linear, forKey: "export.linear")
        defaults.set(includesMetadata, forKey: "export.metadata")
    }
}

/// A save or export being written. Shown in the window's title bar while it runs.
struct SaveActivity: Equatable {
    let title: String
}

/// A save or export that failed, shown as an alert on its window.
struct SaveFailure: Identifiable {
    let id = UUID()
    let title: String
    let message: String
}

/// Where Save writes a photo that did not come from Lightroom: its last export.
struct SaveDestination: Equatable {
    let url: URL
    let settings: ExportSettings
}

extension PhotoSession {
    /// File > Save. A photo from Lightroom goes back into the TIFF Lightroom sent, as Edit In expects;
    /// any other photo is written again to its last export, or asks where to export it.
    func save() {
        guard activity == nil else { return }
        if isCatalogPhoto { flushCatalog(); return }
        if let target = lightroomTarget {
            write(to: target, settings: .lightroom, title: "Saving to Lightroom…", metadataSource: target)
        } else if let destination = saveDestination {
            write(to: destination.url, settings: destination.settings, title: "Saving…")
        } else {
            presentExport()
        }
    }

    /// File > Export: the save panel as a sheet on this window, with the format options inside it.
    func presentExport() {
        guard activity == nil, let window, window.attachedSheet == nil else { return }
        let options = ExportOptions(settings: saveDestination?.settings ?? .remembered)
        let panel = NSSavePanel()
        panel.nameFieldLabel = "Export As:"
        panel.prompt = "Export"
        panel.nameFieldStringValue = (lightroomTarget ?? fileURL).deletingPathExtension().lastPathComponent
            + "-film." + options.settings.format.fileExtension
        panel.directoryURL = saveDestination?.url.deletingLastPathComponent() ?? (lightroomTarget ?? fileURL).deletingLastPathComponent()
        panel.allowedContentTypes = [options.settings.kind.contentType]
        panel.canCreateDirectories = true
        panel.canSelectHiddenExtension = true
        options.onKindChange = { [weak panel] kind in panel?.allowedContentTypes = [kind.contentType] }
        let accessory = NSHostingView(rootView: ExportOptionsForm(options: options, pixelSize: exportPixelSize))
        accessory.sizingOptions = [.intrinsicContentSize]
        panel.accessoryView = accessory
        Task {
            guard await panel.beginSheetModal(for: window) == .OK, let url = panel.url else { return }
            if isCatalogPhoto && FileManager.default.fileExists(atPath: url.path) {
                saveFailure = SaveFailure(title: "Choose a new export name", message: "Catalog exports always create a new file.")
                return
            }
            let settings = options.settings
            settings.remember()
            write(to: url, settings: settings, title: "Exporting “\(url.lastPathComponent)”…") {
                self.saveDestination = SaveDestination(url: url, settings: settings)
            }
        }
    }

    /// The exported image's size after framing and scan resolution.
    var exportPixelSize: String? {
        guard let size = original?.size else { return nil }
        let factor = hasFilm ? scanSettings.resolution.rawValue : 1
        let width = Int((size.width * factor).rounded())
        let height = Int((size.height * factor).rounded())
        return "\(width.formatted()) × \(height.formatted()) pixels"
    }

    private func write(to url: URL, settings: ExportSettings, title: String, metadataSource: URL? = nil,
                       onSuccess: @escaping @MainActor () -> Void = {}) {
        activity = SaveActivity(title: title)
        Task {
            defer { activity = nil }
            do {
                try await export(to: url, format: settings.format, compression: settings.compression,
                                 colorSpace: settings.colorSpace, linear: settings.isLinear,
                                 copyMetadata: settings.includesMetadata, metadataSource: metadataSource)
                onSuccess()
            } catch is CancellationError {
            } catch {
                saveFailure = SaveFailure(title: "“\(url.lastPathComponent)” couldn’t be saved.", message: error.localizedDescription)
            }
        }
    }
}

/// The options shown in the export panel.
@MainActor
@Observable
final class ExportOptions {
    var settings: ExportSettings {
        didSet {
            if !settings.kind.depths.contains(settings.depth) { settings.depth = settings.kind.depths.last ?? .eight }
            if settings.kind != oldValue.kind { onKindChange?(settings.kind) }
        }
    }
    @ObservationIgnored var onKindChange: ((ExportKind) -> Void)?

    init(settings: ExportSettings) { self.settings = settings }
}

/// The export panel's accessory, laid out like the system's own: labels right-aligned in a column.
/// Every row is always present (unavailable ones are disabled) so the panel never changes height.
struct ExportOptionsForm: View {
    @Bindable var options: ExportOptions
    let pixelSize: String?

    var body: some View {
        let settings = options.settings
        Form {
            Picker("Format:", selection: $options.settings.kind) {
                ForEach(ExportKind.allCases) { Text($0.label).tag($0) }
            }
            Picker("Depth:", selection: $options.settings.depth) {
                ForEach(settings.kind.depths) { Text($0.label).tag($0) }
            }
            .disabled(settings.kind.depths.count < 2)
            Picker("Compression:", selection: $options.settings.compression) {
                ForEach(TIFFCompression.allCases) { Text($0.label).tag($0) }
            }
            .disabled(settings.kind != .tiff)
            Picker("Color Profile:", selection: $options.settings.colorSpace) {
                ForEach(ColorSpaceOption.allCases) { Text($0.label).tag($0) }
            }
            Toggle("Linear gamma", isOn: Binding { settings.isLinear } set: { options.settings.linear = $0 })
                .disabled(!settings.canChooseLinear)
                .help("Writes linear light, without the colour space's transfer curve.")
            Toggle("Include metadata", isOn: $options.settings.includesMetadata)
                .help("Copies the camera, lens, exposure, location and IPTC data from the original.")
            if let pixelSize {
                LabeledContent("Size:") { Text(pixelSize).foregroundStyle(.secondary) }
            }
        }
        .formStyle(.columns)
        .padding(.vertical, 14)
        .padding(.horizontal, 24)
        .fixedSize()
    }
}

enum Lightroom {
    static let bundleIdentifier = "com.adobe.LightroomClassicCC7"
    static var presetFile: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Adobe/Lightroom/External Editor Presets/Spektrafilm.lrtemplate")
    }
}
