#!/bin/zsh
set -euo pipefail
cd "${0:A:h:h}"
caffeinate -di -w $$ &
BUILD_CAFFEINATE_PID=$!
trap 'kill "$BUILD_CAFFEINATE_PID" 2>/dev/null || true' EXIT
if command -v go >/dev/null 2>&1; then go clean -cache; fi
build_system_args=()
if ! xcrun metal --version >/dev/null 2>&1 && swift build --help | command grep -q 'default: swiftbuild'; then
  print -u2 'Metal toolchain unavailable; using the legacy Swift build system. Install it with: xcodebuild -downloadComponent MetalToolchain'
  build_system_args=(--build-system native)
fi
# Every test preset is registered here so dispatch and help use the same names.
test_flags=()
test_preset() {
  local flag="$1" filter="$2" configuration="${3:-debug}" skip="${4:-}"
  test_flags+=("$flag")
  [[ "$requested" == "$flag" ]] || return 0
  local -a arguments=(test "${build_system_args[@]}")
  if [[ "$configuration" == release ]]; then arguments+=(-c release); fi
  arguments+=(--filter "$filter")
  if [[ -n "$skip" ]]; then arguments+=(--skip "$skip"); fi
  if [[ "$flag" == --test-localizations ]]; then python3 scripts/check-localizations.py; fi
  swift "${arguments[@]}"
  exit
}

