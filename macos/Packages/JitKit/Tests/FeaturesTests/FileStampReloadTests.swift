import Foundation
import GitCore
import GitTestKit
import Observation
import Testing

@testable import Features
@testable import Services

/// What the changes panel and the diff viewer read again after a change (ADR-0064): no more than needed, and
/// never less.
@MainActor @Suite(.serialized) struct FileStampReloadTests {
    /// A session, the changes panel and the diff viewer over one repository, as the workbench wires them.
    @MainActor struct Bench {
        let repo: TestRepo
        let git: LoggingGit
        let session: RepositorySession
        let panel: WorkingDirectoryModel
        let diff: DiffViewModel

        /// Waits until the views have stopped asking Git for anything.
        func quiet() async throws {
            var last = -1
            var still = 0
            while still < 6 {
                await session.settle()
                try await Task.sleep(for: .milliseconds(50))
                let count = git.commands().count
                still = count == last ? still + 1 : 0
                last = count
            }
        }

        /// What one file-system event does, without waiting for FSEvents.
        func event(_ kinds: Set<InvalidationKind> = [.worktree]) async throws {
            session.scheduleRefresh(kinds, reason: .fileSystem)
            try await quiet()
        }

        func showAllRows() { for file in panel.allFiles { panel.rowAppeared(file) } }
        func additions(_ section: WDSection, _ path: String) -> Int? {
            panel.stats[WDFile.id(section, path)]?.additions
        }
    }

