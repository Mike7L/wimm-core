// Fixed Windows integration fixture. No program, arguments or paths are
// selected by a packet. Keep this opt-in driver separate from the generic CLI.
import { spawnSync } from 'node:child_process';
import { readFileSync } from 'node:fs';
import { join, resolve } from 'node:path';
import { homedir } from 'node:os';
import { Codex, snapshot } from './codex.mjs';
import { Folder, Host, requireThat } from './host.mjs';

const expected = '2e335c270f0cf89e7f429647a4bb7550156b68c7221c03cba9e685dfd39661d7';
const [, , action, project, binary, id] = process.argv;
const folder = new Folder(resolve('exchange'));

function readFixture(work) {
  requireThat(snapshot(work) === expected, 'Unexpected test files');
  return ['check.cjs', 'price.cjs'].map(name =>
    name + '\n' + readFileSync(join(work, name), 'utf8')).join('\n');
}

function checkFixture(work) {
  requireThat(snapshot(work) === expected, 'Unexpected test files');
  const run = spawnSync(process.execPath, ['check.cjs'], {
    cwd: work, timeout: 5000, encoding: 'utf8', windowsHide: true,
    env: { SystemRoot: process.env.SystemRoot }, maxBuffer: 8192,
  });
  requireThat(run.status === 1 && run.stderr.includes('ERR_ASSERTION') &&
    snapshot(work) === expected, 'Missing assertion failure or changed project');
  return 'Windows adapter: node check.cjs · exit ' + run.status + '\n' +
    run.stdout + run.stderr.split('    at ')[0];
}

let report;
const adapter = new Codex(binary, resolve(project), 'price-check-verified', true,
  (exe, args, options) => {
    if (args.includes('--help')) return spawnSync(exe, args, options);
    const files = readFixture(options.cwd);
    report = checkFixture(options.cwd);
    return spawnSync(exe, args, { ...options,
      input: options.input + '\nVerified read-only inputs from this attempt:\n' + files + '\n' + report });
  });
const route = adapter.route();
requireThat(route.contextSnapshot === expected, 'Use only the original synthetic project');
if (action === 'publish') {
  console.log(readFixture(adapter.project), checkFixture(adapter.project));
  folder.publish(route);
} else {
  requireThat(action === 'run' && id, 'Explicit runID required');
  const packet = folder.request(id);
  requireThat(packet.matter === 'D12' && packet.permissions.includes('test') &&
    packet.context === '' && packet.parentRunID, 'Expected a D12 continuation');
  const host = new Host(join(homedir(), '.wimm-execution.sqlite3'), folder);
  try {
    const events = await host.run(packet, {
      route: () => adapter.route(),
      async execute(request) {
        const answer = await adapter.execute(request);
        answer.evidence.push(report);
        return answer;
      },
    });
    console.log(events.at(-1).state);
  } finally { host.close(); }
}
