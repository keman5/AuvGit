import { createHash, randomBytes } from 'node:crypto';
import { lstat, open, rename, unlink, realpath, mkdir } from 'node:fs/promises';
import { constants } from 'node:fs';
import path from 'node:path';
import { git, filePath, status, exclusive } from './git.mjs';
import { headFileObject, indexFileObjects } from './file-objects.mjs';

const MAX_TEXT = 2 * 1024 * 1024;
const hash = bytes => createHash('sha256').update(bytes).digest('hex');

async function safePath(repo, file) {
  filePath(file);
  const absolute = path.join(repo, file);
  let cursor = repo;
  for (const part of path.relative(repo, absolute).split(path.sep)) {
    cursor = path.join(cursor, part);
    try { if ((await lstat(cursor)).isSymbolicLink()) throw new Error('符号链接仅支持查看差异，不能打开编辑器。'); }
    catch (error) { if (error.code !== 'ENOENT') throw error; }
  }
  let parentPath = path.dirname(absolute), parent;
  while (true) {
    try { parent = await realpath(parentPath); break; }
    catch (error) { if (error.code !== 'ENOENT' || parentPath === repo) throw error; parentPath = path.dirname(parentPath); }
  }
  if (parent !== repo && !parent.startsWith(repo + path.sep)) throw new Error('文件必须位于仓库内。');
  return absolute;
}

function decode(bytes, metadata = {}) {
  const result = { exists: true, bytes: bytes.length, token: hash(bytes), editable: false, ...metadata };
  if (bytes.length > MAX_TEXT) return { ...result, reason: '超过 2 MiB，保留只读文件信息；请使用外部编辑器处理大文件。' };
  if (bytes.includes(0)) return { ...result, reason: '二进制或非 UTF-8 文件，不能按文本编辑。' };
  const bom = bytes.subarray(0, 3).equals(Buffer.from([0xef, 0xbb, 0xbf]));
  let text;
  try { text = new TextDecoder('utf-8', { fatal: true }).decode(bom ? bytes.subarray(3) : bytes); }
  catch { return { ...result, reason: '非 UTF-8 文件，不能按文本编辑。' }; }
  const crlf = (text.match(/\r\n/g) || []).length;
  const bare = text.replace(/\r\n/g, '');
  const mixed = (crlf > 0 && bare.includes('\n')) || bare.includes('\r');
  return { ...result, text: text.replace(/\r\n/g, '\n'), bom, eol: crlf ? 'CRLF' : 'LF', editable: !mixed,
    ...(mixed ? { reason: '文件含混合换行；为保留字节格式，只读显示。' } : {}) };
}

async function working(repo, file) {
  const absolute = await safePath(repo, file);
  let stat;
  try { stat = await lstat(absolute); }
  catch (error) { if (error.code === 'ENOENT') return { exists: false, text: '', token: 'missing', mode: 0o644, editable: true, bom: false, eol: 'LF', bytes: 0 }; throw error; }
  if (!stat.isFile()) throw new Error('只支持普通文件，不支持目录或子模块编辑。');
  const handle = await open(absolute, constants.O_RDONLY | constants.O_NOFOLLOW);
  try {
    const opened = await handle.stat();
    if (stat.ino !== opened.ino || stat.dev !== opened.dev) throw new Error('文件正在被替换，请重新加载。');
    if (stat.size > MAX_TEXT) return { exists: true, bytes: stat.size, mode: stat.mode & 0o777, editable: false, reason: '超过 2 MiB，保留只读文件信息。' };
    const bytes = await handle.readFile();
    return decode(bytes, { mode: stat.mode & 0o777 });
  } finally { await handle.close(); }
}

async function blob(repo, object) {
  if (!object) return { exists: false, text: '', token: 'missing', editable: true, bom: false, eol: 'LF', bytes: 0, mode: '100644' };
  const { oid, mode, type } = object;
  if (!['100644', '100755'].includes(mode) || (type && type !== 'blob')) {
    return { exists: true, editable: false, reason: '此版本不是普通文件。', oid, mode };
  }
  const size = Number((await git(repo, ['cat-file', '-s', oid])).stdout.trim());
  if (size > MAX_TEXT) return { exists: true, bytes: size, editable: false, reason: '超过 2 MiB，保留只读文件信息。', oid, mode };
  const bytes = (await git(repo, ['cat-file', 'blob', oid], { binary: true })).stdout;
  return decode(bytes, { oid, mode });
}

