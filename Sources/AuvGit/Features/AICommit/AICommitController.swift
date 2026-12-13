import SwiftUI
import Foundation
import Security
import GitCore
import AuvGitLocalization

@MainActor
final class AICommitController: ObservableObject {
    @Published private(set) var isLoading = false
    @Published private(set) var error: String?
    @Published private(set) var canGenerateSummary = false
    /// Privacy reminder shown in the footer status bar (not as a floating
    /// notice) while workspace scope sends untracked file contents,
    /// including when the scope was remembered. Cleared when generation
    /// finishes, fails, or is cancelled.
    @Published private(set) var scopeNotice: String?
    /// Footer status text: the scope notice temporarily replaces the
    /// regular status while generating, then the fallback returns.
    func footerStatus(fallback: String) -> String {
        isLoading ? (scopeNotice ?? fallback) : fallback
    }
    static let maximumGenerationAttempts = 3
    private(set) var scope: AICommitScope = .staged
    private var task: Task<Void, Never>?
    private var requestID = UUID()
    func cancel() { requestID = UUID(); task?.cancel(); task = nil; if scopeNotice != nil { scopeNotice = nil }; if isLoading { isLoading = false } }
    private let loadConfiguration: () -> AICommitConfiguration
    private let generateMessage: (String, AICommitConfiguration) async throws -> String
    init(loadConfiguration: @escaping () -> AICommitConfiguration = { AICommitConfiguration() }, generateMessage: @escaping (String, AICommitConfiguration) async throws -> String = { try await AICommitService.generate(prompt: $0, configuration: $1) }) {
        self.loadConfiguration = loadConfiguration
        self.generateMessage = generateMessage
    }
    func generate(store: RepositoryStore, scope: AICommitScope = .staged, summaryOnly: Bool = false) {
        guard !isLoading, let repository = store.repository, !store.isBusy else { return }
        let configuration = loadConfiguration(), original = store.commitMessage, token = UUID(), root = repository.url
        self.scope = scope
        scopeNotice = scope == .workspace
            ? L10n.text("Workspace scope: contents of %ld untracked file(s) will be sent to your AI service.", table: "AICommit",
                        arguments: [store.files.filter(\.isUntracked).count])
            : nil
        requestID = token; isLoading = true; error = nil; canGenerateSummary = false
        task = Task { [weak self, weak store] in
            do {
                let draftGuard = AICommitDraftGuard(repository: root, originalDraft: original)
                guard let generateMessage = self?.generateMessage else { return }
                @MainActor func readInput() async throws -> String {
                    do {
                        let input = try await repository.aiCommitInput(scope: scope, summaryOnly: summaryOnly, maximumBytes: summaryOnly ? AICommitInputPolicy.summaryLimit : configuration.maximumPatchKB * 1000)
                        guard !input.isEmpty else { throw AICommitFailure(scope == .staged ? "No staged changes" : "No workspace changes") }
                        return input
                    } catch AICommitInputError.exceedsLimit {
                        if !summaryOnly, let self, self.requestID == token { self.canGenerateSummary = true }
                        throw AICommitFailure(summaryOnly ? "Change summary exceeds the configured limit" : "Changes exceed the configured limit")
                    }
                }
                var input = try await readInput()
                let preferences = configuration.message
                let template = preferences.format == .custom ? AICommitTemplate(preferences.template) : nil
                if preferences.format == .custom, template == nil {
                    throw AICommitFailure("Enter a valid commit template containing $1")
                }
                let convention = preferences.format == .automatic ? await AICommitConvention.detect(in: repository) : nil
                let format = AICommitMessageFormat(language: preferences.language, template: template, convention: convention)
                var attempt = 0
                while true {
                    attempt += 1
                    try Task.checkCancellation()
                    guard let self, let store, self.requestID == token else { return }
                    if let rejection = draftGuard.rejection(repository: store.repositoryURL, draft: store.commitMessage, isBusy: store.isBusy) { throw AICommitFailure(rejection) }
                    let prompt = summaryOnly
                        ? AICommitInputPolicy.summaryPrompt(status: input, stat: "", scope: scope, outputInstructions: format.instructions)
                        : AICommitInputPolicy.patchPrompt(input, scope: scope, outputInstructions: format.instructions)
                    let generated = try await generateMessage(prompt, configuration)
                    try Task.checkCancellation()
                    let latest = try await readInput()
                    guard self.requestID == token else { return }
                    if let rejection = draftGuard.rejection(repository: store.repositoryURL, draft: store.commitMessage, isBusy: store.isBusy) { throw AICommitFailure(rejection) }
                    if latest != input {
                        // Bound the paid retries: a workspace that keeps
                        // changing (build/codegen) must not loop forever.
                        guard attempt < Self.maximumGenerationAttempts else {
                            throw AICommitFailure("Workspace keeps changing; try again when it settles")
                        }
                        input = latest; continue
                    }
                    guard let draft = format.draft(from: generated) else {
                        throw AICommitFailure("AI output does not match the requested commit format")
                    }
                    store.commitMessage = draft
                    break
                }
            } catch is CancellationError {} catch {
                if let self, self.requestID == token {
                    if let apiError = error as? AICommitAPIError { self.error = apiError.displayMessage }
                    else if error is AICommitFailure { self.error = error.localizedDescription }
                    else { self.error = aiCommitText("Generation failed; check AI settings") }
                }
            }
            if let self, self.requestID == token { self.isLoading = false; self.task = nil; self.scopeNotice = nil }
        }
    }
}
