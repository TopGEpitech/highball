import Foundation

// Compatibility sources besides highball-db, used by `highball embedded compat`. Each comes from
// another open project, with its licence beside the data (embedded/third-party, THIRD_PARTY.md).

/// MetalSharp's table of Steam games to graphics routes (configs/mtsp-rules.toml, AGPL-3.0,
/// github.com/metalsharp/MetalSharp). Used only for a game highball-db gives no renderer.
public struct MetalSharpRules: Sendable {
    public struct Rule: Sendable, Equatable {
        public var pipeline: String
        public var name: String?
    }

    public let byAppID: [Int: Rule]

    public init(rules: [Int: Rule]) { byAppID = rules }

    public init(file: URL) {
        self.init(rules: (try? String(contentsOf: file, encoding: .utf8)).map(Self.parse) ?? [:])
    }

    public subscript(appid: Int) -> Rule? { byAppID[appid] }

    /// Reads the `[overrides.<appid>]` tables and their `pipeline` and `name` keys; the nested
    /// tables (`[overrides.<appid>.dependencies]`) and every other key are left alone.
    static func parse(_ text: String) -> [Int: Rule] {
        var rules: [Int: Rule] = [:]
        var current: Int?
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[") {
                current = nil
                if let m = line.wholeMatch(of: #/\[overrides\.([0-9]+)\]/#) { current = Int(m.1) }
                continue
            }
            guard let appid = current, let m = line.wholeMatch(of: #/([A-Za-z_]+)\s*=\s*"([^"]*)"\s*(#.*)?/#) else { continue }
            let key = String(m.1), value = String(m.2)
            if key == "pipeline" { rules[appid, default: Rule(pipeline: value, name: nil)].pipeline = value }
            if key == "name" { rules[appid, default: Rule(pipeline: "", name: nil)].name = value }
        }
        return rules.filter { !$0.value.pipeline.isEmpty }
    }

    /// The Highball renderer for a MetalSharp route: `dxmt` and `dxmt_32` are DXMT, `d3d9` goes to
    /// DXVK's Direct3D 9 (d9vk), `wine_bare` to Wine's own. `d3dmetal` and `vkd3d` are DirectX 12,
    /// returned as nil: the caller serves them with Mullion when it has it.
    public static func renderer(forPipeline pipeline: String) -> String? {
        switch pipeline {
        case "dxmt", "dxmt_32": return "dxmt"
        case "d3d9": return "dxvk"
        case "wine_bare": return "wined3d"
        default: return nil
        }
    }

    public static let direct3D12Pipelines: Set<String> = ["d3dmetal", "vkd3d"]
}

/// The Steam games Obelisk's notes say cannot run on a Mac because of their anti-cheat
/// (crates/game-runtime/notes.json, GPL-3.0, github.com/Zagrios/Obelisk), as derived into
/// embedded/third-party/obelisk/blocked.json.
public struct ObeliskBlocked: Sendable {
    public struct Row: Codable, Sendable, Equatable {
        public var steam_appid: Int
        public var name: String
        public var anticheat: String?
    }
    struct File: Codable { var games: [Row] }

    public let byAppID: [Int: Row]
    public init(rows: [Row]) { byAppID = Dictionary(rows.map { ($0.steam_appid, $0) }, uniquingKeysWith: { a, _ in a }) }
    public init(file: URL) {
        let rows = (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(File.self, from: $0) }?.games ?? []
        self.init(rows: rows)
    }
    public subscript(appid: Int) -> Row? { byAppID[appid] }
}

/// Easy Anti-Cheat in an installed Windows game, found on disk the way Obelisk finds it
/// (crates/game-runtime/src/easy_anti_cheat.rs, GPL-3.0): a bootstrapper program beside an
/// `EasyAntiCheat` folder whose `Settings.json` names the game's program, in the game's folder or
/// a folder at most two below it. The bootstrapper is told by the description in its version
/// resource, "Easy Anti-Cheat Bootstrapper" (Epic Online Services' adds " (EOS)"), whatever its
/// file is called. Links are not followed; at most 256 folders are looked into. The anti-cheat
/// refuses Wine under Rosetta.
public enum EasyAntiCheatScan {
    static let folderName = "EasyAntiCheat"
    static let settingsName = "Settings.json"
    static let bootstrapperDescription = "Easy Anti-Cheat Bootstrapper"
    static let depth = 2
    static let folderLimit = 256
    static let settingsLimit = 64 * 1024
    /// A bootstrapper is small; a larger file is not read whole for its description.
    static let programLimit = 32 * 1024 * 1024

