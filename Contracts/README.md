# Shared desktop/plugin contracts

These fixtures are the single source of truth for behavior that the macOS
app (Swift `GitCore`) and the Codex plugin (`plugins/auvgit`, Node) must
agree on. They previously lived in `Tests/Contracts/`; they moved here so
neither side owns the contract. Do not copy a fixture into either test
tree — both sides read these files in place, so a semantic change must be
made here first and then implemented (and proven) on both sides.

## Fixtures and consumers

| Fixture | Covers | Swift consumer | Plugin consumer |
| --- | --- | --- | --- |
| `git-status.json` | `git status --porcelain=v1 -z` parsing: staged/unstaged/untracked/conflict flags, renames/copies, unmerged `DU`/`AU`, typechange, special filenames (newline, tab, CJK, brackets) | `Tests/GitCoreTests/GitStatusContractTests.swift` (`GitFile.parseStatus`) | `plugins/auvgit/tests/status-contract.test.mjs` (`parseStatus`) |
| `repository-file-paths.json` | Repository-relative file path syntax: accepted special filenames (spaces, tab, newline, combining marks, emoji, leading dash, pathspec magic, backslash, trailing space, `CON.txt`, `colon:name.txt`) and rejected escapes (absolute, `.`/`..`/empty components, any `.git` component in any case, NUL) | `Tests/GitCoreTests/RepositoryFilePathContractTests.swift` (`RepositoryFilePath.components`) | `plugins/auvgit/tests/file-path-contract.test.mjs` (`filePath`) |
| `repository-file-objects.json` | `ls-tree`/`ls-files --stage` record parsing: modes, OIDs, conflict stages 1/2/3, exact byte-wise path matching (NFC vs NFD) | `Tests/GitCoreTests/RepositoryFileObjectContractTests.swift` (`RepositoryFileObject`) | `plugins/auvgit/tests/file-object-contract.test.mjs` (`fileObjectRecords`) |
| `comparison-text.json` | Comparison version decoding: UTF-8, BOM, LF/CRLF, empty/no-trailing-newline, mixed line endings (read-only), binary NUL and invalid UTF-8 (not editable, no text) | `Tests/GitCoreTests/SharedContractFixtureTests.swift` (`decodeComparisonContent`, `ComparisonTextDecoder.format`) | `plugins/auvgit/tests/shared-contract.test.mjs` (`comparison()` worktree version) |
| `write-preconditions.json` | A comparison save is allowed only against the exact loaded snapshot; external worktree/index/HEAD/conflict-stage changes invalidate it and the draft is preserved | `SharedContractFixtureTests.swift` (`FileComparisonSnapshot.hasSameSourceRevisions`) | `shared-contract.test.mjs` (`saveComparison` token check; conflict-stage scenario is Swift-only, see below) |
| `error-classification.json` | Git failure classification (`outsideRepository` only for exit 128 with the canonical fatal prefix) and credential-URL redaction in surfaced messages | `SharedContractFixtureTests.swift` (`GitError.isOutsideRepository`, `GitError.message`) | `shared-contract.test.mjs` (every case via `gitError`/`classifyGitError`/`redactGitMessage`, plus live `repository()`/`git()` rejections) |

## How each side loads them

- Swift tests resolve the repository root from `#filePath`
  (`Tests/GitCoreTests/<file>` → three levels up) and decode
  `Contracts/<fixture>.json` with `JSONDecoder`. No bundle resources are
  involved, so the fixtures are read from the checkout as-is.
- Plugin tests resolve `../../../Contracts/<fixture>.json` relative to
  `plugins/auvgit/tests/` with `new URL(..., import.meta.url)` and
  `JSON.parse`. Run them with `npm test` in `plugins/auvgit`
  (`node --test tests/*.test.mjs`).

## Adding or changing a case

1. Edit the fixture here; keep cases minimal and name the boundary they pin.
2. Run both consumers. A case that only passes on one side is either a bug
   on the other side or a documented divergence below — never silently
   weaken the fixture to match the weaker side.
3. Byte-oriented inputs are base64 (`comparison-text.json`) or use JSON
   `\u0000` escapes for NUL-separated git output; never embed raw control
   bytes in the JSON text.

## Known divergences (not part of the contract yet)

- **Encodings:** the desktop additionally decodes UTF-16LE/BE and Latin-1
  comparison versions and can save CR-only line endings; the plugin treats
  non-UTF-8 content as read-only and mixed/CR endings as read-only.
  `comparison-text.json` therefore only pins the common UTF-8 subset.
- **Write preconditions:** `sourceRevisionsMatch` describes the desktop's
  source-revision check (HEAD/index/conflict stages); a worktree-only
  change still matches there and is rejected by the desktop session's
  separate worktree check. The plugin's single comparison token covers the
  worktree too. `saveAllowed` is the shared end-to-end expectation. The
  plugin test does not yet drive the `conflictStage` scenario through a
  real merge conflict; the desktop test covers it, and plugin conflict
  saves are covered by `plugins/auvgit/tests/compare.test.mjs`.
- **Error classification/redaction:** both sides classify
  `outsideRepository` and redact credential URLs. The plugin additionally
  redacts token parameters (`?access_token=…`, `token=…`, Authorization /
  Bearer values, well-known token shapes) where `git()` rejects in
  `plugins/auvgit/src/git.mjs`; the desktop's broader secret-shape redaction
  lives in `GitCommandLog`. `error-classification.json` pins only the common
  subset, so plugin-only redaction shapes are asserted in
  `shared-contract.test.mjs`, not in the fixture.
- **Path syntax vs filesystem:** `repository-file-paths.json` pins syntax
  only. Names such as `CON.txt` or `colon:name.txt` are syntactically
  accepted on both sides but may not be creatable on Windows filesystems;
  on Windows a backslash is a separator, so the plugin path test skips the
  literal-backslash cases there.
