import Foundation
import GitTestKit
import Testing

@testable import GitCore

/// File stamps (ADR-0064): equal while a file's diff can't have changed, different as soon as it may have.
@Suite struct ChangedFilesTests {
    struct Fixture {
        let repo: TestRepo
        let handle: RepositoryHandle

        func read() async throws -> ChangedFiles {
            await handle.invalidate([.worktree])
            return try await handle.read().changedFiles
        }
    }

    /// Three tracked files with an unstaged change each, and an ignored folder.
    func fixture(_ sandbox: GitSandbox) async throws -> Fixture {
        let repo = try await sandbox.makeRepository()
        for name in ["a.txt", "b.txt", "src/c.txt"] { try repo.write(name, "one\n") }
        try repo.write(".gitignore", "build/\n")
        try await repo.commit("Initial")
        for name in ["a.txt", "b.txt", "src/c.txt"] { try repo.write(name, "one\ntwo\n") }
        let handle = try await sandbox.engine.openRepository(at: URL(fileURLWithPath: repo.path))
        return Fixture(repo: repo, handle: handle)
    }

    /// The paths whose stamp differs between two readings.
    func changed(_ a: ChangedFiles, _ b: ChangedFiles) -> Set<String> {
        Set(["a.txt", "b.txt", "src/c.txt"].filter { a.stamp(for: $0) != b.stamp(for: $0) })
    }

    let all: Set<String> = ["a.txt", "b.txt", "src/c.txt"]

    @Test func nothingChangesWhenOnlyIgnoredFilesDo() async throws {
        let f = try await fixture(try GitSandbox())
        let before = try await f.read()
        try f.repo.write("build/out.o", "x")
        let after = try await f.read()
        #expect(before == after)
        #expect(changed(before, after).isEmpty)
    }

    @Test func editingAListedFileChangesOnlyItsStampAndNotTheStatus() async throws {
        let f = try await fixture(try GitSandbox())
        let status = try await f.handle.status()
        let before = try await f.read()
        try f.repo.write("a.txt", "one\ntwo\nthree\n")
        let after = try await f.read()
        #expect(before != after)
        #expect(changed(before, after) == ["a.txt"])
        #expect(try await f.handle.status() == status)
    }

    @Test func sameSizeEditWithRestoredModificationTimeIsNoticed() async throws {
        let f = try await fixture(try GitSandbox())
        let before = try await f.read()
        try f.repo.overwriteKeepingModificationTime("a.txt", with: "ONE")
        #expect(changed(before, try await f.read()) == ["a.txt"])
    }

    @Test func outsideStagingChangesOnlyThatFile() async throws {
        let f = try await fixture(try GitSandbox())
        let before = try await f.read()
        try await f.repo.git("add", "b.txt")
        #expect(changed(before, try await f.read()) == ["b.txt"])
    }

    @Test func aCommitChangesEveryFileEvenUnlistedOnes() async throws {
        let f = try await fixture(try GitSandbox())
        let before = try await f.read()
        try await f.repo.git("commit", "-q", "--allow-empty", "-m", "Outside")
        let after = try await f.read()
        #expect(changed(before, after) == all)
        #expect(before.stamp(for: ".gitignore") != after.stamp(for: ".gitignore"))
    }

    @Test func leavingTheListChangesTheStamp() async throws {
        let f = try await fixture(try GitSandbox())
        let before = try await f.read()
        try await f.repo.git("checkout", "--", "a.txt")
        #expect(changed(before, try await f.read()) == ["a.txt"])
    }

