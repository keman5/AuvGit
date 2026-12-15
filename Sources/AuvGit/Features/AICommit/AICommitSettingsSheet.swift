import SwiftUI
import Foundation
import Security
import GitCore
import AuvGitLocalization

struct AICommitSettingsSheet: View {
    @SheetDismiss private var dismiss
    @State private var configuration = AICommitConfiguration()
    @State private var key = ""
    @State private var error = ""
    private var template: AICommitTemplate? { AICommitTemplate(configuration.message.template) }
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(aiCommitText("Settings")).font(.headline)
            messageSettings
            Divider()
            Text(aiCommitText("Only changes in the selected scope are sent to your service. Generated text fills the draft and never stages or commits.")).font(.caption).foregroundStyle(.secondary)
            Picker(aiCommitText("Service"), selection: $configuration.provider) {
                Text(aiCommitText("Choose a service")).tag("")
                Text(aiCommitText("Local Codex CLI")).tag("codex")
                Text(aiCommitText("OpenAI-compatible API")).tag("api")
            }.auvGitCompactPicker()
            if configuration.provider == "codex" {
                Text(aiCommitText("Uses your current Codex login and model provider; tools and project settings remain isolated.")).font(.caption).foregroundStyle(.secondary)
                StableTextField(aiCommitText("Codex executable"), text: $configuration.executable)
            }
            if configuration.provider == "api" {
                StableTextField(aiCommitText("API endpoint"), text: $configuration.endpoint)
                SecureField(aiCommitText("API key (stored in Keychain)"), text: $key)
            }
            StableTextField(aiCommitText("Model"), text: $configuration.model)
            HStack {
                Text(aiCommitText("Patch limit (KB)"))
                TextField("120", value: $configuration.maximumPatchKB, format: .number.grouping(.never)).frame(width: 80)
                Stepper("", value: $configuration.maximumPatchKB, in: 30...4000, step: 10).labelsHidden()
                Text("30–4000").font(.caption).foregroundStyle(.secondary)
            }
            Text(aiCommitText("Increase the patch limit in AI settings, or generate from file names and change counts. Summary mode cannot describe code details.")).font(.caption).foregroundStyle(.secondary)

            HStack { if !error.isEmpty { FloatingNotice(message: error) }; DialogButton(aiCommitText("Cancel"), role: .cancel) { dismiss() }; DialogButton(aiCommitText("Save"), prominent: true) {
                do { if !key.isEmpty { try AICommitSecret.save(key) }; configuration.save(); dismiss() }
                catch { self.error = OperationFailure.message(error) }
            }.disabled(configuration.provider.isEmpty || configuration.model.trimmingCharacters(in: .whitespaces).isEmpty || !(30...4000).contains(configuration.maximumPatchKB)
                       || (configuration.message.format == .custom && template == nil)) }.buttonStyle(AuvGitDialogButtonStyle()).frame(maxWidth: .infinity)
        }.textFieldStyle(.roundedBorder).padding(22).frame(width: 460)
    }

    private var messageSettings: some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker(aiCommitText("Commit message language"), selection: $configuration.message.language) {
                ForEach(AICommitMessagePreferences.Language.allCases, id: \.self) { language in
                    Text(aiCommitText(language.label)).tag(language)
                }
            }.auvGitCompactPicker()
            Picker(aiCommitText("Commit message format"), selection: $configuration.message.format) {
                ForEach(AICommitMessagePreferences.Format.allCases, id: \.self) { format in
                    Text(aiCommitText(format.label)).tag(format)
                }
            }.auvGitCompactPicker()
            if configuration.message.format == .automatic {
                Text(aiCommitText("Looks for Commitlint settings and conventions in recent commits."))
                    .font(.caption).foregroundStyle(.secondary)
            }
            if configuration.message.format == .custom {
                StableTextField(aiCommitText("Commit template"), text: $configuration.message.template)
                    .font(.system(.body, design: .monospaced))
                Text(aiCommitText("Commit template placeholders")).font(.caption).foregroundStyle(.secondary)
                if let template {
                    let chinese = configuration.message.language == .chinese
                    Text(template.render(type: "fix", subject: chinese ? "修复加载问题" : "Fix loading issue",
                                         body: chinese ? "加载失败时允许重试。" : "Allow retrying after a load failure."))
                        .font(.system(.caption, design: .monospaced))
                        .lineLimit(4).frame(maxWidth: .infinity, alignment: .leading)
                        .padding(8).background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
                        .accessibilityLabel(aiCommitText("Commit template preview"))
                } else {
                    Text(aiCommitText("Enter a valid commit template containing $1")).font(.caption).foregroundStyle(.red)
                }
            }
        }
    }

}
