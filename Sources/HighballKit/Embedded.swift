import Darwin
import Foundation

/// Highball driven by another program (`highball embedded …`): standard output carries one JSON
/// object per line (NDJSON), everything else goes to standard error, and the caller sets three
/// variables. `HIGHBALL_HOME` holds the data, `HIGHBALL_PACK` the folder the engine ships in
/// (`bin/highball`, `highball-db/{db,recipes}`, `manifest/engine-manifest.json`), and
/// `HIGHBALL_EMBEDDED=1` keeps Highball away from everything that is not its own: no osascript or
/// `open` towards Highball.app, no read of an installed Highball.app, of Highball's own config file,
/// or of Steam for Mac, and no licence-gated renderer (Apple's D3DMetal) installed or offered.
/// See docs/embedded.md for the contract.
public enum Embedded {
    /// Whether this process runs embedded (`HIGHBALL_EMBEDDED=1`).
    public static var isOn: Bool { ProcessInfo.processInfo.environment["HIGHBALL_EMBEDDED"] == "1" }

    /// The one environment embedded mode uses, holding the Windows Steam client.
    public static let bottleName = "Steam"
    /// What `setup` needs free before it downloads anything: the engine (about 1.2 GB unpacked),
    /// the environment and the Steam client, with room left over.
    public static let minimumFreeBytes: Int64 = 4 * 1_073_741_824
    /// macOS 14 is Highball's own floor.
    public static let minimumMacOSMajor = 14
    /// Steamworks Common Redistributables, which Steam installs beside games: not a game.
    public static let ignoredAppIDs: Set<Int> = [228980]
    /// The renderers a manifest lists for `doctor` before its engine is installed, in the order
    /// launches prefer them. Wine's own Direct3D is always there.
    public static let rendererOrder = ["dxmt", "dxvk", "mullion", "wined3d"]
    /// The renderer that serves DirectX 12 without Apple's D3DMetal, when the engine ships it. A
    /// database row that names D3DMetal is launched with it.
    public static let direct3D12Renderer: String? = "mullion"

    /// The pack folder the caller ships (HIGHBALL_PACK), or the folder above `bin/highball` when
    /// the variable is absent and the binary sits in a pack.
    public struct Pack: Sendable {
        public let root: URL
        public init(root: URL) { self.root = root }

        public static func current(environment: [String: String] = ProcessInfo.processInfo.environment,
                                   executable: URL = URL(fileURLWithPath: CommandLine.arguments.first ?? "")) -> Pack? {
            if let p = environment["HIGHBALL_PACK"], !p.isEmpty { return Pack(root: URL(fileURLWithPath: p, isDirectory: true)) }
            let above = executable.resolvingSymlinksInPath().deletingLastPathComponent().deletingLastPathComponent()
            let pack = Pack(root: above)
            return FileManager.default.fileExists(atPath: pack.manifest.path) ? pack : nil
        }

        public var manifest: URL { root.appending(path: "manifest/engine-manifest.json") }
        public var gameDB: URL { root.appending(path: "highball-db/db/games", directoryHint: .isDirectory) }
        public var anticheat: URL { root.appending(path: "highball-db/db/anticheat.json") }
        public var recipes: URL { root.appending(path: "highball-db/recipes", directoryHint: .isDirectory) }
        /// Players' reports and the engines the database names, derived from highball-db when the
        /// pack is built (embedded/derive-compat-facts.py).
        public var compatFacts: URL { root.appending(path: "highball-db/derived-embedded/compat-facts.json") }
        /// MetalSharp's game-to-route table (AGPL-3.0), used when highball-db has no renderer.
        public var metalSharpRules: URL { root.appending(path: "third-party/metalsharp/mtsp-rules.toml") }
        /// The games Obelisk's notes say an anti-cheat blocks (GPL-3.0).
        public var obeliskBlocked: URL { root.appending(path: "third-party/obelisk/blocked.json") }

        /// A recipe of the pack's database by id, from its launchers, games or tweaks.
        public func recipe(_ id: String) -> Recipe? {
            for kind in ["launchers", "games", "tweaks"] {
                let file = recipes.appending(path: "\(kind)/\(id).json")
                if let r = try? Recipe.load(from: file) { return r }
            }
            return nil
        }
    }
}

// MARK: - Errors

