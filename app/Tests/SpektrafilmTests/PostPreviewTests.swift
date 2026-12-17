import AppKit
import IOSurface
import Foundation
import SpektraEngine
import Testing
@testable import Spektrafilm

@Test func postPreviewCacheKeyTracksOnlyScanInputs() {
    var look = BuiltInLooks.look.look
    let source = SourceSettings()
    let key = NativeRenderer.PostPreviewKey(look: look, source: source, exact: false)
    look.post.setNumber(0.35, for: "Exposure2012")
    #expect(NativeRenderer.PostPreviewKey(look: look, source: source, exact: false) == key)
    #expect(NativeRenderer.PostPreviewKey(look: look, source: source, exact: true) != key)
    var rotated = source
    rotated.quarterTurns = 1
    #expect(NativeRenderer.PostPreviewKey(look: look, source: rotated, exact: false) != key)
    look.print.exposureStops += 1
    #expect(NativeRenderer.PostPreviewKey(look: look, source: source, exact: false) != key)
}

@Test func postPreviewFramesStayImmutableAndMatchFreshRenders() throws {
    let metal = try #require(NativePostDevelopMetal.shared)
    let size = 97 * 65 * 3
    let input = RGBImage(width: 97, height: 65, pixels: (0..<size).map { Float($0 % 231) / 231 })
    var settings = BuiltInLooks.preset
    let key = Int.random(in: 1...Int.max)
    let original = try #require(metal.renderDisplayP3CGImage(input, settings: settings, bits: 16, cacheKey: key))
    let first = try #require(original.dataProvider?.data) as Data
    for (control, value) in [("Vibrance", 42.0), ("Saturation", -21), ("Highlights2012", -20),
                             ("Shadows2012", 32), ("Blacks2012", -10), ("Whites2012", 44),
                             ("Exposure2012", 0.65), ("IncrementalTemperature", 7),
                             ("Clarity2012", 15), ("Texture", 30), ("Dehaze", 12)] {
        settings.setNumber(value, for: control)
        let cached = try #require(metal.renderDisplayP3CGImage(input, settings: settings, bits: 16, cacheKey: key))
        let bytes = try #require(cached.dataProvider?.data) as Data
        let fresh = try #require(metal.renderDisplayP3CGImage(input, settings: settings, bits: 16, cacheKey: 0))
        let expected = try #require(fresh.dataProvider?.data) as Data
        #expect(bytes == expected, "Cached render changed the output for \(control)")
        #expect(bytes != first)
    }
    let retained = try #require(original.dataProvider?.data) as Data
    #expect(first == retained)
}

@Test func measureFullResolutionPostPreview() throws {
    guard ProcessInfo.processInfo.environment["SFM_BENCH_POST"] == "1" else { return }
    let metal = try #require(NativePostDevelopMetal.shared)
    let w = 5152, h = 7728
    var pixels = [Float](repeating: 0, count: w * h * 3)
    for i in pixels.indices { pixels[i] = Float((i * 17) % 1009) / 1009 }
    let input = RGBImage(width: w, height: h, pixels: pixels)
    var settings = BuiltInLooks.preset
    let key = Int.random(in: 1...Int.max)
    var visible = try #require(metal.renderDisplayP3CGImage(input, settings: settings, bits: 16, cacheKey: key))
    for (control, value) in [("Vibrance", 22.0), ("Vibrance", 24), ("Shadows2012", 15),
                             ("Exposure2012", 0.3), ("Whites2012", 12), ("IncrementalTemperature", 5)] {
        settings.setNumber(value, for: control)
        let start = ContinuousClock.now
        let next = try #require(metal.renderDisplayP3CGImage(input, settings: settings, bits: 16, cacheKey: key))
        let elapsed = start.duration(to: .now)
        #expect(next.width == w && next.height == h && next.bitsPerComponent == 16)
        #expect(next !== visible)
        visible = next
        print("Full resolution \(w)x\(h) \(control) \(elapsed)")
    }
}

