import SwiftUI
import GitCore
import AuvGitLocalization

func historyRefinementText(_ key: String) -> String { L10n.text(key, table: "HistoryRefinement") }

struct HistoryDisplayMenu: View {
    var showMergedCommits: Binding<Bool>? = nil
    @SettingsValue(SettingsKeys.historyShowAuthorAvatars) private var avatars
    @SettingsValue(SettingsKeys.historyShowAuthorNames) private var names
    @SettingsValue(SettingsKeys.historyShowRemoteLabels) private var remoteLabels
    @SettingsValue(SettingsKeys.historyShowTagLabels) private var tagLabels
    @SettingsValue(SettingsKeys.historyIdentityMode) private var identityMode
    @SettingsValue(SettingsKeys.historyShowIdentityEmails) private var emails
    @SettingsValue(SettingsKeys.historyShowDateColumn) private var dates
    @SettingsValue(SettingsKeys.historyShowHashColumn) private var hashes
    @SettingsValue(SettingsKeys.historyShowOverlapColumn) private var overlap
    var body: some View {
        Menu {
            if let showMergedCommits { Toggle(historyRefinementText("Show merged commits"), isOn: showMergedCommits); Divider() }
            Picker(graphFeatureText("Identity"), selection: $identityMode) {
                Text(graphFeatureText("Author")).tag(HistoryIdentityMode.author.rawValue)
                Text(graphFeatureText("Committer")).tag(HistoryIdentityMode.committer.rawValue)
            }
            Toggle(graphFeatureText("Show identity avatars"), isOn: $avatars)
            Toggle(graphFeatureText("Show identity names"), isOn: $names)
            Toggle(graphFeatureText("Show identity emails"), isOn: $emails)
            Toggle(graphFeatureText("Show date column"), isOn: $dates)
            Toggle(graphFeatureText("Show SHA column"), isOn: $hashes)
            Toggle(graphFeatureText("Show overlap column"), isOn: $overlap)
            Toggle(historyRefinementText("Show remote branch labels"), isOn: $remoteLabels)
            Toggle(historyRefinementText("Show tag labels"), isOn: $tagLabels)
            Divider()
            Menu(graphFeatureText("Graph legend")) {
                ForEach(["legend.current", "legend.remote", "legend.unpushed", "legend.merge", "legend.virtual", "legend.signature", "legend.upstream", "legend.projected", "legend.collapse", "legend.drag"], id: \.self) { key in Text(graphFeatureText(key)) }
            }
        } label: {
            Image(systemName: "ellipsis").frame(width: 24, height: 24).contentShape(Rectangle())
        }.menuIndicator(.hidden).menuStyle(.borderlessButton).fixedSize()
            .buttonStyle(ToolbarRowButtonStyle())
            .help(historyRefinementText("History display options")).accessibilityLabel(historyRefinementText("History display options"))
    }
}

struct CommitAvatar: View {
    let email: String
    var size: CGFloat = 22
    @State private var image: NSImage?
    @State private var displayedURL: URL?
    private var avatarURL: URL? { CommitAvatarIdentity.url(email: email) }
    private var displayedImage: NSImage? {
        if displayedURL == avatarURL, let image { return image }
        return avatarURL.flatMap { CommitAvatarCache.shared.cachedImage(for: $0) }
    }
    var body: some View {
        Group {
            if let image = displayedImage { Image(nsImage: image).resizable().scaledToFill() }
            else { Image(systemName: "person.crop.circle").resizable().scaledToFit().foregroundStyle(.secondary) }
        }.frame(width: size, height: size).clipShape(RoundedRectangle(cornerRadius: 4)).accessibilityHidden(true)
            .task(id: avatarURL) {
                guard let url = avatarURL else { image = nil; displayedURL = nil; return }
                if let cached = CommitAvatarCache.shared.cachedImage(for: url) { image = cached; displayedURL = url; return }
                image = nil; displayedURL = url
                let loaded = await CommitAvatarCache.shared.image(for: url)
                guard !Task.isCancelled else { return }
                image = loaded
            }
    }
}

struct CommitIdentityDetails: View {
    let commit: GitCommit
    var compact = false
    @SettingsValue(SettingsKeys.historyShowAuthorAvatars) private var avatars
    var body: some View {
        Group {
            if compact {
                HStack(spacing: 6) {
                    if avatars { CommitAvatar(email: commit.committerEmail, size: 20) }
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 8) {
                            compactName
                            if !commit.committerEmail.isEmpty { compactEmail }
                            compactDate
                        }.fixedSize(horizontal: true, vertical: false)
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 8) {
                                compactName
                                Spacer(minLength: 0)
                                compactDate.fixedSize()
                            }
                            if !commit.committerEmail.isEmpty { compactEmail }
                        }
                    }
                }.font(.system(size: 11))
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    identity(name: commit.committer, email: commit.committerEmail, role: "Committer")
                    Text(historyRefinementText("Commit date") + ": " + HistoryCalendarDate.text(commit.committedDate)).font(.caption).foregroundStyle(.secondary)
                }
            }
        }.textSelection(.enabled)
    }
    private var compactName: some View {
        Text(commit.committer).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
            .help(historyRefinementText("Committer") + ": " + commit.committer)
    }
    private var compactEmail: some View {
        Text(commit.committerEmail).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            .help(commit.committerEmail)
    }
    private var compactDate: some View {
        Text(HistoryCalendarDate.text(commit.committedDate)).foregroundStyle(.secondary)
            .help(historyRefinementText("Commit date"))
    }
    private func identity(name: String, email: String, role: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            if avatars { CommitAvatar(email: email, size: compact ? 22 : 28) }
            VStack(alignment: .leading, spacing: 2) {
                Text(historyRefinementText(role) + ": " + name).font(.caption).fontWeight(.medium)
                if !email.isEmpty { Text(email).font(.caption).foregroundStyle(.secondary) }
            }
        }
    }
}
