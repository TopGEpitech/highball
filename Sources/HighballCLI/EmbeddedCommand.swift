import ArgumentParser
import Darwin
import Foundation
import HighballKit

// MARK: - highball embedded

/// Highball driven by another program: one JSON object per line on standard output, the last one
/// always the result; everything else on standard error. See docs/embedded.md.
struct EmbeddedCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "embedded",
        abstract: "Steam games for a program that drives Highball: NDJSON on stdout (see docs/embedded.md).",
        subcommands: [Doctor.self, Setup.self, SteamOpen.self, SteamStatus.self, Games.self, Compat.self,
                      Launch.self, Stop.self, Quit.self])

    struct Doctor: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "This Mac, the engine, the environment and Steam, without changing anything.")
        func run() async throws { await EmbeddedRun.go { ctx in ctx.doctor() } }
    }

    struct Setup: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Install the engine, the Steam environment and the Steam client. Idempotent, resumable.")
        func run() async throws { await EmbeddedRun.go { ctx in try await ctx.setup() } }
    }

    struct SteamOpen: AsyncParsableCommand {
        static let configuration = CommandConfiguration(commandName: "steam-open", abstract: "Show the Steam client (sign-in, store, or a game's install window) and return once it runs.")
        @Option(help: "Open Steam's install window for this app id.") var install: Int?
        @Flag(help: "Open Steam's store.") var store = false
        func run() async throws {
            let install = install, store = store
            await EmbeddedRun.go { ctx in try await ctx.steamOpen(install: install, store: store) }
        }
    }

    struct SteamStatus: AsyncParsableCommand {
        static let configuration = CommandConfiguration(commandName: "steam-status", abstract: "Whether Steam is installed, runs, is signed in, stuck or updating.")
        func run() async throws { await EmbeddedRun.go { ctx in ctx.steamStatus() } }
    }

    struct Games: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "The games of the environment's Steam library, most recently played first.")
        func run() async throws { await EmbeddedRun.go { ctx in try ctx.games() } }
    }

    struct Compat: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Compatibility verdicts for Steam app ids.")
        @Argument(help: "Steam app ids.") var appids: [Int]
        func run() async throws {
            let ids = appids
            await EmbeddedRun.go { ctx in
                let src = ctx.sources()
                let engine = ctx.engine()
                // An installed game is also looked into for Easy Anti-Cheat.
                let installed = ctx.bottle().map { SteamLibrary.games(in: $0) } ?? []
                return .object([("items", .array(ids.map { id in
                    ctx.compat(id, engine: engine, sources: src, folder: installed.first { $0.appid == id }?.installFolder).json
                }))])
            }
        }
    }

    struct Launch: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Start a game through Steam and stay until it exits. SIGTERM leaves the game running.")
        @Argument var appid: Int
        func run() async throws {
            let id = appid
            await EmbeddedRun.go(cancelGrace: 5) { ctx in try await ctx.launch(appid: id) }
        }
    }

    struct Stop: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "End one game's processes; Steam and other games stay.")
        @Argument var appid: Int
        func run() async throws {
            let id = appid
            await EmbeddedRun.go { ctx in try ctx.stop(appid: id) }
        }
    }

    struct Quit: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Close Steam cleanly, then every process of the environment.")
        func run() async throws { await EmbeddedRun.go { ctx in try await ctx.quit() } }
    }
}

// MARK: - Running a command

enum EmbeddedRun {
    /// Runs `body` with the contract around it: stdout taken over for NDJSON, SIGTERM turned into a
    /// cancellation that ends in a `cancelled` result, and exactly one result line before exit.
    /// A body that does not end within `cancelGrace` seconds of SIGTERM is not waited for.
    static func go(cancelGrace: TimeInterval = 30, _ body: @escaping @Sendable (EmbeddedContext) async throws -> JSON) async -> Never {
        // The signal handler first: a SIGTERM from here on ends in `cancelled`, never in a silent death.
        let signals = EmbeddedSignals.shared
        signals.install(grace: cancelGrace)
        let out = EmbeddedOutput.takeOverStandardOutput()
        signals.attach(output: out)
        // Embedded commands always behave embedded, whether or not the caller said so.
        setenv("HIGHBALL_EMBEDDED", "1", 1)
        signal(SIGPIPE, SIG_IGN)
        let ctx: EmbeddedContext
        do { ctx = try EmbeddedContext(out: out) } catch {
            out.emit(EmbeddedEvent.failure(signals.isCancelled ? EmbeddedError(.cancelled, "cancelled") : EmbeddedError.classify(error))); exit(1)
        }
        if signals.isCancelled { out.emit(EmbeddedEvent.failure(EmbeddedError(.cancelled, "cancelled"))); exit(1) }
        let task = Task { try await body(ctx) }
        signals.attach(task: task)
        do {
            let data = try await task.value
            if signals.isCancelled { out.emit(EmbeddedEvent.failure(EmbeddedError(.cancelled, "cancelled"))); exit(1) }
            out.emit(EmbeddedEvent.ok(data))
            exit(0)
        } catch {
            let e = signals.isCancelled ? EmbeddedError(.cancelled, "cancelled") : EmbeddedError.classify(error)
            embeddedLog("error: \(e)")
            out.emit(EmbeddedEvent.failure(e))
            exit(1)
        }
    }

