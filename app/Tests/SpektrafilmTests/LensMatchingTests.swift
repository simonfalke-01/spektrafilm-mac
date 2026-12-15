import Testing
import Foundation
@testable import Spektrafilm

/// Lens names as cameras write them, matched against the bundled Lensfun database.
@MainActor
struct LensMatchingTests {
    init() throws {
        let database = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appending(path: "Resources/lensfun-db")
        NativeLens.files = try FileManager.default.contentsOfDirectory(at: database, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "xml" }
    }

    private func match(camera: String, lensMake: String, lens: String, focal: Double, aperture: Double,
                       specification: [Double]? = nil) -> LensInfo {
        NativeLens.info(shot: .init(make: "FUJIFILM", model: camera, lensMake: lensMake, lensModel: lens,
                                    focal: focal, aperture: aperture), specification: specification)
    }

    @Test func thirdPartyZoomWithDifferentName() throws {
        let info = match(camera: "X-T5", lensMake: "TAMRON", lens: "17-70mm F/2.8 DiIII-A VC RXD B070X",
                         focal: 17, aperture: 22, specification: [17, 70, 2.8, 2.8])
        #expect(info.camera?.mount == "Fujifilm X")
        let lens = try #require(info.automatic)
        #expect(lens.maker == "Tamron" && lens.model.contains("17-70mm"))
    }

    @Test func nativePrime() throws {
        let info = match(camera: "X-T5", lensMake: "FUJIFILM", lens: "XF35mmF2 R WR", focal: 35, aperture: 2,
                         specification: [35, 35, 2, 2])
        let lens = try #require(info.automatic)
        #expect(lens.maker == "Fujifilm" && lens.model == "XF35mmF2 R WR")
        #expect(lens.label == "Fujifilm XF 35mm f/2 R WR")
    }

    @Test func noLensInFile() {
        #expect(match(camera: "X-T5", lensMake: "", lens: "", focal: 21, aperture: 0).automatic == nil)
    }

    @Test func wrongApertureIsNotTheLens() {
        // a 35mm f/1.4 must not match the file's 35mm f/2
        let info = match(camera: "X-T5", lensMake: "FUJIFILM", lens: "XF35mmF2 R WR", focal: 35, aperture: 2,
                         specification: [35, 35, 2, 2])
        #expect(info.automatic?.model.contains("1.4") != true)
    }
}

/// The zoom that keeps a lens correction inside the photo.
struct LensFillScaleTests {
    @Test func pincushionZoomsIn() {
        // Tamron 17-70mm at 35 mm (ptlens a, b, c), on a portrait X-T5 frame
        let (a, b, c): (Float, Float, Float) = (0.0093634, -0.0093575, 0.0135469)
        let s = NativeLens.fillScale(width: 5152, height: 7728, distortion: SIMD4(1 - a - b - c, c, b, a), k2: 0,
                                     red: SIMD4(1, 0, 0, 0), blue: SIMD4(1, 0, 0, 0))
        #expect(s < 0.99 && s > 0.95)
    }

    @Test func noCorrectionKeepsTheFrame() {
        let s = NativeLens.fillScale(width: 7728, height: 5152, distortion: SIMD4(1, 0, 0, 0), k2: 0,
                                     red: SIMD4(1, 0, 0, 0), blue: SIMD4(1, 0, 0, 0))
        #expect(abs(s - 1) < 0.001)
    }

    /// Lensfun's models keep the middle of the short edge in place, so a barrel correction, which
    /// pulls everything else inward, already fills the frame.
    @Test func barrelNeedsNoZoom() {
        let k1: Float = -0.05  // poly3 barrel
        let s = NativeLens.fillScale(width: 7728, height: 5152, distortion: SIMD4(1 - k1, 0, k1, 0), k2: 0,
                                     red: SIMD4(1, 0, 0, 0), blue: SIMD4(1, 0, 0, 0))
        #expect(abs(s - 1) < 0.001)
    }
}
