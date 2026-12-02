import { git } from './git.mjs';

export function fileObjectRecords(listing, file) {
  const records = [];
  for (const record of listing.split('\0')) {
    const separator = record.indexOf('\t');
    if (separator < 0 || record.slice(separator + 1) !== file) continue;
    const fields = record.slice(0, separator).split(' ');
    if (fields.length === 3 && fields.every(Boolean)) records.push(fields);
  }
  return records;
}

export async function headFileObject(repo, file) {
  const head = await git(repo, ['rev-parse', '--verify', 'HEAD'], { allowFailure: true });
  if (head.code !== 0) return undefined;
  const tree = await git(repo, ['ls-tree', '-z', head.stdout.trim(), '--', file]);
  const [entry] = fileObjectRecords(tree.stdout, file);
  if (!entry) return undefined;
  const [mode, type, oid] = entry;
  return { mode, oid, type };
}

export async function indexFileObjects(repo, file) {
  const listing = await git(repo, ['ls-files', '--stage', '-z', '--', file]);
  return new Map(fileObjectRecords(listing.stdout, file)
    .filter(([, , stage]) => ['0', '1', '2', '3'].includes(stage))
    .map(([mode, oid, stage]) => [stage, { mode, oid }]));
}