    /// An `embedded` command line the parser refuses (a bad argument, an unknown option or
    /// subcommand) still ends with a result line and exit status 1. Help and version stay as usual.
    static func refuse(_ message: String) -> Never {
        let out = EmbeddedOutput(fd: STDOUT_FILENO)
        embeddedLog("error: \(message)")
        out.emit(EmbeddedEvent.failure(EmbeddedError(.internal, message)))
        exit(1)
    }
}

/// SIGTERM for an embedded command, installed before anything else runs. It only records the
/// request until there is work to cancel; then it cancels it, and gives it `grace` seconds before
/// writing `cancelled` itself and exiting.
final class EmbeddedSignals: @unchecked Sendable {
    static let shared = EmbeddedSignals()
    private let lock = NSLock()
    private var installed = false
    private var cancelled = false
    private var task: Task<JSON, Error>?
    private var output: EmbeddedOutput?
    private var grace: TimeInterval = 30
    private var source: DispatchSourceSignal?

    var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }

    func install(grace: TimeInterval) {
        lock.lock(); defer { lock.unlock() }
        self.grace = grace
        guard !installed else { return }
        installed = true
        signal(SIGTERM, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global())
        source.setEventHandler { [weak self] in self?.received() }
        source.resume()
        self.source = source
    }

    func attach(output: EmbeddedOutput) { lock.lock(); self.output = output; lock.unlock() }

    func attach(task: Task<JSON, Error>) {
        lock.lock(); self.task = task; let late = cancelled; lock.unlock()
        if late { task.cancel() }
    }

    private func received() {
        lock.lock()
        let first = !cancelled
        cancelled = true
        let task = self.task, grace = self.grace
        lock.unlock()
        guard first else { return }
        embeddedLog("SIGTERM: cancelling")
        task?.cancel()
        DispatchQueue.global().asyncAfter(deadline: .now() + grace) { [weak self] in
            let out = self.flatMap { s -> EmbeddedOutput? in s.lock.lock(); defer { s.lock.unlock() }; return s.output }
                ?? EmbeddedOutput(fd: STDOUT_FILENO)
            out.emit(EmbeddedEvent.failure(EmbeddedError(.cancelled, "cancelled")))
            exit(1)
        }
    }
}

final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func callAsFunction(_ body: () -> Void) { lock.lock(); let first = !done; done = true; lock.unlock(); if first { body() } }
}

// MARK: - Context

struct EmbeddedContext: Sendable {
    let out: EmbeddedOutput
    let paths: HighballPaths
    let pack: Embedded.Pack?

    init(out: EmbeddedOutput) throws {
        guard let home = ProcessInfo.processInfo.environment["HIGHBALL_HOME"], !home.isEmpty else {
            throw EmbeddedError(.internal, "HIGHBALL_HOME is not set")
        }
        self.out = out
        self.paths = HighballPaths(home: URL(fileURLWithPath: home, isDirectory: true))
        self.pack = Embedded.Pack.current()
    }

    // MARK: What is there

    func manifest() throws -> EngineManifest {
        guard let pack else { throw EmbeddedError(.engineMissing, "HIGHBALL_PACK is not set and no pack surrounds this binary") }
        do { return try EngineManifest.load(from: pack.manifest) } catch {
            throw EmbeddedError(.engineMissing, "cannot read \(pack.manifest.path): \(error)")
        }
    }

    /// The pack's engine when it is installed, else none: embedded mode runs on its own engine only.
    func engine() -> InstalledEngine? {
        guard let id = try? manifest().id else { return nil }
        return (try? EngineStore(paths: paths).installedEngines())?.first { $0.id == id }
    }

