import XCTest
@testable import GitCore
@testable import AuvGit

final class AICommitInputPolicyTests: XCTestCase {
    func testRememberedScopeCanBeChangedAndForgotten() throws {
        let name = "AICommitScopeTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        XCTAssertNil(AICommitScopeChoice.remembered(defaults: defaults))
        AICommitScopeChoice.save(.workspace, remember: true, defaults: defaults)
        XCTAssertEqual(AICommitScopeChoice.remembered(defaults: defaults), .workspace)
        AICommitScopeChoice.save(.staged, remember: true, defaults: defaults)
        XCTAssertEqual(AICommitScopeChoice.remembered(defaults: defaults), .staged)
        AICommitScopeChoice.save(.workspace, remember: false, defaults: defaults)
        XCTAssertNil(AICommitScopeChoice.remembered(defaults: defaults))
        XCTAssertTrue(AICommitInputPolicy.patchPrompt("patch", scope: .workspace).contains("unstaged, and untracked"))
        XCTAssertFalse(AICommitInputPolicy.patchPrompt("patch", scope: .workspace).contains("based only on the staged patch"))
    }

    @MainActor
    func testGenerateFallsBackToModifiedFilesThenUntrackedFilesAndRejectsCleanWorkspace() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = try await GitRepository.initialize(at: root)
        let tracked = root.appendingPathComponent("tracked.txt")
        let untracked = root.appendingPathComponent("new.txt")
        try Data("base\n".utf8).write(to: tracked)
        _ = try await repository.workflowRead(["add", "tracked.txt"])
        _ = try await repository.workflowRead(["-c", "user.name=QA", "-c", "user.email=qa@example.test", "-c", "commit.gpgSign=false", "commit", "-m", "Initial"])

        // 1. No staged files, modified + untracked both exist -> generate directly from modified files.
        try Data("modified-line\n".utf8).write(to: tracked)
        try Data("brand-new-line\n".utf8).write(to: untracked)

        let store = RepositoryStore(persistsSession: false)
        store.repository = repository
        store.repositoryURL = repository.url
        store.files = try await repository.status()
        store.commitMessage = ""

        var capturedPrompts: [String] = []
        let controller = AICommitController(generateMessage: { prompt, _ in
            capturedPrompts.append(prompt)
            return "Update tracked file"
        })
        controller.generate(store: store)
        for _ in 0..<200 where controller.isLoading { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNil(controller.error)
        XCTAssertEqual(store.commitMessage, "Update tracked file")
        XCTAssertEqual(capturedPrompts.count, 1)
        XCTAssertEqual(capturedPrompts.first?.contains("modified-line"), true)
        XCTAssertEqual(capturedPrompts.first?.contains("brand-new-line"), false)
        XCTAssertEqual(capturedPrompts.first?.contains("<unstaged-patch-"), true)
        XCTAssertEqual(controller.resolvedSource, .unstaged)

        // 2. Only untracked new files exist -> generate from new files without staging them.
        _ = try await repository.workflowRead(["checkout", "--", "tracked.txt"])
        store.files = try await repository.status()
        store.commitMessage = ""
        capturedPrompts.removeAll()

        let untrackedController = AICommitController(generateMessage: { prompt, _ in
            capturedPrompts.append(prompt)
            return "Add new file"
        })
        untrackedController.generate(store: store)
        for _ in 0..<200 where untrackedController.isLoading { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNil(untrackedController.error)
        XCTAssertEqual(store.commitMessage, "Add new file")
        XCTAssertEqual(capturedPrompts.count, 1)
        XCTAssertEqual(capturedPrompts.first?.contains("brand-new-line"), true)
        XCTAssertEqual(capturedPrompts.first?.contains("<untracked-files-"), true)
        XCTAssertEqual(untrackedController.resolvedSource, .untracked)
        let stagedAfter = try await repository.workflowRead(["diff", "--cached", "--name-only"])
        XCTAssertTrue(stagedAfter.isEmpty)

        // 3. Clean workspace -> reports no workspace changes and keeps existing draft.
        try FileManager.default.removeItem(at: untracked)
        store.files = try await repository.status()
        store.commitMessage = "Existing draft"
        let cleanController = AICommitController(generateMessage: { _, _ in
            XCTFail("Must not invoke AI when workspace has no changes")
            return "Unused"
        })
        cleanController.generate(store: store)
        for _ in 0..<200 where cleanController.isLoading { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(cleanController.error, aiCommitText("No workspace changes"))
        XCTAssertEqual(store.commitMessage, "Existing draft")
    }

    @MainActor
    func testGenerationRefreshesChangedInputAndPreservesManualDraft() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = try await GitRepository.initialize(at: root)
        let file = root.appendingPathComponent("example.txt")
        try Data("initial\n".utf8).write(to: file)
        _ = try await repository.workflowRead(["add", "."])
        let store = RepositoryStore(persistsSession: false)
        store.repository = repository
        store.repositoryURL = repository.url
        for scope in AICommitScope.allCases {
            var calls = 0
            store.commitMessage = "Draft"
            let controller = AICommitController(generateMessage: { prompt, _ in
                calls += 1
                if calls == 1 {
                    try Data("latest-\(scope.rawValue)\n".utf8).write(to: file)
                    if scope == .staged { _ = try await repository.workflowRead(["add", "."]) }
                    return "Outdated result"
                }
                XCTAssertTrue(prompt.contains("latest-\(scope.rawValue)"))
                return "Latest result"
            })
            controller.generate(store: store, scope: scope)
            for _ in 0..<500 where controller.isLoading { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertFalse(controller.isLoading)
            XCTAssertNil(controller.error)
            XCTAssertEqual(calls, 2)
            XCTAssertEqual(store.commitMessage, "Latest result")
        }
        let controller = AICommitController(generateMessage: { _, _ in
            store.commitMessage = "Manually edited"
            return "Must not overwrite"
        })
        controller.generate(store: store, scope: .workspace)
        for _ in 0..<500 where controller.isLoading { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(controller.isLoading)
        XCTAssertNotNil(controller.error)
        XCTAssertEqual(store.commitMessage, "Manually edited")
    }

    func testPersistedLimitsAndBounds() throws {
        let name = "AICommitInputPolicyTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        XCTAssertEqual(AICommitInputPolicy.loadLimit(defaults: defaults), 120)
        AICommitInputPolicy.saveLimit(500, defaults: defaults)
        XCTAssertEqual(AICommitInputPolicy.loadLimit(defaults: defaults), 500)
        AICommitInputPolicy.saveLimit(Int.max, defaults: defaults)
        XCTAssertEqual(AICommitInputPolicy.loadLimit(defaults: defaults), 4000)
        defaults.set(-1, forKey: AICommitInputPolicy.limitKey)
        XCTAssertEqual(AICommitInputPolicy.loadLimit(defaults: defaults), 30)
    }
    func testSummaryPromptContainsMetadataWithoutPatchClaims() {
        let prompt = AICommitInputPolicy.summaryPrompt(status: "M\tFile.swift", stat: "1 file changed, 2 insertions(+)")
        XCTAssertTrue(prompt.contains("M\tFile.swift"))
        XCTAssertTrue(prompt.contains("2 insertions(+)"))
        XCTAssertTrue(prompt.contains("The patch has not been supplied"))
        XCTAssertTrue(prompt.contains("do not infer code behavior"))
        XCTAssertFalse(prompt.contains("<staged-patch>"))
    }
}
