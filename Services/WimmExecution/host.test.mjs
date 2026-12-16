import test from 'node:test';
import assert from 'node:assert/strict';
import { join } from 'node:path';
import { tmpdir } from 'node:os';
import { mkdtempSync, rmSync, writeFileSync, readFileSync, mkdirSync } from 'node:fs';
import { randomUUID } from 'node:crypto';
import { Folder, Host } from './host.mjs';
import { Codex, snapshot, stamped } from './codex.mjs';
import { Analyst } from './simulate.mjs';

function fixture(t) {
  const root = mkdtempSync(join(tmpdir(), 'wimm-test-'));
  const db = join(root, 'test.sqlite3');
  const folder = new Folder(root);
  const adapter = new Analyst();
  const request = { contractVersion: 1, runID: randomUUID().toUpperCase(), matter: 'D12',
    route: adapter.route(), prompt: 'check', acceptance: 'proof', context: 'fixture',
    permissions: ['read'], restrictions: ['noProjectWrites'], requiredCapabilities: ['analysis','readOnly'] };
  const host = new Host(db, folder);
  t.after(() => { host.close(); rmSync(root, { recursive: true, force: true }); });
  return { host, adapter, request, folder, db, root };
}

test('simultaneous deliveries, restart, conflict and lost final receipt', async t => {
  const { host, adapter, request, db, folder } = fixture(t);
  let starts = 0;
  adapter.execute = () => { starts++; return { result: 'ok' }; };
  const other = new Host(db, folder);
  try { await Promise.all([host.run(request, adapter), other.run(request, adapter)]); }
  finally { other.close(); }
  const memory = { receipt(id, events) { this.events = events; } };
  const restored = new Host(db, memory);
  try {
    await restored.run(request, adapter);
    assert.equal(starts, 1);
    assert.equal(memory.events[1].result, 'ok');
    await assert.rejects(restored.run({ ...request, prompt: 'other' }, adapter), /Conflicting/);
  } finally { restored.close(); }
});

test('rejects wrong route, extra rights, unsupported tool and private mode', async t => {
  const { host, adapter, request } = fixture(t);
  await assert.rejects(host.run({ ...request, route: { ...request.route, host: 'elsewhere' } }, adapter));
  await assert.rejects(host.run({ ...request, permissions: ['write'] }, adapter));
  await assert.rejects(host.run({ ...request, requiredCapabilities: [...request.requiredCapabilities, 'tests'] }, adapter));
  assert.deepEqual(host.status(request.runID), []);
  const previous = process.env.WIMM_PRIVATE_MODE;
  process.env.WIMM_PRIVATE_MODE = '1';
  try { await assert.rejects(Codex.prototype.execute(request), /Private/); }
  finally {
    if (previous == null) delete process.env.WIMM_PRIVATE_MODE;
    else process.env.WIMM_PRIVATE_MODE = previous;
  }
});

test('claim survives interruption before launch receipt', async t => {
  const { host, request, adapter, folder } = fixture(t);
  let starts = 0;
  adapter.execute = () => { starts++; };
  folder.receipt = () => { throw new Error('offline'); };
  await assert.rejects(host.run(request, adapter), /reconcile/);
  folder.receipt = () => {};
  assert.equal((await host.run(request, adapter))[0].state, 'В работе');
  assert.equal(starts, 0);
});

