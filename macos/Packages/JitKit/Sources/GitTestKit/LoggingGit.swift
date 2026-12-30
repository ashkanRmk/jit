import Foundation
import GitCore

/// An engine whose `git` writes each command line to a file (one write, so parallel processes never share a
/// line) before running the real one: counts the Git processes of one test, unaffected by other suites in the
/// same process (unlike `ProcessRunner.spawnObserver`).
public struct LoggingGit: Sendable {
    public let engine: GitEngine
    private let log: String

    public init(_ sandbox: GitSandbox) throws {
        let real = try GitLocator(configuration: .init(allowsEnvironmentOverride: false)).locate().path
        let wrapper = sandbox.root + "/logging-git"
        log = sandbox.root + "/git-commands.log"
        try """
        #!/bin/sh
        printf '%s\\n' "$*" >> '\(log)'
        exec '\(real)' "$@"
        """.write(toFile: wrapper, atomically: true, encoding: .utf8)
        chmod(wrapper, 0o755)
        var configuration = sandbox.engineConfiguration()
        configuration.locator = .init(allowsEnvironmentOverride: true, environment: ["JIT_GIT_PATH": wrapper])
        engine = GitEngine(configuration: configuration)
    }

    public func clear() { try? FileManager.default.removeItem(atPath: log) }

    public func commands(containing word: String = "") -> [String] {
        let text = (try? String(contentsOfFile: log, encoding: .utf8)) ?? ""
        return text.split(separator: "\n").map(String.init).filter { word.isEmpty || $0.contains(word) }
    }
}