export async function comparison(repo, file) {
  filePath(file);
  const [state, entries] = await Promise.all([status(repo), indexFileObjects(repo, file)]);
  const headPath = state.files.find(item => item.path === file)?.originalPath || file;
  if ([...entries.values()].some(entry => ['120000', '160000'].includes(entry.mode))) throw new Error('符号链接和子模块不支持文本编辑。');
  const conflicts = [...entries.keys()].filter(stage => stage !== '0');
  const definitions = [['head', await headFileObject(repo, headPath)], ['index', entries.get('0')]];
  if (conflicts.length) {
    definitions.push(['base', entries.get('1')], ['ours', entries.get('2')], ['theirs', entries.get('3')]);
  }
  const versions = Object.fromEntries(await Promise.all(definitions.map(async ([name, object]) => [name, await blob(repo, object)])));
  versions.worktree = await working(repo, file);
  const conflict = conflicts.map(stage => [stage, entries.get(stage)]);
  const token = hash(JSON.stringify({
    head: versions.head.oid, headMode: versions.head.mode, index: versions.index.oid, indexMode: versions.index.mode,
    conflict, worktree: versions.worktree.token, mode: versions.worktree.mode,
  }));
  return { repo, file, versions, conflict: conflicts.length > 0, snapshot: state.snapshot, token };
}

function encode(text, original) {
  if (text.includes('\0')) throw new Error('不能保存含 NUL 的文本。');
  const normalized = text.replace(/\r\n/g, '\n');
  if (normalized.includes('\r')) throw new Error('不支持独立 CR 换行。');
  const bytes = Buffer.from((original.bom ? '\ufeff' : '') + (original.eol === 'CRLF' ? normalized.replace(/\n/g, '\r\n') : normalized), 'utf8');
  if (bytes.length > MAX_TEXT) throw new Error('编辑结果超过 2 MiB。');
  return bytes;
}

export async function saveComparison(repo, { file, token, target = 'worktree', text, stage = false }) {
  return exclusive(repo, async () => {
    const current = await comparison(repo, file);
    if (current.token !== token) throw new Error('文件、索引或 HEAD 已被外部修改。草稿已保留，请重新加载后比较。');
    const original = current.versions[target];
    if (!original?.editable) throw new Error(original?.reason || '此版本不能编辑。');
    if (target === 'index' && current.conflict) throw new Error('请编辑工作区合并结果，保存后显式标记解决。');
    if (stage && /^(<<<<<<< |=======|>>>>>>> )/m.test(text)) throw new Error('仍有冲突标记，尚未保存或暂存。');
    const bytes = encode(text, original);
    const write = { target, staged: false };
    let written;
    if (target === 'index') {
      const blobId = (await git(repo, ['hash-object', '-w', '--stdin'], { input: bytes })).stdout.trim();
      const mode = original.exists ? original.mode : ((current.versions.worktree.mode & 0o111) ? '100755' : '100644');
      await git(repo, ['update-index', '-z', '--index-info'], { input: `${mode} ${blobId}\t${file}\0` });
      written = decode(bytes, { oid: blobId, mode });
    } else {
      const absolute = await safePath(repo, file);
      await mkdir(path.dirname(absolute), { recursive: true });
      await safePath(repo, file);
      const temporary = path.join(path.dirname(absolute), `.auvgit-save-${randomBytes(12).toString('hex')}`);
      const handle = await open(temporary, 'wx', original.mode || 0o644);
      try {
        await handle.writeFile(bytes); await handle.chmod(original.mode || 0o644); await handle.sync(); await handle.close();
        // Recheck immediately before replacing; never write through a symlink.
        await safePath(repo, file);
        const live = await working(repo, file);
        if (live.token !== original.token || live.mode !== original.mode) throw new Error('保存前文件已变化，草稿保留。');
        await rename(temporary, absolute);
      } catch (error) { await handle.close().catch(() => {}); throw error; }
      finally { await unlink(temporary).catch(() => {}); }
      written = decode(bytes, { mode: original.mode || 0o644 });
      if (stage) {
        try {
          await git(repo, ['add', '--', file]);
          write.staged = true;
        } catch (error) {
          write.stagingError = error.message;
        }
      }
    }

    const notice = target === 'index' ? '已保存到索引，工作区未改变。'
      : write.staged ? '已保存并暂存。'
      : write.stagingError ? '已保存工作区，无法确认暂存结果。' : '已保存工作区，索引未改变。';
    let refreshed;
    try {
      refreshed = await comparison(repo, file);
    } catch (error) {
      const versions = { ...current.versions, [target]: written };
      return { ...current, versions, token: null, snapshot: null, notice, write, refreshError: error.message };
    }
    const observed = refreshed.versions[target];
    if (observed.token !== written.token || observed.mode !== written.mode || observed.oid !== written.oid) {
      write.superseded = true;
      return { ...refreshed, token: null, notice, write, refreshError: '刚保存的版本已发生变化。请重新加载文件。' };
    }
    return { ...refreshed, notice, write };
  });
}
