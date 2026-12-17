import Foundation

/// The anti-cheat list highball-db carries (db/anticheat.json, from Are We Anti-Cheat Yet?, MIT),
/// by Steam app id. Highball's own `macVerdict` says whether a game is blocked on a Mac.
public struct AnticheatDB: Sendable {
    public struct Row: Codable, Sendable, Equatable {
        public var title: String?
        public var anticheats: [String]?
        public var steam_appid: Int?
        public var macVerdict: String?
    }
    struct File: Codable { var games: [String: Row] }

    public let byAppID: [Int: Row]

    public init(rows: [Row]) {
        var index: [Int: Row] = [:]
        for row in rows { if let id = row.steam_appid { index[id] = row } }
        byAppID = index
    }

    public init(file: URL) {
        guard let data = try? Data(contentsOf: file), let decoded = try? JSONDecoder().decode(File.self, from: data) else {
            self.init(rows: []); return
        }
        self.init(rows: decoded.games.keys.sorted().compactMap { decoded.games[$0] })
    }

    public subscript(appid: Int) -> Row? { byAppID[appid] }
}

/// What the caller is told about a game before it offers Play: a verdict, the graphics mode a
/// launch would use, and when it cannot run, a short stable reason code the caller translates.
public struct CompatVerdict: Sendable, Equatable {
    public enum Verdict: String, Sendable { case verified, playable, untested, needsNewer = "needs-newer", blocked }
    public var appid: Int
    public var verdict: Verdict
    /// The renderer a launch uses (a raw value of `Renderer`).
    public var renderer: String
    /// `anticheat`, `publisher` or `d3d12`; nil when nothing stands in the way.
    public var reason: String?
    /// The anti-cheat systems the game carries, comma separated, or nil.
    public var anticheat: String?

    public var json: JSON {
        .object([("appid", .num(appid)), ("verdict", .string(verdict.rawValue)), ("renderer", .string(renderer)),
                 ("reason", .str(reason)), ("anticheat", .str(anticheat))])
    }
}

public enum EmbeddedCompat {
    /// The renderers that serve DirectX 12. D3DMetal is never available embedded; vkd3d-proton is
    /// not in the embedded engine. A row that names one of them is a DirectX 12 game.
    static let direct3D12Modes: Set<String> = ["d3dmetal", "vkd3d"]