    func requireEngine() throws -> InstalledEngine {
        guard let e = engine() else { throw EmbeddedError(.engineMissing, "the engine is not installed; run setup") }
        guard e.isComplete else { throw EmbeddedError(.engineMissing, "the engine is incomplete (\(e.missingFiles.joined(separator: ", "))); run setup") }
        return e
    }

    /// The Steam environment when it booted all the way (its 32-bit kernel is there).
    func bottle() -> HighballKit.Bottle? {
        guard let b = try? BottleStore(paths: paths).get(Embedded.bottleName) else { return nil }
        return FileManager.default.fileExists(atPath: BottleStore.woW64Kernel32(in: b).path) ? b : nil
    }

    func requireBottle() throws -> HighballKit.Bottle {
        guard let b = bottle() else { throw EmbeddedError(.bottleMissing, "the Steam environment does not exist; run setup") }
        return b
    }

    func steamRoot(_ bottle: HighballKit.Bottle) -> URL {
        bottle.driveC.appending(path: "Program Files (x86)/Steam", directoryHint: .isDirectory)
    }

    func requireSteam(_ bottle: HighballKit.Bottle) throws {
        guard PEExportName.isWindowsExecutable(at: SteamLaunchPlan.steamExecutable(in: bottle)) else {
            throw EmbeddedError(.steamMissing, "Steam is not installed in the environment; run setup")
        }
    }

    var gameDB: GameDB { GameDB(directories: pack.map { [$0.gameDB] } ?? []) }
    var anticheat: AnticheatDB { pack.map { AnticheatDB(file: $0.anticheat) } ?? AnticheatDB(rows: []) }

    /// The renderers a launch can use here, in preference order: the installed engine's, else what
    /// the pack's manifest will install.
    func renderers(engine: InstalledEngine?) -> [String] {
        let major = Renderer.hostMacOSMajor
        if let engine {
            return Embedded.rendererOrder.filter { name in
                guard let r = Renderer(rawValue: name) else { return false }
                return r.availability(in: engine) == .available
            }
        }
        guard let m = try? manifest() else { return ["wined3d"] }
        return Embedded.rendererOrder.filter { name in
            switch name {
            case "wined3d": return true
            case "dxmt": return m.components["dxmt"] != nil && major >= (Renderer.minimumMacOS[.dxmt] ?? 0)
            // DXVK comes with the Sikarugir runtime (frameworks/renderer/dxvk).
            case "dxvk": return m.components["runtime"] != nil
            default:
                guard let r = Renderer(rawValue: name), m.components[name] != nil else { return false }
                return major >= (Renderer.minimumMacOS[r] ?? 0)
            }
        }
    }

    /// The compatibility sources of the pack, read once per command.
    struct Sources: Sendable {
        let db: GameDB
        let anticheat: AnticheatDB
        let rules: MetalSharpRules
        let obelisk: ObeliskBlocked
        let facts: CompatFacts
    }

    func sources() -> Sources {
        Sources(db: gameDB, anticheat: anticheat,
                rules: pack.map { MetalSharpRules(file: $0.metalSharpRules) } ?? MetalSharpRules(rules: [:]),
                obelisk: pack.map { ObeliskBlocked(file: $0.obeliskBlocked) } ?? ObeliskBlocked(rows: []),
                facts: pack.map { CompatFacts(file: $0.compatFacts) } ?? CompatFacts(games: [:]))
    }

    /// `folder`: the installed game, looked into for Easy Anti-Cheat.
    func compat(_ appid: Int, engine: InstalledEngine? = nil, sources given: Sources? = nil, folder: URL? = nil) -> CompatVerdict {
        let src = given ?? sources()
        let installed = engine ?? self.engine()
        let available = renderers(engine: installed)
        // The family of the engine this pack ships: the installed one, else the manifest's.
        let family = EngineFamily.of(installed?.id ?? (try? manifest().id))
        let eac = folder.flatMap { EasyAntiCheatScan.bootstrapper(in: $0) }
        if let eac { embeddedLog("app \(appid): Easy Anti-Cheat bootstrapper \(eac)") }
        return EmbeddedCompat.verdict(appid: appid, entry: src.db[appid], anticheat: src.anticheat[appid],
                                      available: available, direct3D12: Embedded.direct3D12Renderer,
                                      rule: src.rules[appid], obelisk: src.obelisk[appid], easyAntiCheat: eac != nil,
                                      facts: src.facts[appid], engineFamily: family)
    }

    // MARK: doctor

