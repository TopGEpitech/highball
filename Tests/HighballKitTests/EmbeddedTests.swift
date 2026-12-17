import XCTest
@testable import HighballKit

/// `highball embedded`: the NDJSON lines another program reads (docs/embedded.md).
final class EmbeddedEventTests: XCTestCase {
    func testProgressLeavesOutWhatIsNotKnown() {
        XCTAssertEqual(EmbeddedEvent.progress(step: "download", component: "wine", bytes: 123, total: 456).encoded,
                       #"{"event":"progress","step":"download","component":"wine","bytes":123,"total":456}"#)
        XCTAssertEqual(EmbeddedEvent.progress(step: "prefix").encoded, #"{"event":"progress","step":"prefix"}"#,
                       "bytes and total are absent, not null, when unknown")
        XCTAssertEqual(EmbeddedEvent.progress(step: "steam-update", bytes: 5, total: 0).encoded,
                       #"{"event":"progress","step":"steam-update","bytes":5}"#, "a zero total is unknown")
    }

    func testResultLines() {
        XCTAssertEqual(EmbeddedEvent.ok(.object([("pid", 42)])).encoded, #"{"event":"result","ok":true,"data":{"pid":42}}"#)
        XCTAssertEqual(EmbeddedEvent.failure(EmbeddedError(.steamMissing, "no Steam")).encoded,
                       #"{"event":"result","ok":false,"error":{"code":"steam-missing","message":"no Steam"}}"#)
        XCTAssertEqual(EmbeddedEvent.state("running", [("pids", .array([1, 2])), ("renderer", "dxmt")]).encoded,
                       #"{"event":"state","state":"running","pids":[1,2],"renderer":"dxmt"}"#)
    }

    func testStringsAreEscapedOntoOneLine() {
        let line = JSON.object([("s", .string("a \"b\"\\\n\tc\u{1}\u{2028}é"))]).encoded
        XCTAssertEqual(line, #"{"s":"a \"b\"\\\n\tc\u0001\u2028é"}"#)
        XCTAssertFalse(line.contains("\n"))
        let decoded = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: String]
        XCTAssertEqual(decoded?["s"], "a \"b\"\\\n\tc\u{1}\u{2028}é")
    }

    func testNullAndNestedValues() {
        let value = JSON.object([("a", .null), ("b", .num(nil as Int64?)), ("c", .str(nil)), ("d", .array([true, false])), ("e", .str("x"))])
        XCTAssertEqual(value.encoded, #"{"a":null,"b":null,"c":null,"d":[true,false],"e":"x"}"#)
        XCTAssertEqual(value.setting("a", 1).encoded, #"{"a":1,"b":null,"c":null,"d":[true,false],"e":"x"}"#)
    }

    func testOnlyOneResultIsWritten() {
        let out = EmbeddedOutput(capturing: true)
        out.progress("launch", component: "Portal 2")
        out.emit(EmbeddedEvent.ok(.object([])))
        out.emit(EmbeddedEvent.failure(EmbeddedError(.cancelled, "late")))
        out.progress("launch")
        XCTAssertEqual(out.lines, [#"{"event":"progress","step":"launch","component":"Portal 2"}"#, #"{"event":"result","ok":true,"data":{}}"#])
        XCTAssertTrue(out.finished)
    }

    func testErrorsMapToTheContractsCodes() {
        XCTAssertEqual(EmbeddedError.classify(CancellationError()).code, .cancelled)
        XCTAssertEqual(EmbeddedError.classify(URLError(.cancelled)).code, .cancelled)
        XCTAssertEqual(EmbeddedError.classify(URLError(.notConnectedToInternet)).code, .network)
        XCTAssertEqual(EmbeddedError.classify(HighballError.checksumMismatch(file: "a", expected: "b", actual: "c")).code, .checksum)
        XCTAssertEqual(EmbeddedError.classify(HighballError.invalid("HTTP 404 for https://x/y")).code, .network)
        XCTAssertEqual(EmbeddedError.classify(NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC))).code, .diskFull)
        XCTAssertEqual(EmbeddedError.classify(NSError(domain: NSCocoaErrorDomain, code: NSFileWriteOutOfSpaceError)).code, .diskFull)
        XCTAssertEqual(EmbeddedError.classify(EmbeddedError(.gameBlocked, "x")).code, .gameBlocked)
        XCTAssertEqual(EmbeddedError.classify(HighballError.failed("something")).code, .internal)
        XCTAssertEqual(Set(EmbeddedError.Code.allCases.map(\.rawValue)), [
            "rosetta-missing", "macos-too-old", "disk-full", "network", "checksum", "engine-missing", "bottle-missing",
            "steam-missing", "steam-hung", "steam-not-logged-in", "game-not-installed", "game-blocked", "game-exited-early",
            "cancelled", "internal"])
    }
}

final class EmbeddedCompatTests: XCTestCase {
    private func row(_ status: String, renderer: Renderer? = nil, anticheat: GameDBEntry.AnticheatInfo? = nil,
                     rendererMinMacOS: String? = nil, rendererBelow: Renderer? = nil, verifiedOn engine: String? = nil) -> GameDBEntry {
        var json: [String: Any] = ["id": "g", "title": "G", "steam_appid": 1, "status": status]
        if let engine { json["verified"] = ["engine": engine] }
        if let renderer { json["renderer"] = renderer.rawValue }
        if let rendererMinMacOS { json["rendererMinMacOS"] = rendererMinMacOS }
        if let rendererBelow { json["rendererBelow"] = rendererBelow.rawValue }
        var entry = try! JSONDecoder().decode(GameDBEntry.self, from: JSONSerialization.data(withJSONObject: json))
        entry.anticheat = anticheat
        return entry
    }
    private let all = ["dxmt", "dxvk", "wined3d"]

    func testAGameTheDatabaseDoesNotKnowIsUntestedOnTheDefaultMode() {
        let v = EmbeddedCompat.verdict(appid: 9, entry: nil, anticheat: nil, available: all)
        XCTAssertEqual(v, CompatVerdict(appid: 9, verdict: .untested, renderer: "dxmt", reason: nil, anticheat: nil))
        XCTAssertEqual(v.json.encoded, #"{"appid":9,"verdict":"untested","renderer":"dxmt","reason":null,"anticheat":null}"#)
    }

    private let ours = "x64-sikarugir10.0_6"
    private func good(_ renderer: String?, _ engine: String? = "x64-sikarugir10.0_6", rating: Int = 5) -> CompatFacts.Report {
        CompatFacts.Report(rating: rating, engine: engine, renderer: renderer)
    }

    func testVerifiedAndPlayableKeepTheRowsMode() {
        let verified = EmbeddedCompat.verdict(appid: 1, entry: row("verified-local", renderer: .dxvk, verifiedOn: "x64-sikarugir10.0_6-r21"),
                                              anticheat: nil, available: all, engineFamily: ours)
        XCTAssertEqual(verified, CompatVerdict(appid: 1, verdict: .verified, renderer: "dxvk", reason: nil, anticheat: nil))
        let community = EmbeddedCompat.verdict(appid: 1, entry: row("community", renderer: .wined3d), anticheat: nil, available: all,
                                               facts: .init(reports: [good("wined3d")]), engineFamily: ours)
        XCTAssertEqual(community.verdict, .playable)
        XCTAssertEqual(community.renderer, "wined3d")
        XCTAssertEqual(EmbeddedCompat.verdict(appid: 1, entry: row("reported-upstream"), anticheat: nil, available: all).renderer, "dxmt",
                       "no mode on the row: the default")
    }

    func testAModeThisMacCannotRunFallsBack() {
        // DXMT needs macOS 15: on 14 the engine offers DXVK first.
        let v = EmbeddedCompat.verdict(appid: 1, entry: row("community", renderer: .dxmt), anticheat: nil, available: ["dxvk", "wined3d"])
        XCTAssertEqual(v.renderer, "dxvk")
        XCTAssertEqual(v.verdict, .untested, "no player rated it on what this Mac can run")
        let gated = EmbeddedCompat.verdict(appid: 1, entry: row("community", renderer: .dxmt, rendererMinMacOS: "15.0", rendererBelow: .wined3d),
                                           anticheat: nil, available: all, macOSMajor: 14)
        XCTAssertEqual(gated.renderer, "wined3d", "the row's own rule for older macOS applies")
    }

    func testADirectX12OnlyGameNeedsNewerWithoutTheNonAppleOverlay() {
        let d3dmetal = EmbeddedCompat.verdict(appid: 1, entry: row("verified-local", renderer: .d3dmetal), anticheat: nil, available: all, direct3D12: "mullion")
        XCTAssertEqual(d3dmetal, CompatVerdict(appid: 1, verdict: .needsNewer, renderer: "dxmt", reason: "d3d12", anticheat: nil),
                       "never a silent launch on D3DMetal: a clear verdict and the best mode there is")
        XCTAssertEqual(EmbeddedCompat.verdict(appid: 1, entry: row("community", renderer: .vkd3d), anticheat: nil, available: all).verdict, .needsNewer)
        let mullion = EmbeddedCompat.verdict(appid: 1, entry: row("community", renderer: .d3dmetal), anticheat: nil,
                                             available: ["dxmt", "dxvk", "mullion", "wined3d"], direct3D12: "mullion")
        XCTAssertEqual(mullion, CompatVerdict(appid: 1, verdict: .untested, renderer: "mullion", reason: "d3d12", anticheat: nil))
        let noD3D12 = EmbeddedCompat.verdict(appid: 1, entry: nil, anticheat: nil, available: ["dxmt", "dxvk", "mullion", "wined3d"])
        XCTAssertEqual(noD3D12.renderer, "dxmt", "the DirectX 12 overlay is never a default")
    }

    func testBlockedGames() {
        let ac = GameDBEntry.AnticheatInfo(names: ["Easy Anti-Cheat"], macVerdict: "blocked", note: nil)
        XCTAssertEqual(EmbeddedCompat.verdict(appid: 1, entry: row("blocked-anticheat", anticheat: ac), anticheat: nil, available: all),
                       CompatVerdict(appid: 1, verdict: .blocked, renderer: "dxmt", reason: "anticheat", anticheat: "Easy Anti-Cheat"))
        XCTAssertEqual(EmbeddedCompat.verdict(appid: 1, entry: row("blocked-publisher"), anticheat: nil, available: all).reason, "publisher")
        let list = AnticheatDB.Row(title: "X", anticheats: ["EA anticheat", "Easy Anti-Cheat"], steam_appid: 5, macVerdict: "blocked")
        let fromList = EmbeddedCompat.verdict(appid: 5, entry: nil, anticheat: list, available: all)
        XCTAssertEqual(fromList.verdict, .blocked, "the anti-cheat list blocks a game the rows do not know")
        XCTAssertEqual(fromList.anticheat, "EA anticheat, Easy Anti-Cheat")
        let warning = AnticheatDB.Row(title: "Y", anticheats: ["Easy Anti-Cheat"], steam_appid: 6, macVerdict: "warning")
        let warned = EmbeddedCompat.verdict(appid: 6, entry: row("community", anticheat: GameDBEntry.AnticheatInfo(names: ["easy anti-cheat"], macVerdict: "warning", note: nil)),
                                            anticheat: warning, available: all)
        XCTAssertEqual(warned.verdict, .untested, "a warning names the anti-cheat without blocking")
        XCTAssertNil(warned.reason)
        XCTAssertEqual(warned.anticheat, "easy anti-cheat", "the same system is named once")
    }

    func testTheAnticheatListIsReadByAppID() throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "ac-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        try Data(#"{"source":"x","games":{"a":{"title":"A","anticheats":["BattlEye"],"steam_appid":7,"macVerdict":"blocked"},"b":{"title":"B","anticheats":[],"steam_appid":null}}}"#.utf8).write(to: file)
        let db = AnticheatDB(file: file)
        XCTAssertEqual(db[7]?.anticheats, ["BattlEye"])
        XCTAssertEqual(db.byAppID.count, 1)
        XCTAssertEqual(AnticheatDB(file: file.appending(path: "missing")).byAppID.count, 0)
    }
}

final class EmbeddedGamesTests: XCTestCase {
    private func game(_ appid: Int, _ name: String, played: TimeInterval?, flags: Int = 4) -> EmbeddedGame {
        let g = SteamGame(appid: appid, name: name, installdir: name, sizeOnDisk: 10, stateFlags: flags,
                          lastPlayed: played.map { Date(timeIntervalSince1970: $0) }, bytesDownloaded: 3, bytesToDownload: 9)
        return EmbeddedGame(game: g, coverPath: nil, compat: CompatVerdict(appid: appid, verdict: .untested, renderer: "dxmt", reason: nil, anticheat: nil))
    }

    func testMostRecentlyPlayedFirstThenNeverPlayedByName() {
        let sorted = EmbeddedGame.sorted([game(1, "zeta", played: nil), game(2, "Alpha", played: 100), game(3, "beta", played: nil),
                                          game(4, "Gamma", played: 300), game(228980, "Steamworks Common Redistributables", played: 999)])
        XCTAssertEqual(sorted.map(\.appid), [4, 2, 3, 1], "228980 is not a game")
    }

    func testStateAndJSON() {
        let ready = game(620, "Portal 2", played: 1_765_000_000)
        XCTAssertTrue(ready.ready); XCTAssertFalse(ready.updating)
        let updating = game(10, "Half", played: nil, flags: 1026)
        XCTAssertFalse(updating.ready); XCTAssertTrue(updating.updating)
        XCTAssertEqual(ready.json.encoded,
                       #"{"appid":620,"name":"Portal 2","sizeBytes":10,"ready":true,"updating":false,"bytesDownloaded":3,"bytesToDownload":9,"lastPlayed":1765000000,"coverPath":null,"compat":{"appid":620,"verdict":"untested","renderer":"dxmt","reason":null,"anticheat":null}}"#)
    }

    func testACFByteCountersAreRead() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "acf-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let acf = dir.appending(path: "appmanifest_620.acf")
        try Data("\"AppState\"\n{\n\t\"appid\"\t\t\"620\"\n\t\"name\"\t\t\"Portal 2\"\n\t\"StateFlags\"\t\t\"1026\"\n\t\"BytesToDownload\"\t\t\"1000\"\n\t\"BytesDownloaded\"\t\t\"250\"\n}\n".utf8).write(to: acf)
        let g = try XCTUnwrap(SteamLibrary.parseManifest(acf))
        XCTAssertEqual(g.bytesDownloaded, 250)
        XCTAssertEqual(g.bytesToDownload, 1000)
    }

    func testCoverPathPrefersThePortraitInEitherLayout() throws {
        // Resolved first: the temporary folder is reached through the /var link, and the folder
        // walk reports /private/var.
        let root = FileManager.default.temporaryDirectory.appending(path: "steam-\(UUID().uuidString)").resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = root.appending(path: "appcache/librarycache")
        try FileManager.default.createDirectory(at: cache.appending(path: "620/abc"), withIntermediateDirectories: true)
        let real = { (p: String?) in p.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path } }
        XCTAssertNil(EmbeddedGame.coverPath(steamRoot: root, appid: 620))
        try Data().write(to: cache.appending(path: "620/abc/header.jpg"))
        XCTAssertEqual(real(EmbeddedGame.coverPath(steamRoot: root, appid: 620)), cache.appending(path: "620/abc/header.jpg").path)
        try Data().write(to: cache.appending(path: "620/abc/library_600x900.jpg"))
        XCTAssertEqual(real(EmbeddedGame.coverPath(steamRoot: root, appid: 620)), cache.appending(path: "620/abc/library_600x900.jpg").path)
        try Data().write(to: cache.appending(path: "730_library_600x900.jpg"))
        XCTAssertEqual(real(EmbeddedGame.coverPath(steamRoot: root, appid: 730)), cache.appending(path: "730_library_600x900.jpg").path)
    }
}

final class EmbeddedSteamTests: XCTestCase {
    func testBootstrapProgress() {
        let running = """
        [2026-12-17 10:00:00] Startup - updater built Nov 26 2025 21:47:51\r
        [2026-12-17 10:00:01] Checking for update on startup\r
        [2026-12-17 10:00:02] Downloading update (0 of 254,000 KB)...\r
        [2026-12-17 10:01:00] Downloading update (12,345 of 254,000 KB)...\r
        """
        XCTAssertEqual(SteamBootstrap.progress(log: running), SteamBootstrap.Progress(complete: false, inProgress: true, bytes: 12_345 * 1024, total: 254_000 * 1024))
        let done = running + "\n[2026-12-17 10:05:00] Extracting package...\r\n[2026-12-17 10:06:00] Update complete, launching...\r\n"
        let p = SteamBootstrap.progress(log: done)
        XCTAssertTrue(p.complete); XCTAssertFalse(p.inProgress)
        let next = done + "[2026-12-18 10:00:00] Startup - updater built Nov 26 2025\r\n[2026-12-18 10:00:01] Downloading manifest: client\r\n"
        XCTAssertEqual(SteamBootstrap.progress(log: next), SteamBootstrap.Progress(complete: false, inProgress: true, bytes: nil, total: nil),
                       "only the newest run counts")
        XCTAssertEqual(SteamBootstrap.progress(log: ""), SteamBootstrap.Progress(complete: false, inProgress: false, bytes: nil, total: nil))
    }

    func testLaunchPlanFollowsTheRowThenTheCaller() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "plan-\(UUID().uuidString)")
        var settings = BottleSettings(name: "Steam", engineID: "e")
        settings.renderer = .dxmt
        let bottle = Bottle(url: url, settings: settings)
        let game = SteamGame(appid: 620, name: "Portal 2", installdir: "Portal 2", sizeOnDisk: 0, stateFlags: 4, lastPlayed: nil)
        let entry = try JSONDecoder().decode(GameDBEntry.self, from: Data(#"{"id":"portal-2","title":"Portal 2","steam_appid":620,"status":"verified-local","renderer":"dxvk","launchArgs":["-windowed"]}"#.utf8))
        let plan = SteamLaunchPlan(game: game, bottle: bottle, entry: entry, playerArguments: ["-novid"], osMajor: 15)
        XCTAssertEqual(plan.renderer, .dxvk)
        XCTAssertEqual(plan.steamArguments(appid: 620), ["-silent", "-applaunch", "620", "-windowed", "-novid"])
        XCTAssertEqual(plan.markers, ["steamapps/common/Portal 2/", "steamapps\\common\\Portal 2\\"])
        XCTAssertEqual(SteamLaunchPlan(game: game, bottle: bottle, entry: entry, preferred: .wined3d).renderer, .wined3d)
        var explicit = bottle
        explicit.settings.rendererExplicit = true
        XCTAssertNil(SteamLaunchPlan(game: game, bottle: explicit, entry: entry).renderer, "the environment's own choice stands")
    }
}

/// Apple's D3DMetal never reaches the disk in embedded mode: the manifest's runtime component
/// excludes it, and extraction honours the exclusion.
final class EmbeddedManifestTests: XCTestCase {
    private var repo: URL { URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent() }

    func testTheEmbeddedManifestCarriesNoD3DMetal() throws {
        let m = try EngineManifest.load(from: repo.appending(path: "embedded/engine-manifest.json"))
        try m.validate()
        XCTAssertNil(m.components["d3dmetal-tsshim"])
        XCTAssertEqual(m.components["runtime"]?.exclude, ["renderer/d3dmetal", "renderer/apple_gptk"])
        XCTAssertEqual(m.components["runtime"]?.archiveExcludes, ["Template-1.0.11.app/Contents/Frameworks/renderer/d3dmetal",
                                                                  "Template-1.0.11.app/Contents/Frameworks/renderer/apple_gptk"])
        XCTAssertTrue(m.components["dxmt"]?.license?.hasPrefix("LGPL-2.1") == true, "DXMT's fork is LGPL-2.1, not MIT")
        XCTAssertNil(m.licenses?["apple-gptk-license-2023-08-17"])
        let spike = try EngineManifest.load(from: repo.appending(path: "spike/engine-manifest.json"))
        for (name, c) in m.components where spike.components[name] != nil {
            XCTAssertEqual(c.sha256, spike.components[name]?.sha256, "\(name): the same archive as upstream")
        }
        let mullion = try XCTUnwrap(m.components["mullion"])
        XCTAssertTrue(mullion.isOptional)
        XCTAssertEqual(mullion.sha256.prefix(8), "7837bc7c")
        XCTAssertEqual(mullion.size, 43_757_482)
        XCTAssertTrue(mullion.license?.hasPrefix("LGPL-2.1") == true)
        let raw = try JSONSerialization.jsonObject(with: Data(contentsOf: repo.appending(path: "embedded/engine-manifest.json"))) as? [String: Any]
        let components = raw?["components"] as? [String: [String: Any]]
        XCTAssertEqual(components?["mullion"]?["experimental"] as? Bool, true, "marked experimental: never run by this project")
    }

    func testExcludePathsMustBePlainAndInsideAnArchive() throws {
        var m = try EngineManifest.load(from: repo.appending(path: "embedded/engine-manifest.json"))
        m.components["runtime"]?.exclude = ["../escape"]
        XCTAssertThrowsError(try m.validate())
        m.components["runtime"]?.exclude = ["renderer/*"]
        XCTAssertThrowsError(try m.validate())
        m.components["runtime"]?.exclude = nil
        m.components["winetricks"]?.exclude = ["x"]
        XCTAssertThrowsError(try m.validate(), "a plain file has nothing to exclude")
    }

    func testExtractionNeverWritesExcludedPaths() throws {
        let fm = FileManager.default
        let work = fm.temporaryDirectory.appending(path: "exclude-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: work) }
        let src = work.appending(path: "src")
        let fw = src.appending(path: "T.app/Contents/Frameworks")
        try fm.createDirectory(at: fw.appending(path: "renderer/d3dmetal/external"), withIntermediateDirectories: true)
        try fm.createDirectory(at: fw.appending(path: "renderer/dxmt/wine"), withIntermediateDirectories: true)
        try Data("apple".utf8).write(to: fw.appending(path: "renderer/d3dmetal/external/libd3dshared.dylib"))
        try Data("dxmt".utf8).write(to: fw.appending(path: "renderer/dxmt/wine/d3d11.dll"))
        try fm.createSymbolicLink(atPath: fw.appending(path: "renderer/apple_gptk").path, withDestinationPath: "d3dmetal")
        let archive = work.appending(path: "t.tar.xz")
        try Shell.run("/usr/bin/tar", ["-cJf", archive.path, "-C", src.path, "T.app"])
        let component = EngineManifest.Component(kind: "frameworks", url: archive, sha256: String(repeating: "0", count: 64), size: nil,
                                                 license: nil, optional: nil, acceptance: nil,
                                                 extract: .init(subpath: "T.app/Contents/Frameworks", strip: nil, into: "frameworks"),
                                                 note: nil, version: nil, exclude: ["renderer/d3dmetal", "renderer/apple_gptk"])
        let root = work.appending(path: "engine")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        try EngineStore(paths: HighballPaths(home: work.appending(path: "home"))).extract(archive, component: component, name: "runtime", into: root)
        XCTAssertTrue(fm.fileExists(atPath: root.appending(path: "frameworks/renderer/dxmt/wine/d3d11.dll").path))
        XCTAssertFalse(fm.fileExists(atPath: root.appending(path: "frameworks/renderer/d3dmetal").path))
        XCTAssertNil(try? fm.destinationOfSymbolicLink(atPath: root.appending(path: "frameworks/renderer/apple_gptk").path))
        let all = fm.enumerator(atPath: root.path)?.allObjects as? [String] ?? []
        XCTAssertFalse(all.contains { $0.lowercased().contains("d3dmetal") || $0.contains("libd3dshared") || $0.contains("apple_gptk") }, "\(all)")
    }
}

/// The other compatibility sources and the order they count in (embedded/THIRD_PARTY.md).
final class EmbeddedSourcesTests: XCTestCase {
    private var repo: URL { URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent() }
    private let all = ["dxmt", "dxvk", "wined3d"]
    private func row(_ status: String, renderer: Renderer? = nil) -> GameDBEntry {
        var json: [String: Any] = ["id": "g", "title": "G", "steam_appid": 1, "status": status]
        if let renderer { json["renderer"] = renderer.rawValue }
        return try! JSONDecoder().decode(GameDBEntry.self, from: JSONSerialization.data(withJSONObject: json))
    }

    func testMetalSharpTableIsRead() throws {
        let text = """
        # comment
        [rule_set]
        build = "regular"

        [overrides.105600]
        pipeline = "dxmt"
        name = "Terraria"

        [overrides.312520]
        name = "Rain World"
        pipeline = "dxmt_32" # trailing comment

        [overrides.312520.dependencies]
        components = ["vcrun2019"]
        pipeline = "ignored"

        [overrides.9]
        name = "No route"
        """
        let rules = MetalSharpRules.parse(text)
        XCTAssertEqual(rules[105600], MetalSharpRules.Rule(pipeline: "dxmt", name: "Terraria"))
        XCTAssertEqual(rules[312520], MetalSharpRules.Rule(pipeline: "dxmt_32", name: "Rain World"), "a nested table is not the game's")
        XCTAssertNil(rules[9])
        let shipped = MetalSharpRules(file: repo.appending(path: "embedded/third-party/metalsharp/mtsp-rules.toml"))
        XCTAssertEqual(shipped.byAppID.count, 717)
        XCTAssertEqual(Set(shipped.byAppID.values.map(\.pipeline)), ["dxmt", "dxmt_32", "d3d9", "wine_bare", "d3dmetal", "vkd3d"])
    }

    func testMetalSharpRoutesMapToHighballRenderers() {
        XCTAssertEqual(MetalSharpRules.renderer(forPipeline: "dxmt"), "dxmt")
        XCTAssertEqual(MetalSharpRules.renderer(forPipeline: "dxmt_32"), "dxmt")
        XCTAssertEqual(MetalSharpRules.renderer(forPipeline: "d3d9"), "dxvk")
        XCTAssertEqual(MetalSharpRules.renderer(forPipeline: "wine_bare"), "wined3d")
        XCTAssertNil(MetalSharpRules.renderer(forPipeline: "d3dmetal"))
    }

    func testHighballDBComesBeforeMetalSharp() {
        let d3d9 = MetalSharpRules.Rule(pipeline: "d3d9", name: nil)
        XCTAssertEqual(EmbeddedCompat.verdict(appid: 1, entry: row("community", renderer: .wined3d), anticheat: nil, available: all, rule: d3d9).renderer,
                       "wined3d", "the row's renderer wins")
        let onlyRule = EmbeddedCompat.verdict(appid: 1, entry: nil, anticheat: nil, available: all, rule: d3d9)
        XCTAssertEqual(onlyRule, CompatVerdict(appid: 1, verdict: .untested, renderer: "dxvk", reason: nil, anticheat: nil),
                       "MetalSharp gives the route, not a verdict")
        XCTAssertEqual(EmbeddedCompat.verdict(appid: 1, entry: row("community"), anticheat: nil, available: all, rule: d3d9,
                                              facts: .init(reports: [.init(rating: 5, engine: "x64-sikarugir10.0_6", renderer: "dxvk")]), engineFamily: "x64-sikarugir10.0_6"),
                       CompatVerdict(appid: 1, verdict: .playable, renderer: "dxvk", reason: nil, anticheat: nil),
                       "a row without a renderer takes MetalSharp's route")
        let d3d12 = MetalSharpRules.Rule(pipeline: "vkd3d", name: nil)
        XCTAssertEqual(EmbeddedCompat.verdict(appid: 1, entry: nil, anticheat: nil, available: all, direct3D12: "mullion", rule: d3d12).verdict, .needsNewer)
        XCTAssertEqual(EmbeddedCompat.verdict(appid: 1, entry: nil, anticheat: nil, available: all + ["mullion"], direct3D12: "mullion", rule: d3d12),
                       CompatVerdict(appid: 1, verdict: .untested, renderer: "mullion", reason: "d3d12", anticheat: nil))
    }

    func testObeliskAndEasyAntiCheatBlock() {
        let ob = ObeliskBlocked.Row(steam_appid: 578080, name: "PUBG", anticheat: "BattlEye")
        XCTAssertEqual(EmbeddedCompat.verdict(appid: 578080, entry: row("community"), anticheat: nil, available: all, obelisk: ob),
                       CompatVerdict(appid: 578080, verdict: .blocked, renderer: "dxmt", reason: "anticheat", anticheat: "BattlEye"),
                       "Obelisk's list blocks even a row that says it plays")
        XCTAssertEqual(EmbeddedCompat.verdict(appid: 2, entry: nil, anticheat: nil, available: all, easyAntiCheat: true),
                       CompatVerdict(appid: 2, verdict: .blocked, renderer: "dxmt", reason: "anticheat", anticheat: "Easy Anti-Cheat"))
        let plays = EmbeddedCompat.verdict(appid: 2, entry: row("community", renderer: .dxvk), anticheat: nil, available: all, easyAntiCheat: true)
        XCTAssertNotEqual(plays.verdict, .blocked, "highball-db saying the game plays beats the files on disk")
        XCTAssertEqual(plays.anticheat, "Easy Anti-Cheat", "and the anti-cheat is still named")
        XCTAssertEqual(EmbeddedCompat.verdict(appid: 2, entry: row("blocked-publisher"), anticheat: nil, available: all,
                                              rule: MetalSharpRules.Rule(pipeline: "dxmt", name: nil)).verdict, .blocked)
        let shipped = ObeliskBlocked(file: repo.appending(path: "embedded/third-party/obelisk/blocked.json"))
        XCTAssertEqual(shipped[578080]?.anticheat, "BattlEye")
        XCTAssertNil(shipped[440], "Team Fortress 2 runs offline: not blocked")
        XCTAssertEqual(shipped.byAppID.count, 10)
    }

    private func bootstrapper(_ url: URL, description: String = "Easy Anti-Cheat Bootstrapper (EOS)") throws {
        var data = Data([0x4D, 0x5A]) + Data(count: 200)
        data += Data(description.utf16.flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] }) + Data(count: 10)
        try data.write(to: url)
    }

    func testEasyAntiCheatIsFoundTheWayObeliskFindsIt() throws {
        let fm = FileManager.default
        let game = fm.temporaryDirectory.appending(path: "eac-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: game) }
        let bin = game.appending(path: "Binaries/Win64")
        try fm.createDirectory(at: bin.appending(path: "easyanticheat"), withIntermediateDirectories: true)
        XCTAssertNil(EasyAntiCheatScan.bootstrapper(in: game))
        try bootstrapper(bin.appending(path: "Game_EAC.exe"))
        try Data([0x4D, 0x5A, 0, 0]).write(to: bin.appending(path: "Game.exe"))
        XCTAssertNil(EasyAntiCheatScan.bootstrapper(in: game), "no settings naming a program: not the anti-cheat")
        // A byte order mark and single backslashes, as ELDEN RING's and Halo Infinite's settings have.
        try Data([0xEF, 0xBB, 0xBF] + Array(#"{"productid":"x","executable":"game\bin\Game.exe"}"#.utf8))
            .write(to: bin.appending(path: "easyanticheat/settings.json"))
        XCTAssertEqual(EasyAntiCheatScan.bootstrapper(in: game), "Binaries/Win64/Game_EAC.exe")
        try Data(#"{"executable":"../../outside.exe"}"#.utf8).write(to: bin.appending(path: "easyanticheat/settings.json"))
        XCTAssertNil(EasyAntiCheatScan.bootstrapper(in: game), "a program outside the folder is refused")
    }

    func testEasyAntiCheatSearchStopsTwoFoldersDownAndSkipsLinks() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: "eac-deep-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: root) }
        let deep = root.appending(path: "game/a/b/c")
        try fm.createDirectory(at: deep.appending(path: "EasyAntiCheat"), withIntermediateDirectories: true)
        try bootstrapper(deep.appending(path: "start_protected_game.exe"))
        try Data(#"{"executable":"Game.exe"}"#.utf8).write(to: deep.appending(path: "EasyAntiCheat/Settings.json"))
        XCTAssertNil(EasyAntiCheatScan.bootstrapper(in: root.appending(path: "game")), "three folders down is not looked into")
        XCTAssertEqual(EasyAntiCheatScan.bootstrapper(in: root.appending(path: "game/a")), "b/c/start_protected_game.exe")
        let linked = root.appending(path: "linked")
        try fm.createDirectory(at: linked, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: linked.appending(path: "x"), withDestinationURL: deep)
        XCTAssertNil(EasyAntiCheatScan.bootstrapper(in: linked), "links are not followed")
        try bootstrapper(deep.appending(path: "start_protected_game.exe"), description: "Some Launcher")
        XCTAssertNil(EasyAntiCheatScan.bootstrapper(in: root.appending(path: "game/a")), "told by its description, not its name")
    }

    func testMullionIsAnOverlayLikeDXMT() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: "mullion-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: root) }
        let engine = InstalledEngine(manifest: EngineManifest(id: "t", displayName: "t", arch: "x86_64", minMacOS: "14.0", components: [:]), root: root)
        XCTAssertEqual(Renderer.mullion.availability(in: engine), .notShipped)
        try fm.createDirectory(at: root.appending(path: "renderers/mullion/wine/x86_64-windows"), withIntermediateDirectories: true)
        XCTAssertEqual(Renderer.mullion.availability(in: engine, macOSMajor: 15), .available)
        XCTAssertEqual(Renderer.mullion.availability(in: engine, macOSMajor: 14), .needsMacOS(15))
        let env = try Renderer.mullion.environment(engine: engine)
        XCTAssertEqual(env["WINEDLLPATH_PREPEND"], root.appending(path: "renderers/mullion").appending(path: "wine").path)
        XCTAssertEqual(env["WINEDLLOVERRIDES+"], "dxgi,d3d10core,d3d11,d3d12,d3d12core=n,b")
        XCTAssertTrue(Renderer.mullion.servesDirect3D12)
        XCTAssertEqual(SteamRestart.rendererName(ofLive: ["WINEDLLPATH_PREPEND": "/e/renderers/mullion/wine"]), "mullion")
    }
}

/// What the commands that need Steam read, on folders and processes made up for the test: no
/// Steam client and no game ever runs here.
final class EmbeddedSteamFolderTests: XCTestCase {
    private let fm = FileManager.default

    private func steamRoot() throws -> (bottle: URL, root: URL) {
        let bottle = fm.temporaryDirectory.appending(path: "steam-bottle-\(UUID().uuidString)")
        let root = bottle.appending(path: "drive_c/Program Files (x86)/Steam")
        try fm.createDirectory(at: root.appending(path: "steamapps/common"), withIntermediateDirectories: true)
        try fm.createDirectory(at: root.appending(path: "logs"), withIntermediateDirectories: true)
        return (bottle, root)
    }

    private func acf(_ appid: Int, _ name: String, flags: Int, played: Int, in steamapps: URL) throws {
        let text = "\"AppState\"\n{\n\t\"appid\"\t\t\"\(appid)\"\n\t\"name\"\t\t\"\(name)\"\n\t\"StateFlags\"\t\t\"\(flags)\"\n\t\"installdir\"\t\t\"\(name)\"\n\t\"LastPlayed\"\t\t\"\(played)\"\n\t\"SizeOnDisk\"\t\t\"1000\"\n}\n"
        try fm.createDirectory(at: steamapps, withIntermediateDirectories: true)
        try Data(text.utf8).write(to: steamapps.appending(path: "appmanifest_\(appid).acf"))
    }

    func testGamesComeFromEveryLibraryFolderAndAreSorted() throws {
        let (bottle, root) = try steamRoot()
        defer { try? fm.removeItem(at: bottle) }
        try acf(620, "Portal 2", flags: 4, played: 1_700_000_000, in: root.appending(path: "steamapps"))
        try acf(228980, "Steamworks Common Redistributables", flags: 4, played: 1_800_000_000, in: root.appending(path: "steamapps"))
        // A second library on drive D:, which the environment maps to another folder.
        let second = bottle.appending(path: "otherlib")
        try acf(70, "Half-Life", flags: 1026, played: 0, in: second.appending(path: "steamapps"))
        try acf(400, "Portal", flags: 4, played: 1_750_000_000, in: second.appending(path: "steamapps"))
        try fm.createDirectory(at: bottle.appending(path: "dosdevices"), withIntermediateDirectories: true)
        try fm.createSymbolicLink(atPath: bottle.appending(path: "dosdevices/d:").path, withDestinationPath: second.path)
        try Data("\"libraryfolders\"\n{\n\t\"0\"\n\t{\n\t\t\"path\"\t\t\"C:\\\\Program Files (x86)\\\\Steam\"\n\t}\n\t\"1\"\n\t{\n\t\t\"path\"\t\t\"D:\\\\\"\n\t}\n}\n".utf8)
            .write(to: root.appending(path: "steamapps/libraryfolders.vdf"))
        let games = SteamLibrary.games(steamRoot: root, bottleURL: bottle)
        let listed = EmbeddedGame.sorted(games.map { EmbeddedGame(game: $0, coverPath: nil, compat: CompatVerdict(appid: $0.appid, verdict: .untested, renderer: "dxmt", reason: nil, anticheat: nil)) })
        XCTAssertEqual(listed.map(\.appid), [400, 620, 70], "most recently played first, the redistributables left out")
        XCTAssertEqual(listed.last?.updating, true)
        XCTAssertEqual(games.first { $0.appid == 400 }?.installFolder?.path, second.appending(path: "steamapps/common/Portal").path)
    }

    func testRunningGamesAreToldByTheirFolders() {
        let games = [SteamGame(appid: 620, name: "Portal 2", installdir: "Portal 2", sizeOnDisk: 0, stateFlags: 4, lastPlayed: nil),
                     SteamGame(appid: 70, name: "Half-Life", installdir: "Half-Life", sizeOnDisk: 0, stateFlags: 4, lastPlayed: nil),
                     SteamGame(appid: 228980, name: "Steamworks", installdir: "Steamworks Shared", sizeOnDisk: 0, stateFlags: 4, lastPlayed: nil)]
        let ps = """
          101 ??  S  0:01 C:\\Program Files (x86)\\Steam\\steam.exe -silent
          102 ??  S  0:09 C:\\Program Files (x86)\\Steam\\steamapps\\common\\Portal 2\\portal2.exe -game portal2
          103 ??  S  0:00 /x/drive_c/Program Files (x86)/Steam/steamapps/common/Steamworks Shared/_CommonRedist/vc.exe
          104 ??  S  0:02 C:\\Program Files (x86)\\Steam\\steamapps\\common\\Mystery\\m.exe
        """
        let found = SteamClientState.runningAppIDs(games: games, ps: ps)
        XCTAssertEqual(found.appids, [620], "Half-Life is not running and the redistributables are no game")
        XCTAssertEqual(found.unmatched, ["Mystery"], "a folder no installed game owns gets no app id")
        XCTAssertEqual(SteamClientState.runningAppIDs(games: games, ps: "").appids, [])
    }

    func testOnlyThisEnvironmentsProcessesCount() {
        let prefix = URL(fileURLWithPath: "/tmp/hb-own/bottles/Steam")
        let paths = PrefixProcesses.paths(of: prefix)
        let ours = ["WINEPREFIX": "/tmp/hb-own/bottles/Steam", "PATH": "/usr/bin"]
        let other = ["WINEPREFIX": "/Users/x/.wine", "PATH": "/usr/bin"]
        let mac = ["PATH": "/usr/bin", "HOME": "/Users/x"]
        let windows = "C:\\Program Files (x86)\\Steam\\steamapps\\common\\Portal 2\\portal2.exe"
        let macSteam = "/Users/x/Library/Application Support/Steam/steamapps/common/Portal 2/portal2_osx"
        // 1. A readable environment decides.
        XCTAssertEqual(PrefixProcesses.owner(commandLine: windows, environment: ours, prefixPaths: paths, serverRunning: false), .ours)
        XCTAssertEqual(PrefixProcesses.owner(commandLine: windows, environment: other, prefixPaths: paths, serverRunning: true), .foreign,
                       "another Wine's game of the same folder is not ours, even with our server running")
        XCTAssertEqual(PrefixProcesses.owner(commandLine: macSteam, environment: mac, prefixPaths: paths, serverRunning: true), .foreign,
                       "Steam for Mac's game: no WINEPREFIX")
        // 2. An unreadable (or empty) environment: the command line decides.
        XCTAssertEqual(PrefixProcesses.owner(commandLine: "/tmp/hb-own/bottles/Steam/drive_c/x/steamapps/common/Portal 2/p.exe",
                                             environment: nil, prefixPaths: paths, serverRunning: false), .ours)
        XCTAssertEqual(PrefixProcesses.owner(commandLine: macSteam, environment: [:], prefixPaths: paths, serverRunning: true), .foreign)
        XCTAssertEqual(PrefixProcesses.owner(commandLine: windows, environment: nil, prefixPaths: paths, serverRunning: true), .ours,
                       "a Windows path while our wineserver runs: not missed")
        XCTAssertEqual(PrefixProcesses.owner(commandLine: windows, environment: nil, prefixPaths: paths, serverRunning: false), .foreign)
        XCTAssertEqual(PrefixProcesses.owner(commandLine: "/tmp/hb-own/bottles/Steam2/drive_c/p.exe", environment: nil, prefixPaths: paths, serverRunning: false),
                       .foreign, "a sibling folder whose name starts the same is not under the prefix")
        let ps = """
          11 ??  S  0:01 \(windows)
          12 ??  S  0:01 \(macSteam)
          13 ??  S  0:01 /usr/bin/other
        """
        let env: (pid_t) -> [String: String]? = { pid in pid == 11 ? ours : pid == 12 ? mac : nil }
        let kept = PrefixProcesses.lines(ps: ps, prefix: prefix, candidates: ["steamapps"], serverRunning: false, environment: env)
        XCTAssertEqual(kept.split(separator: "\n").count, 1)
        XCTAssertTrue(kept.contains("portal2.exe"))
        let games = [SteamGame(appid: 620, name: "Portal 2", installdir: "Portal 2", sizeOnDisk: 0, stateFlags: 4, lastPlayed: nil)]
        XCTAssertEqual(SteamClientState.runningAppIDs(games: games, ps: kept).appids, [620])
        let onlyMac = PrefixProcesses.lines(ps: ps, prefix: prefix, serverRunning: true, environment: { $0 == 12 ? mac : $0 == 11 ? other : nil })
        XCTAssertEqual(SteamClientState.runningAppIDs(games: games, ps: onlyMac).appids, [], "nothing of ours runs")
    }

    func testClientInstalledNeedsTheSixtyFourBitPackage() throws {
        let (bottle, root) = try steamRoot()
        defer { try? fm.removeItem(at: bottle) }
        XCTAssertFalse(SteamBootstrap.clientUnpacked(steamRoot: root))
        try Data().write(to: root.appending(path: "SteamUI.dll"))
        try fm.createDirectory(at: root.appending(path: "package"), withIntermediateDirectories: true)
        try Data().write(to: root.appending(path: "package/steam_client_win32.installed"))
        XCTAssertFalse(SteamBootstrap.clientUnpacked(steamRoot: root), "the 32-bit stage alone does not sign in (seen 2026-12-17)")
        try Data().write(to: root.appending(path: "package/steam_client_win64.installed"))
        XCTAssertTrue(SteamBootstrap.clientUnpacked(steamRoot: root))
        XCTAssertFalse(SteamBootstrap.clientInstalled(steamRoot: root), "steam.exe must be a Windows program too")
        XCTAssertFalse(SteamBootstrap.everSignedIn(steamRoot: root))
    }

    private func stamp(_ d: Date) -> String {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH:mm:ss"; f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = .current
        return "[" + f.string(from: d) + "]"
    }

    func testAStuckFirstStartIsJudgedAgainstTheClientsOwnStart() throws {
        let (bottle, root) = try steamRoot()
        defer { try? fm.removeItem(at: bottle) }
        let now = Date()
        let done = now.addingTimeInterval(-600)
        try Data("\(stamp(done.addingTimeInterval(-60))) Startup - updater built\r\n\(stamp(done)) Update complete, launching Steam...\r\n".utf8)
            .write(to: root.appending(path: "logs/bootstrap_log.txt"))
        XCTAssertTrue(SteamBootstrap.isHung(steamRoot: root, clientStarted: nil, now: now), "ten minutes without a connection")
        XCTAssertFalse(SteamBootstrap.isHung(steamRoot: root, clientStarted: now.addingTimeInterval(-30), now: now),
                       "a client started 30 s ago is not stuck because an earlier one was closed after its update")
        try Data("\(stamp(now.addingTimeInterval(-60))) [Connecting] ok\r\n".utf8).write(to: root.appending(path: "logs/connection_log.txt"))
        XCTAssertFalse(SteamBootstrap.isHung(steamRoot: root, clientStarted: nil, now: now), "it connected since")
        try fm.removeItem(at: root.appending(path: "logs/connection_log.txt"))
        try Data("\(stamp(now.addingTimeInterval(-500))) Startup - updater built\r\n\(stamp(now.addingTimeInterval(-400))) Downloading update (1 of 2 KB)...\r\n".utf8)
            .write(to: root.appending(path: "logs/bootstrap_log.txt"))
        XCTAssertFalse(SteamBootstrap.isHung(steamRoot: root, clientStarted: nil, now: now), "still downloading: never stuck")
        try fm.createDirectory(at: root.appending(path: "config"), withIntermediateDirectories: true)
        try Data("\(stamp(done)) Startup\r\n\(stamp(done)) Update complete\r\n".utf8).write(to: root.appending(path: "logs/bootstrap_log.txt"))
        try Data().write(to: root.appending(path: "config/loginusers.vdf"))
        XCTAssertFalse(SteamBootstrap.isHung(steamRoot: root, clientStarted: nil, now: now), "a Steam that has signed in once is never restarted for this")
    }

    func testAGameIsFollowedByItsProcessesAndStoppedAlone() throws {
        // A made-up game process: a shell whose command line names the game's folder, working
        // inside a made-up prefix, as Wine's processes do. Stop finds it by the markers and ends it.
        let (bottle, root) = try steamRoot()
        defer { try? fm.removeItem(at: bottle) }
        let folder = root.appending(path: "steamapps/common/Fake Game")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let markers = SessionWatch.markers(installdir: "Fake Game")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/bash")
        p.arguments = ["-c", "exec -a \"\(folder.path)/game.exe\" /bin/sleep 60"]
        p.currentDirectoryURL = folder
        p.environment = ["WINEPREFIX": bottle.path]
        try p.run()
        defer { if p.isRunning { p.terminate() } }
        var pids: [pid_t] = []
        for _ in 0..<50 where pids.isEmpty {
            usleep(100_000)
            pids = SessionWatch.pids(ofPrefix: bottle, markers: markers)
        }
        XCTAssertEqual(pids, [p.processIdentifier])
        let session = GameSession(title: "Fake Game", bottleName: "Steam", appid: 1, markers: markers)
        XCTAssertTrue(SessionWatch.isAlive(session, ps: SessionWatch.currentProcessList()))
        XCTAssertEqual(SessionWatch.pids(ofPrefix: bottle, markers: SessionWatch.markers(installdir: "Other Game")), [], "another game's stop leaves it")
        ProcessTable.terminate(pids, grace: 2)
        p.waitUntilExit()
        XCTAssertFalse(SessionWatch.isAlive(session, ps: SessionWatch.currentProcessList()))
    }
}

/// The verdicts promise no more than what was seen (rules in EmbeddedCompat.verdict), on the
/// engine family the manifest ships, read from the manifest.
final class EmbeddedVerdictRulesTests: XCTestCase {
    private var repo: URL { URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent() }
    private let all = ["dxmt", "dxvk", "wined3d"]
    private var ours: String { EngineFamily.of(try! EngineManifest.load(from: repo.appending(path: "embedded/engine-manifest.json")).id)! }
    private func entry(_ json: String) -> GameDBEntry { try! JSONDecoder().decode(GameDBEntry.self, from: Data(json.utf8)) }
    private func report(_ rating: Int, _ engine: String?, _ renderer: String?) -> CompatFacts.Report { .init(rating: rating, engine: engine, renderer: renderer) }

    func testEngineFamilies() {
        XCTAssertEqual(ours, "x64-sikarugir10.0_6", "read from the manifest the pack ships")
        XCTAssertEqual(EngineFamily.of("x64-sikarugir10.0_6-embedded-r30"), "x64-sikarugir10.0_6")
        XCTAssertEqual(EngineFamily.of("x64-crossover26.3-r15"), "x64-crossover26.3")
        XCTAssertEqual(EngineFamily.of("arm64-wine11.18-r5"), "arm64-wine11.18")
        XCTAssertNil(EngineFamily.of("No idea sorry"))
        XCTAssertNil(EngineFamily.of(nil))
    }

    func testTheKKVariantIsTheSameFamilyAsThePlainBuild() {
        for id in ["arm64-kk-wine11.18-r3", "arm64-kk-wine11.18-r5", "arm64-wine11.18-r5"] {
            XCTAssertEqual(EngineFamily.of(id), "arm64-wine11.18", id)
        }
    }

    func testAnEngineWeCannotNameNeverMakesAGameNeedNewer() {
        let gta = entry(#"{"id":"grand-theft-auto-v","title":"GTA V","steam_appid":271590,"status":"verified-local","renderer":"dxmt","verified":{"engine":"x64-crossover26.3-r15"}}"#)
        let facts = CompatFacts.Game(verifiedEngine: "x64-crossover26.3", recipeEngine: "x64-crossover26.3", launcherEngine: "x64-crossover26.3")
        let v = EmbeddedCompat.verdict(appid: 271590, entry: gta, anticheat: nil, available: all, facts: facts, engineFamily: nil)
        XCTAssertNotEqual(v.verdict, .needsNewer)
        XCTAssertNotEqual(v.reason, "engine")
        XCTAssertEqual(v.verdict, .untested)
        XCTAssertEqual(EmbeddedCompat.verdict(appid: 271590, entry: gta, anticheat: nil, available: all, facts: facts, engineFamily: ours).reason, "engine",
                       "a known family is still told apart from another")
    }

    func testCounterStrike2IsVerifiedOnlyWithItsMainRenderer() {
        let cs2 = entry(#"{"id":"counter-strike-2","title":"Counter-Strike 2","steam_appid":730,"status":"verified-local","renderer":"dxmt","rendererMinMacOS":"15.0","rendererBelow":"dxvk","verified":{"engine":"x64-sikarugir10.0_6-r1"}}"#)
        let on14 = EmbeddedCompat.verdict(appid: 730, entry: cs2, anticheat: nil, available: all, engineFamily: ours, macOSMajor: 14)
        XCTAssertNotEqual(on14.verdict, .verified, "DXVK is what the row calls choppy: not a verified rendering")
        XCTAssertEqual(on14.verdict, .untested)
        XCTAssertEqual(on14.renderer, "dxvk", "the launch still uses the row's rule for older macOS")
        let on14NoDXMT = EmbeddedCompat.verdict(appid: 730, entry: cs2, anticheat: nil, available: ["dxvk", "wined3d"], engineFamily: ours, macOSMajor: 14)
        XCTAssertNotEqual(on14NoDXMT.verdict, .verified)
        let on15 = EmbeddedCompat.verdict(appid: 730, entry: cs2, anticheat: nil, available: all, engineFamily: ours, macOSMajor: 15)
        XCTAssertEqual(on15, CompatVerdict(appid: 730, verdict: .verified, renderer: "dxmt", reason: nil, anticheat: nil))
    }

    func testAPerfectReportNamingNoEngineIsNotPlayable() {
        let row = entry(#"{"id":"x","title":"X","steam_appid":11,"status":"community","renderer":"dxmt"}"#)
        let v = EmbeddedCompat.verdict(appid: 11, entry: row, anticheat: nil, available: all,
                                       facts: .init(reports: [report(5, nil, "dxmt"), report(5, nil, "dxmt"), report(5, nil, "dxmt"), report(5, nil, "dxmt"), report(5, nil, "dxmt")]),
                                       engineFamily: ours)
        XCTAssertNotEqual(v.verdict, .playable)
        XCTAssertEqual(v.verdict, .untested)
    }

    func testRule1VerifiedOnlyOnThisFamilyWithTheRendererUsed() {
        let row = entry(#"{"id":"p","title":"P","steam_appid":620,"status":"verified-local","renderer":"dxvk","verified":{"engine":"x64-sikarugir10.0_6-r1"}}"#)
        XCTAssertEqual(EmbeddedCompat.verdict(appid: 620, entry: row, anticheat: nil, available: all, engineFamily: ours).verdict, .verified)
        XCTAssertEqual(EmbeddedCompat.verdict(appid: 620, entry: row, anticheat: nil, available: all, engineFamily: "x64-crossover26.3").verdict, .needsNewer,
                       "the same row read by a pack shipping another engine")
        XCTAssertNotEqual(EmbeddedCompat.verdict(appid: 620, entry: row, anticheat: nil, available: ["dxmt", "wined3d"], engineFamily: ours).verdict, .verified,
                          "verified with DXVK, launched with something else: not verified")
        let noEngine = entry(#"{"id":"k","title":"PEAK","steam_appid":3527290,"status":"verified-local","renderer":"dxvk"}"#)
        XCTAssertEqual(EmbeddedCompat.verdict(appid: 3527290, entry: noEngine, anticheat: nil, available: all, engineFamily: ours).verdict, .untested,
                       "a verification that names no engine is not ours")
    }

    func testRule2AnotherEngineNeedsNewer() {
        // GTA V: verified on Wine 11, its launcher's recipe asks for Wine 11, which this pack does not ship.
        let gta = entry(#"{"id":"grand-theft-auto-v","title":"GTA V","steam_appid":271590,"status":"verified-local","renderer":"dxmt","verified":{"engine":"x64-crossover26.3-r15"},"launchArgs":["-nobattleye"]}"#)
        let gtaFacts = CompatFacts.Game(reports: [report(5, ours, "dxmt"), report(5, "x64-crossover26.3", "dxmt")], verifiedEngine: "x64-crossover26.3",
                                        recipeEngine: "x64-crossover26.3", launcherEngine: "x64-crossover26.3")
        XCTAssertEqual(EmbeddedCompat.verdict(appid: 271590, entry: gta, anticheat: nil, available: all, facts: gtaFacts, engineFamily: ours),
                       CompatVerdict(appid: 271590, verdict: .needsNewer, renderer: "dxmt", reason: "engine", anticheat: nil),
                       "its launcher needs another engine: one player's report does not make a fresh setup work")
        // RDR2: verified and rated only on Wine 11.
        let rdr2 = entry(#"{"id":"red-dead-redemption-2","title":"RDR2","steam_appid":1174180,"status":"verified-local","renderer":"dxmt","verified":{"engine":"x64-crossover26.3-r15"}}"#)
        let rdr2Facts = CompatFacts.Game(reports: [report(5, "x64-crossover26.3", "dxmt"), report(4, "x64-crossover26.3", "dxvk")],
                                         verifiedEngine: "x64-crossover26.3", recipeEngine: "x64-crossover26.3")
        XCTAssertEqual(EmbeddedCompat.verdict(appid: 1174180, entry: rdr2, anticheat: nil, available: all, facts: rdr2Facts, engineFamily: ours).reason, "engine")
        // The Last Flame: only a recipe on Wine 11.
        let flame = entry(#"{"id":"the-last-flame","title":"The Last Flame","steam_appid":1830970,"status":"verified-local","renderer":"dxmt","verified":{"engine":"x64-crossover26.3-r11"}}"#)
        XCTAssertEqual(EmbeddedCompat.verdict(appid: 1830970, entry: flame, anticheat: nil, available: all,
                                              facts: .init(recipeEngine: "x64-crossover26.3"), engineFamily: ours).verdict, .needsNewer)
        // A recipe for another engine, but players rated it well here: proof wins.
        let proved = EmbeddedCompat.verdict(appid: 5, entry: entry(#"{"id":"x","title":"X","steam_appid":5,"status":"community","renderer":"dxmt"}"#),
                                            anticheat: nil, available: all,
                                            facts: .init(reports: [report(4, ours, "dxmt")], recipeEngine: "x64-crossover26.3"), engineFamily: ours)
        XCTAssertEqual(proved.verdict, .playable)
    }

    func testRule3PoorReportsNeedNewer() {
        let row = entry(#"{"id":"x","title":"X","steam_appid":7,"status":"community","renderer":"dxmt"}"#)
        XCTAssertEqual(EmbeddedCompat.verdict(appid: 7, entry: row, anticheat: nil, available: all,
                                              facts: .init(reports: [report(2, ours, "dxmt"), report(1, nil, nil)]), engineFamily: ours),
                       CompatVerdict(appid: 7, verdict: .needsNewer, renderer: "dxmt", reason: "reports", anticheat: nil))
        XCTAssertEqual(EmbeddedCompat.verdict(appid: 7, entry: row, anticheat: nil, available: all,
                                              facts: .init(reports: [report(2, ours, "dxmt"), report(3, ours, "dxmt")]), engineFamily: ours).verdict, .untested,
                       "a 3 is above 2 but not a 4: neither poor nor playable")
    }

    func testRule4PlayableNeedsAGoodRatingOnThisFamilyWithARendererWeHave() {
        let row = entry(#"{"id":"x","title":"X","steam_appid":8,"status":"community","renderer":"dxmt"}"#)
        func verdict(_ reports: [CompatFacts.Report], available: [String]? = nil) -> CompatVerdict {
            EmbeddedCompat.verdict(appid: 8, entry: row, anticheat: nil, available: available ?? all, facts: .init(reports: reports), engineFamily: ours)
        }
        XCTAssertEqual(verdict([report(5, ours, "dxmt")]), CompatVerdict(appid: 8, verdict: .playable, renderer: "dxmt", reason: nil, anticheat: nil))
        XCTAssertEqual(verdict([report(4, ours, "dxvk")]).renderer, "dxvk", "the renderer the player used is taken")
        XCTAssertEqual(verdict([report(5, nil, "dxmt")]).verdict, .untested, "no engine named: nothing says it was this engine")
        XCTAssertEqual(verdict([report(5, "x64-crossover26.3", "dxmt")]).verdict, .untested, "only on another engine: does not count")
        XCTAssertEqual(verdict([report(5, ours, "d3dmetal")]).verdict, .untested, "only with D3DMetal: does not count")
        XCTAssertEqual(verdict([report(5, ours, nil)]).verdict, .untested, "no renderer named: not one we know we have")
        XCTAssertEqual(verdict([report(5, ours, "dxmt")], available: ["dxvk", "wined3d"]).verdict, .untested, "DXMT not on this Mac")
        XCTAssertEqual(verdict([report(4, ours, "dxvk"), report(5, ours, "dxvk"), report(4, ours, "dxmt")]).renderer, "dxmt",
                       "the planned renderer when a player used it")
    }

    func testRule5EverythingElseIsUntested() {
        XCTAssertEqual(EmbeddedCompat.verdict(appid: 9, entry: nil, anticheat: nil, available: all, engineFamily: ours).verdict, .untested)
        let row = entry(#"{"id":"x","title":"X","steam_appid":9,"status":"community","renderer":"dxmt"}"#)
        XCTAssertEqual(EmbeddedCompat.verdict(appid: 9, entry: row, anticheat: nil, available: all, engineFamily: ours).verdict, .untested,
                       "a community row with no rating is no proof")
    }

    func testTheShippedFactsMatchTheCitedGames() throws {
        // The derived file the pack ships, built from the pinned highball-db by the same script.
        let db = repo.appending(path: ".build/highball-db")
        guard FileManager.default.fileExists(atPath: db.appending(path: "db/reports").path) else { throw XCTSkip("no highball-db checkout in .build") }
        let out = FileManager.default.temporaryDirectory.appending(path: "facts-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: out) }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        p.arguments = [repo.appending(path: "embedded/derive-compat-facts.py").path, db.path, out.path]
        p.standardOutput = FileHandle.nullDevice
        try p.run(); p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, 0)
        let facts = CompatFacts(file: out)
        let games = GameDB(directories: [db.appending(path: "db/games")])
        func v(_ appid: Int) -> CompatVerdict {
            EmbeddedCompat.verdict(appid: appid, entry: games[appid], anticheat: nil, available: all, facts: facts[appid], engineFamily: ours)
        }
        for appid in [271590, 1174180, 1222670, 2679460, 1830970, 2698780, 4465480] {
            XCTAssertNotEqual(v(appid).verdict, .verified, "\(appid) was verified on another engine only")
        }
        XCTAssertEqual(v(271590).reason, "engine")
        XCTAssertEqual(v(620).verdict, .verified, "Portal 2, verified on this engine family with DXVK")
    }
}