requested="${1:-}"
test_preset --test-worktree-deletion 'GitInteractionTests.testDeletingBranchWithMissingWorktreePreservesOtherRegistrations|GitInteractionTests.testDeletingCheckedOutBranchRequiresConfirmationAndPreservesWorktree|GitInteractionTests.testUnmergedWorktreeBranchStillRequiresForceConfirmation|GitInteractionTests.testForceDeleteRequiresFreshBranchTipAndRejectsCurrentBranch|NativeBranchTableTests.testMenusFollowTrackingCurrentAndWorktreeStateAtExecution|BranchSwitchTests|WorktreeRepositoryStoreTests'
test_preset --test-pull-recovery 'PullRecoveryTests|GitRepositoryTests.testLocalRemoteFetchPullPushAndDivergence|BranchSwitchTests|PullResultNoticeTests'
test_preset --test-remote-editor 'RepositoryContextEditorTests|RepositoryContextTests|RepositoryContextTargetingTests'
test_preset --test-apple-design 'AppleWorkspaceDesignTests|WorkspaceSplitLayoutTests|ControlTypographyTests|ComparisonChromeGeometryTests.testChangeArrowPairIgnoresInheritedToolbarMinimumWidth|WorkspaceNativeFilesTableTests|NativeBranchTableTests|DialogAppearanceTests.testSheetUsesSharedRadiusWithoutSystemModalFrame|DialogAppearanceTests.testMainWindowClipsTheFrameContainingTheSheetDimmer'
test_preset --test-log-layout "${AUVGIT_LOG_LAYOUT_TEST_FILTER:-LogLayoutAndSelectionTests|WorkspaceSplitLayoutTests|NativeFocusAppearanceTests|NativeBranchTableTests|WorkspaceNativeFilesTableTests|WorkspaceTreeRenderingTests|LogFileSortingTests}"
test_preset --test-log-branch-selection 'LogBranchNavigationTests|LogBranchSelectionTests|HistoryRemoteScopeTests|MainHistoryScopeTests|HistoryBranchUnionTests|HistoryScopeAndDateTests|ListRangeSelectionTests'
test_preset --test-configured-remotes 'NativeBranchTableTests|RepositoryRemoteSyncTests.testConfiguredRemote|RepositoryChangeStateTests|RepositoryPresentationCacheTests'
test_preset --test-comparison-lifecycle "${AUVGIT_COMPARISON_LIFECYCLE_FILTER:-ComparisonSearchInputTests|ComparisonSearchShortcutFocusTests|ComparisonSearchTests|WorkspaceNativeFilesTableTests|WorkspaceFilesLifecycleTests|WorkspaceFilePreparationTests}"
test_preset --test-interaction-latency "${AUVGIT_LATENCY_TEST_FILTER:-InteractionLatencyTests|ForegroundRefreshTests|RepositoryQuietRefreshTests|GitRepositoryTests|ConflictResolutionGateTests|ComparisonReviewTests|ComparisonUndoTests|LoadingPerformanceRegressionTests|RepositoryReadCoordinatorTests}" release
test_preset --test-fetch-branches "${AUVGIT_FETCH_BRANCHES_TEST_FILTER:-FetchOutcomeTests|FetchResultNoticeTests|FetchRemoteBranchesTests|NativeBranchTableTests|RemoteAuthenticationTests|GitProcessTests|PullRecoveryTests|NetworkAuthenticationPolicyTests|OperationFailureTests|GitCommandLogTests}"
test_preset --test-project-selection 'RepositorySidebarScrollTests|RepositorySidebarSelectionTests|RepositoryCreationOperationTests|WorkspaceProjectsTests|ListRangeSelectionTests|WorktreeRepositoryStoreTests|RepositorySwitchLatencyTests.testLatestRepositoryClickWinsWhilePreviousOpenIsWaiting'
test_preset --test-batch-stash-drop 'NativeBranchTableTests|GitInteractionTests.testBatchStashDrop|RepositoryWorkflowTests.testCapturedStash|StashPresentationTests|ListRangeSelectionTests'
test_preset --test-stash-sidebar 'NativeBranchTableTests|StashPresentationTests|ListRangeSelectionTests|StashHistoryTests'
test_preset --test-list-selection 'ListRangeSelectionTests|NativeBranchTableTests|NativeCompactHistoryTableTests|WorkspaceNativeFilesTableTests|WorkspaceTreeRenderingTests|LogFileSortingTests' debug 'testExpandedHistoryUsesNativeSelectedTextColorDuringTracking|testNativeSelectionPaintsWhiteTextBeforeSwiftUISelectionUpdates'
test_preset --test-dialog-dismissal 'DisabledDialogButtonTests|RemoteAuthenticationLayoutTests|DialogButtonWidthTests|PullRecoveryTests|HistoryResetTests|NetworkAuthenticationPolicyTests'
test_preset --test-performance-round2 "${AUVGIT_ROUND2_TEST_FILTER:-RepositoryReadCoordinatorTests|RepositoryEventScopeTests|SessionSavePerformanceTests|ComparisonRailVirtualizationTests|ComparisonActionRailTests|ComparisonOverviewTests|ComparisonChromeGeometryTests|WorkspaceTreeCacheTests|WorkspaceTreeRenderingTests|WorkspaceFilePreparationTests|OperationLogContentTests|RepositoryQuietRefreshTests|ForegroundRefreshTests|LoadingPerformanceRegressionTests|RepositorySwitchLatencyTests|WorkspaceProjectsTests|GitProcessTests|RepositoryChangeStateTests}" release
test_preset --test-loading-performance 'LoadingPerformanceRegressionTests|HistoryLoadingCacheTests|HistoryPaginationTests|HistoryRemoteScopeTests|WorkspaceProjectsTests|ComparisonSearchTests|ComparisonDocumentGeometryTests|ComparisonInitialNavigationTests|ComparisonBandNavigationTests|ComparisonActionRailTests|ComparisonReviewTests|ComparisonPageRevealTests|ComparisonUndoTests|CommitAvatarCacheTests|StaticImagePreviewTests|SafeStaticDocumentTests|RepositorySwitchLatencyTests|RepositoryQuietRefreshTests|HistoryReferenceTests|HistoryBranchUnionTests|HistoryInspectionTests' release
test_preset --test-dialog-audit "${AUVGIT_DIALOG_AUDIT_FILTER:-DialogOperationAuditTests|DialogAppearanceTests|NativeFocusBridgeTests|NativeFocusAppearanceTests|DialogButtonWidthTests|DisabledDialogButtonTests|RemoteAuthenticationLayoutTests|WorkspaceCommitTests|RepositoryContextTargetingTests|RepositoryCreationOperationTests|HistoryResetTests|AICommitInputPolicyTests|NativeSelectAllTests|RepositoryWorkflowTests|InteractiveRebaseTests|ComparisonExtrasTests|RepositoryContextTests|NetworkAuthenticationPolicyTests|GuardedForcePushTests|PullRecoveryTests|CloneDestinationTests|CloneAuthenticationTests|CloneCredentialSecurityTests|ComparisonSearchTests|ExternalComparisonConfigurationTests}"
test_preset --test-history-reset 'HistoryResetTests|HistoryResetSelectionTests'
test_preset --test-staging 'GitRepositoryTests|ConflictResolutionGateTests|PartialStagingTests|FileManagementTests'
test_preset --test-select-all 'NativeSelectAllTests|NativeFocusAppearanceTests|WorkspaceKeyboardShortcutsTests|ComparisonKeyboardShortcutsTests|HistoryKeyboardShortcutsTests'
test_preset --test-localizations LocalizationTests
test_preset --test-ai-commit 'AICommit|AuvGitLocalizationTests'
test_preset --test-git-workflow-audit 'GitCoreTests|AuvGitLocalizationTests|HistorySelectionIntegrationTests|HistoryRemoteScopeTests|HistoryScopeAndDateTests|HistoryGraphFeaturesTests|HistoryGraphColorsTests|HistoryPaginationTests|HistoryResetSelectionTests|MainHistoryScopeTests|LogBranchNavigationTests|LogBranchSelectionTests|RepositoryRemoteSyncTests|FetchResultNoticeTests|PullResultNoticeTests|BranchSwitchTests|WorkspaceCommitTests|WorkspaceConflictEditingTests|StashPresentationTests|StashHistoryTests|NativeCompactHistoryTableTests.testRetina|PatchPreviewRowsTests'
test_preset --test-ui-operation-audit 'UITagForcePushAuditTests'
test_preset --test-tools-confirmations 'RepositoryToolsConfirmationTests|UITagForcePushAuditTests.testToolsForcePush|GuardedForcePushTests'
test_preset --test-main-window-button-clicks 'MainWindowGitButtonClickTests'
test_preset --test-background-ui-buttons 'HiddenSheetButtonClickTests|RepositoryContextEditorTests|HistoryResetSelectionTests|ComparisonActionRailTests|ComparisonOverviewTests|ComparisonRailVirtualizationTests|WorkspaceTreeRenderingTests|ComparisonReviewTests|ComparisonSearchShortcutFocusTests|DisabledDialogButtonTests|DialogButtonWidthTests|MainWindowGitButtonClickTests|WorkspaceCommitTests.testHiddenWorkspaceCommitSheetButtonCommitsTrackedChangesAndKeepsUntrackedFile|NativeFocusBridgeTests.testWorkspaceUntrackedCheckboxSupportsTabAndSpace|RepositoryToolsConfirmationTests'
test_preset --test-repository-workflow-coverage 'RepositoryWorkflowCoverageTests|RepositoryWorkflowRouteAuditTests|HistoryResetTests.testResetConfirmationBindsResolvedTargetEvenIfTargetBranchMoves'
test_preset --test-core-contracts 'GitCoreTests|AuvGitLocalizationTests' release
test_preset --test-workspace-contracts 'WorkspaceConflictEditingTests|UnavailableRepositoryTests|NativeBranchTableTests.testStashMenuRejectsAnotherObject|NativeBranchTableTests.testDoubleClickAppliesClickedStash|NativeBranchTableTests.testBranchMenuCopyKeepsCapturedNames|NativeCompactHistoryTableTests.testHistoryMenuCopyKeepsCapturedCommits|HistoryResetSelectionTests|WorkspaceContextMenuTests|WorkspaceContextEligibilityTests|ConflictResolutionMenuTests|ListRangeSelectionTests|WorkspaceKeyboardShortcutsTests|ComparisonKeyboardShortcutsTests|HistoryKeyboardShortcutsTests|ComparisonSearchShortcutFocusTests|FileCompareSessionTests|WorkspaceQuickLookTests.testTextPreviewWritesUnicodeNormalizationChanges|ComparisonUndoTests.testNormalizationReplacementIsAnUndoableEdit|ComparisonSearchTests.testNormalizationChangeRefreshesNativeTextAndSearchOffsets|WorktreeRepositoryStoreTests|BranchSwitchTests|WorkspaceProjectsTests.testSwitchingDuringGitOperationRetainsOwnerAndAllowsOtherProjectWork|RepositoryRefreshGateTests|RepositoryEventScopeTests|RepositoryFileRefreshTests|RepositoryPresentationCacheTests|HistorySelectionIntegrationTests|HistoryPaginationTests|RepositoryRemoteSyncTests.testIncomingHistoryStaysAboveNewerLocalCommitsAcrossPages|RepositoryPresentationOpeningTests.testBackgroundPreparation|RepositoryPresentationOpeningTests.testFirstDiskCachedOpen|RepositoryPresentationOpeningTests.testSupersededIndexDiagnosisCannotClearRecoveredWorkspace|ForegroundRefreshTests.testCancellingAutomaticStatusDoesNotInvalidateManualRefresh|NetworkAuthenticationPolicyTests' release
test_preset --test-disabled-buttons 'DisabledDialogButtonTests|DialogButtonWidthTests|ControlTypographyTests|NativeFocusBridgeTests.testWorkspaceUntrackedCheckboxSupportsTabAndSpace'
test_preset --test-dialog-focus 'DialogAppearanceTests|NativeFocusBridgeTests|NativeFocusAppearanceTests|DialogButtonWidthTests|RemoteAuthenticationLayoutTests'
test_preset --test-default-action "${AUVGIT_DEFAULT_ACTION_TEST_FILTER:-DialogAppearanceTests.testDefaultActionCueSupportsSpaceWithoutTakingFirstResponder|DialogAppearanceTests.testRealPullSheetWaitsForTabAndCyclesButtonsOnEveryPresentation|DialogAppearanceTests.testPullDefaultActionIsPullWithoutTakingKeyboardFocus|DialogAppearanceTests.testDefaultButtonHighlightDoesNotReplaceDraftEditorFocus|DialogAppearanceTests.testLatePrimaryRegistrationOverridesRewrittenCancelShortcut|NativeFocusAppearanceTests}"
test_preset --test-clone-dialogs "${AUVGIT_CLONE_TEST_FILTER:-RepositoryCreationOperationTests|CloneDestinationTests|CloneAuthenticationTests|CloneCredentialSecurityTests|DialogButtonWidthTests|DialogAppearanceTests|NativeFocusBridgeTests|NativeFocusAppearanceTests|WorkspaceProjectsTests|OperationProgressTests|UserOperationRetentionTests|LocalizationTests}"
test_preset --test-history-interactions "${AUVGIT_HISTORY_INTERACTION_FILTER:-GitCoreTests|Comparison|FileCompareSessionTests|History|LogLayoutAndSelectionTests|LogBranch|LogFileSortingTests|MainHistoryScopeTests|NativeCompactHistoryTableTests|CommitAvatarCacheTests|AuvGitLocalizationTests}" release 'LogWindowSelectionFocusTests|ComparisonChromeGeometryTests.testMissingFileComparisonPaintsOpaqueBackgroundInBothAppearances|NativeCompactHistoryTableTests.testExpandedHistoryUsesNativeSelectedTextColorDuringTracking|NativeCompactHistoryTableTests.testNativeSelectionPaintsWhiteTextBeforeSwiftUISelectionUpdates'
test_preset --test-performance-review "${AUVGIT_REVIEW_TEST_FILTER:-Comparison|ConflictPreviewPerformanceTests|RepositorySwitchLatencyTests|RepositoryQuietRefreshTests|ForegroundRefreshTests|DiffPreviewPerformanceTests|FileCompareSessionTests|WorkspaceCommitTests}" release
test_preset --test-dialog-buttons 'ControlTypographyTests|DialogButtonWidthTests|DialogAppearanceTests.testLatePrimaryRegistrationOverridesRewrittenCancelShortcut|DialogAppearanceTests.testAlertDefaultSkipsDisabledActionsAndPrefersCancelToDestructive|DialogAppearanceTests.testLongAlertMessagesScrollWhileActionsStayVisibleAndKeyboardReachable|DialogAppearanceTests.testRealSwiftUISheetUsesSharedOuterSilhouetteAndNativeDismissal|NativeFocusBridgeTests.testWorkspaceUntrackedCheckboxSupportsTabAndSpace'
test_preset --test-workspace-preview "${AUVGIT_PREVIEW_TEST_FILTER:-WorkspaceSplitLayoutTests|WorkspaceNativeFilesTableTests|WorkspaceTreeRenderingTests|WorkspaceQuickLookTests}"
test_preset --test-checkbox-focus "${AUVGIT_CHECKBOX_TEST_FILTER:-NativeFocusBridgeTests|NativeFocusAppearanceTests|WorkspaceCommitTests}"
test_preset --test-terminal "${AUVGIT_TERMINAL_TEST_FILTER:-TerminalAppearanceTests|WorkspaceKeyboardShortcutsTests|TerminalTests|NativeCompactHistoryTableTests.testHistoryToolTipsRejectDelayedRequestsOverTerminal}"
test_preset --test-context-focus NativeFocusAppearanceTests
test_preset --test-refresh "${AUVGIT_REFRESH_TEST_FILTER:-ForegroundRefreshTests|RepositoryRemoteSyncTests|WorkspaceProjectsTests}"
test_preset --test-file-sorting 'LogFileSortingTests|WorkspaceFilePreparationTests|WorkspaceNativeFilesTableTests|NativeCompactHistoryTableTests|LogWindowSelectionFocusTests' release

