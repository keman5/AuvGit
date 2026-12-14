import SwiftUI
import AppKit
import Combine
import GitCore
import AuvGitLocalization
import Observation

/// Phase 3: application delegate split out of AuvGitApp.swift so the
/// app entry file holds only the Scene and the store core.
@MainActor
final class AuvGitApplicationDelegate: NSObject, NSApplicationDelegate {
    weak var store: RepositoryStore?
    private var refreshTimer: Timer?
    private var pollingTask: Task<Void, Never>?
    func applicationDidFinishLaunching(_ notification: Notification) {
        startRepositoryPolling()
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(didWake), name: NSWorkspace.didWakeNotification, object: nil)
    }
    // The borderless shell hides the bootstrap SwiftUI window. App lifecycle
    // and periodic work must not depend on that scene's subscriptions staying live.
    // Store deadlines are in seconds. A 30-second tick rounds up settings
    // like 45 seconds and can skip even the default due to timer drift.
    func startRepositoryPolling(interval: TimeInterval = 1) {
        refreshTimer?.invalidate()
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.pollingTask == nil else { return }
                self.pollingTask = Task { [weak self] in
                    await RepositoryStore.pollAllRepositories()
                    self?.pollingTask = nil
                }
            }
        }
        refreshTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }
    func applicationDidBecomeActive(_ notification: Notification) {
        RepositoryStore.setApplicationActiveForAllStores(true)
    }
    func applicationDidResignActive(_ notification: Notification) {
        RepositoryStore.setApplicationActiveForAllStores(false)
    }
    @objc private func didWake(_ notification: Notification) {
        RepositoryStore.setApplicationActiveForAllStores(false)
        RepositoryStore.setApplicationActiveForAllStores(NSApp.isActive)
        store?.refreshRecentRepositoryStates()
    }
    deinit {
        pollingTask?.cancel(); NSWorkspace.shared.notificationCenter.removeObserver(self)
        // The timer lives on the main run loop; invalidate it there.
        if Thread.isMainThread { MainActor.assumeIsolated { refreshTimer?.invalidate() } }
    }
    func applicationWillTerminate(_ notification: Notification) {
        refreshTimer?.invalidate(); pollingTask?.cancel()
        store?.stopBackgroundRepositorySync(); store?.flushSession()
    }
    private var workspaceSessions: [RepositoryStore] {
        guard let store else { return [] }
        return store.workspaceProjects?.sessions ?? [store]
    }

    var hasPendingWorkspaceEdits: Bool {
        workspaceSessions.contains { $0.conflictEdits.hasPendingChanges }
    }

    func prepareWorkspaceEditsToTerminate(
        confirm: (URL) -> NSApplication.ModalResponse,
        showError: (String) -> Void
    ) async -> Bool {
        let sessions = workspaceSessions.filter { $0.conflictEdits.hasPendingChanges }
        guard sessions.allSatisfy({ !$0.isBusy && !$0.conflictEdits.hasSaveInProgress }) else { return false }
        var approvedDiscards = Set<UUID>()
        for session in sessions {
            let drafts = session.conflictEdits.pendingDrafts
            for (file, revision) in drafts.sorted(by: { $0.key.path < $1.key.path }) {
                let response = confirm(file)
                guard session.conflictEdits.pendingDrafts[file] == revision else { return false }
                switch response {
                case .alertFirstButtonReturn:
                    guard await session.saveWorkspaceConflictDraft(file) else {
                        if let message = session.conflictEdits.error(for: file) { showError(message) }
                        return false
                    }
                case .alertSecondButtonReturn:
                    // Keep the draft if another document cancels quitting.
                    approvedDiscards.insert(revision)
                default: return false
                }
            }
        }
        return workspaceSessions.allSatisfy { session in
            !session.conflictEdits.hasSaveInProgress &&
                session.conflictEdits.pendingDrafts.values.allSatisfy(approvedDiscards.contains)
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard hasPendingWorkspaceEdits || ComparePresenter.hasUnsavedChanges || WorkspaceTextPreviewPresenter.hasUnsavedChanges else {
            store?.flushSession()
            return .terminateNow
        }
        Task {
            let approved = WorkspaceTextPreviewPresenter.prepareToTerminate()
            let comparisonsApproved = approved ? await ComparePresenter.prepareToTerminate() : false
            let workspaceApproved = comparisonsApproved ? await prepareWorkspaceEditsToTerminate(
                confirm: { DialogAppearance.confirmClose(message: $0.path) },
                showError: { message in
                    let alert = NSAlert()
                    alert.messageText = message
                    alert.runModal()
                }
            ) : false
            if workspaceApproved { self.store?.flushSession() }
            sender.reply(toApplicationShouldTerminate: workspaceApproved)
        }
        return .terminateLater
    }
}
