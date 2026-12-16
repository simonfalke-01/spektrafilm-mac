import Foundation

/// Reads looks saved by any version of the app. A setting the saved look doesn't have takes today's
/// default, and the defaults of before the experimental engine (which the app then stored even when
/// untouched) read as today's, so an untouched setting follows the engine.
enum LookMigration {
    /// A look from JSON data.
    static func look(from data: Data) throws -> Look {
        let object = try JSONSerialization.jsonObject(with: data)
        return try decode(Look.self, from: upgrade(object))
    }

    /// Saved looks: each one's look upgraded, a look that can't be read dropped.
    static func savedLooks(from data: Data) throws -> [SavedLook] {
        guard let array = try JSONSerialization.jsonObject(with: data) as? [Any] else { return [] }
        return array.compactMap { element in
            guard var saved = element as? [String: Any], let look = saved["look"] else { return nil }
            saved["look"] = upgrade(look)
            return try? decode(SavedLook.self, from: saved)
        }
    }

    /// The saved look over today's defaults, with the old defaults moved to today's.
    static func upgrade(_ object: Any) -> Any {
        guard var look = object as? [String: Any] else { return object }
        let oldKnee: [String: Double] = ["threshold": 0, "limit": 1, "power": 6]
        func isOldKnee(_ value: Any?) -> Bool { (value as? [String: Double]) == oldKnee }
        if var camera = look["camera"] as? [String: Any] {
            if isOldKnee(camera["inputGamutKnee"]) { camera["inputGamutKnee"] = nil }
            look["camera"] = camera
        }
        if var scan = look["scan"] as? [String: Any] {
            if isOldKnee(scan["outputGamutKnee"]) { scan["outputGamutKnee"] = nil }
            if scan["outputGamut"] as? String == "cam16ucs" { scan["outputGamut"] = nil }
            look["scan"] = scan
        }
        if var film = look["film"] as? [String: Any] {
            // The film's contrast was `densityCurveGamma`; experimental develops it through the chemistry.
            if let gamma = film.removeValue(forKey: "gamma") as? Double, film["chemistry"] == nil, gamma != 1 {
                film["chemistry"] = ["gamma": gamma]
            }
            look["film"] = film
        }
        let defaults = (try? JSONSerialization.jsonObject(with: JSONEncoder().encode(Look()))) ?? [:]
        return merge(defaults, look)
    }

    /// `over` on `base`, table by table.
    static func merge(_ base: Any, _ over: Any) -> Any {
        guard let base = base as? [String: Any], let over = over as? [String: Any] else { return over }
        var result = base
        for (key, value) in over { result[key] = base[key].map { merge($0, value) } ?? value }
        return result
    }

    private static func decode<T: Decodable>(_ type: T.Type, from object: Any) throws -> T {
        try JSONDecoder().decode(type, from: JSONSerialization.data(withJSONObject: object))
    }
}