test_preset --test-review-fixes 'AuditFix4WorkspaceTests|AuditFix5BranchRemoteTests|BackgroundFetchTests|RepositoryChangeStateTests|GitInteractionTests|WorkspaceCommitTests' debug 'testHiddenWorkspaceCommitSheetButtonCommitsTrackedChangesAndKeepsUntrackedFile'

usage() {
  print "Usage: $0 [--no-install|--help|--check-architecture|--test-…]"
  print -rl -- "${test_flags[@]}"
}
INSTALL_APP=true
case "$requested" in
  "") ;;
  --no-install) INSTALL_APP=false ;;
  --help|-h) usage; exit 0 ;;
  --check-architecture)
    python3 scripts/check-architecture.py
    python3 scripts/test-build-presets.py
    python3 scripts/test-build-app.py
    exit ;;
  *) usage >&2; exit 1 ;;
esac
python3 scripts/check-localizations.py
rm -rf -- "$PWD/.artifacts"
# Compile the native icon so macOS 26+ does not wrap the legacy icns in a gray tile.
ICON_BUILD_DIR="$(mktemp -d "${TMPDIR:-/tmp}/auvgit-app-icon.XXXXXX")"
trap 'rm -rf -- "$ICON_BUILD_DIR"; kill "$BUILD_CAFFEINATE_PID" 2>/dev/null || true' EXIT
xcrun actool "$PWD/Resources/AppIcon.icon" \
  --compile "$ICON_BUILD_DIR" \
  --app-icon AppIcon \
  --platform macosx \
  --minimum-deployment-target 14.0 \
  --target-device mac \
  --output-partial-info-plist "$ICON_BUILD_DIR/icon-info.plist"