@Test func livePostSurfaceMatchesDisplayPixelsAndKeepsPreviousFrame() throws {
    let renderer = try #require(NativePostDevelopMetal.shared)
    let w = 103, h = 59
    let image = RGBImage(width: w, height: h, pixels: (0..<(w*h*3)).map { Float($0 % 233) / 232 })
    let id = Int.random(in: 1...Int.max)
    var previous: PostPreviewFrame?
    for settings in [PostDevelopSettings(), BuiltInLooks.preset] {
        let frame = try #require(renderer.renderDisplayP3Surface(image, settings: settings, cacheKey: id))
        let surface = frame.surface
        #expect(surface !== previous?.surface)
        #expect(surface.width == w && surface.height == h)
        let cg = try #require(renderer.renderDisplayP3CGImage(image, settings: settings, bits: 8, cacheKey: id))
        let target = try #require(cg.dataProvider?.data) as Data
        surface.lock(options: .readOnly, seed: nil)
        defer { surface.unlock(options: .readOnly, seed: nil) }
        let pixels = surface.baseAddress.assumingMemoryBound(to: UInt8.self)
        var peak = 0
        for y in 0..<h {
            for i in 0..<(w * 4) {
                peak = max(peak, abs(Int(pixels[y * surface.bytesPerRow + i]) - Int(target[y * cg.bytesPerRow + i])))
            }
        }
        #expect(peak <= 1)
        previous = frame
    }
}

@MainActor
@Test func postScrubCommitsOnlyTheLastValueAndUndoesOnce() throws {
    let url = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appending(path: "Resources/catalog.json")
    let catalog = try JSONDecoder().decode(Catalog.self, from: Data(contentsOf: url))
    let session = PhotoSession(catalog: catalog, fileURL: url, isLightroomSession: false, isRaw: false)
    session.start(with: BuiltInLooks.look)
    let original = session.postDevelop
    let undo = UndoManager()
    session.undoManager = undo
    for value in -100...100 { session.previewPostValue(Double(value), for: "Shadows2012") }
    #expect(session.postDevelop == original)
    #expect(!undo.canUndo)
    session.finishPostValue(100, for: "Shadows2012")
    session.commitNow(named: nil)
    #expect(session.postDevelop.number("Shadows2012") == 100)
    undo.undo()
    #expect(session.postDevelop == original)
    #expect(!undo.canUndo)
}

@MainActor
@Test func measurePostScrubThroughSession() async throws {
    guard let file = ProcessInfo.processInfo.environment["SFM_SCRUB_IMAGE"] else { return }
    let catalogURL = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appending(path: "Resources/catalog.json")
    let catalog = try JSONDecoder().decode(Catalog.self, from: Data(contentsOf: catalogURL))
    let session = PhotoSession(catalog: catalog, fileURL: URL(filePath: file), isLightroomSession: false, isRaw: false)
    session.start(with: BuiltInLooks.look)
    session.tool = .develop
    let layer = CALayer()
    layer.actions = ["contents": NSNull()]
    session.previewLayer = layer
    session.viewport = Viewport(rect: CGRect(x: 0, y: 0, width: 1, height: 1), density: 0.3, fitLongEdge: 2560)
    session.startRendering()
    let deadline = ContinuousClock.now.advanced(by: .seconds(60))
    while ContinuousClock.now < deadline && (session.rendered == nil || session.rendered?.size != session.fullFrameSize) {
        if session.engineError != nil { break }
        try await Task.sleep(for: .milliseconds(20))
    }
    try #require(session.engineError == nil)
    try #require(session.rendered != nil && session.rendered?.size == session.fullFrameSize)
    for key in ["Exposure2012", "Vibrance", "Shadows2012", "IncrementalTemperature", "Contrast2012"] {
        session.isFitting = key != "Contrast2012"
        let start = ContinuousClock.now
        let count = session.previewFrames
        var slowest = Duration.zero
        var previousHistogram = session.histogram
        var histogramChanges = 0
        for i in 0..<36 {
            let event = ContinuousClock.now
            let v = key == "Exposure2012" ? Double(i) / 40 : Double(i)
            session.previewPostValue(v, for: key)
            slowest = max(slowest, event.duration(to: .now))
            try await Task.sleep(for: .milliseconds(8))
            if previousHistogram != session.histogram {
                histogramChanges += 1
                previousHistogram = session.histogram
            }
        }
        let frames = session.previewFrames - count
        print("Scrub \(key) frames=\(frames) elapsed=\(start.duration(to: .now)) slowest input=\(slowest) preview=\(String(describing: session.previewSurface?.height))")
        print("Observed histogram changes during \(key) drag: \(histogramChanges)")
        #expect(histogramChanges > 1)
        #expect(frames > 0)
        let frame = try #require(session.previewSurface)
        #expect(layer.contents as AnyObject? === frame)
        let full = try #require(session.fullFrameSize)
        let longest = Int(max(full.width, full.height))
        #expect(max(frame.width, frame.height) == (session.isFitting ? min(longest, 2560) : longest))
        session.finishPostValue(key == "Exposure2012" ? 0.875 : 35, for: key)
        session.commitNow(named: nil)
        try await Task.sleep(for: .milliseconds(180))
        #expect(session.previewSurface == nil)
        #expect(session.rendered?.size == session.fullFrameSize)
    }
}

