import Foundation
import Testing
@testable import Spektrafilm

@Test func bundledPostPresetMatchesPortra800Post() throws {
    let preset = BuiltInLooks.preset
    #expect(preset.presetName == "Nice preset 1")
    #expect(preset.number("Highlights2012") == -15)
    #expect(preset.number("Whites2012") == 39)
    #expect(preset.number("Shadows2012") == 31)
    #expect(preset.number("LuminanceAdjustmentBlue") == 41)
    #expect(preset.curve("ToneCurvePV2012") == [0, 20, 77, 67, 170, 174, 255, 255])
    if let path = ProcessInfo.processInfo.environment["SFM_TEST_PORTRA_POST"] {
        var source = try LightroomPreset.read(URL(filePath: path)).settings
        source.setNumber(-15, for: "Highlights2012")
        #expect(source.values == preset.values)
    }
}

@MainActor
@Test func bundledLookAndUserDefaultsSurviveRestarts() throws {
    let suite = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    let file = FileManager.default.temporaryDirectory.appending(path: suite + ".json")
    defer {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: file)
    }
    #expect(LooksStore(fileURL: file, defaults: defaults).defaultLook == nil)
    defaults.set(BuiltInLooks.look.id.uuidString, forKey: "defaultLookID")
    let store = LooksStore(fileURL: file, defaults: defaults)
    #expect(store.defaultLook == nil)
    let builtIn = try #require(store.looks.first)
    store.defaultLookID = builtIn.id
    #expect(builtIn.name == "Nice look 1")
    #expect(builtIn.look.film.stock == "kodak_portra_800")
    #expect(builtIn.look.post == BuiltInLooks.preset)
    #expect(builtIn.applied(to: Adjustments()).look.post.presetName == "Nice preset 1")
    if let path = ProcessInfo.processInfo.environment["SFM_TEST_PORTRA_LOOKS"] {
        let data = try Data(contentsOf: URL(filePath: path))
        let original = try #require(LookMigration.savedLooks(from: data).first { $0.name == "Portra 800" })
        var expected = original.look
        expected.post = BuiltInLooks.preset
        #expect(builtIn.look == expected)
        #expect(builtIn.lens == original.lens)
    }
    store.rename(builtIn.id, to: "Changed")
    store.update(builtIn.id, look: Look(), lens: nil)
    store.delete(builtIn.id)
    #expect(store.looks == [builtIn])
    #expect(store.defaultLook == builtIn)
    let personal = store.save(Look(), lens: nil, named: "Personal")
    store.defaultLookID = personal.id
    let reopened = LooksStore(fileURL: file, defaults: defaults)
    #expect(reopened.looks.map(\.id) == [builtIn.id, personal.id])
    #expect(reopened.defaultLook?.id == personal.id)
    #expect(try LookMigration.savedLooks(from: Data(contentsOf: file)).map(\.id) == [personal.id])
    reopened.defaultLookID = nil
    #expect(LooksStore(fileURL: file, defaults: defaults).defaultLook == nil)
    reopened.defaultLookID = builtIn.id
    #expect(LooksStore(fileURL: file, defaults: defaults).defaultLook == builtIn)
}
