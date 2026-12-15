import Testing
import Foundation
import AppKit
import SpektraEngine
@testable import Spektrafilm

@Test func nativeRoundTrip() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: dir) }
    let input = dir.appendingPathComponent("input.png")
    let pipeline = try FilmPipeline()
    let sample = RGBImage(width:128,height:96,pixels:(0..<128*96*3).map { Float($0%255)/255 })
    try sample.writePhoto(input,format:.png,space:.sRGB,linear:false,turns:0,metadata:nil,pipeline:pipeline)
    let renderer = NativeRenderer()
    let opened = try await renderer.open(input,source:SourceSettings())
    #expect(opened.original.width == 128)
    var edits = Adjustments()
    let live = try await renderer.render(edits.look,pass:.live,exact:false)
    #expect(live.width == 128)
    edits.look.camera.compensationEV = 0.5
    edits.look.film.channelOrder = .bgr
    edits.look.print.channelOrder = .grb
    edits.look.film.halation.strength = RGBValue(0.1,0.02,0.01)
    edits.look.film.couplers.gammaSameLayer = RGBValue(0.2,0.1,0.2)
    let frame = try await renderer.render(edits.look,pass:.full,exact:false)
    #expect(frame.bitsPerComponent == 16)
    let curves = try await renderer.curves(edits.look)
    #expect(curves.histogram.bins[0].reduce(0,+) == 128*96)
    let strips = try await renderer.strips(edits.look,width:90,generation:1,exact:true)
    #expect(strips.rms.count == 3 && strips.rms.allSatisfy { $0.isFinite })
    let catalog = try JSONDecoder().decode(Catalog.self,from: Data(contentsOf:URL(filePath:#filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appending(path:"Resources/catalog.json")))
    for stock in catalog.films + catalog.papers {
        var look = Look()
        if catalog.film(stock.id) != nil { look.film.stock = stock.id } else { look.print.paper = stock.id }
        let thumb = try await renderer.render(look,pass:.thumbnail,exact:false)
        #expect(thumb.width == 128)
    }
    edits.source.quarterTurns = 1
    edits.look.scan.resolution = .oneAndHalf
    for format in ExportFormat.allCases {
        let url = dir.appendingPathComponent("export-"+format.rawValue+"."+format.fileExtension)
        try await renderer.export(url,input:input,edits:edits,exact:true,format:format,space:.proPhoto,
                                  linear:format.supportsLinear,metadata:input)
        let decoded = try RGBImage(contentsOf:url)
        #expect(decoded.width == 144 && decoded.height == 192)
        #expect(decoded.pixels.allSatisfy { $0.isFinite })
    }
}

@Test func rawDevelopment() async throws {
    guard let file = ProcessInfo.processInfo.environment["SFM_TEST_RAW"] else { return }
    let renderer = NativeRenderer(), url = URL(filePath:file)
    var settings = SourceSettings()
    settings.whiteBalance = .daylight
    let opened = try await renderer.open(url,source:settings)
    #expect(opened.original.width > 1000)
    let image = try await renderer.render(Look(),pass:.full,exact:true)
    #expect(image.width == opened.original.width)
    #expect(image.height == opened.original.height)
}

/// Saving over a file writes into it, so Lightroom Classic, which watches the file it sent to Edit In,
/// always sees the change. A file swapped into its place would be a different file.
@Test func savingOverAFileKeepsTheFile() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = dir.appendingPathComponent("photo-Edit.tif")
    let pipeline = try FilmPipeline()
    func identity() throws -> Int { try FileManager.default.attributesOfItem(atPath: url.path)[.systemFileNumber] as! Int }
    try RGBImage(width: 64, height: 48, pixels: Array(repeating: 0.2, count: 64 * 48 * 3))
        .writePhoto(url, format: .tiff16, space: .proPhoto, linear: false, turns: 0, metadata: nil, pipeline: pipeline)
    let before = try identity()
    try RGBImage(width: 64, height: 48, pixels: Array(repeating: 0.7, count: 64 * 48 * 3))
        .writePhoto(url, format: .tiff16, space: .proPhoto, linear: false, turns: 0, metadata: nil, pipeline: pipeline)
    #expect(try identity() == before)
    let written = try RGBImage(contentsOf: url)
    #expect(written.width == 64 && written.pixels.allSatisfy { $0 > 0.5 })
    #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path) == ["photo-Edit.tif"])
}