    func doctor() -> JSON {
        let engine = self.engine()
        let bottle = self.bottle()
        let steam = SteamClientState.read(bottle: bottle)
        return .object([
            ("macos", .string(EngineManifest.currentMacOS)),
            ("arch", .string(EmbeddedMachine.arch)),
            ("rosetta", .bool(EmbeddedMachine.rosettaInstalled)),
            ("freeBytes", .int(EmbeddedMachine.freeBytes(at: paths.home))),
            ("engine", .object([("installed", .bool(engine != nil)), ("id", .str(engine?.id)),
                                ("complete", .bool(engine?.isComplete ?? false)),
                                ("renderers", .array(renderers(engine: engine).map { .string($0) }))])),
            ("bottle", .bool(bottle != nil)),
            ("steam", .object([("installed", .bool(steam.installed)), ("running", .bool(steam.running)), ("loggedIn", .bool(steam.loggedIn))])),
        ])
    }

    // MARK: setup

    func setup() async throws -> JSON {
        let manifest = try manifest()
        let haveEngine = engine().map(\.isComplete) ?? false
        let haveBottle = bottle() != nil
        let haveSteam = bottle().map { SteamBootstrap.clientInstalled(steamRoot: steamRoot($0)) } ?? false
        if manifest.requiresRosetta, !EmbeddedMachine.rosettaInstalled {
            throw EmbeddedError(.rosettaMissing, "Rosetta is not installed: softwareupdate --install-rosetta --agree-to-license")
        }
        let major = ProcessInfo.processInfo.operatingSystemVersion.majorVersion
        guard major >= Embedded.minimumMacOSMajor, manifest.runs(onMacOS: EngineManifest.currentMacOS) else {
            throw EmbeddedError(.macOSTooOld, "macOS \(manifest.minMacOS) or later is needed, this Mac runs \(EngineManifest.currentMacOS)")
        }
        if !(haveEngine && haveBottle && haveSteam) {
            try FileManager.default.createDirectory(at: paths.home, withIntermediateDirectories: true)
            let free = EmbeddedMachine.freeBytes(at: paths.home)
            guard free >= Embedded.minimumFreeBytes else {
                throw EmbeddedError(.diskFull, "\(free / 1_048_576) MB free, \(Embedded.minimumFreeBytes / 1_048_576) MB needed")
            }
        }
        let engine = try await ensureEngine(manifest)
        var bottle = try await ensureBottle(engine)
        do {
            bottle = try await ensureSteamInstalled(engine: engine, bottle: bottle)
            try await ensureSteamUpdated(engine: engine, bottle: bottle)
        } catch {
            // A stop or a failure leaves no Wine process behind; the next setup resumes from here.
            if Task.isCancelled || error is CancellationError {
                _ = try? WineRunner(paths: paths, engine: engine, bottle: bottle).kill()
            }
            throw error
        }
        return doctor()
    }

    func ensureEngine(_ manifest: EngineManifest) async throws -> InstalledEngine {
        if let e = engine(), e.isComplete, EmbeddedMachine.licenceGatedFiles(in: e.root).isEmpty { return e }
        let out = self.out
        let sizes = manifest.components.mapValues { Int64($0.size ?? 0) }
        let engine = try await EngineStore(paths: paths).install(manifest, accepted: [], progress: { name, got, total in
            out.progress("download", component: name, bytes: got, total: total ?? sizes[name])
        }, onStage: { step, name in
            if step == "extract" { out.progress("extract", component: name) }
            else { out.progress("download", component: name, bytes: 0, total: sizes[name]) }
        })
        // Whatever the archives held, no file of Apple's D3DMetal may be in the engine.
        let gated = EmbeddedMachine.licenceGatedFiles(in: engine.root)
        guard gated.isEmpty else {
            try? FileManager.default.removeItem(at: engine.root)
            throw EmbeddedError(.internal, "the engine unpacked files it must not carry: \(gated.prefix(3).joined(separator: ", "))")
        }
        return engine
    }

    func ensureBottle(_ engine: InstalledEngine) async throws -> HighballKit.Bottle {
        if var b = bottle() {
            // A new revision of the pack's engine with the same Wine takes the environment along
            // without a first boot; another Wine build re-runs the Windows setup (EngineManifest).
            if b.settings.engineID != engine.id {
                let old = try? EngineStore(paths: paths).engine(b.settings.engineID).manifest
                b.settings.engineID = engine.id
                try b.save()
                if EngineManifest.needsPrefixRefresh(from: old, to: engine.manifest) {
                    out.progress("prefix", component: Embedded.bottleName)
                    try await BottleStore.refreshPrefix(runner: WineRunner(paths: paths, engine: engine, bottle: b), bottle: b)
                }
            }
            return b
        }
        let store = BottleStore(paths: paths)
        // A folder left by a first boot that never finished (a SIGKILL) is started over.
        if (try? store.get(Embedded.bottleName)) != nil || FileManager.default.fileExists(atPath: paths.bottles.appending(path: Embedded.bottleName).path) {
            embeddedLog("the Steam environment is incomplete; making it again")
            if let b = try? store.get(Embedded.bottleName) { _ = try? WineRunner(paths: paths, engine: engine, bottle: b).kill() }
            _ = try? store.delete(Embedded.bottleName)
        }
        out.progress("prefix", component: Embedded.bottleName)
        return try await store.create(name: Embedded.bottleName, engine: engine)
    }