    @Test func gitAttributesReachTheirFolderAndBelow() async throws {
        let f = try await fixture(try GitSandbox())
        let before = try await f.read()
        try f.repo.write("src/.gitattributes", "*.txt -diff\n")
        // An untracked `.gitattributes` is itself listed, which is allowed to reload more than needed.
        #expect(changed(before, try await f.read()).contains("src/c.txt"))

        // Ignored, so Git's status never mentions it; its folder's files still change.
        try f.repo.write(".git/info/exclude", ".gitattributes\n")
        let hidden = try await f.read()
        try f.repo.write("src/.gitattributes", "*.txt diff\n# again\n")
        #expect(changed(hidden, try await f.read()) == ["src/c.txt"])
        let nested = try await f.read()
        try f.repo.write(".gitattributes", "*.txt -diff\n")
        #expect(changed(nested, try await f.read()) == all)
    }

    @Test func configAndInfoAttributesReachEveryFile() async throws {
        let f = try await fixture(try GitSandbox())
        let before = try await f.read()
        try await f.repo.git("config", "core.autocrlf", "input")
        let configured = try await f.read()
        #expect(changed(before, configured) == all)
        try f.repo.write(".git/info/attributes", "*.txt -diff\n")
        #expect(changed(configured, try await f.read()) == all)
    }

    @Test func linkedWorktreeFollowsItsOwnAndTheSharedConfig() async throws {
        let f = try await fixture(try GitSandbox())
        let linked = TestRepo(sandbox: f.repo.sandbox, path: try await f.repo.addWorktree("wt", branch: "side"))
        try linked.write("a.txt", "linked\n")
        try await f.repo.git("config", "extensions.worktreeConfig", "true")
        let handle = try await f.repo.sandbox.engine.openRepository(at: URL(fileURLWithPath: linked.path))
        let fixture = Fixture(repo: linked, handle: handle)
        let first = try await fixture.read()
        #expect(first == (try await fixture.read()))
        try await linked.git("config", "--worktree", "core.autocrlf", "input")
        let second = try await fixture.read()
        #expect(first.stamp(for: "a.txt") != second.stamp(for: "a.txt"))
        try await f.repo.git("config", "core.autocrlf", "true")
        #expect(second.stamp(for: "a.txt") != (try await fixture.read()).stamp(for: "a.txt"))
    }

    @Test func aChangedSubmoduleNeverMatches() async throws {
        let sandbox = try GitSandbox()
        let library = try await sandbox.makeRepository("library")
        try await library.git("commit", "-q", "--allow-empty", "-m", "1")
        let f = try await fixture(sandbox)
        try await f.repo.git(
            "-c", "protocol.file.allow=always", "submodule", "--quiet", "add", "--", library.path, "library")
        try await f.repo.git("commit", "-q", "-m", "Submodule")
        let clean = try await f.read()
        #expect(clean == (try await f.read()))

        try await sandbox.git(["commit", "-q", "--allow-empty", "-m", "2"], in: f.repo.path + "/library")
        let first = try await f.read()
        let line = try await f.repo.git("status", "--porcelain=v2", "--", "library")
        let diff = try await f.repo.git("diff", "--", "library")
        try await sandbox.git(["commit", "-q", "--allow-empty", "-m", "3"], in: f.repo.path + "/library")
        // Why it can't be trusted: the same status line for a different diff.
        #expect(try await f.repo.git("status", "--porcelain=v2", "--", "library") == line)
        #expect(try await f.repo.git("diff", "--", "library") != diff)
        let second = try await f.read()
        #expect(first.stamp(for: "library") != second.stamp(for: "library"))
        #expect(changed(first, second).isEmpty)
    }

    @Test func filesInAnUntrackedFolderNeverMatch() async throws {
        let f = try await fixture(try GitSandbox())
        try f.repo.write("new/deep/d.txt", "one\n")
        let first = try await f.read()
        #expect(first.entries.index(of: "new/deep/d.txt") == nil)  // Git lists `new/` only
        try f.repo.write("new/deep/d.txt", "two\n")
        let second = try await f.read()
        #expect(first != second)
        #expect(first.stamp(for: "new/deep/d.txt") != second.stamp(for: "new/deep/d.txt"))
        #expect(first.stamp(for: "new.txt") == second.stamp(for: "new.txt"))
        #expect(changed(first, second).isEmpty)
    }

