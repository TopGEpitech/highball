import Foundation

/// How a Steam game is launched through an environment's Windows Steam client: the mode, the
/// arguments and the variables, and how its processes are recognised. Moved out of the app's
/// `AppState.launchGame` so the app and `highball embedded launch` decide the same way.
public struct SteamLaunchPlan: Sendable, Equatable {
    /// The mode the launch asks for; nil leaves the environment's own.
    public var renderer: Renderer?
    /// Arguments Steam hands the game: the database row's, then the player's.
    public var extraArguments: [String]
    /// The variables the game's recipe scoped to it (highball#198); other games get none of them.
    public var gameEnvironment: [String: String]
    /// What the game's processes carry in their command lines (SessionWatch).
    public var markers: [String]
    /// The game's folder, when Steam's record names one.
    public var folder: URL?

    /// - Parameters:
    ///   - preferred: a mode forced for this launch, which beats everything.
    ///   - playerArguments: the arguments the player set on the game's page (highball#236).
    public init(game: SteamGame, bottle: Bottle, entry: GameDBEntry?, preferred: Renderer? = nil,
                playerArguments: [String] = [], osMajor: Int = ProcessInfo.processInfo.operatingSystemVersion.majorVersion) {
        // A mode the user set on the environment is respected, as the page promises; the row's
        // verified mode applies otherwise, and a forced mode (the D3DMetal ask) beats both.
        renderer = preferred ?? (bottle.settings.rendererExplicit ? nil : entry?.effectiveRenderer(osMajor: osMajor))
        // Per-game launch args ride the db (e.g. windowed for legacy CS:GO on macOS 26, #21).
        extraArguments = (entry?.effectiveLaunchArgs(osMajor: osMajor) ?? []) + playerArguments
        gameEnvironment = bottle.settings.environment(forGame: entry?.id)
        markers = SessionWatch.markers(installdir: game.installdir)
        folder = game.installdir.isEmpty ? nil : game.installFolder
            ?? bottle.driveC.appending(path: "Program Files (x86)/Steam/steamapps/common/\(game.installdir)", directoryHint: .isDirectory)
    }

    /// Steam's command line for the launch: a silent client that starts the game.
    public func steamArguments(appid: Int) -> [String] {
        ["-silent", "-applaunch", String(appid)] + extraArguments
    }

    /// The Windows Steam client of an environment.
    public static func steamExecutable(in bottle: Bottle) -> URL {
        bottle.driveC.appending(path: "Program Files (x86)/Steam/steam.exe")
    }
}

/// The state of an environment's Steam client, read from its files and processes. The account's
/// name never leaves Steam's files: sign-in is judged from the registry's ActiveUser number alone.
public struct SteamClientState: Sendable, Equatable {
    public var installed: Bool
    public var running: Bool
    public var loggedIn: Bool
    public var hung: Bool
    public var updating: Bool

    public init(installed: Bool, running: Bool, loggedIn: Bool, hung: Bool, updating: Bool) {
        self.installed = installed; self.running = running; self.loggedIn = loggedIn; self.hung = hung; self.updating = updating
    }

    public static let absent = SteamClientState(installed: false, running: false, loggedIn: false, hung: false, updating: false)

    public static func read(bottle: Bottle?) -> SteamClientState {
        guard let bottle else { return .absent }
        let root = bottle.driveC.appending(path: "Program Files (x86)/Steam", directoryHint: .isDirectory)
        let running = WineRunner.steamIsRunning(inPrefix: bottle.url)
        let log = (try? String(contentsOf: root.appending(path: "logs/bootstrap_log.txt"), encoding: .utf8)) ?? ""
        return SteamClientState(
            installed: SteamBootstrap.clientInstalled(steamRoot: root),
            running: running,
            // ActiveUser can outlive Steam, so it counts only while Steam runs (SteamAccounts).
            loggedIn: running && SteamAccounts.signedIn(bottleURL: bottle.url) != nil,
            hung: running && SteamBootstrap.isHung(steamRoot: root, clientStarted: clientStart(prefix: bottle.url)),
            updating: running && SteamBootstrap.progress(log: log).inProgress)
    }

