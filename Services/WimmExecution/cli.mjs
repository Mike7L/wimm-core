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
  codex: { type: 'string' }, tests: { type: 'boolean' }, effort: { type: 'string' },
} });
function outside(root, path) {
  const rel = relative(root, path);
  return isAbsolute(rel) || rel === '..' || rel.startsWith('..' + sep);
}
const folder = new Folder(realpathSync(values.exchange));
const db = join(homedir(), '.wimm-execution.sqlite3');
requireThat(outside(folder.root, db), 'Use a separate exchange directory');
// Status for whoever watches this terminal (Herdr shows it on every device).
function report(state) {
  if (process.stdout.isTTY) process.stdout.write(`\x1b]7501;state=${state}:app=wimm\x1b\\`);
}
function approved(packet) {
  const bytes = readFileSync(join(folder.root, checkID(id) + '.request.json'));
  requireThat(createHash('sha256').update(bytes).digest('hex') === values.approval &&
    JSON.stringify(JSON.parse(bytes)) === JSON.stringify(packet), 'Packet changed after approval');
}
if (action === 'status') {
  const host = new Host(db, folder);
  try { console.log(host.status(id).at(-1)?.state ?? 'Unknown'); } finally { host.close(); }
} else if (action === 'routes' || action === 'receipt') {
  // Read-only answers for a transport that has no folder to copy (Herdr).
  const host = new Host(db, folder);
  try {
    console.log(JSON.stringify(action === 'receipt' ? host.events(id) : folder.routes().filter(r => host.launch(r))));
  } finally { host.close(); }
} else if (action === 'start') {
  // Started by Wimm through Herdr. The approval was given in Studio; the
  // digest binds it to this packet. What runs comes from `publish` here.
  let done = false;
  try {
    requireThat(values.approval && !process.env.WIMM_TEST_MODE &&
      (process.env.WIMM_PRIVATE_MODE ?? '0') === '0', 'Disabled');
    report('working');
    const packet = folder.request(id);
    approved(packet);
    const host = new Host(db, folder);
    try {
      const options = host.launch(packet.route ?? {});
      requireThat(options && packet.route.executor === 'Codex', 'Route is not published on this computer');
      const adapter = new Codex(options.codex, options.project, packet.route.environment, options.tests, undefined, options.effort);
      const state = (await host.run(packet, adapter)).at(-1).state;
      console.log(state);
      done = state === 'Получен ответ';
    } finally { host.close(); }
  } catch (error) { console.error(error.message); }
  report(done ? 'done' : 'error');
  process.exitCode = done ? 0 : 1;
} else {
  const project = realpathSync(values.project);
  requireThat(outside(project, db) && outside(project, folder.root) && outside(folder.root, project)
    && outside(project, realpathSync(tmpdir())), 'Use separate directories');
  const adapter = new Codex(values.codex, project, values.environment, values.tests, undefined, values.effort);
  if (action === 'publish') {
    const route = adapter.route();
    folder.publish(route);
    const host = new Host(db, folder);
    try { host.remember(route, { project, codex: values.codex, tests: !!values.tests, effort: values.effort }); } finally { host.close(); }
  } else {
    requireThat(action === 'run' && !process.env.WIMM_TEST_MODE &&
      (process.env.WIMM_PRIVATE_MODE ?? '0') === '0', 'Disabled');
    const packet = folder.request(id);
    if (values.approval) approved(packet);
    console.log(JSON.stringify(packet, null, 2));
    const prompt = createInterface({ input: process.stdin, output: process.stdout });
    try {
      requireThat((await prompt.question('Approve this read-only Codex cloud run? Type runID: ')).trim() === id, 'Cancelled');
    } finally { prompt.close(); }
    const host = new Host(db, folder);
    try { console.log((await host.run(packet, adapter)).at(-1).state); } finally { host.close(); }
  }
}
