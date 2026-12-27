import { existsSync, rmSync, statSync } from 'node:fs';
import { join, resolve } from 'node:path';

const raw = process.env.ORCA_WORKTREE_PATH;
if (!raw) process.exit(0);

const wtPath = resolve(raw);
const gitEntry = join(wtPath, '.git');
if (!existsSync(gitEntry) || !statSync(gitEntry).isFile()) {
  console.warn('[orca-archive] 非独立 worktree 或已不存在，跳过清理:', wtPath);
  process.exit(0);
}

for (const rel of ['outputs/tmp', '.turbo', 'tmp']) {
  const target = join(wtPath, rel);
  if (existsSync(target)) {
    rmSync(target, { recursive: true, force: true });
  }
}
console.log('[orca-archive] cleaned temp dirs in', wtPath);
