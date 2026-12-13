import Foundation
@testable import GitCore
import XCTest
@testable import AuvGit

final class AICommitMessageFormatTests: XCTestCase {
    func testTemplateRendersLiteralPrefixesAndReplacesPlaceholdersOnlyOnce() throws {
        let template = try XCTUnwrap(AICommitTemplate(#"$0: $1\n$2"#))
        XCTAssertEqual(template.render(type: "fixed", subject: "修复加载问题", body: "失败时支持重试"), "fixed: 修复加载问题\n失败时支持重试")
        let literal = try XCTUnwrap(AICommitTemplate(#"fixed: $1\n\n$2 $$100"#))
        XCTAssertEqual(literal.render(type: "fix", subject: "修复 $0 问题", body: #"原样保留 \n"#), "fixed: 修复 $0 问题\n\n原样保留 \\n $100")
        XCTAssertNil(AICommitTemplate("$0: $10"))
        XCTAssertNil(AICommitTemplate("$$1"))
        let noBody = try XCTUnwrap(AICommitTemplate(#"fixed: $1\n\n$2"#))
        let format = AICommitMessageFormat(language: .chinese, template: noBody, convention: nil)
        XCTAssertEqual(format.draft(from: #"{"subject":"修复加载问题"}"#), "fixed: 修复加载问题")
        XCTAssertNil(format.draft(from: #"{"subject":"第一行\n第二行"}"#))
    }

    func testPreferencesPersistAndDefaultToAutomatic() throws {
        let suite = "AICommitMessageFormatTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var preferences = AICommitMessagePreferences(defaults: defaults)
        XCTAssertEqual(preferences.language, .automatic)
        XCTAssertEqual(preferences.format, .automatic)
        preferences.language = .chinese
        preferences.format = .custom
        preferences.template = #"fixed: $1\n$2"#
        preferences.save(defaults: defaults)
        let restored = AICommitMessagePreferences(defaults: defaults)
        XCTAssertEqual(restored.language, .chinese)
        XCTAssertEqual(restored.format, .custom)
        XCTAssertEqual(restored.template, preferences.template)
    }

    func testReadsCommitlintPackageRulesAndRecognizesPresetInJavaScriptAsData() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let repo = try await GitRepository.initialize(at: root)
        try """
        {"commitlint":{"extends":["@commitlint/config-conventional"],"rules":{"type-enum":[2,"always",["fixed","new"]],"header-max-length":[2,"always",18],"subject-full-stop":[0]}}}
        """.write(to: root.appendingPathComponent("package.json"), atomically: true, encoding: .utf8)
        let readPackage = await AICommitConvention.detect(in: repo)
        let policy = try XCTUnwrap(readPackage)
        XCTAssertEqual(policy.allowedTypes, ["fixed", "new"])
        XCTAssertEqual(policy.headerLimit, 18)
        XCTAssertFalse(policy.forbidSubjectPeriod)
        let format = AICommitMessageFormat(language: .chinese, template: nil, convention: policy)
        XCTAssertTrue(format.instructions.contains("Simplified Chinese"))
        XCTAssertEqual(format.draft(from: #"{"type":"fixed","subject":"修复加载.","scope":"ui","body":"支持重试"}"#), "fixed(ui): 修复加载.\n\n支持重试")
        XCTAssertNil(format.draft(from: #"{"type":"fix","subject":"修复加载"}"#))
        XCTAssertNil(format.draft(from: #"{"type":"fixed","subject":"这个提交标题超过了仓库长度"}"#))

        try """
        module.exports = {
          extends: ['@commitlint/config-conventional'],
          rules: {'type-enum': [2, 'always', ['fix', 'docs']], 'header-max-length': [2, 'always', 72]}
        }
        throw new Error('This config should only be read as data')
        """.write(to: root.appendingPathComponent("commitlint.config.cjs"), atomically: true, encoding: .utf8)
        let readJS = await AICommitConvention.detect(in: repo)
        let js = try XCTUnwrap(readJS)
        XCTAssertEqual(js.allowedTypes, ["fix", "docs"])
        XCTAssertEqual(js.headerLimit, 72)
        XCTAssertTrue(js.forbidSubjectPeriod)
    }

    func testRecognizesConventionalHistoryWithoutSendingPriorSubjects() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let repo = try await GitRepository.initialize(at: root)
        let empty = await AICommitConvention.detect(in: repo)
        XCTAssertNil(empty)
        for subject in ["fix(ui): Old change", "feat!: Private feature", "docs: Old documentation"] {
            let args = ["-c", "user.name=Test", "-c", "user.email=test@example.invalid", "-c", "commit.gpgsign=false",
                        "commit", "--allow-empty", "-m", subject]
            _ = try await repo.workflowRead(args)
        }
        let detected = await AICommitConvention.detect(in: repo)
        let convention = try XCTUnwrap(detected)
        XCTAssertTrue(convention.allowedTypes.contains("fix"))
        let format = AICommitMessageFormat(language: .automatic, template: nil, convention: convention)
        XCTAssertFalse(format.instructions.contains("Private feature"))
        XCTAssertEqual(format.draft(from: #"{"type":"feat","subject":"Change API","scope":"auth","breaking":true}"#), "feat(auth)!: Change API")
    }

    @MainActor
    func testControllerFormatsChineseDraftAndPreservesItOnInvalidOutput() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let repo = try await GitRepository.initialize(at: root)
        try Data("new content\n".utf8).write(to: root.appendingPathComponent("file.txt"))
        try await repo.stage(paths: ["file.txt"])
        let store = RepositoryStore(persistsSession: false)
        defer { store.closeTransientSession() }
        store.repository = repo
        store.repositoryURL = repo.url

        var configuration = AICommitConfiguration()
        configuration.message.format = .custom
        configuration.message.language = .chinese
        configuration.message.template = #"$0: $1\n$2"#
        let savedConfiguration = configuration
        let controller = AICommitController(loadConfiguration: { savedConfiguration }) { prompt, _ in
            XCTAssertTrue(prompt.contains("Simplified Chinese"))
            XCTAssertTrue(prompt.contains("Return a single JSON object only"))
            XCTAssertTrue(prompt.contains("file.txt"))
            return #"{"type":"fixed","subject":"修复加载问题","body":"失败时支持重试"}"#
        }
        controller.generate(store: store, summaryOnly: true)
        for _ in 0..<300 where controller.isLoading { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNil(controller.error)
        XCTAssertEqual(store.commitMessage, "fixed: 修复加载问题\n失败时支持重试")
        let bad = AICommitController(loadConfiguration: { savedConfiguration }) { _, _ in "Wrong response" }
        bad.generate(store: store)
        for _ in 0..<300 where bad.isLoading { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(bad.error, aiCommitText("AI output does not match the requested commit format"))
        XCTAssertEqual(store.commitMessage, "fixed: 修复加载问题\n失败时支持重试")
    }
}