test('Codex runs against a disposable copy with read-only flags, stdin, evidence and no session', async t => {
  const { host, request, root } = fixture(t);
  const exportDir = join(root, 'export');
  mkdirSync(exportDir);
  writeFileSync(join(exportDir, 'sample'), 'source');
  let change = false;
  const invoke = (bin, args, opts) => {
    if (args.includes('--help')) return { status: 0, stdout: '--ephemeral --ignore-user-config --ignore-rules --skip-git-repo-check --sandbox --json --output-last-message' };
    assert.notEqual(opts.cwd, exportDir);
    assert.equal(args[args.indexOf('--sandbox') + 1], 'read-only');
    assert.equal(args[args.indexOf('model_reasoning_effort=low') - 1], '-c');
    assert.ok(opts.input.includes(request.prompt));
    assert.equal(args.at(-1), '-');
    if (change) writeFileSync(join(opts.cwd, 'sample'), 'modified');
    writeFileSync(args[args.indexOf('--output-last-message') + 1], 'ok');
    return { status: 0, stdout: JSON.stringify({ type: 'item.completed', item: {
      type: 'command_execution', command: 'sample', exit_code: 1 } }) };
  };
  const adapter = new Codex(process.execPath, exportDir, 'demo', true, invoke, 'low');
  assert.throws(() => new Codex(process.execPath, exportDir, 'demo', true, invoke, 'none'), /effort/);
  request.route = adapter.route();
  request.requiredCapabilities.push('tests');
  request.permissions.push('test');
  const result = (await host.run(request, adapter)).at(-1);
  assert.equal(result.result, 'ok');
  assert.match(result.evidence[1], /exit 1/);
  assert.match(result.evidence.at(-1), /^timing ms · prepare \d+ · codex \d+ · verify \d+$/);
  change = true;
  const second = { ...request, runID: randomUUID().toUpperCase() };
  assert.equal((await host.run(second, adapter)).at(-1).state, 'Ошибка');
  assert.equal(readFileSync(join(exportDir, 'sample'), 'utf8'), 'source');
  writeFileSync(join(exportDir, 'sample'), 'changed');
  assert.notEqual(snapshot(exportDir), request.route.contextSnapshot);
  await assert.rejects(host.run({ ...request, runID: randomUUID().toUpperCase() }, adapter), /stale/);
});

test('a stamped call returns the output and one arrival time per line', async () => {
  const script = "process.stdin.once('data', d => { console.log(String(d)); setTimeout(() => console.log('second'), 120) })";
  const run = await stamped(process.execPath, ['-e', script],
    { input: 'first', encoding: 'utf8', timeout: 10000, maxBuffer: 1024 });
  assert.equal(run.status, 0);
  assert.deepEqual(run.stdout.split(/\r?\n/).filter(Boolean), ['first', 'second']);
  assert.equal(run.marks.length, 2);
  assert.ok(run.marks[1] - run.marks[0] >= 80, String(run.marks));
  const late = await stamped(process.execPath, ['-e', 'setTimeout(() => {}, 5000)'],
    { input: '', encoding: 'utf8', timeout: 100, maxBuffer: 1024 });
  assert.ok(late.error && late.status !== 0);
  const missing = await stamped(process.execPath + '-missing', [], { input: '', encoding: 'utf8', timeout: 1000, maxBuffer: 1024 });
  assert.ok(missing.error);
});

test('sandbox preflight requires both successful execution and read-only confirmation', async () => {
  const { probeSandbox } = await import('./codex.mjs');
  for (const result of [{status: null}, {status: 3}, {status: 0, stdout: ''}]) {
    assert.throws(() => probeSandbox('codex', () => result), /unavailable/);
  }
  probeSandbox('codex', (_, args, {cwd}) => {
    assert.ok(args.includes('sandbox_mode=read-only'));
    assert.equal(readFileSync(join(cwd, 'input.txt'), 'utf8'), 'wimm-canary');
    return { status: 0, stdout: 'read-only-ok\r\n' };
  });
});

test('a published route remembers what it starts; routes and receipt are read-only', async t => {
  const { host, adapter, request, folder, root } = fixture(t);
  const route = adapter.route();
  folder.publish(route);
  assert.deepEqual(folder.routes(), [route]);
  assert.equal(host.launch(route), undefined);
  host.remember(route, { project: '/export', codex: '/bin/codex', tests: false });
  host.remember(route, { project: '/export', codex: '/bin/codex', tests: true });
  assert.deepEqual(host.launch({ ...route, contextSnapshot: 'later' }), { project: '/export', codex: '/bin/codex', tests: true });
  assert.equal(host.launch({ ...route, environment: 'other' }), undefined);
  assert.deepEqual(host.events(request.runID), []);
  assert.throws(() => readFileSync(join(root, request.runID + '.events.json')), /ENOENT/);
  await host.run(request, adapter);
  assert.deepEqual(host.events(request.runID).map(e => e.state), ['В работе', 'Получен ответ']);
});