if [[ ! -s "$ICON_BUILD_DIR/Assets.car" ]]; then
  print -u2 "Missing compiled application icon: $ICON_BUILD_DIR/Assets.car"
  exit 1
fi
swift build "${build_system_args[@]}" -c release
BUILD_BIN_PATH="$(swift build "${build_system_args[@]}" -c release --show-bin-path)"
APP="$PWD/.artifacts/AuvGit.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
cp "$ICON_BUILD_DIR/Assets.car" "$APP/Contents/Resources/Assets.car"
cp Resources/THIRD_PARTY_NOTICES.txt "$APP/Contents/Resources/THIRD_PARTY_NOTICES.txt"
cp "$BUILD_BIN_PATH/AuvGit" "$APP/Contents/MacOS/AuvGit"
RESOURCE_BUNDLE="$BUILD_BIN_PATH/AuvGit_AuvGitLocalization.bundle"
if [[ ! -d "$RESOURCE_BUNDLE" ]]; then
  print -u2 "Missing localization resource bundle: $RESOURCE_BUNDLE"
  exit 1
fi
# Keep translated resources self-contained in the distributable app.
rm -rf "$APP/Contents/Resources/AuvGit_AuvGitLocalization.bundle"
cp -R "$RESOURCE_BUNDLE" "$APP/Contents/Resources/"
TERMINAL_RESOURCE_BUNDLE="$BUILD_BIN_PATH/SwiftTerm_SwiftTerm.bundle"
if [[ ! -d "$TERMINAL_RESOURCE_BUNDLE" ]]; then
  print -u2 "Missing terminal resource bundle: $TERMINAL_RESOURCE_BUNDLE"
  exit 1