    func ensureSteamInstalled(engine: InstalledEngine, bottle: HighballKit.Bottle) async throws -> HighballKit.Bottle {
        let exe = SteamLaunchPlan.steamExecutable(in: bottle)
        if PEExportName.isWindowsExecutable(at: exe), bottle.settings.recipes.contains("steam") { return bottle }
        guard let recipe = pack?.recipe("steam") else { throw EmbeddedError(.internal, "the pack has no Steam recipe") }
        out.progress("steam-download", component: "steam")
        let out = self.out
        let installing = Once()
        var runner = RecipeRunner(paths: paths, engine: engine, bottle: bottle)
        let pack = self.pack
        _ = try await runner.apply(recipe, resolve: { pack?.recipe($0) }, log: { line in
            embeddedLog(line)
            // The installer's own output follows its download: from there on it installs.
            if !line.hasPrefix("[steam]") { installing { out.progress("steam-install", component: "steam") } }
        })
        installing { out.progress("steam-install", component: "steam") }
        guard PEExportName.isWindowsExecutable(at: exe) else { throw EmbeddedError(.steamMissing, "Steam's installer ended without steam.exe") }
        return try BottleStore(paths: paths).get(Embedded.bottleName)
    }

    /// Steam's first start downloads and unpacks the whole client (15 to 25 minutes under Rosetta).
    /// Run here, silently, so the first `steam-open` shows the sign-in window. Steam's updater dies
    /// now and then at a known Wine spot and resumes on a relaunch (the Steam recipe's known
    /// issues), so it is started again, three times at most. Steam is closed at the end.
    func ensureSteamUpdated(engine: InstalledEngine, bottle: HighballKit.Bottle) async throws {
        let root = steamRoot(bottle)
        let logFile = root.appending(path: "logs/bootstrap_log.txt")
        func progress() -> SteamBootstrap.Progress {
            SteamBootstrap.progress(log: (try? String(contentsOf: logFile, encoding: .utf8)) ?? "")
        }
        if SteamBootstrap.clientUnpacked(steamRoot: root), !progress().inProgress { return }
        let runner = WineRunner(paths: paths, engine: engine, bottle: bottle)
        let exe = SteamLaunchPlan.steamExecutable(in: bottle)
        let pinEnvironment = bottle.settings.pins.first { WineRunner.isSteamExecutable("/" + $0.path) }?.environment ?? ["WINEMSYNC": "0", "WINEESYNC": "0"]
        out.progress("steam-update", component: "steam")
        var lastBytes: Int64 = -1
        let deadline = Date().addingTimeInterval(45 * 60)
        var attempt = 0
        var done = false
        while !done {
            attempt += 1
            if attempt > 5 { throw EmbeddedError(.steamHung, "Steam's first update did not finish after five starts") }
            if !WineRunner.steamIsRunning(inPrefix: bottle.url) {
                let started = try await runner.startDetached(exe, arguments: ["-silent"], extraEnvironment: pinEnvironment)
                embeddedLog("Steam's updater started (pid \(started.pid)), log \(started.log.path)")
            }
            var absentSince: Date?
            while Date() < deadline {
                try await Task.sleep(for: .seconds(2))
                let p = progress()
                if let bytes = p.bytes, bytes != lastBytes {
                    lastBytes = bytes
                    out.progress("steam-update", component: "steam", bytes: bytes, total: p.total)
                }
                if p.complete, SteamBootstrap.clientUnpacked(steamRoot: root) { done = true; break }
                if WineRunner.steamIsRunning(inPrefix: bottle.url) { absentSince = nil; continue }
                if absentSince == nil { absentSince = Date() }
                if Date().timeIntervalSince(absentSince!) > 10 { embeddedLog("Steam's updater stopped before the end; starting it again"); break }
            }
            if !done, Date() >= deadline { throw EmbeddedError(.steamHung, "Steam's first update did not finish in 45 minutes") }
        }
        // The client the bootstrapper relaunches is closed again: the caller opens it when it wants.
        try? await Task.sleep(for: .seconds(5))
        try? await runner.stopSteam()
        _ = try? runner.kill()
    }

