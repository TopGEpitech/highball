import Foundation

/// An engine's family: its id without the revision and without a variant name, the Wine build it
/// is ("x64-sikarugir10.0_6-embedded-r30" and "x64-sikarugir10.0_6-r28" are both
/// "x64-sikarugir10.0_6", "x64-crossover26.3-r15" is "x64-crossover26.3", "arm64-kk-wine11.18-r3" and
/// "arm64-wine11.18-r5" are both "arm64-wine11.18"). A verdict counts what
/// was seen on the family of the engine the manifest ships. embedded/derive-compat-facts.py
/// applies the same rule to what players typed.
public enum EngineFamily {
    public static func of(_ id: String?) -> String? {
        guard let id = id?.lowercased(), !id.isEmpty,
              let m = id.firstMatch(of: #/^(x64|arm64)-(?:kk-)?([a-z]+[0-9]+(?:\.[0-9]+)*(?:_[0-9]+)?)/#) else { return nil }
        return "\(m.1)-\(m.2)"
    }
}

/// What players and the database say about each game, derived from highball-db when the pack is
/// built (embedded/derive-compat-facts.py, highball-db/derived-embedded/compat-facts.json).
public struct CompatFacts: Sendable {
    public struct Report: Sendable, Equatable {
        public var rating: Int
        /// The engine family the player ran, nil when the report names none.
        public var engine: String?
        /// The renderer the player ran, nil when the report gives none.
        public var renderer: String?
        public init(rating: Int, engine: String?, renderer: String?) { self.rating = rating; self.engine = engine; self.renderer = renderer }
    }

    public struct Game: Sendable, Equatable {
        public var reports: [Report] = []
        /// The family the maintainer's verification ran on.
        public var verifiedEngine: String?
        /// The family the game's recipe asks for.
        public var recipeEngine: String?
        /// The family the recipe of the launcher the game needs asks for.
        public var launcherEngine: String?
        public init(reports: [Report] = [], verifiedEngine: String? = nil, recipeEngine: String? = nil, launcherEngine: String? = nil) {
            self.reports = reports; self.verifiedEngine = verifiedEngine; self.recipeEngine = recipeEngine; self.launcherEngine = launcherEngine
        }
    }

    public let byAppID: [Int: Game]
    public init(games: [Int: Game]) { byAppID = games }

    public init(file: URL) {
        guard let data = try? Data(contentsOf: file),
              let doc = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let games = doc["games"] as? [[String: Any]] else { self.init(games: [:]); return }
        var index: [Int: Game] = [:]
        for g in games {
            guard let appid = g["appid"] as? Int else { continue }
            let reports = (g["reports"] as? [[Any]] ?? []).compactMap { r -> Report? in
                guard r.count == 3, let rating = r[0] as? Int else { return nil }
                return Report(rating: rating, engine: r[1] as? String, renderer: r[2] as? String)
            }
            index[appid] = Game(reports: reports, verifiedEngine: g["verifiedEngine"] as? String,
                                recipeEngine: g["recipeEngine"] as? String, launcherEngine: g["launcherEngine"] as? String)
        }
        self.init(games: index)
    }

    public subscript(appid: Int) -> Game? { byAppID[appid] }
}