/// A failure as the caller sees it: a stable code it can translate, and a message for its logs.
public struct EmbeddedError: Error, Equatable, CustomStringConvertible {
    public enum Code: String, Sendable, CaseIterable {
        case rosettaMissing = "rosetta-missing"
        case macOSTooOld = "macos-too-old"
        case diskFull = "disk-full"
        case network
        case checksum
        case engineMissing = "engine-missing"
        case bottleMissing = "bottle-missing"
        case steamMissing = "steam-missing"
        case steamHung = "steam-hung"
        case steamNotLoggedIn = "steam-not-logged-in"
        case gameNotInstalled = "game-not-installed"
        case gameBlocked = "game-blocked"
        case gameExitedEarly = "game-exited-early"
        case cancelled
        case `internal`
    }

    public let code: Code
    public let message: String
    public init(_ code: Code, _ message: String) { self.code = code; self.message = message }
    public var description: String { "\(code.rawValue): \(message)" }

    /// Any error thrown below the embedded commands, as one of the contract's codes.
    public static func classify(_ error: Error) -> EmbeddedError {
        if let e = error as? EmbeddedError { return e }
        if error is CancellationError { return EmbeddedError(.cancelled, "cancelled") }
        if let u = error as? URLError {
            if u.code == .cancelled { return EmbeddedError(.cancelled, "cancelled") }
            return EmbeddedError(.network, u.localizedDescription)
        }
        if let h = error as? HighballError {
            switch h {
            case .checksumMismatch: return EmbeddedError(.checksum, h.description)
            case .engineDamaged: return EmbeddedError(.engineMissing, h.description)
            case let .invalid(text) where text.hasPrefix("HTTP "): return EmbeddedError(.network, text)
            default:
                if isOutOfSpace(h.description) { return EmbeddedError(.diskFull, h.description) }
                return EmbeddedError(.internal, h.description)
            }
        }
        let ns = error as NSError
        if ns.domain == NSCocoaErrorDomain, ns.code == NSFileWriteOutOfSpaceError { return EmbeddedError(.diskFull, ns.localizedDescription) }
        if ns.domain == NSPOSIXErrorDomain, ns.code == Int(ENOSPC) { return EmbeddedError(.diskFull, ns.localizedDescription) }
        if ns.domain == NSURLErrorDomain {
            return ns.code == NSURLErrorCancelled ? EmbeddedError(.cancelled, "cancelled") : EmbeddedError(.network, ns.localizedDescription)
        }
        let text = String(describing: error)
        return EmbeddedError(isOutOfSpace(text) ? .diskFull : .internal, text)
    }

    static func isOutOfSpace(_ text: String) -> Bool {
        let t = text.lowercased()
        return t.contains("no space left") || t.contains("not enough space") || t.contains("out of space")
    }
}

// MARK: - JSON

/// A JSON value whose objects keep their keys in the order written, so every line reads with
/// `event` first. Encoded compactly on one line.
public indirect enum JSON: Equatable, Sendable, ExpressibleByStringLiteral, ExpressibleByIntegerLiteral, ExpressibleByBooleanLiteral, ExpressibleByNilLiteral {
    case null
    case bool(Bool)
    case int(Int64)
    case double(Double)
    case string(String)
    case array([JSON])
    case object([(String, JSON)])

    public init(stringLiteral value: String) { self = .string(value) }
    public init(integerLiteral value: Int) { self = .int(Int64(value)) }
    public init(booleanLiteral value: Bool) { self = .bool(value) }
    public init(nilLiteral: ()) { self = .null }

    /// A number from an Int.
    public static func num(_ v: Int) -> JSON { .int(Int64(v)) }
    /// A number, or null.
    public static func num(_ v: Int64?) -> JSON { v.map { .int($0) } ?? .null }
    /// A string, or null.
    public static func str(_ v: String?) -> JSON { v.map { .string($0) } ?? .null }

    public static func == (a: JSON, b: JSON) -> Bool { a.encoded == b.encoded }

    /// A copy of this object with `key` set (replaced in place, else appended).
    public func setting(_ key: String, _ value: JSON) -> JSON {
        guard case var .object(pairs) = self else { return self }
        if let i = pairs.firstIndex(where: { $0.0 == key }) { pairs[i].1 = value } else { pairs.append((key, value)) }
        return .object(pairs)
    }

    /// The value under `key` of an object.
    public subscript(key: String) -> JSON? {
        guard case let .object(pairs) = self else { return nil }
        return pairs.first { $0.0 == key }?.1
    }

    public var encoded: String {
        switch self {
        case .null: return "null"
        case let .bool(b): return b ? "true" : "false"
        case let .int(i): return String(i)
        case let .double(d): return d.isFinite ? String(d) : "null"
        case let .string(s): return Self.quote(s)
        case let .array(items): return "[" + items.map(\.encoded).joined(separator: ",") + "]"
        case let .object(pairs): return "{" + pairs.map { Self.quote($0.0) + ":" + $0.1.encoded }.joined(separator: ",") + "}"
        }
    }

    static func quote(_ s: String) -> String {
        var out = "\""
        for scalar in s.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            default:
                if scalar.value < 0x20 || scalar.value == 0x2028 || scalar.value == 0x2029 {
                    out += String(format: "\\u%04x", scalar.value)
                } else {
                    out.unicodeScalars.append(scalar)
                }
            }
        }
        return out + "\""
    }
}