    /// The verdict for one game. `available` lists the renderers the engine can run on this Mac,
    /// in preference order (`Embedded.rendererOrder`), `direct3D12` the one that serves DirectX 12
    /// without Apple's D3DMetal, when the engine has it (Mullion). `engineFamily` is the family of
    /// the engine the manifest ships (EngineFamily), `facts` what players and the database say.
    ///
    /// In this order:
    /// 1. blocked: a highball-db row marked blocked, highball-db's anti-cheat list, Obelisk's notes,
    ///    or Easy Anti-Cheat in the installed game unless a highball-db row says the game plays;
    /// 2. verified: the maintainers verified it on this engine family, with the renderer we use, and
    ///    that renderer is the row's own (`renderer`), not its fallback for an older macOS (`rendererBelow`);
    /// 3. needs-newer, `engine`: the launcher it needs asks for another engine family;
    /// 4. playable: a player rated it 4 or 5 on this engine family (a report naming no engine does not count) with a
    ///    renderer this engine has; the renderer is then one such player used;
    /// 5. needs-newer, `d3d12` (or untested on Mullion): known only through DirectX 12;
    /// 6. needs-newer, `engine`: its recipe or its verification is on another engine family;
    /// 7. needs-newer, `reports`: players tried it and none rated it above 2;
    /// 8. untested, on highball-db's renderer, else MetalSharp's route, else the default.
    public static func verdict(appid: Int, entry: GameDBEntry?, anticheat: AnticheatDB.Row?, available: [String],
                               direct3D12: String? = nil, rule: MetalSharpRules.Rule? = nil, obelisk: ObeliskBlocked.Row? = nil,
                               easyAntiCheat: Bool = false, facts: CompatFacts.Game? = nil, engineFamily: String? = nil,
                               macOSMajor: Int = Renderer.hostMacOSMajor) -> CompatVerdict {
        let rowPlays = entry.map { !$0.isBlocked } ?? false
        var names = (entry?.anticheat?.names ?? []) + (anticheat?.anticheats ?? []) + (obelisk?.anticheat.map { [$0] } ?? [])
        if easyAntiCheat { names.append("Easy Anti-Cheat") }
        var seen = Set<String>()
        let anticheatNames = names.filter { seen.insert($0.lowercased().replacingOccurrences(of: "-", with: " ")).inserted }
        let anticheatText = anticheatNames.isEmpty ? nil : anticheatNames.joined(separator: ", ")
        let fallback = available.first { $0 != "mullion" } ?? "wined3d"
        func result(_ v: CompatVerdict.Verdict, _ renderer: String, _ reason: String? = nil) -> CompatVerdict {
            CompatVerdict(appid: appid, verdict: v, renderer: renderer, reason: reason, anticheat: anticheatText)
        }

        // 1. Blocked first: nothing else matters for a game that cannot start on a Mac.
        let blockedByPublisher = entry?.status == "blocked-publisher"
        let blockedByAnticheat = entry?.status == "blocked-anticheat" || entry?.anticheat?.macVerdict == "blocked"
            || anticheat?.macVerdict == "blocked" || obelisk != nil || (easyAntiCheat && !rowPlays)
        if blockedByPublisher || blockedByAnticheat {
            return result(.blocked, fallback, blockedByPublisher && !blockedByAnticheat ? "publisher" : "anticheat")
        }
        // The route a launch would take: the row's renderer, else MetalSharp's.
        let wanted: String?
        if let fromRow = entry?.effectiveRenderer(osMajor: macOSMajor)?.rawValue { wanted = fromRow }
        else if let pipeline = rule?.pipeline {
            wanted = MetalSharpRules.direct3D12Pipelines.contains(pipeline) ? "d3dmetal" : MetalSharpRules.renderer(forPipeline: pipeline)
        } else { wanted = nil }
        let wantsDirect3D12 = wanted.map { direct3D12Modes.contains($0) } ?? false
        let planned = wanted.flatMap { available.contains($0) ? $0 : nil } ?? fallback
        let ours = { (family: String?) in family != nil && family == engineFamily }
        // Another engine only when both families are known: an unreadable manifest or an unrecognized id proves nothing.
        let otherEngine = { (family: String?) in family != nil && engineFamily != nil && family != engineFamily }

        // 2. Verified here: on this engine family, with the very renderer the launch uses, and that is
        //    the row's main one: `rendererBelow` is what the row calls choppy, never a verification.
        if entry?.status == "verified-local", ours(EngineFamily.of(entry?.verified?.engine) ?? facts?.verifiedEngine),
           let wanted, !wantsDirect3D12, wanted == planned, wanted == entry?.renderer?.rawValue {
            return result(.verified, planned)
        }
        // 3. A launcher that only works on another engine: everyone goes through it, so a player's
        //    report from a setup that got past it does not make a fresh one work.
        if otherEngine(facts?.launcherEngine) { return result(.needsNewer, planned, "engine") }
        // 4. Players: 4 or 5 on this family (a report naming no engine does not count), with a renderer this engine has.
        let good = (facts?.reports ?? []).filter { r in
            r.rating >= 4 && ours(r.engine) && r.renderer.map { available.contains($0) } == true
        }
        if !good.isEmpty {
            let used = good.compactMap(\.renderer)
            // The planned renderer when players used it, else the one they used most (ties: the
            // engine's order of preference).
            var renderer = planned
            if !(used.contains(planned) && !wantsDirect3D12) {
                var best = 0
                for r in available { let n = used.filter { $0 == r }.count; if n > best { best = n; renderer = r } }
            }
            return result(.playable, renderer)
        }
        // 5. Known only through DirectX 12.
        if wantsDirect3D12 {
            if let d3d12 = direct3D12, available.contains(d3d12) { return result(.untested, d3d12, "d3d12") }
            return result(.needsNewer, fallback, "d3d12")
        }
        // 6. The recipe or the verification is on another engine, and nothing shows it plays here.
        if otherEngine(facts?.recipeEngine) || otherEngine(EngineFamily.of(entry?.verified?.engine) ?? facts?.verifiedEngine) {
            return result(.needsNewer, planned, "engine")
        }
        // 7. Players tried it and nobody rated it above 2.
        if let reports = facts?.reports, !reports.isEmpty, reports.allSatisfy({ $0.rating <= 2 }) {
            return result(.needsNewer, planned, "reports")
        }
        // 8. Everything else.
        return result(.untested, planned)
    }
}

