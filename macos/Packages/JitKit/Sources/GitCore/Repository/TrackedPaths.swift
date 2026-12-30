import Foundation
import Synchronization

/// Tracked paths for the command palette's file source (P6.9): `git ls-files -z`, bounded.
public struct TrackedPaths: Sendable {
    public let paths: [String]
    /// More paths exist than `limit`; only the first `limit` (Git's index order) are listed.
    public let isTruncated: Bool
}

extension RepositoryHandle {
    /// The tracked paths in index order, at most `CacheLimits.paletteTrackedPaths`. Read-only. Git runs only when
    /// the index changed since the last call; `stdoutLimit` bounds memory.
    public nonisolated func trackedPaths() async throws(GitCoreError) -> TrackedPaths {
        guard let topLevel = info.topLevel else { return TrackedPaths(paths: [], isTruncated: false) }
        // Taken before Git reads the index, so a later change always shows.
        let index = FileMetadata.read(info.gitDirectory + "/index", clock: VolumeClock(path: info.gitDirectory))
        if let known = TrackedPathsCache.shared.paths(for: info.gitDirectory, index: index) { return known }
        let paths = try await listTrackedPaths(in: topLevel, limit: CacheLimits.paletteTrackedPaths)
        TrackedPathsCache.shared.store(paths, for: info.gitDirectory, index: index)
        return paths
    }

    private nonisolated func listTrackedPaths(in topLevel: String, limit: Int) async throws(GitCoreError)
        -> TrackedPaths
    {
        let output: ProcessOutput
        do {
            output = try await gitEngine.run(
                GitCommand(
                    ["ls-files", "-z", "--cached"], in: topLevel, kind: .read, timeout: .seconds(30),
                    stdoutLimit: 64 * 1024 * 1024))
        } catch {
            throw RepositoryDiscovery.classify(error, path: topLevel)
        }
        var paths: [String] = []
        paths.reserveCapacity(min(limit, 4096))
        var start = 0
        let bytes = output.stdout
        var truncated = false
        for index in bytes.indices where bytes[index] == 0 {
            if paths.count == limit {
                truncated = true
                break
            }
            if index > start { paths.append(String(decoding: bytes[start..<index], as: UTF8.self)) }
            start = index + 1
        }
        return TrackedPaths(paths: paths, isTruncated: truncated)
    }
}

/// Tracked paths of the most recently used repositories, each valid while its index file is unchanged
/// (ADR-0043: bounded, emptied under memory pressure).
final class TrackedPathsCache: Sendable {
    static let shared = TrackedPathsCache()

    private struct Item {
        let gitDirectory: String
        let index: FileMetadata
        let paths: TrackedPaths
    }
    /// Most recent first.
    private let items = Mutex<[Item]>([])

    private init() {
        // Lives as long as the process; never removed.
        NotificationCenter.default.addObserver(forName: CacheLimits.trimNotification, object: nil, queue: nil) {
            [weak self] _ in self?.items.withLock { $0.removeAll() }
        }
    }

    var count: Int { items.withLock { $0.count } }

    func paths(for gitDirectory: String, index: FileMetadata) -> TrackedPaths? {
        guard index.isTrusted else { return nil }
        return items.withLock { items in
            guard let position = items.firstIndex(where: { $0.gitDirectory == gitDirectory && $0.index == index })
            else { return nil }
            let item = items.remove(at: position)
            items.insert(item, at: 0)
            return item.paths
        }
    }

    func store(_ paths: TrackedPaths, for gitDirectory: String, index: FileMetadata) {
        guard index.isTrusted else { return }
        items.withLock { items in
            items.removeAll { $0.gitDirectory == gitDirectory }
            items.insert(Item(gitDirectory: gitDirectory, index: index, paths: paths), at: 0)
            if items.count > CacheLimits.paletteFileIndexRepositories { items.removeLast() }
        }
    }
}