fi
rm -rf "$APP/Contents/Resources/SwiftTerm_SwiftTerm.bundle" "$APP/SwiftTerm_SwiftTerm.bundle"
# SwiftTerm probes Contents/Resources directly without the generated Bundle.module accessor.
cp -R "$TERMINAL_RESOURCE_BUNDLE" "$APP/Contents/Resources/"
cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>CFBundleIconName</key><string>AppIcon</string>
<key>CFBundleExecutable</key><string>AuvGit</string>
<key>CFBundleIdentifier</key><string>dev.auvgit.mac</string>
<key>CFBundleName</key><string>AuvGit</string>
<key>CFBundleDisplayName</key><string>AuvGit</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>0.1.0</string>
<key>CFBundleVersion</key><string>2</string>
<key>CFBundleDevelopmentRegion</key><string>en</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>NSHighResolutionCapable</key><true/>
</dict></plist>
PLIST
python3 - "$APP/Contents/Info.plist" /Applications/AuvGit.app/Contents/Info.plist "$RESOURCE_BUNDLE" <<'PYTHON'
import pathlib
import plistlib
import sys

output = pathlib.Path(sys.argv[1])
with output.open('rb') as stream:
    info = plistlib.load(stream)
resources = pathlib.Path("Sources/AuvGitLocalization/Resources")
locales = sorted(directory.name.removesuffix(".lproj") for directory in resources.glob("*.lproj") if directory.is_dir())
source_locales = {locale.casefold() for locale in locales}
shipped_locales = {
    directory.name.removesuffix(".lproj").casefold()
    for directory in pathlib.Path(sys.argv[3]).rglob("*.lproj")
    if directory.is_dir()
}
if source_locales != shipped_locales:
    raise SystemExit(
        "Packaged language resources do not match the source manifest: "
        f"source={sorted(source_locales)} shipped={sorted(shipped_locales)}"
    )