// MARK: - Events

/// The lines of the contract. Every command writes progress and state lines while it works and
/// always ends with exactly one result line.
public enum EmbeddedEvent {
    public static func progress(step: String, component: String? = nil, bytes: Int64? = nil, total: Int64? = nil) -> JSON {
        var pairs: [(String, JSON)] = [("event", "progress"), ("step", .string(step))]
        if let component { pairs.append(("component", .string(component))) }
        if let bytes { pairs.append(("bytes", .int(bytes))) }
        if let total, total > 0 { pairs.append(("total", .int(total))) }
        return .object(pairs)
    }

    public static func state(_ state: String, _ fields: [(String, JSON)] = []) -> JSON {
        .object([("event", "state"), ("state", .string(state))] + fields)
    }

    public static func ok(_ data: JSON) -> JSON {
        .object([("event", "result"), ("ok", true), ("data", data)])
    }

    public static func failure(_ error: EmbeddedError) -> JSON {
        .object([("event", "result"), ("ok", false),
                 ("error", .object([("code", .string(error.code.rawValue)), ("message", .string(error.message))]))])
    }
}

/// Where the lines go: the process's original standard output, kept aside while standard output
/// itself is pointed at standard error, so nothing but the contract's lines can reach the caller's
/// stream (a stray print from deep inside goes to stderr instead). Every line is one write(2), so
/// it is flushed the moment it is written. The result line is written once.
public final class EmbeddedOutput: @unchecked Sendable {
    private let fd: Int32
    private let lock = NSLock()
    private var resultWritten = false
    /// Collects lines instead of writing them (tests).
    private var captured: [String]?

    public init(fd: Int32) { self.fd = fd }
    /// An output that keeps its lines in memory, for tests.
    public init(capturing: Bool) { self.fd = -1; self.captured = [] }

    /// Takes over standard output: the contract's lines keep the original descriptor (close on
    /// exec, so no child process can hold the caller's stream open), and descriptor 1 becomes a
    /// copy of standard error.
    public static func takeOverStandardOutput() -> EmbeddedOutput {
        fflush(stdout)
        let saved = dup(STDOUT_FILENO)
        _ = fcntl(saved, F_SETFD, FD_CLOEXEC)
        dup2(STDERR_FILENO, STDOUT_FILENO)
        return EmbeddedOutput(fd: saved)
    }

    public var lines: [String] { lock.lock(); defer { lock.unlock() }; return captured ?? [] }

    public func emit(_ value: JSON) {
        lock.lock(); defer { lock.unlock() }
        guard !resultWritten else { return }
        if case .string("result")? = value["event"] { resultWritten = true }
        write(value.encoded)
    }

    public func progress(_ step: String, component: String? = nil, bytes: Int64? = nil, total: Int64? = nil) {
        emit(EmbeddedEvent.progress(step: step, component: component, bytes: bytes, total: total))
    }

    public var finished: Bool { lock.lock(); defer { lock.unlock() }; return resultWritten }

    private func write(_ line: String) {
        if captured != nil { captured!.append(line); return }
        var bytes = Array((line + "\n").utf8)
        var offset = 0
        while offset < bytes.count {
            let n = bytes.withUnsafeMutableBytes { Darwin.write(fd, $0.baseAddress! + offset, $0.count - offset) }
            if n < 0 { if errno == EINTR { continue }; return }
            offset += n
        }
    }
}

/// Writes a line to standard error, for the caller's logs.
public func embeddedLog(_ text: String) {
    FileHandle.standardError.write(Data((text + "\n").utf8))
}
