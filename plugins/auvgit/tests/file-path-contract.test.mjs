import test from 'node:test';
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { filePath } from '../src/git.mjs';

test('concrete file paths match the shared desktop contract', async () => {
  const path = new URL('../../../Tests/Contracts/repository-file-paths.json', import.meta.url);
  const fixture = JSON.parse(await readFile(path, 'utf8'));
  for (const value of Object.keys(fixture.accepted)) {
    // A backslash is a directory separator on Windows.
    if (process.platform === 'win32' && value.includes('\\')) continue;
    assert.equal(filePath(value), value, JSON.stringify(value));
  }
  for (const value of fixture.rejected) {
    assert.throws(() => filePath(value), /仓库内/, JSON.stringify(value));
  }
});
