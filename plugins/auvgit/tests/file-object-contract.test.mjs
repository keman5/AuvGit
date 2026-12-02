import test from 'node:test';
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { fileObjectRecords } from '../src/file-objects.mjs';

test('tree and index objects match the shared desktop contract', async () => {
  const path = new URL('../../../Tests/Contracts/repository-file-objects.json', import.meta.url);
  const fixture = JSON.parse(await readFile(path, 'utf8'));
  for (const lookup of fixture.cases) {
    const [tree] = fileObjectRecords(lookup.tree, lookup.path);
    const head = tree ? { mode: tree[0], oid: tree[2] } : null;
    const stages = Object.fromEntries(fileObjectRecords(lookup.index, lookup.path)
      .map(([mode, oid, stage]) => [stage, { mode, oid }]));
    assert.deepEqual(head, lookup.head, JSON.stringify(lookup.path));
    assert.deepEqual(stages, lookup.stages, JSON.stringify(lookup.path));
  }
});