/// One game of the environment's Steam library, as `games` lists it.
public struct EmbeddedGame: Sendable, Equatable {
    public var appid: Int
    public var name: String
    public var sizeBytes: Int64
    public var ready: Bool
    public var updating: Bool
    public var bytesDownloaded: Int64?
    public var bytesToDownload: Int64?
    /// Unix seconds, nil when never played.
    public var lastPlayed: Int64?
    public var coverPath: String?
    public var compat: CompatVerdict

    public init(game: SteamGame, coverPath: String?, compat: CompatVerdict) {
        appid = game.appid; name = game.name; sizeBytes = game.sizeOnDisk; ready = game.isReady
        // Anything but "fully installed" (4) or "nothing recorded" (0) is Steam working on it.
        updating = !game.isReady && game.stateFlags != 0
        bytesDownloaded = game.bytesDownloaded; bytesToDownload = game.bytesToDownload
        lastPlayed = game.lastPlayed.map { Int64($0.timeIntervalSince1970) }
        self.coverPath = coverPath; self.compat = compat
    }

    public var json: JSON {
        .object([("appid", .num(appid)), ("name", .string(name)), ("sizeBytes", .int(sizeBytes)), ("ready", .bool(ready)),
                 ("updating", .bool(updating)), ("bytesDownloaded", .num(bytesDownloaded)), ("bytesToDownload", .num(bytesToDownload)),
                 ("lastPlayed", .num(lastPlayed)), ("coverPath", .str(coverPath)), ("compat", compat.json)])
    }

    /// Most recently played first; never-played games after them, by name.
    public static func sorted(_ games: [EmbeddedGame]) -> [EmbeddedGame] {
        games.filter { !Embedded.ignoredAppIDs.contains($0.appid) }.sorted { a, b in
            switch (a.lastPlayed, b.lastPlayed) {
            case let (x?, y?) where x != y: return x > y
            case (.some, nil): return true
            case (nil, .some): return false
            default:
                let order = a.name.localizedCaseInsensitiveCompare(b.name)
                return order == .orderedSame ? a.appid < b.appid : order == .orderedAscending
            }
        }
    }

    /// The game's portrait cover in Steam's own cache, nil when Steam has not fetched one. Steam
    /// keeps `librarycache/<appid>_library_600x900.jpg` in older clients and a folder per game
    /// (`librarycache/<appid>/…/library_600x900.jpg`) in newer ones; the header image is the fallback.
    public static func coverPath(steamRoot: URL, appid: Int) -> String? {
        let cache = steamRoot.appending(path: "appcache/librarycache", directoryHint: .isDirectory)
        let fm = FileManager.default
        for name in ["\(appid)_library_600x900.jpg", "\(appid)/library_600x900.jpg"] {
            let file = cache.appending(path: name)
            if fm.fileExists(atPath: file.path) { return file.path }
        }
        let folder = cache.appending(path: String(appid), directoryHint: .isDirectory)
        var header: String?
        if let walk = fm.enumerator(at: folder, includingPropertiesForKeys: nil) {
            for case let url as URL in walk where url.pathExtension.lowercased() == "jpg" {
                if url.lastPathComponent.hasPrefix("library_600x900") { return url.path }
                if header == nil, url.lastPathComponent.hasPrefix("header") { header = url.path }
            }
        }
        if let header { return header }
        let old = cache.appending(path: "\(appid)_header.jpg")
        return fm.fileExists(atPath: old.path) ? old.path : nil
    }
}