    // MARK: steam-open

    func steamOpen(install: Int?, store: Bool) async throws -> JSON {
        let engine = try requireEngine()
        let bottle = try requireBottle()
        try requireSteam(bottle)
        let runner = WineRunner(paths: paths, engine: engine, bottle: bottle)
        let exe = SteamLaunchPlan.steamExecutable(in: bottle)
        let root = steamRoot(bottle)
        var arguments: [String] = []
        if let install { arguments = ["steam://install/\(install)"] } else if store { arguments = ["steam://store"] }
        // A first start that deadlocked after its bootstrap (issue #9) is ended, then started again.
        if WineRunner.steamIsRunning(inPrefix: bottle.url), EmbeddedMachine.steamHung(bottle, root: root) {
            embeddedLog("Steam's first start is stuck after its update; restarting it")
            try? await runner.stopSteam()
            _ = try? runner.kill()
            try await Task.sleep(for: .seconds(2))
        }
        out.progress("launch", component: "steam")
        let pinEnvironment = bottle.settings.pins.first { WineRunner.isSteamExecutable("/" + $0.path) }?.environment ?? ["WINEMSYNC": "0", "WINEESYNC": "0"]
        if let client = EmbeddedMachine.steamClientPID(prefix: bottle.url) {
            // A running client (a silent one after a game, say) is asked to show itself (#33).
            let forward = arguments.isEmpty ? ["steam://open/main"] : arguments
            _ = try await runner.startDetached(exe, arguments: forward, extraEnvironment: pinEnvironment)
            return .object([("pid", .int(Int64(client)))])
        }
        let started = try await runner.startDetached(exe, arguments: arguments, extraEnvironment: pinEnvironment)
        embeddedLog("Steam started (pid \(started.pid)), log \(started.log.path)")
        for _ in 0..<60 {
            if let client = EmbeddedMachine.steamClientPID(prefix: bottle.url) { return .object([("pid", .int(Int64(client)))]) }
            if kill(started.pid, 0) != 0 { break }
            try await Task.sleep(for: .milliseconds(500))
        }
        guard kill(started.pid, 0) == 0 else { throw EmbeddedError(.steamHung, "Steam ended as it started; see \(started.log.path)") }
        return .object([("pid", .int(Int64(started.pid)))])
    }

    // MARK: steam-status

    /// Steam's state and the games that run now. One process listing, no Wine started: callers ask often.
    func steamStatus() -> JSON {
        let bottle = self.bottle()
        let state = SteamClientState.read(bottle: bottle)
        var running: [Int] = []
        if let bottle {
            let found = SteamClientState.runningAppIDs(games: SteamLibrary.games(in: bottle),
                                                       ps: PrefixProcesses.currentList(prefix: bottle.url, candidates: ["steamapps"]))
            running = found.appids
            for folder in found.unmatched {
                embeddedLog("a process runs from steamapps/common/\(folder), which no installed game of this Steam owns; not reported")
            }
        }
        return state.json.setting("runningAppids", .array(running.map { .num($0) }))
    }

    // MARK: games

    func games() throws -> JSON {
        let bottle = try requireBottle()
        let root = steamRoot(bottle)
        let engine = self.engine()
        let src = sources()
        let games = SteamLibrary.games(in: bottle).map { game in
            EmbeddedGame(game: game, coverPath: EmbeddedGame.coverPath(steamRoot: root, appid: game.appid),
                         compat: compat(game.appid, engine: engine, sources: src, folder: game.installFolder))
        }
        return .object([("games", .array(EmbeddedGame.sorted(games).map(\.json)))])
    }

    // MARK: launch

