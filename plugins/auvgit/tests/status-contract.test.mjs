import test from 'node:test';
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { parseStatus } from '../src/git.mjs';

test('status matches the shared desktop contract', async () => {
  const path = new URL('../../../Tests/Contracts/git-status.json', import.meta.url);
  const fixture = JSON.parse(await readFile(path, 'utf8'));
  assert.deepEqual(parseStatus(fixture.porcelain), fixture.files);
});
