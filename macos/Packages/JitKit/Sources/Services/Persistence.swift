import Darwin
import Foundation
import Synchronization
import os

let persistenceLog = Logger(subsystem: "jit.app", category: "persistence")

/// Where Jit keeps its small JSON files: `~/Library/Application Support/Jit` (`0700`).
public struct StoreLocation: Sendable {
    public let directory: URL

    public init(directory: URL) {
        self.directory = directory
    }

    /// The user's own folder, for the app itself only. `JIT_APP_SUPPORT=<dir>` (screenshot and benchmark scripts)
    /// points it elsewhere. Tests and command-line tools get a temporary folder of their own, so a store that was
    /// given no location never writes into the user's state.
    public static func applicationSupport() -> StoreLocation {
        applicationSupport(environment: ProcessInfo.processInfo.environment, mainBundle: Bundle.main.bundleURL)
    }

    static func applicationSupport(environment: [String: String], mainBundle: URL) -> StoreLocation {
        if let override = environment["JIT_APP_SUPPORT"], !override.isEmpty {
            return StoreLocation(directory: URL(fileURLWithPath: override, isDirectory: true))
        }
        // The app-level tests run inside the app; Xcode tells it so.
        guard mainBundle.pathExtension == "app", !environment.keys.contains(where: { $0.hasPrefix("XCTest") }) else {
            return ofThisProcess
        }
        let base =
            FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory() + "/Library/Application Support", isDirectory: true)
        return StoreLocation(directory: base.appendingPathComponent("Jit", isDirectory: true))
    }

    private static let ofThisProcess = StoreLocation(
        directory: FileManager.default.temporaryDirectory
            .appendingPathComponent("jit-state-\(UUID().uuidString)", isDirectory: true))

    public func url(_ fileName: String) -> URL { directory.appendingPathComponent(fileName) }

    func ensureDirectory() throws {
        let path = directory.path
        if !FileManager.default.fileExists(atPath: path) {
            try FileManager.default.createDirectory(
                atPath: path, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
    }
}

/// Versioned JSON files: atomic `0600` writes, corrupt or unknown-version files backed up and reset.
public enum JSONFile {
    public enum LoadOutcome<Value> {
        case loaded(Value)
        case missing
        /// The file was unreadable or from an unknown version; it was moved to `backup`.
        case reset(backup: URL?)

        public var value: Value? {
            if case .loaded(let value) = self { return value }
            return nil
        }
    }

    private struct VersionProbe: Decodable {
        let version: Int?
    }

    public static func load<Value: Decodable>(
        _ type: Value.Type, at url: URL, version: Int
    ) -> LoadOutcome<Value> {
        guard let data = FileManager.default.contents(atPath: url.path) else { return .missing }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let probe = try? decoder.decode(VersionProbe.self, from: data), probe.version == version,
            let value = try? decoder.decode(Value.self, from: data)
        {
            return .loaded(value)
        }
        return .reset(backup: backUp(url))
    }

    /// Moves an unusable file aside as `<name>.bak-<timestamp>` so nothing is silently lost.
    static func backUp(_ url: URL) -> URL? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let backup = URL(fileURLWithPath: url.path + ".bak-" + formatter.string(from: Date()))
        try? FileManager.default.removeItem(at: backup)
        do {
            try FileManager.default.moveItem(at: url, to: backup)
            persistenceLog.error("Unreadable \(url.lastPathComponent, privacy: .public); backed up and reset")
            return backup
        } catch {
            return nil
        }
    }

    public static func encode<Value: Encodable>(_ value: Value) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(value)
    }

    /// Writes `data` to a new `0600` temporary file in the same directory and renames it over `url`, so
    /// readers see the old or the new file, never a partial one.
    public static func write(_ data: Data, to url: URL) throws {
        try StoreLocation(directory: url.deletingLastPathComponent()).ensureDirectory()
        let temporary = url.deletingLastPathComponent()
            .appendingPathComponent(".\(url.lastPathComponent).tmp-\(UUID().uuidString)").path
        let descriptor = open(temporary, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw CocoaError(.fileWriteUnknown) }
        var ok = true
        data.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count, let base = buffer.baseAddress {
                let written = Darwin.write(descriptor, base + offset, buffer.count - offset)
                if written <= 0 {
                    if written < 0, errno == EINTR { continue }
                    ok = false
                    return
                }
                offset += written
            }
        }
        if ok, fsync(descriptor) != 0 { ok = false }
        close(descriptor)
        guard ok, rename(temporary, url.path) == 0 else {
            unlink(temporary)
            throw CocoaError(.fileWriteUnknown)
        }
    }
}

/// Serializes one file's writes and orders them by generation, so a slower, older write can never land
/// over a newer one, and `flush()` waits for a write already in progress.
final class WriteGate: Sendable {
    private let lastWritten = Mutex<UInt64>(0)

    func write(_ data: Data, to url: URL, generation: UInt64) {
        lastWritten.withLock { last in
            guard generation > last else { return }
            do {
                try JSONFile.write(data, to: url)
                last = generation
            } catch {
                persistenceLog.error("Failed to write \(url.lastPathComponent, privacy: .public)")
            }
        }
    }
}

/// Coalesces bursts of changes into one write, 500 ms after the last change, using a single cancellable
/// one-shot task (never a repeating timer). Encoding happens on the main actor (small values); the
/// file write happens off it. `flush()` writes synchronously (app termination) after any write in progress.
@MainActor
public final class DebouncedWriter {
    public let url: URL
    private let delay: Duration
    private let gate = WriteGate()
    private var generation: UInt64 = 0
    private var pending: Task<Void, Never>?
    private var makeData: (@MainActor () -> Data?)?

    public init(url: URL, delay: Duration = .milliseconds(500)) {
        self.url = url
        self.delay = delay
    }

    public var hasPendingWrite: Bool { makeData != nil }

    public func schedule(_ makeData: @escaping @MainActor () -> Data?) {
        self.makeData = makeData
        pending?.cancel()
        pending = Task { [weak self, delay] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self else { return }
            let data = self.makeData?()
            self.makeData = nil
            self.pending = nil
            self.generation += 1
            if let data { await Self.write(data, to: self.url, gate: self.gate, generation: self.generation) }
        }
    }

    public func flush() {
        pending?.cancel()
        pending = nil
        generation += 1
        // Even with nothing new to write, taking the gate waits for an in-flight write to finish.
        let data = makeData?() ?? Data()
        makeData = nil
        if data.isEmpty {
            gate.write(Data(), to: url, generation: 0)
        } else {
            gate.write(data, to: url, generation: generation)
        }
    }

    @concurrent
    private static func write(_ data: Data, to url: URL, gate: WriteGate, generation: UInt64) async {
        gate.write(data, to: url, generation: generation)
    }
}