info["CFBundleLocalizations"] = locales
installed = pathlib.Path(sys.argv[2])
if installed.is_file():
    with installed.open('rb') as stream:
        previous = plistlib.load(stream)
else:
    previous = info
version = previous['CFBundleShortVersionString'].split('.')
if len(version) != 3 or not all(part.isdecimal() for part in version):
    raise SystemExit('Cannot increment the installed version: expected major.minor.patch')
version[-1] = str(int(version[-1]) + 1)
info['CFBundleShortVersionString'] = '.'.join(version)
info['CFBundleVersion'] = str(int(previous['CFBundleVersion']) + 1)
with output.open('wb') as stream:
    plistlib.dump(info, stream)
print(f"Version {info['CFBundleShortVersionString']} ({info['CFBundleVersion']})")
PYTHON
# Sign with a stable identity when available so Keychain ACLs (the AI
# API key) survive reinstalls. Ad-hoc signatures change cdhash on every
# build, which invalidates the stored Keychain authorization and forces
# a password prompt (or a silent denial) after each reinstall.
# Override with AUVGIT_CODESIGN_IDENTITY ("-" forces ad-hoc).
CODESIGN_IDENTITY="${AUVGIT_CODESIGN_IDENTITY:-}"
if [[ -z "$CODESIGN_IDENTITY" ]]; then
  CODESIGN_IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null \
    | sed -n 's/.*"\(Developer ID Application:[^"]*\)".*/\1/p' | head -n 1)"