    func launch(appid: Int) async throws -> JSON {
        let engine = try requireEngine()
        let bottle = try requireBottle()
        try requireSteam(bottle)
        let root = steamRoot(bottle)
        guard let game = SteamLibrary.games(in: bottle).first(where: { $0.appid == appid }) else {
            throw EmbeddedError(.gameNotInstalled, "app \(appid) is not installed in the environment's Steam")
        }
        guard game.isReady else {
            throw EmbeddedError(.gameNotInstalled, "\(game.name) is still installing or updating in Steam")
        }
        let src = sources()
        let db = src.db
        let verdict = compat(appid, engine: engine, sources: src, folder: game.installFolder)
        if verdict.verdict == .blocked {
            throw EmbeddedError(.gameBlocked, "\(game.name) cannot run on a Mac (\(verdict.reason ?? "blocked"))")
        }
        guard SteamBootstrap.everSignedIn(steamRoot: root) else {
            throw EmbeddedError(.steamNotLoggedIn, "nobody has signed in to Steam yet; open Steam first")
        }
        let runner = WineRunner(paths: paths, engine: engine, bottle: bottle)
        if WineRunner.steamIsRunning(inPrefix: bottle.url) {
            if EmbeddedMachine.steamHung(bottle, root: root) {
                embeddedLog("Steam is stuck after its update; restarting it before the launch")
                try? await runner.stopSteam(); _ = try? runner.kill()
            } else {
                // A client that just started sets its account within seconds.
                var signedIn = SteamAccounts.signedIn(bottleURL: bottle.url) != nil
                for _ in 0..<30 where !signedIn {
                    try await Task.sleep(for: .seconds(2))
                    signedIn = SteamAccounts.signedIn(bottleURL: bottle.url) != nil
                }
                guard signedIn else { throw EmbeddedError(.steamNotLoggedIn, "Steam runs but nobody is signed in") }
            }
        }
        out.progress("launch", component: game.name)
        let entry = db[appid]
        // The verdict's mode: the row's, or the best this engine has in place of one it lacks.
        let plan = SteamLaunchPlan(game: game, bottle: bottle, entry: entry, preferred: Renderer(rawValue: verdict.renderer))
        if let folder = plan.folder {
            let removed = AppleDouble.cleanGameFolder(folder)
            if removed > 0 { embeddedLog("removed \(removed) macOS '._' files from \(game.name)'s folder") }
        }
        var bottleNow = bottle
        if let entry, let recipe = pack?.recipe(entry.id), recipe.kind == .game, !bottle.settings.recipes.contains(recipe.id) {
            if recipe.engine == nil || recipe.engine.map({ EngineManifest.isAtOrAfter(current: engine.id, wanted: $0) }) == true {
                embeddedLog("applying \(game.name)'s recipe")
                var recipeRunner = RecipeRunner(paths: paths, engine: engine, bottle: bottle)
                let pack = self.pack
                do {
                    _ = try await recipeRunner.apply(recipe, resolve: { pack?.recipe($0) }, log: { embeddedLog($0) })
                    bottleNow = (try? BottleStore(paths: paths).get(Embedded.bottleName)) ?? bottle
                } catch {
                    if error is CancellationError { throw error }
                    embeddedLog("\(game.name)'s recipe failed, launching without it: \(error)")
                }
            } else {
                embeddedLog("\(game.name)'s recipe names engine \(recipe.engine ?? "?"), not this one; launching without it")
            }
        }
        let launchRunner = WineRunner(paths: paths, engine: engine, bottle: bottleNow)
        var served = plan.renderer ?? bottleNow.settings.renderer
        var headerNote: String?
        switch try await launchRunner.restartSteamIfMismatched(renderer: plan.renderer, extraEnvironment: plan.gameEnvironment) {
        case .restarted(let why): embeddedLog("restarted Steam before \(game.name): \(why)")
        case .kept(let why, let live):
            let text = "Steam keeps running as it is because a game is still open: \(why). \(game.name) gets the client's \(live) stack."
            headerNote = text; embeddedLog(text)
            if let r = Renderer(rawValue: live) { served = r }
        case .noClient, .serves: break
        }
        let exe = SteamLaunchPlan.steamExecutable(in: bottleNow)
        let started = try await launchRunner.startDetached(exe, arguments: plan.steamArguments(appid: appid), renderer: plan.renderer,
                                                           extraEnvironment: plan.gameEnvironment, headerNote: headerNote)
        embeddedLog("\(game.name): waiting for a process running from steamapps/common/\(game.installdir); log \(started.log.path)")
        // The game's own processes decide when it runs: Steam's client outlives it.
        let session = GameSession(title: game.name, bottleName: bottleNow.name, appid: appid, markers: plan.markers, renderer: served.rawValue)
        var names: Set<String> = []
        var runningSince: Date?
        let waitUntil = Date().addingTimeInterval(360)
        while runningSince == nil {
            let ps = PrefixProcesses.currentList(prefix: bottleNow.url)
            if !game.installdir.isEmpty, SessionWatch.isAlive(session, ps: ps) {
                names = SessionWatch.programNames(session, ps: ps)
                runningSince = Date()
                break
            }
            if WineRunner.steamIsRunning(inPrefix: bottleNow.url), EmbeddedMachine.steamHung(bottleNow, root: root) {
                throw EmbeddedError(.steamHung, "Steam is stuck after its update; open Steam again")
            }
            if Date() > waitUntil {
                throw EmbeddedError(.gameExitedEarly, "\(game.name) did not start within 6 minutes; see \(started.log.path)")
            }
            try await Task.sleep(for: .seconds(2))
        }
        let pids = SessionWatch.pids(ofPrefix: bottleNow.url, markers: plan.markers)
        out.emit(EmbeddedEvent.state("running", [("pids", .array(pids.map { .int(Int64($0)) })), ("renderer", .string(served.rawValue)),
                                                 ("log", .string(started.log.path))]))
        // Two misses in a row end the session: a game that restarts itself leaves a gap.
        var misses = 0
        while misses < 2 {
            try await Task.sleep(for: .seconds(3))
            let ps = PrefixProcesses.currentList(prefix: bottleNow.url)
            names.formUnion(SessionWatch.programNames(session, ps: ps))
            misses = SessionWatch.isAlive(session, names: names, ps: ps) ? 0 : misses + 1
        }
        let seconds = Int(Date().timeIntervalSince(runningSince!))
        if seconds < 10 {
            throw EmbeddedError(.gameExitedEarly, "\(game.name) exited after \(seconds) s; see \(started.log.path)")
        }
        // The game is Steam's child, not ours: its exit status is not known here.
        return .object([("seconds", .num(seconds)), ("exit", .null)])
    }

