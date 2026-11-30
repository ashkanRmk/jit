import Foundation

/// One record from `git worktree list --porcelain -z`. The first record is the main checkout.
public struct WorktreeInfo: Sendable, Hashable, Identifiable {
    public let path: String
    public let head: String?
    public let branch: String?
    public let isMain: Bool
    public let isBare: Bool
    public let locked: String?
    public let prunable: String?
    public var id: String { path }
    public var name: String { URL(fileURLWithPath: path).lastPathComponent }
    public var branchLabel: String { branch ?? (isBare ? "Bare repository" : "Detached \(head?.prefix(7) ?? "HEAD")") }

    static func parse(_ bytes: [UInt8]) -> [WorktreeInfo] {
        var result: [WorktreeInfo] = []
        var fields: [String] = []
        func appendRecord() {
            guard let pathField = fields.first, pathField.hasPrefix("worktree ") else { fields = []; return }
            func value(_ key: String) -> String? {
                fields.first(where: { $0 == key || $0.hasPrefix(key + " ") }).map {
                    $0 == key ? "" : String($0.dropFirst(key.count + 1))
                }
            }
            result.append(
                WorktreeInfo(
                    path: String(pathField.dropFirst(9)), head: value("HEAD"),
                    branch: value("branch").map { $0.hasPrefix("refs/heads/") ? String($0.dropFirst(11)) : $0 },
                    isMain: result.isEmpty, isBare: fields.contains("bare"), locked: value("locked"),
                    prunable: value("prunable")))
            fields = []
        }
        for field in bytes.split(separator: 0, omittingEmptySubsequences: false) {
            if field.isEmpty { appendRecord() } else { fields.append(String(decoding: field, as: UTF8.self)) }
        }
        appendRecord()
        return result
    }
}

public enum WorktreeSource: Sendable, Equatable {
    case newBranch(name: String, commit: String)
    case existingBranch(String)
    case detached(String)
}

extension RepositoryHandle {
    public nonisolated func worktrees() async throws(GitCoreError) -> [WorktreeInfo] {
        WorktreeInfo.parse(try await runRead(["worktree", "list", "--porcelain", "-z"], limit: 16 * 1024 * 1024))
    }

    public func addWorktree(at path: String, source: WorktreeSource, expected: RepoStateToken)
        async throws(GitCoreError)
    {
        try Self.requireWorktreePath(path)
        switch source {
        case .newBranch(let name, let commit):
            _ = try await validateBranchName(name)
            try Self.requireObjectID(commit)
        case .existingBranch(let name): try await requireValidBranchRef(name)
        case .detached(let commit): try Self.requireObjectID(commit)
        }
        try await performExclusive("Create worktree", invalidating: [.refs, .config]) {
            [self] () throws(GitCoreError) in
            try await Self.ensureCurrent(
                expected, engine: gitEngine, in: workingDirectory, gitDirectory: info.gitDirectory)
            var args = ["worktree", "add"]
            switch source {
            case .newBranch(let name, let commit): args += ["-b", name, "--", path, commit]
            case .existingBranch(let name):
                guard try await Self.readRef(engine: gitEngine, in: workingDirectory, "refs/heads/\(name)") != nil
                else {
                    throw .refused(summary: "The selected local branch no longer exists.")
                }
                args += ["--", path, name]
            case .detached(let commit): args += ["--detach", "--", path, commit]
            }
            try await runWorktreeMutation(args)
        }
    }

    public func lockWorktree(_ worktree: WorktreeInfo, locked: Bool) async throws(GitCoreError) {
        try await performExclusive(locked ? "Lock worktree" : "Unlock worktree", invalidating: [.config]) {
            [self] () throws(GitCoreError) in
            try await validateWorktree(worktree)
            guard !worktree.isMain else { throw .refused(summary: "The main worktree cannot be locked.") }
            try await runWorktreeMutation(["worktree", locked ? "lock" : "unlock", "--", worktree.path])
        }
    }

    public func moveWorktree(_ worktree: WorktreeInfo, to destination: String) async throws(GitCoreError) {
        try Self.requireWorktreePath(destination)
        try await performExclusive("Move worktree", invalidating: [.config]) { [self] () throws(GitCoreError) in
            try await validateWorktree(worktree)
            try requireEditableWorktree(worktree)
            try await runWorktreeMutation(["worktree", "move", "--", worktree.path, destination])
        }
    }

    public func removeWorktree(_ worktree: WorktreeInfo, token: ConfirmationToken) async throws(GitCoreError) {
        try token.verify(.removeWorktree(worktree))
        try await performExclusive("Remove worktree", invalidating: [.refs, .config]) {
            [self] () throws(GitCoreError) in
            try await validateWorktree(worktree)
            try requireEditableWorktree(worktree)
            // Deliberately no force: Git refuses dirty, untracked, locked and submodule worktrees.
            try await runWorktreeMutation(["worktree", "remove", "--", worktree.path])
        }
    }

    public func pruneWorktrees(_ snapshot: [WorktreeInfo], token: ConfirmationToken) async throws(GitCoreError) {
        try token.verify(.pruneWorktrees(snapshot))
        try await performExclusive("Prune worktrees", invalidating: [.config]) { [self] () throws(GitCoreError) in
            guard try await worktrees() == snapshot else {
                throw .staleSnapshot(summary: "The worktree list changed. Review it before pruning.")
            }
            try await runWorktreeMutation(["worktree", "prune", "--expire", "now"])
        }
    }

    private func validateWorktree(_ expected: WorktreeInfo) async throws(GitCoreError) {
        guard try await worktrees().contains(expected) else {
            throw .staleSnapshot(summary: "This worktree changed. Refresh the list and try again.")
        }
    }

    private nonisolated func requireEditableWorktree(_ worktree: WorktreeInfo) throws(GitCoreError) {
        guard !worktree.isMain,
            URL(fileURLWithPath: worktree.path).resolvingSymlinksInPath().path
                != URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        else {
            throw .refused(summary: "The main or current worktree cannot be moved or removed.")
        }
        guard worktree.locked == nil else { throw .refused(summary: "Unlock this worktree first.") }
    }

    private static func requireWorktreePath(_ path: String) throws(GitCoreError) {
        guard path.hasPrefix("/"), !path.utf8.contains(0) else {
            throw .refused(summary: "Choose an absolute worktree folder path.")
        }
    }

    private func runWorktreeMutation(_ arguments: [String]) async throws(GitCoreError) {
        _ = try await Self.runClassified(
            GitCommand(arguments, in: workingDirectory, kind: .write, timeout: .seconds(300)),
            engine: gitEngine, gitDirectory: info.gitDirectory)
    }
}