    /// The Steam games whose own processes run now, however they were started (`launch`, Steam's
    /// window, a launch whose caller went away), from one process listing: a game runs when a
    /// line carries its folder under steamapps/common. `unmatched` names the game folders seen
    /// running that no installed game of the library owns; they get no app id.
    public static func runningAppIDs(games: [SteamGame], ps: String) -> (appids: [Int], unmatched: [String]) {
        var ids: [Int] = []
        for game in games where !game.installdir.isEmpty && !Embedded.ignoredAppIDs.contains(game.appid) {
            if SessionWatch.isAlive(markers: SessionWatch.markers(installdir: game.installdir), ps: ps) { ids.append(game.appid) }
        }
        let known = Set(games.map { $0.installdir.lowercased() })
        var unmatched: [String] = []
        for line in ps.split(whereSeparator: \.isNewline) {
            for sep in ["steamapps/common/", "steamapps\\common\\"] {
                guard let r = line.range(of: sep, options: .caseInsensitive) else { continue }
                let rest = line[r.upperBound...]
                let end = rest.firstIndex { $0 == "/" || $0 == "\\" } ?? rest.endIndex
                let folder = String(rest[..<end])
                if !folder.isEmpty, !known.contains(folder.lowercased()), !unmatched.contains(folder) { unmatched.append(folder) }
            }
        }
        return (ids.sorted(), unmatched)
    }

    /// When the environment's Steam client process started, from the kernel.
    public static func clientStart(prefix: URL) -> Date? {
        guard let pid = clientPID(prefix: prefix) else { return nil }
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 else { return nil }
        let t = info.kp_proc.p_un.__p_starttime
        return Date(timeIntervalSince1970: TimeInterval(t.tv_sec) + TimeInterval(t.tv_usec) / 1_000_000)
    }

    /// The process id of the environment's Steam client, by its command line.
    public static func clientPID(prefix: URL) -> pid_t? {
        ProcessTable.processes(ofPrefix: prefix).first { pid in
            guard let first = ProcessTable.commandLineAndEnvironment(of: pid)?.arguments.first else { return false }
            return WineRunner.isSteamExecutable(first)
        }
    }

    public var json: JSON {
        .object([("installed", .bool(installed)), ("running", .bool(running)), ("loggedIn", .bool(loggedIn)),
                 ("hung", .bool(hung)), ("updating", .bool(updating))])
    }
}

/// Steam's bootstrapper: SteamSetup.exe installs only it, and its first start downloads and
/// unpacks the whole client, writing what it does to logs/bootstrap_log.txt.
public enum SteamBootstrap {
    /// steam.exe is a real Windows program (not an empty leftover, highball#245) and the client the
    /// bootstrapper unpacks is there.
    public static func clientInstalled(steamRoot root: URL) -> Bool {
        PEExportName.isWindowsExecutable(at: root.appending(path: "steam.exe")) && clientUnpacked(steamRoot: root)
    }

    /// The bootstrapper has unpacked the whole client: its interface library is there and the
    /// 64-bit client package is recorded as installed. The first start fetches the client in two
    /// runs, the 32-bit package and then the 64-bit one (measured 2026-12-17, 336 MB then 235 MB),
    /// and only the second leaves a client that signs in.
    public static func clientUnpacked(steamRoot root: URL) -> Bool {
        let fm = FileManager.default
        // SteamUI.dll as Steam writes it; the other spelling for a case-sensitive volume.
        let ui = ["SteamUI.dll", "steamui.dll"].contains { fm.fileExists(atPath: root.appending(path: $0).path) }
        return ui && fm.fileExists(atPath: root.appending(path: "package/steam_client_win64.installed").path)
    }

    /// Whether Steam has ever signed in here, without reading who: only the file's presence counts.
    public static func everSignedIn(steamRoot root: URL) -> Bool {
        FileManager.default.fileExists(atPath: root.appending(path: "config/loginusers.vdf").path)
    }

    public struct Progress: Equatable, Sendable {
        /// The newest bootstrap run said "Update complete" (or that there was nothing to update).
        public var complete: Bool
        /// When it said so (Steam writes local time).
        public var completedAt: Date? = nil
        /// The newest run is downloading, unpacking or installing.
        public var inProgress: Bool
        public var bytes: Int64?
        public var total: Int64?
    }

    /// Reads the newest bootstrap run, from its last "Startup" line on.
    /// "Downloading update (12,345 of 254,000 KB)..." gives the bytes.
    public static func progress(log text: String) -> Progress {
        let lines = text.split(whereSeparator: \.isNewline).map(String.init)
        let start = lines.lastIndex { $0.contains("Startup") } ?? 0
        let run = lines.count > start ? Array(lines[start...]) : []
        var bytes: Int64?, total: Int64?
        let pattern = #/Downloading update \(([0-9,]+) of ([0-9,]+) KB\)/#
        for line in run.reversed() {
            if let m = line.firstMatch(of: pattern) {
                bytes = Int64(m.1.replacingOccurrences(of: ",", with: "")).map { $0 * 1024 }
                total = Int64(m.2.replacingOccurrences(of: ",", with: "")).map { $0 * 1024 }
                break
            }
        }
        let completeIndex = run.lastIndex { $0.contains("Update complete") || $0.contains("Nothing to do") }
        let activity = ["Downloading update", "Extracting package", "Installing update", "Verifying installation", "Downloading manifest"]
        let activityIndex = run.lastIndex { line in activity.contains { line.contains($0) } }
        let complete = completeIndex != nil && (activityIndex == nil || completeIndex! > activityIndex!)
        let completedAt = complete ? stamp(of: run[completeIndex!]) : nil
        return Progress(complete: complete, completedAt: completedAt, inProgress: !complete && activityIndex != nil, bytes: bytes, total: total)
    }