    // MARK: stop, quit

    func stop(appid: Int) throws -> JSON {
        let bottle = try requireBottle()
        guard let game = SteamLibrary.games(in: bottle).first(where: { $0.appid == appid }), !game.installdir.isEmpty else {
            throw EmbeddedError(.gameNotInstalled, "app \(appid) is not installed in the environment's Steam")
        }
        let pids = SessionWatch.pids(ofPrefix: bottle.url, markers: SessionWatch.markers(installdir: game.installdir))
        ProcessTable.terminate(pids, grace: 5)
        return .object([("stopped", .array(pids.map { .int(Int64($0)) }))])
    }

    func quit() async throws -> JSON {
        guard let bottle = bottle(), let engine = engine() else { return .object([]) }
        let runner = WineRunner(paths: paths, engine: engine, bottle: bottle)
        try? await runner.stopSteam()
        _ = try runner.kill()
        let left = ProcessTable.processes(ofPrefix: bottle.url)
        if !left.isEmpty { ProcessTable.terminate(left, grace: 5) }
        return .object([])
    }
}

// MARK: - This Mac

enum EmbeddedMachine {
    static var arch: String {
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        if sysctlbyname("hw.optional.arm64", &value, &size, nil, 0) == 0, value == 1 { return "arm64" }
        return "x86_64"
    }

    static var rosettaInstalled: Bool {
        arch != "arm64" || FileManager.default.fileExists(atPath: "/Library/Apple/usr/libexec/oah/libRosettaRuntime")
    }

    /// Free space for `url`'s volume, from the nearest folder that exists.
    static func freeBytes(at url: URL) -> Int64 {
        var dir = url
        while !FileManager.default.fileExists(atPath: dir.path), dir.path != "/" { dir = dir.deletingLastPathComponent() }
        let values = try? dir.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
        if let important = values?.volumeAvailableCapacityForImportantUsage, important > 0 { return important }
        return Int64(values?.volumeAvailableCapacity ?? 0)
    }

    /// Files of a licence-gated renderer (Apple's D3DMetal) under `root`.
    static func licenceGatedFiles(in root: URL) -> [String] {
        let marks = ["d3dmetal", "apple_gptk", "libd3dshared"]
        guard let walk = FileManager.default.enumerator(atPath: root.path) else { return [] }
        var found: [String] = []
        while let path = walk.nextObject() as? String {
            let name = (path as NSString).lastPathComponent.lowercased()
            if marks.contains(where: { name.contains($0) }) { found.append(path) }
        }
        return found
    }

    /// The process id of the environment's Steam client, by its command line.
    static func steamClientPID(prefix: URL) -> pid_t? { SteamClientState.clientPID(prefix: prefix) }

    /// Steam stuck after its update, judged against the running client's own start.
    static func steamHung(_ bottle: HighballKit.Bottle, root: URL) -> Bool {
        SteamBootstrap.isHung(steamRoot: root, clientStarted: SteamClientState.clientStart(prefix: bottle.url))
    }
}
