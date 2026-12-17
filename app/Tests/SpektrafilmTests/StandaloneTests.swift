import Foundation
import ImageIO
import SpektraEngine
import Testing
@testable import Spektrafilm

@Test func disconnectedLightroomNeverRequiredForRendering() {
    #expect(!PostRenderMode.native.usesLightroom)
    #expect(PostRenderMode.automatic.usesLightroom == LightroomPostRenderer.isReady)
    #expect(PostRenderMode.lightroom.usesLightroom == LightroomPostRenderer.isReady)
}

@Test func standaloneRawToTIFF() async throws {
    guard let path = ProcessInfo.processInfo.environment["SFM_STANDALONE_DIR"] else {
        try Test.cancel("No standalone RAW fixture supplied")
    }
    let folder = URL(filePath: path)
    let input = folder.appending(path: "source.RAF")
    let output = folder.appending(path: "edited.tif")
    try #require(input.isRawImage)
    try #require(!FileManager.default.fileExists(atPath: output.path))
    try #require(!LightroomPostRenderer.isReady)
    try #require(!LightroomPostRenderer.pluginInstalled)
    try #require(LightroomPreset.library().isEmpty)
    try #require(!PostRenderMode.current.usesLightroom)
    let renderer = NativeRenderer()
    var edits = BuiltInLooks.look.applied(to: Adjustments())
    let opened = try await renderer.open(input, source: edits.source)
    let original = try await renderer.render(edits.look, source: edits.source, pass: .live, exact: false)
    edits.look.post.setNumber(0.5, for: "Exposure2012")
    edits.look.post.setNumber(28, for: "Vibrance")
    let edited = try await renderer.render(edits.look, source: edits.source, pass: .live, exact: false)
    let before = try #require(original.dataProvider?.data) as Data
    let after = try #require(edited.dataProvider?.data) as Data
    #expect(before != after)
    let settings = ExportSettings()
    try await renderer.export(output, input: input, edits: edits, exact: false,
                              format: settings.format, compression: settings.compression,
                              space: settings.colorSpace, linear: false, metadata: input)
    let source = try #require(CGImageSourceCreateWithURL(output as CFURL, nil))
    #expect(CGImageSourceGetType(source) as String? == "public.tiff")
    let saved = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
    #expect(saved.width == Int(opened.fullSize.width))
    #expect(saved.height == Int(opened.fullSize.height))
    #expect(saved.bitsPerComponent == 8)
    let histogram = try #require(Histogram.analyse(saved))
    #expect(histogram.luminance.filter { $0 > 0 }.count > 1)
    print("Standalone TIFF verified at \(saved.width) x \(saved.height), \(saved.bitsPerComponent) bits")
}
