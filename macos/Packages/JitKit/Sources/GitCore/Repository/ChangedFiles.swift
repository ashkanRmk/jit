import Darwin
import Foundation
import Synchronization

/// Cheap evidence of which version of a file a status saw (ADR-0064). The only rule for callers: remember the
/// stamp a view was loaded with, and reload when `ChangedFiles.stamp(for:)` returns a different one.
///
/// Equal stamps mean the file's diff and line counts are the same. Different stamps mean they may differ.
/// Everything that can alter a diff is folded in, and a file that can't be judged gets a stamp that equals no
/// other stamp. In-memory comparison only; never persisted, and never proof for a write (`SnapshotToken` is).
public struct FileStamp: Sendable, Hashable {
    fileprivate let digest: Int
    /// Not zero: nothing vouches for this version, so the stamp equals no other stamp.
    fileprivate let uncertainty: UInt64

    fileprivate init(digest: Int, isCertain: Bool) {
        self.digest = digest
        uncertainty = isCertain ? 0 : Self.uncertainties.add(1, ordering: .relaxed).newValue
    }

    private static let uncertainties = Atomic<UInt64>(0)
}

/// The files Git lists as changed, each with a `FileStamp`. Equal values mean nothing shown for any file can
/// be out of date; comparing is constant time.
public struct ChangedFiles: Sendable, Equatable {
    public let entries: StatusEntries
    /// Parallel to `entries`.
    private let stamps: [FileStamp]
    /// For files Git doesn't list: only the facts shared by every file.
    private let unlisted: FileStamp
    private let digest: Int

    public static let none = ChangedFiles(entries: .empty, stamps: [], unlisted: FileStamp(digest: 0, isCertain: true))

    fileprivate init(entries: StatusEntries, stamps: [FileStamp], unlisted: FileStamp) {
        self.entries = entries
        self.stamps = stamps
        self.unlisted = unlisted
        var hasher = Hasher()
        hasher.combine(stamps)
        digest = hasher.finalize()
    }

    public func stamp(at index: Int) -> FileStamp { stamps[index] }

    /// The stamp of the file at `path` (relative to the working tree), listed or not.
    /// Git lists an untracked folder instead of the files in it, so such a file has its folder's stamp.
    public func stamp(for path: String) -> FileStamp {
        (entries.index(of: path) ?? entries.index(ofFolderContaining: path)).map { stamps[$0] } ?? unlisted
    }

    public static func == (a: Self, b: Self) -> Bool {
        a.digest == b.digest && a.unlisted == b.unlisted && a.stamps.count == b.stamps.count
    }
}

/// Builds `ChangedFiles` from one status result: `lstat` calls only, no Git process and no file content.
struct FileStamper {
    let topLevel: String
    let gitDirectory: String
    let commonDirectory: String
    /// Changes when every file must be reloaded whatever its stamp said (⌘R, returning to the tab).
    let epoch: UInt64
    let worktreeVolume: VolumeClock
    let gitVolume: VolumeClock

    private static let epochs = Atomic<UInt64>(0)
    static func newEpoch() -> UInt64 { epochs.add(1, ordering: .relaxed).newValue }

    init(info: RepositoryInfo, topLevel: String, epoch: UInt64) {
        self.init(
            topLevel: topLevel, gitDirectory: info.gitDirectory, commonDirectory: info.commonDirectory, epoch: epoch,
            worktreeVolume: VolumeClock(path: topLevel), gitVolume: VolumeClock(path: info.gitDirectory))
    }

    init(
        topLevel: String, gitDirectory: String, commonDirectory: String, epoch: UInt64, worktreeVolume: VolumeClock,
        gitVolume: VolumeClock
    ) {
        self.topLevel = topLevel
        self.gitDirectory = gitDirectory
        self.commonDirectory = commonDirectory
        self.epoch = epoch
        self.worktreeVolume = worktreeVolume
        self.gitVolume = gitVolume
    }

    func stamp(_ entries: StatusEntries, head: String?) -> ChangedFiles {
        // What every file's diff depends on. Git's file-system events can't tell these apart from an ordinary
        // `git add` (directory-level streams name only `.git`), so the files themselves are the evidence.
        var shared = Evidence()
        shared.combine(epoch)
        shared.combine(head)
        for path in [
            commonDirectory + "/config", gitDirectory + "/config.worktree", commonDirectory + "/info/attributes",
        ] {
            shared.combine(FileMetadata.read(path, clock: gitVolume))
        }
        // Git falls back to the index's `.gitattributes` when the working tree has none.
        for index in 0..<entries.count where entries.isAttributesFile(at: index) {
            shared.combine(bytes: entries.recordBytes(at: index))
        }

        var attributes = AttributesEvidence(topLevel: Array(topLevel.utf8), clock: worktreeVolume)
        var stamps: [FileStamp] = []
        stamps.reserveCapacity(entries.count)
        for index in 0..<entries.count {
            var evidence = shared
            // Git's own record: kind, codes, modes, object ids, path. It says nothing about the content of the
            // working-tree file, and for a submodule not even which commit is checked out.
            evidence.combine(bytes: entries.recordBytes(at: index))
            if entries.isSubmodule(at: index) { evidence.isCertain = false }
            let path = entries.pathBytes(at: index)
            // An untracked folder: its own metadata says nothing about edits to the files in it.
            if path.last == UInt8(ascii: "/") { evidence.isCertain = false }
            evidence.combine(attributes.evidence(forFileAt: path))
            if let original = entries.originalPathBytes(at: index) {
                evidence.combine(bytes: original)
                evidence.combine(attributes.evidence(forFileAt: original))
            }
            evidence.combine(FileMetadata.read(attributes.absolute(path), clock: worktreeVolume))
            stamps.append(evidence.stamp())
        }
        return ChangedFiles(entries: entries, stamps: stamps, unlisted: shared.stamp())
    }
}

