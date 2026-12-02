import test from 'node:test';
import assert from 'node:assert/strict';
import { ComparisonEditor } from '../ui/compare.mjs';

test('comparison keeps the save result when refresh fails and disables another write', async t => {
  const nodes = new Map();
  const controls = id => {
    if (!nodes.has(id)) nodes.set(id, {
      value: '', replaceChildren() {}, append() {}, classList: { toggle() {} },
    });
    return nodes.get(id);
  };
  globalThis.document = { getElementById: controls, querySelectorAll: () => [] };
  globalThis.Option = function (label, value) { Object.assign(this, { label, value }); };
  t.after(() => { delete globalThis.document; delete globalThis.Option; });

  const editor = Object.create(ComparisonEditor.prototype);
  const version = text => ({ text, editable: true, eol: 'LF' });
  Object.assign(editor, {
    target: 'worktree',
    drafts: { worktree: 'resolved\n', index: '' },
    data: {
      repo: '/fixture', file: 'conflict.txt', token: 'old', conflict: true,
      versions: { head: version('before'), index: version(''), worktree: version('markers'), ours: version('ours'), theirs: version('theirs') },
    },
    confirm: async () => true,
    onSaved: async () => { throw new Error('workspace refresh failed'); },
    showThird() {},
  });
  controls('compare-left').value = 'ours';
  controls('compare-third').value = 'theirs';
  let saves = 0;
  editor.call = async () => {
    saves++;
    return {
      token: null, notice: '已保存并暂存。', write: { target: 'worktree', staged: true }, refreshError: 'comparison refresh failed',
      versions: { head: version('before'), index: version('resolved\n'), worktree: version('resolved\n') },
    };
  };

  await editor.save(true);
  assert.equal(editor.dirty(), false);
  assert.equal(controls('compare-left').value, 'index');
  assert.equal(controls('compare-third').value, '');
  assert.equal(controls('compare-save').disabled, true);
  assert.equal(controls('compare-stage').disabled, true);
  assert.match(controls('compare-message').textContent, /已保存并暂存.*comparison refresh failed.*workspace refresh failed/);
  await editor.save(false);
  assert.equal(saves, 1);
});