@MainActor
@Test func liveHistogramTracksEachPresentedFrameBeforeCommit() async throws {
    let url = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appending(path: "Resources/catalog.json")
    let catalog = try JSONDecoder().decode(Catalog.self, from: Data(contentsOf: url))
    let session = PhotoSession(catalog: catalog, fileURL: url, isLightroomSession: false, isRaw: false)
    let gpu = try #require(NativePostDevelopMetal.shared)
    let width = 103, height = 59
    let image = RGBImage(width: width, height: height, pixels: (0..<(width * height * 3)).map {
        Float(($0 * 13) % 241) / 255
    })
    let key = Int.random(in: 1...Int.max)
    let original = session.postDevelop
    let settled = try #require(gpu.renderDisplayP3CGImage(image, settings: original, bits: 16, cacheKey: key))
    session.show(settled, refined: true)
    var last: Histogram?
    for exposure in [-1.0, 0.0, 1.0] {
        var post = BuiltInLooks.preset
        post.setNumber(exposure, for: "Exposure2012")
        let frame = try #require(gpu.renderDisplayP3Surface(image, settings: post, cacheKey: key))
        session.showPreview(frame)
        let live = try #require(session.histogram)
        #expect(live != last)
        #expect(session.postDevelop == original)
        #expect(session.previewSurface === frame.surface)
        last = live
    }
    await Task.yield()
    #expect(session.histogram == last)
}

@Test func liveHistogramUsesVisibleRGBAndCountsEachClippedPixelOnce() throws {
    let gpu = try #require(NativePostDevelopMetal.shared)
    let image = RGBImage(width: 8, height: 2, pixels: [Float](repeating: 1, count: 24) + [Float](repeating: 0, count: 24))
    let frame = try #require(gpu.renderDisplayP3Surface(image, settings: PostDevelopSettings(), cacheKey: 0))
    #expect(frame.histogram.highlightsClipped == 0.5)
    #expect(frame.histogram.shadowsClipped == 0.5)
    #expect(frame.histogram.highlightChannels == .init(red: true, green: true, blue: true))
    #expect(frame.histogram.shadowChannels == .init(red: true, green: true, blue: true))
    let color = RGBImage(width: 1, height: 1, pixels: [0.71, 0.54, 0.3])
    let colorFrame = try #require(gpu.renderDisplayP3Surface(color, settings: PostDevelopSettings(), cacheKey: 0))
    let surface = colorFrame.surface
    surface.lock(options: .readOnly, seed: nil)
    defer { surface.unlock(options: .readOnly, seed: nil) }
    let bytes = surface.baseAddress.assumingMemoryBound(to: UInt8.self)
    let r = Int(bytes[2]), g = Int(bytes[1]), b = Int(bytes[0])
    #expect(colorFrame.histogram.red[r] == 1)
    #expect(colorFrame.histogram.green[g] == 1)
    #expect(colorFrame.histogram.blue[b] == 1)
    #expect(colorFrame.histogram.luminance[(2126 * r + 7152 * g + 722 * b) / 10000] == 1)
    #expect(colorFrame.histogram.shadowsClipped == 0)
    #expect(colorFrame.histogram.highlightsClipped == 0)
}
