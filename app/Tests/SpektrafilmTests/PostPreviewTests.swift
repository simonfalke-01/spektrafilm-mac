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