    /// The `[YYYY-MM-DD HH:MM:SS]` stamp a Steam log line starts with, in local time.
    static func stamp(of line: String) -> Date? {
        guard line.hasPrefix("["), let close = line.firstIndex(of: "]") else { return nil }
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"; f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = .current
        return f.date(from: String(line[line.index(after: line.startIndex)..<close]))
    }

    /// Whether a running client is stuck after its update (issue #9, SteamFirstStart): the newest
    /// bootstrap run completed, and neither since then nor since this client started has it
    /// connected, for SteamFirstStart.patience. A run still downloading is never stuck, and an
    /// update completed by an earlier client (one closed after `setup`) does not count against
    /// a client that has just started.
    public static func isHung(steamRoot root: URL, clientStarted: Date?, now: Date = Date()) -> Bool {
        let logs = root.appending(path: "logs")
        let text = (try? String(contentsOf: logs.appending(path: "bootstrap_log.txt"), encoding: .utf8)) ?? ""
        guard let done = progress(log: text).completedAt else { return false }
        let since = max(done, clientStarted ?? done)
        let connected = SteamFirstStart.lastTimestamp(in: logs.appending(path: "connection_log.txt"), matching: nil)
        return SteamFirstStart.isHung(bootstrapDone: since, lastConnection: connected, everLoggedIn: everSignedIn(steamRoot: root), now: now)
    }
}

/// The lines of a process listing that belong to one environment, so a game Steam for Mac or
/// another Wine runs from a folder of the same name is not taken for this environment's (used by
/// `highball embedded`; the app keeps its own listing). A process is this environment's when:
/// 1. its environment can be read and its WINEPREFIX is this prefix (another one, or none, makes
///    it someone else's);
/// 2. its environment cannot be read (another user's process, or an Apple binary, whose
///    environment the kernel returns empty) and its command line names a path under this prefix,
///    or a Windows path ("C:\…") while this environment's wineserver runs.
public enum PrefixProcesses {
    public enum Owner: Equatable, Sendable { case ours, foreign }

    public static func owner(commandLine: String, environment: [String: String]?, prefixPaths: [String], serverRunning: Bool) -> Owner {
        if let environment, !environment.isEmpty {
            guard let declared = environment["WINEPREFIX"], !declared.isEmpty else { return .foreign }
            let path = ProcessTable.canonical(declared)
            return prefixPaths.contains(path) ? .ours : .foreign
        }
        if prefixPaths.contains(where: { commandLine.contains($0 + "/") }) { return .ours }
        if serverRunning, commandLine.range(of: #"(^|[\s"'])[A-Za-z]:\\"#, options: .regularExpression) != nil { return .ours }
        return .foreign
    }

    /// The canonical spellings of a prefix's path (/var and /private/var are the same folder).
    public static func paths(of prefix: URL) -> [String] {
        Array(Set([prefix.path, ProcessTable.canonical(prefix.path), prefix.resolvingSymlinksInPath().path]))
            .map { $0.hasSuffix("/") ? String($0.dropLast()) : $0 }
    }

    /// The lines of `ps` (`ps axww`, pid first) that are this environment's. `candidates`, when
    /// given, keeps only lines containing one of them (case-insensitive) before any environment is
    /// read, which keeps a frequent caller fast.
    public static func lines(ps: String, prefix: URL, candidates: [String]? = nil, serverRunning: Bool,
                             environment: (pid_t) -> [String: String]?) -> String {
        let prefixPaths = paths(of: prefix)
        var kept: [Substring] = []
        for line in ps.split(whereSeparator: \.isNewline) {
            if let candidates, !candidates.contains(where: { line.range(of: $0, options: .caseInsensitive) != nil }) { continue }
            let trimmed = line.drop { $0 == " " }
            guard let pid = Int32(trimmed.prefix { $0.isNumber }) else { continue }
            if owner(commandLine: String(line), environment: environment(pid), prefixPaths: prefixPaths, serverRunning: serverRunning) == .ours {
                kept.append(line)
            }
        }
        return kept.joined(separator: "\n")
    }

    /// The current listing, this environment's lines only.
    public static func currentList(prefix: URL, candidates: [String]? = nil) -> String {
        lines(ps: SessionWatch.currentProcessList(), prefix: prefix, candidates: candidates,
              serverRunning: ProcessTable.liveServer(forPrefix: prefix) != nil,
              environment: { ProcessTable.commandLineAndEnvironment(of: $0)?.environment })
    }
}
