import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtemp, realpath, writeFile, readFile, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import path from 'node:path';
import { git, repository, gitError, classifyGitError, redactGitMessage } from '../src/git.mjs';
import { comparison, saveComparison } from '../src/compare.mjs';

// Shared desktop/plugin fixtures live in the repository-root Contracts/
// directory (see Contracts/README.md). The Swift side asserts the same
// files from Tests/GitCoreTests/SharedContractFixtureTests.swift.
const fixture = async name =>
  JSON.parse(await readFile(new URL(`../../../Contracts/${name}`, import.meta.url), 'utf8'));

async function repoFixture(t) {
  const repo = await realpath(await mkdtemp(path.join(tmpdir(), 'auvgit-contract-')));
  t.after(() => rm(repo, { recursive: true, force: true }));
  await git(repo, ['init', '-b', 'main']);
  for (const [k, v] of [['user.name', 'Test'], ['user.email', 'test@example.invalid'],
    ['commit.gpgsign', 'false'], ['core.hooksPath', '/dev/null']]) await git(repo, ['config', k, v]);
  await writeFile(path.join(repo, 'file.txt'), 'first\nsecond\n');
  await git(repo, ['add', '.']);
  await git(repo, ['commit', '-m', 'Initial']);
  return repo;
}

test('comparison text matches the shared desktop contract', async t => {
  const repo = await repoFixture(t);
  for (const entry of (await fixture('comparison-text.json')).cases) {
    await writeFile(path.join(repo, 'file.txt'), Buffer.from(entry.base64, 'base64'));
    const { worktree } = (await comparison(repo, 'file.txt')).versions;
    assert.equal(worktree.editable, entry.editable, entry.name);
    assert.equal(worktree.text ?? null, entry.text, entry.name);
    assert.equal(worktree.bom ?? false, entry.bom, entry.name);
    if (entry.eol !== null) assert.equal(worktree.eol, entry.eol, entry.name);
  }
});

test('write preconditions match the shared desktop contract', async t => {
  const { scenarios } = await fixture('write-preconditions.json');
  // The conflict-stage scenario is asserted on the desktop side; plugin
  // conflict saves are covered by compare.test.mjs. Fail loudly if a new
  // scenario is added without plugin coverage.
  const implemented = ['none', 'worktreeContent', 'indexMode', 'headContent'];
  assert.deepEqual(scenarios.map(s => s.change).filter(c => !implemented.includes(c)), ['conflictStage']);
  for (const scenario of scenarios.filter(s => implemented.includes(s.change))) {
    const repo = await repoFixture(t);
    const loaded = await comparison(repo, 'file.txt');
    if (scenario.change === 'worktreeContent') {
      await writeFile(path.join(repo, 'file.txt'), 'external\nsecond\n');
    } else if (scenario.change === 'indexMode') {
      await git(repo, ['update-index', '--chmod=+x', 'file.txt']);
    } else if (scenario.change === 'headContent') {
      await git(repo, ['switch', '-c', 'other']);
      await writeFile(path.join(repo, 'file.txt'), 'other\nsecond\n');
      await git(repo, ['commit', '-am', 'Other']);
      await git(repo, ['switch', 'main']);
      await git(repo, ['update-ref', 'HEAD', 'other']);
    }
    const save = saveComparison(repo, { file: 'file.txt', token: loaded.token, text: 'draft\n' });
    if (scenario.saveAllowed) await save;
    else await assert.rejects(save, /外部修改/, scenario.id);
  }
});

test('error classification and redaction match the shared desktop contract', async t => {
  const { cases } = await fixture('error-classification.json');
  assert.ok(cases.length >= 4, 'fixture must keep covering every category boundary');
  for (const entry of cases) {
    const error = gitError(entry.message, entry.exitCode);
    assert.equal(error.message, entry.redactedMessage, entry.id);
    assert.equal(error.category, entry.category, entry.id);
    assert.equal(error.exitCode, entry.exitCode, entry.id);
    assert.equal(classifyGitError(entry.message, entry.exitCode), entry.category, entry.id);
    assert.equal(redactGitMessage(entry.message), entry.redactedMessage, entry.id);
  }
  // Token parameters beyond the fixture's userinfo case.
  assert.equal(
    redactGitMessage('https://example.invalid/repo.git?access_token=abc123&x=1'),
    'https://example.invalid/repo.git?access_token=[redacted]&x=1');
  assert.doesNotMatch(
    redactGitMessage('https://user:p@ss@example.invalid/r.git token=abc123'),
    /p@ss|abc123/);
  // Live path: repository() on a non-repository rejects classified, with
  // the fixture's exact redacted message.
  const outside = cases.find(entry => entry.category === 'outsideRepository');
  const dir = await realpath(await mkdtemp(path.join(tmpdir(), 'auvgit-contract-')));
  t.after(() => rm(dir, { recursive: true, force: true }));
  await assert.rejects(repository(dir), error => {
    assert.equal(error.category, 'outsideRepository');
    assert.equal(error.exitCode, 128);
    assert.equal(error.message, outside.redactedMessage);
    return true;
  });
  // Live path: a git() rejection never surfaces credential URLs or token
  // parameters from stderr. The alias fails deterministically, no network.
  const repo = await repoFixture(t);
  await assert.rejects(
    git(repo, ['-c', "alias.probe=!echo 'fatal: unable to access https://user:secret-token@example.invalid/repo.git?access_token=abc123' >&2; exit 3", 'probe']),
    error => {
      assert.equal(error.category, 'other');
      assert.equal(error.exitCode, 3);
      assert.equal(error.message,
        'fatal: unable to access https://[redacted]@example.invalid/repo.git?access_token=[redacted]');
      return true;
    });
});