    func waitUntil(_ timeout: Duration = .seconds(5), _ condition: () -> Bool) async throws -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now + TimingBudget.latency(timeout)
        while clock.now < deadline {
            if condition() { return true }
            try await Task.sleep(for: .milliseconds(20))
        }
        return condition()
    }

    func scratchDefaults() throws -> UserDefaults {
        try #require(UserDefaults(suiteName: "jit.tests.\(UUID().uuidString)"))
    }

    /// Unstaged `a.txt` and `b.txt`, staged `s.txt`, an ignored `build/`; panel shown, `a.txt` open.
    func bench(watching: Bool = false) async throws -> Bench {
        let sandbox = try GitSandbox()
        let repo = try await sandbox.makeRepository()
        for name in ["a.txt", "b.txt", "s.txt"] { try repo.write(name, "one\n") }
        try repo.write(".gitignore", "build/\n")
        try repo.write("build/x.o", "0")
        try await repo.commit("Initial")
        for name in ["a.txt", "b.txt", "s.txt"] { try repo.write(name, "one\ntwo\n") }
        try await repo.git("add", "s.txt")
        let git = try LoggingGit(sandbox)
        let session = RepositorySession(path: repo.path, engine: git.engine, watchesFileSystem: watching)
        session.activate()
        #expect(try await waitUntil { session.status != nil && session.isWatching == watching })
        let panel = WorkingDirectoryModel(session: session)
        panel.handle = session.repository
        panel.activate()
        #expect(try await waitUntil { panel.list.totalRows == 3 })
        let diff = DiffViewModel(session: session, defaults: try scratchDefaults())
        diff.open(.unstaged(path: "a.txt"))
        #expect(try await waitUntil { diff.state == .loaded })
        let bench = Bench(repo: repo, git: git, session: session, panel: panel, diff: diff)
        bench.showAllRows()
        try await bench.quiet()
        git.clear()
        return bench
    }

    func text(_ diff: DiffViewModel) -> String {
        String(decoding: diff.document?.storage.bytes ?? [], as: UTF8.self)
    }

    // MARK: No more than needed

    @Test func ignoredFileCostsOneStatus() async throws {
        let bench = try await bench()
        try bench.repo.write("build/x.o", "1")
        try await bench.event()
        #expect(bench.git.commands().count == 1, "\(bench.git.commands())")
    }

    @Test func anotherFileCostsItsCountOnly() async throws {
        let bench = try await bench()
        try bench.repo.write("b.txt", "one\ntwo\nthree\n")
        try await bench.event()
        #expect(bench.git.commands().count == 2, "\(bench.git.commands())")
        #expect(bench.git.commands(containing: "numstat").allSatisfy { !$0.contains("a.txt") })
        #expect(bench.additions(.unstaged, "b.txt") == 2)
    }

    @Test func theOpenFileCostsItsCountAndItsDiff() async throws {
        let bench = try await bench()
        try bench.repo.write("a.txt", "one\ntwo\nthree\n")
        try await bench.event()
        #expect(bench.git.commands().count == 9, "\(bench.git.commands())")
        #expect(bench.additions(.unstaged, "a.txt") == 2)
        #expect(text(bench.diff).contains("+three"))
    }

    /// The same through real file-system events, whose stream names only the changed folder.
    @Test func realEventsCostTheSame() async throws {
        let bench = try await bench(watching: true)
        defer { bench.session.close() }
        try await Task.sleep(for: .milliseconds(500))
        try await bench.quiet()
        func cost(_ change: () async throws -> Void) async throws -> [String] {
            bench.git.clear()
            let refreshes = bench.session.refreshCount
            try await change()
            #expect(try await waitUntil { bench.session.refreshCount > refreshes })
            try await bench.quiet()
            #expect(bench.session.refreshCount == refreshes + 1)
            return bench.git.commands()
        }
        let ignored = try await cost { try bench.repo.write("build/x.o", "2") }
        #expect(ignored.count == 1, "\(ignored)")
        let other = try await cost { try bench.repo.write("b.txt", "one\ntwo\nthree\n") }
        #expect(other.count == 2, "\(other)")
        let open = try await cost { try bench.repo.write("a.txt", "one\ntwo\nthree\n") }
        #expect(open.count == 9, "\(open)")
    }

    @Test func outsideStagingOfAnotherFileKeepsTheOpenDiff() async throws {
        let bench = try await bench()
        try await bench.repo.git("add", "b.txt")
        // What FSEvents reports for `.git`: it can't say that only the index changed.
        try await bench.event(FSEventClassifier.gitDirectoryLevel)
        #expect(bench.git.commands(containing: "hash-object").isEmpty)
        #expect(bench.panel.list.staged.map(\.path) == ["b.txt", "s.txt"])
    }

    @Test func aSecondEditDoesNotNotifyStatusObservers() async throws {
        let bench = try await bench()
        let flag = Flag()
        withObservationTracking {
            _ = bench.session.status
        } onChange: {
            flag.raise()
        }
        try bench.repo.write("a.txt", "one\ntwo\nthree\n")
        try await bench.event()
        #expect(!flag.isRaised)
        #expect(bench.additions(.unstaged, "a.txt") == 2)
        try bench.repo.write("new.txt", "n\n")
        try await bench.event()
        #expect(flag.isRaised)
    }

    // MARK: Never less than needed

    @Test func offScreenEditIsCountedWhenTheRowReturns() async throws {
        let bench = try await bench()
        let row = try #require(bench.panel.list.unstaged.first { $0.path == "b.txt" })
        #expect(bench.additions(.unstaged, "b.txt") == 1)
        bench.panel.rowDisappeared(row)
        try bench.repo.write("b.txt", "one\ntwo\nthree\nfour\n")
        try await bench.event()
        #expect(bench.additions(.unstaged, "b.txt") == nil)  // no number rather than a wrong one
        bench.panel.rowAppeared(try #require(bench.panel.list.unstaged.first { $0.path == "b.txt" }))
        #expect(try await waitUntil { bench.additions(.unstaged, "b.txt") == 3 })
    }

    @Test func savingTheSameContentKeepsLineActionsUsable() async throws {
        let bench = try await bench()
        try bench.repo.write("a.txt", "one\ntwo\n")
        try await bench.event()
        // The diff looks the same, but its token must describe the file as it is now.
        let token = try #require(bench.diff.document?.token)
        let current = try await #require(bench.session.repository).snapshotToken(for: "a.txt")
        #expect(token.sameState(as: current))
    }

    /// Git lists `new/`, not the open file in it: the diff follows the file, and nothing else is read again.
    @Test func editingAFileInAnUntrackedFolderReloadsItsDiff() async throws {
        let bench = try await bench()
        try bench.repo.write("new/d.txt", "one\n")
        try await bench.event()
        bench.showAllRows()
        try await bench.quiet()
        bench.git.clear()
        try bench.repo.write("build/x.o", "1")
        try await bench.event()
        #expect(bench.git.commands().count == 1, "\(bench.git.commands())")

        bench.diff.open(.unstaged(path: "new/d.txt"))
        #expect(try await waitUntil { bench.diff.state == .loaded })
        #expect(text(bench.diff).contains("+one"))
        try bench.repo.write("new/d.txt", "one\ntwo\n")
        try await bench.event()
        #expect(text(bench.diff).contains("+two"))
    }

    @Test func attributesConfigAndCommitsReloadTheOpenDiff() async throws {
        let bench = try await bench()
        try bench.repo.write(".gitattributes", "*.txt -diff\n")
        try await bench.event()
        #expect(text(bench.diff).contains("GIT binary patch"))
        try FileManager.default.removeItem(atPath: bench.repo.path + "/.gitattributes")
        try await bench.event()
        #expect(text(bench.diff).contains("+two"))
        for change in [["config", "core.autocrlf", "input"], ["commit", "-q", "--allow-empty", "-m", "Outside"]] {
            bench.git.clear()
            try await bench.repo.sandbox.git(change, in: bench.repo.path)
            try await bench.event(FSEventClassifier.gitDirectoryLevel)
            #expect(!bench.git.commands(containing: "hash-object").isEmpty, "\(change)")
        }
    }

    @Test func refreshAndReturningToTheTabReloadEverything() async throws {
        let bench = try await bench()
        bench.session.reload()
        try await bench.quiet()
        #expect(bench.git.commands(containing: "numstat").count == 2)
        #expect(!bench.git.commands(containing: "hash-object").isEmpty)

        bench.session.deactivate()
        try await bench.quiet()
        try bench.repo.write("a.txt", "one\ntwo\nwhile hidden\n")
        bench.session.activate()
        try await bench.quiet()
        #expect(bench.additions(.unstaged, "a.txt") == 2)
        #expect(text(bench.diff).contains("+while hidden"))
    }

    @Test func aSuspendedTabShowsItsListAndCatchesUp() async throws {
        let bench = try await bench()
        bench.session.deactivate()
        bench.session.suspend()
        #expect(bench.session.changedFiles == nil)
        #expect(bench.panel.list.totalRows == 3)
        try bench.repo.write("b.txt", "one\ntwo\nthree\n")
        bench.session.activate()
        try await bench.quiet()
        #expect(bench.additions(.unstaged, "b.txt") == 2)
        #expect(text(bench.diff).contains("+two"))
    }

    /// Random changes by other programs: whatever happened, the panel's counts and the open diff end up equal to
    /// a fresh read, and the token of a diff with lines is current. `JIT_PROPERTY_CASES` / `JIT_PROPERTY_SEED` as usual.
    @Test func viewsAlwaysMatchAFreshReadAfterRandomChanges() async throws {
        let (cases, seed) = SplitMix64.propertyConfiguration(localDefault: 40, ciDefault: 200)
        print("FileStampReloadTests seed \(seed), \(cases) changes")
        var random = SplitMix64(seed: seed)
        let bench = try await bench()
        let repo = bench.repo
        let fresh = try await repo.sandbox.engine.openRepository(at: URL(fileURLWithPath: repo.path))
        let names = ["a.txt", "b.txt", "s.txt", "src/c.txt"]
        var history: [String] = []

        for step in 0..<cases {
            // Some rows are off screen while the change happens.
            for file in bench.panel.allFiles where Bool.random(using: &random) { bench.panel.rowDisappeared(file) }
            let name = names.randomElement(using: &random)!
            let file = repo.path + "/" + name
            let exists = FileManager.default.fileExists(atPath: file)
            let action = Int.random(in: 0..<15, using: &random)
            history.append("\(step): \(action) \(name)")
            switch action {
            case 0...2: try repo.write(name, (0...step % 5).map { "line \($0) \(step)\n" }.joined())
            case 3 where exists:
                guard let first = try String(contentsOfFile: file, encoding: .utf8).first else { break }
                try repo.overwriteKeepingModificationTime(name, with: first == "x" ? "y" : "x")
            case 4 where exists: try repo.write(name, String(contentsOfFile: file, encoding: .utf8))
            case 5 where exists: try FileManager.default.removeItem(atPath: file)
            case 6, 7: try await repo.git("add", "-A", "--", ".")
            case 8 where exists: try await repo.git("add", "--", name)
            case 9: try await repo.git("reset", "-q")
            case 10: try await repo.git("commit", "-q", "--allow-empty", "-m", "Step \(step)")
            case 11: try repo.write(".gitattributes", step % 2 == 0 ? "*.txt -diff\n" : "a.txt diff\n")
            case 12: try repo.write(".git/info/attributes", step % 2 == 0 ? "b.txt -diff\n" : "")
            case 13: try await repo.git("config", "core.autocrlf", step % 2 == 0 ? "input" : "false")
            case 14:  // HEAD moves, the index and every file stay
                try await repo.git("commit", "-q", "--allow-empty", "--only", "-m", "Step \(step)")
            default: try repo.write("build/x.o", "\(step)")
            }
            if Int.random(in: 0..<4, using: &random) == 0 {
                bench.diff.open(
                    Bool.random(using: &random) ? .unstaged(path: name) : .staged(path: name))
            }
            bench.session.scheduleRefresh([.worktree], reason: .fileSystem)
            await bench.session.settle()

            let target = try #require(bench.diff.target)
            let truth = try? await fresh.openDiff(target, options: DiffOptions(ignoreWhitespace: false))
            let shown = try await waitUntil {
                guard let truth else { if case .failed = bench.diff.state { return true } else { return false } }
                guard bench.diff.state == .loaded, let document = bench.diff.document, document.target == target
                else { return false }
                guard document.storage.bytes == truth.storage.bytes else { return false }
                // A file Git doesn't list has an empty diff: no line to act on, so its token may be older.
                if truth.storage.bytes.isEmpty { return true }
                guard let token = document.token, let now = truth.token else { return truth.token == nil }
                return token.sameState(as: now)
            }
            #expect(shown, "diff of \(target) is out of date; seed \(seed)\n\(history.joined(separator: "\n"))")

            await fresh.invalidate([.worktree])
            let files = WorkingDirectoryList(try await fresh.read().changedFiles)
            let staged = try await fresh.lineStats(staged: true, paths: files.staged.flatMap(\.operationPaths))
            let tracked = files.unstaged.filter { $0.change != .untracked }
            let unstaged = try await fresh.lineStats(staged: false, paths: tracked.map(\.path))
            let ids = (files.conflicts + files.staged + files.unstaged).map(\.id)
            #expect(try await waitUntil { bench.panel.allFiles.map(\.id) == ids })
            bench.showAllRows()
            let counted = try await waitUntil {
                files.staged.allSatisfy { bench.panel.stats[$0.id] == staged[$0.path] }
                    && tracked.allSatisfy { bench.panel.stats[$0.id] == unstaged[$0.path] }
            }
            #expect(counted, "line counts are out of date; seed \(seed)\n\(history.joined(separator: "\n"))")
            if !shown || !counted { return }
        }
    }

}

private final class Flag: Sendable {
    private let raised = Locked(false)
    func raise() { raised.withLock { $0 = true } }
    var isRaised: Bool { raised.withLock { $0 } }
}