    /// The bootstrapper's path relative to `install`, or nil when the game carries no Easy Anti-Cheat.
    public static func bootstrapper(in install: URL) -> String? {
        var queue: [(String, Int)] = [("", 0)]
        var looked = 0
        while !queue.isEmpty, looked < folderLimit {
            let (folder, level) = queue.removeFirst()
            looked += 1
            let dir = folder.isEmpty ? install : install.appending(path: folder, directoryHint: .isDirectory)
            let entries = Self.entries(of: dir)
            if let found = beside(dir, entries: entries) { return folder.isEmpty ? found : folder + "/" + found }
            guard level < depth else { continue }
            for e in entries where e.isFolder && !e.name.hasPrefix(".") {
                queue.append((folder.isEmpty ? e.name : folder + "/" + e.name, level + 1))
            }
        }
        return nil
    }

    struct Entry { let name: String; let isFolder: Bool }

    /// A folder's entries by name, links left out.
    static func entries(of dir: URL) -> [Entry] {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: dir.path) else { return [] }
        return names.sorted().compactMap { name in
            guard let attrs = try? fm.attributesOfItem(atPath: dir.appending(path: name).path),
                  let type = attrs[.type] as? FileAttributeType, type != .typeSymbolicLink else { return nil }
            return Entry(name: name, isFolder: type == .typeDirectory)
        }
    }

    static func beside(_ dir: URL, entries: [Entry]) -> String? {
        guard let folder = entries.first(where: { $0.isFolder && $0.name.caseInsensitiveCompare(folderName) == .orderedSame }) else { return nil }
        let eac = dir.appending(path: folder.name, directoryHint: .isDirectory)
        guard let settings = Self.entries(of: eac).first(where: { !$0.isFolder && $0.name.caseInsensitiveCompare(settingsName) == .orderedSame }),
              namesAProgram(eac.appending(path: settings.name)) else { return nil }
        return entries.first { e in
            !e.isFolder && e.name.lowercased().hasSuffix(".exe") && isBootstrapper(dir.appending(path: e.name))
        }?.name
    }

    /// The settings name the game's program in `executable`, as a relative path inside the folder.
    /// Publishers write it with single backslashes (Halo Infinite's `game\HaloInfinite.exe`) and
    /// with a byte order mark (ELDEN RING), so it is read as text, not as strict JSON.
    static func namesAProgram(_ file: URL) -> Bool {
        guard let size = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int), size <= settingsLimit,
              let data = try? Data(contentsOf: file) else { return false }
        let text = String(decoding: data, as: UTF8.self)
        guard let m = text.firstMatch(of: #/"executable"\s*:\s*"((?:[^"\\]|\\.)*)"/#) else { return false }
        let path = String(m.1).replacingOccurrences(of: "\\\\", with: "/").replacingOccurrences(of: "\\", with: "/")
        return !path.isEmpty && !path.hasPrefix("/") && !path.contains(":") && !path.split(separator: "/").contains("..")
    }

    /// Whether the program's version resource describes it as the bootstrapper: its description
    /// is stored as UTF-16LE text in the file.
    static func isBootstrapper(_ program: URL) -> Bool {
        guard let size = (try? FileManager.default.attributesOfItem(atPath: program.path)[.size] as? Int), size <= programLimit,
              let data = try? Data(contentsOf: program, options: .mappedIfSafe),
              data.starts(with: [0x4D, 0x5A]) else { return false }
        let needle = Data(bootstrapperDescription.utf16.flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] })
        return data.range(of: needle) != nil
    }
}
