import { randomUUID } from 'node:crypto';
import { mkdir, rename, writeFile } from 'node:fs/promises';
import { homedir } from 'node:os';
import path from 'node:path';

export function configFile(name) {
  const directory = process.env.AUVGIT_CONFIG_DIR || path.join(homedir(), '.config', 'auvgit');
  return path.join(directory, name);
}

export async function writeConfig(file, contents) {
  await mkdir(path.dirname(file), { recursive: true, mode: 0o700 });
  const temporary = file + '.' + randomUUID();
  await writeFile(temporary, contents, { mode: 0o600 });
  await rename(temporary, file);
}