    @Test func renewingStampsChangesEveryFile() async throws {
        let f = try await fixture(try GitSandbox())
        let before = try await f.read()
        await f.handle.invalidate([.worktree], renewingStamps: true)
        let renewed = try await f.handle.read().changedFiles
        #expect(changed(before, renewed) == all)
        #expect(renewed == (try await f.read()))
    }

    @Test func findsPathsInEitherUnicodeForm() async throws {
        let f = try await fixture(try GitSandbox())
        let composed = "caf\u{E9}.txt"
        try f.repo.write(composed, "x\n")
        let files = try await f.read()
        let index = try #require(files.entries.index(of: composed.decomposedStringWithCanonicalMapping))
        #expect(files.entries.path(at: index) == composed)
        #expect(files.stamp(for: composed) == files.stamp(at: index))
        #expect(files.entries.index(of: "cafe.txt") == nil)
    }

    // MARK: Timestamps

    @Test func recentChangesAreNotTrustedOnCoarseVolumes() async throws {
        let start = Date()
        let f = try await fixture(try GitSandbox())
        let entries = try await f.read().entries
        func files(_ clock: VolumeClock) -> ChangedFiles {
            FileStamper(
                topLevel: f.repo.path, gitDirectory: f.repo.path + "/.git", commonDirectory: f.repo.path + "/.git",
                epoch: 1, worktreeVolume: clock, gitVolume: VolumeClock(precise: true, isLocal: true)
            ).stamp(entries, head: nil)
        }
        let precise = VolumeClock(precise: true, isLocal: true)
        #expect(files(precise) == files(precise))
        // Written a moment ago: never equal, not even to itself read again.
        let recent = VolumeClock(precise: false, isLocal: true, now: start)
        #expect(changed(files(recent), files(recent)) == all)
        // The same files once the moment has passed; a share needs longer (its clock may differ).
        let later = VolumeClock(precise: false, isLocal: true, now: Date().addingTimeInterval(10))
        #expect(files(later) == files(later))
        let share = VolumeClock(precise: false, isLocal: false, now: start.addingTimeInterval(10))
        #expect(changed(files(share), files(share)) == all)
    }

    @Test func unreadableMetadataIsNotTrusted() async throws {
        let f = try await fixture(try GitSandbox())
        let clock = VolumeClock(precise: true, isLocal: true)
        #expect(FileMetadata.read(f.repo.path + "/missing", clock: clock).isTrusted)
        #expect(FileMetadata.read(f.repo.path + "/a.txt/below", clock: clock).isTrusted)
        #expect(!FileMetadata.read(f.repo.path + "/" + String(repeating: "x", count: 300), clock: clock).isTrusted)
        let now = FileMetadata.nanoseconds(timespec(tv_sec: time(nil), tv_nsec: 0))
        #expect(!VolumeClock(path: "/no/such/volume").trusts(now))
    }

    // MARK: Tracked paths

    @Test func trackedPathsAreListedAgainOnlyWhenTheIndexChanges() async throws {
        let sandbox = try GitSandbox()
        let f = try await fixture(sandbox)
        let git = try LoggingGit(sandbox)
        let handle = RepositoryHandle(info: f.handle.info, engine: git.engine)
        #expect(try await handle.trackedPaths().paths == [".gitignore", "a.txt", "b.txt", "src/c.txt"])
        try f.repo.write("a.txt", "edited\n")
        _ = try await handle.trackedPaths()
        #expect(git.commands(containing: "ls-files").count == 1)
        try f.repo.write("new.txt", "x\n")
        try await f.repo.git("add", "new.txt")
        #expect(try await handle.trackedPaths().paths.contains("new.txt"))
        #expect(git.commands(containing: "ls-files").count == 2)
        #expect(TrackedPathsCache.shared.count <= CacheLimits.paletteFileIndexRepositories)
    }
}