/// Accumulates what a stamp is made of.
private struct Evidence {
    private var hasher = Hasher()
    var isCertain = true

    mutating func combine(_ value: some Hashable) { hasher.combine(value) }
    mutating func combine(bytes: ArraySlice<UInt8>) {
        hasher.combine(bytes.count)
        bytes.withUnsafeBytes { hasher.combine(bytes: $0) }
    }
    mutating func combine(_ metadata: FileMetadata) {
        hasher.combine(metadata)
        if !metadata.isTrusted { isCertain = false }
    }
    mutating func combine(_ other: Evidence) {
        hasher.combine(other.hasher.finalize())
        if !other.isCertain { isCertain = false }
    }

    func stamp() -> FileStamp { FileStamp(digest: hasher.finalize(), isCertain: isCertain) }
}

/// The `.gitattributes` files that apply to a path: its folder's and those of every folder above.
private struct AttributesEvidence {
    private let root: [UInt8]
    private let clock: VolumeClock
    private var folders: [ArraySlice<UInt8>: Evidence] = [:]
    /// Git lists paths in order, so neighbours usually share a folder.
    private var last: (folder: ArraySlice<UInt8>, evidence: Evidence)?

    init(topLevel: [UInt8], clock: VolumeClock) {
        root = topLevel + [UInt8(ascii: "/")]
        self.clock = clock
    }

    func absolute(_ path: ArraySlice<UInt8>) -> [UInt8] {
        // Untracked folders end in `/`, which would make `lstat` follow a link.
        root + (path.last == UInt8(ascii: "/") ? path.dropLast() : path)
    }

    mutating func evidence(forFileAt path: ArraySlice<UInt8>) -> Evidence {
        let trimmed = path.last == UInt8(ascii: "/") ? path.dropLast() : path
        return evidence(inFolder: trimmed.lastIndex(of: UInt8(ascii: "/")).map { trimmed[..<$0] } ?? [])
    }

    private mutating func evidence(inFolder folder: ArraySlice<UInt8>) -> Evidence {
        if let last, last.folder == folder { return last.evidence }
        let evidence: Evidence
        if let known = folders[folder] {
            evidence = known
        } else {
            var found =
                folder.isEmpty
                ? Evidence()
                : self.evidence(inFolder: folder.lastIndex(of: UInt8(ascii: "/")).map { folder[..<$0] } ?? [])
            let separator = folder.isEmpty ? [] : [UInt8(ascii: "/")]
            found.combine(FileMetadata.read(root + folder + separator + Self.name, clock: clock))
            folders[folder] = found
            evidence = found
        }
        last = (folder, evidence)
        return evidence
    }

    static let name = Array(".gitattributes".utf8)
}

/// What the file system says about one path, without opening the file.
struct FileMetadata: Sendable, Hashable {
    private var device: Int32 = 0
    private var inode: UInt64 = 0
    private var mode: UInt16 = 0
    private var size: Int64 = 0
    private var modified: Int64 = 0
    /// Also set by the kernel when a tool restores the modification time.
    private var changed: Int64 = 0
    private var exists = false
    /// `false`: the path couldn't be read, or its timestamp can't rule out another change.
    private(set) var isTrusted = true

    static func read(_ path: String, clock: VolumeClock) -> FileMetadata { read(Array(path.utf8), clock: clock) }

    static func read(_ path: [UInt8], clock: VolumeClock) -> FileMetadata {
        var info = stat()
        let result = (path + [0]).withUnsafeBufferPointer { bytes in
            bytes.withMemoryRebound(to: CChar.self) { $0.baseAddress.map { lstat($0, &info) } ?? -1 }
        }
        var metadata = FileMetadata()
        guard result == 0 else {
            metadata.isTrusted = errno == ENOENT || errno == ENOTDIR
            return metadata
        }
        metadata.exists = true
        metadata.device = info.st_dev
        metadata.inode = info.st_ino
        metadata.mode = info.st_mode
        metadata.size = Int64(info.st_size)
        metadata.modified = Self.nanoseconds(info.st_mtimespec)
        metadata.changed = Self.nanoseconds(info.st_ctimespec)
        metadata.isTrusted = clock.trusts(max(metadata.modified, metadata.changed))
        return metadata
    }

    static func nanoseconds(_ time: timespec) -> Int64 { Int64(time.tv_sec) * 1_000_000_000 + Int64(time.tv_nsec) }
}

/// How far the timestamps of a volume can be trusted. APFS records nanoseconds. Other volumes (exFAT, HFS+,
/// network shares) may record whole seconds, so a second change right after the first can leave the same
/// timestamp behind: a file changed moments ago is not trusted there until the moment has passed.
struct VolumeClock: Sendable {
    /// Changes newer than this can't be told apart from later ones; `nil` trusts every timestamp.
    private let untrustedSince: Int64?

    init(path: String) {
        var volume = statfs()
        guard statfs(path, &volume) == 0 else {
            self.init(precise: false, isLocal: false)
            return
        }
        let type = withUnsafeBytes(of: volume.f_fstypename) { bytes in
            String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
        }
        self.init(precise: type == "apfs", isLocal: volume.f_flags & UInt32(MNT_LOCAL) != 0)
    }

    /// - Parameter isLocal: a server's clock may differ from this Mac's, so shares get a longer window.
    init(precise: Bool, isLocal: Bool, now: Date = Date()) {
        let window: TimeInterval = isLocal ? 3 : 60
        untrustedSince = precise ? nil : Int64((now.timeIntervalSince1970 - window) * 1_000_000_000)
    }

    func trusts(_ timestamp: Int64) -> Bool { untrustedSince.map { timestamp < $0 } ?? true }
}
