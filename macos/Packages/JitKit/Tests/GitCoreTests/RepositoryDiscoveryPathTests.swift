import Foundation
import GitTestKit
import Testing

@testable import GitCore

@Suite struct RepositoryDiscoveryPathTests {
    @Test func preservesNewlinesInRepositoryAndLinkedCheckoutPaths() async throws {
        let sandbox = try GitSandbox()
        let repo = try await sandbox.makeRepository("main\nrepository")
        try await repo.commit("Initial")
        let handle = try await sandbox.engine.openRepository(at: URL(fileURLWithPath: repo.path))
        #expect(handle.path == repo.path)
        #expect(handle.info.gitDirectory == repo.path + "/.git")
        #expect(handle.info.commonDirectory == repo.path + "/.git")
        let path = sandbox.root + "/linked\ncheckout"
        try await repo.git("worktree", "add", "--detach", "--", path)
        let linked = try await sandbox.engine.openRepository(at: URL(fileURLWithPath: path))
        #expect(linked.path == path)
        #expect(linked.info.commonDirectory == handle.info.commonDirectory)
        #expect(try await linked.status().summary?.isClean == true)
    }
}
