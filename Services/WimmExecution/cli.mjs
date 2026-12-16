import { createHash } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { parseArgs } from 'node:util';
import { homedir, tmpdir } from 'node:os';
import { join, relative, isAbsolute, sep } from 'node:path';
import { realpathSync } from 'node:fs';
import { createInterface } from 'node:readline/promises';
import { Folder, Host, requireThat, checkID } from './host.mjs';
import { Codex } from './codex.mjs';

const { values, positionals: [action, id] } = parseArgs({ allowPositionals: true, options: {
  approval: { type: 'string' }, exchange: { type: 'string' }, project: { type: 'string' }, environment: { type: 'string' },
  codex: { type: 'string' }, tests: { type: 'boolean' },
} });
function outside(root, path) {
  const rel = relative(root, path);
  return isAbsolute(rel) || rel === '..' || rel.startsWith('..' + sep);
}
const folder = new Folder(realpathSync(values.exchange));
const db = join(homedir(), '.wimm-execution.sqlite3');
requireThat(outside(folder.root, db), 'Use a separate exchange directory');
if (action === 'status') {
  const host = new Host(db, folder);
  try { console.log(host.status(id).at(-1)?.state ?? 'Unknown'); } finally { host.close(); }
} else {
  const project = realpathSync(values.project);
  requireThat(outside(project, db) && outside(project, folder.root) && outside(folder.root, project)
    && outside(project, realpathSync(tmpdir())), 'Use separate directories');
  const adapter = new Codex(values.codex, project, values.environment, values.tests);
  if (action === 'publish') {
    folder.publish(adapter.route());
  } else {
    requireThat(action === 'run' && !process.env.WIMM_TEST_MODE &&
      (process.env.WIMM_PRIVATE_MODE ?? '0') === '0', 'Disabled');
    const packet = folder.request(id);
    if (values.approval) {
      const bytes = readFileSync(join(folder.root, checkID(id) + '.request.json'));
      requireThat(createHash('sha256').update(bytes).digest('hex') === values.approval &&
        JSON.stringify(JSON.parse(bytes)) === JSON.stringify(packet), 'Packet changed after approval');
    }
    console.log(JSON.stringify(packet, null, 2));
    const prompt = createInterface({ input: process.stdin, output: process.stdout });
    try {
      requireThat((await prompt.question('Approve this read-only Codex cloud run? Type runID: ')).trim() === id, 'Cancelled');
    } finally { prompt.close(); }
    const host = new Host(db, folder);
    try { console.log((await host.run(packet, adapter)).at(-1).state); } finally { host.close(); }
  }
}