fi
if [[ -n "$CODESIGN_IDENTITY" && "$CODESIGN_IDENTITY" != "-" ]]; then
  print "Signing with stable identity: $CODESIGN_IDENTITY"
  codesign --force --options runtime --sign "$CODESIGN_IDENTITY" "$APP"
else
  print -u2 "Warning: no Developer ID Application identity found; signing ad-hoc."
  print -u2 "Keychain authorization (AI API key) will be invalidated on every reinstall."
  codesign --force --sign - "$APP"
fi
# Reusing the bundle directory otherwise leaves Finder's cached icon unchanged.
touch "$APP/Contents/Resources" "$APP/Contents" "$APP"
print "Built $APP"
DMG="$PWD/.artifacts/AuvGit.dmg"
DMG_ROOT="$ICON_BUILD_DIR/dmg"
mkdir -p "$DMG_ROOT"
ditto "$APP" "$DMG_ROOT/AuvGit.app"
ln -s /Applications "$DMG_ROOT/Applications"
if diskutil image create from --help >/dev/null 2>&1 && \
  diskutil image create from --format UDZO --volumeName AuvGit "$DMG_ROOT" "$DMG"; then
  :
else
  hdiutil create -volname AuvGit -srcfolder "$DMG_ROOT" -ov -format UDZO "$DMG"
fi
print "Packaged $DMG"
if $INSTALL_APP; then
  LOCAL_APP="/Applications/AuvGit.app"
  codesign --verify --strict "$APP"
  swift - "$LOCAL_APP" "/Applications/RayGit.app" <<'SWIFT'
import AppKit
let appURLs = Set(CommandLine.arguments.dropFirst().map { URL(fileURLWithPath: $0).standardizedFileURL })
let apps = NSWorkspace.shared.runningApplications.filter {
    ["dev.auvgit.mac", "dev.raygit.mac"].contains($0.bundleIdentifier ?? "") &&
    $0.bundleURL.map { appURLs.contains($0.standardizedFileURL) } == true
}
for app in apps where !app.isTerminated {
    guard app.terminate() else {
        fputs("AuvGit could not quit. Quit it before rebuilding.\n", stderr)
        exit(1)
    }
}
let deadline = Date().addingTimeInterval(15)
while apps.contains(where: { !$0.isTerminated }) && Date() < deadline {
    RunLoop.current.run(until: Date().addingTimeInterval(0.1))
}
guard apps.allSatisfy({ $0.isTerminated }) else {
    fputs("AuvGit is still running, possibly waiting for unsaved changes. Save or discard changes and quit AuvGit, then rerun this build. Local application was not replaced.\n", stderr)
    exit(1)
}
SWIFT
  rm -rf -- "$LOCAL_APP"
  ditto "$APP" "$LOCAL_APP"
  codesign --verify --strict "$LOCAL_APP"
  cmp "$APP/Contents/MacOS/AuvGit" "$LOCAL_APP/Contents/MacOS/AuvGit"
  swift - <<'SWIFT'
import AppKit
let legacyApps = [URL(fileURLWithPath: "/Applications/RayGit.app"),
    URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(".artifacts/RayGit.app")]
for legacy in legacyApps {
    if FileManager.default.fileExists(atPath: legacy.path), Bundle(url: legacy)?.bundleIdentifier == "dev.raygit.mac" {
        try FileManager.default.trashItem(at: legacy, resultingItemURL: nil)
    }
}
let artifacts = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(".artifacts", isDirectory: true)
for artifact in try FileManager.default.contentsOfDirectory(at: artifacts, includingPropertiesForKeys: nil)
    where !["AuvGit.app", "AuvGit.dmg"].contains(artifact.lastPathComponent) {
    try FileManager.default.trashItem(at: artifact, resultingItemURL: nil)
}
SWIFT
  print "Installed $LOCAL_APP"
  rm -rf -- "$PWD/.artifacts"
  print "Cleaned $PWD/.artifacts (generated app and disk image)"
  swift package clean
  if [[ "${AUVGIT_LAUNCH_AFTER_BUILD:-1}" == 1 ]]; then open -g "$LOCAL_APP"; fi
fi
