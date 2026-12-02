import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { resolveWimmTeraBinary, TeraWorkerClient } from './teraWorker.ts';

function makeTempDir(prefix: string): string {
  return fs.mkdtempSync(path.join(os.tmpdir(), prefix));
}

test('resolveWimmTeraBinary respects opt-out, explicit path, and default home location', () => {
  const dir = makeTempDir('wimm-tera-resolve-');
  try {
    const installed = path.join(dir, '.local', 'share', 'wimm', 'WimmTera');
    fs.mkdirSync(path.dirname(installed), { recursive: true });
    fs.writeFileSync(installed, '#!/bin/sh\nexit 0\n', { mode: 0o755 });

    assert.equal(resolveWimmTeraBinary({ env: {}, home: dir, repoRoot: dir }), installed);
    assert.equal(resolveWimmTeraBinary({ env: { WIMM_TERA_IN_PROCESS: '1' }, home: dir, repoRoot: dir }), null);
    assert.equal(resolveWimmTeraBinary({ env: { WIMM_TERA_HELPER: installed }, home: '/nonexistent', repoRoot: dir }), installed);
    assert.equal(resolveWimmTeraBinary({ env: { WIMM_TERA_HELPER: path.join(dir, 'missing') }, home: dir, repoRoot: dir }), null);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test('TeraWorkerClient reuses one helper process across chunks, recovers from crashes, and shuts down when idle', async () => {
  const dir = makeTempDir('wimm-tera-worker-');
  const crashFlag = path.join(dir, 'crash_once');
  const pidLog = path.join(dir, 'pids.log');
  const helper = path.join(dir, 'fake-tera');

  const script = `#!/usr/bin/env python3
import json, os, struct, sys

stdin = sys.stdin.buffer
stdout = sys.stdout.buffer
crash_flag = ${JSON.stringify(crashFlag)}
pid_log = ${JSON.stringify(pidLog)}

def read_exact(n):
    buf = bytearray()
    while len(buf) < n:
        chunk = stdin.read(n - len(buf))
        if not chunk:
            return None
        buf.extend(chunk)
    return bytes(buf)

while True:
    raw_len = read_exact(4)
    if raw_len is None:
        break
    req_len = struct.unpack('<I', raw_len)[0]
    req = json.loads(read_exact(req_len).decode('utf-8'))
    if req['op'] == 'synthesize':
        if os.path.exists(crash_flag):
            os.unlink(crash_flag)
            sys.exit(1)
        with open(pid_log, 'a', encoding='utf-8') as f:
            f.write(f"{os.getpid()}\\n")
        out_path = req['outPath']
        with open(out_path, 'wb') as f:
            f.write(b'RIFF' + b'\\x00' * 48)
        resp = {
            'id': req['id'],
            'ok': True,
            'loaded': True,
            'sampleRate': 44100,
            'sampleCount': 4,
            'audioSeconds': 0.1,
            'synthSeconds': 0.02,
        }
        header = json.dumps(resp).encode('utf-8')
        stdout.write(struct.pack('<I', len(header)))
        stdout.write(header)
        stdout.write(struct.pack('<I', 0))
        stdout.flush()
`;
  fs.writeFileSync(helper, script, { mode: 0o755 });

  const client = new TeraWorkerClient({
    binaryProvider: () => helper,
    idleTimeoutMs: 120,
    requestTimeoutMs: 5000,
  });

  try {
    const wav1 = path.join(dir, 'c1.wav');
    const wav2 = path.join(dir, 'c2.wav');
    const wav3 = path.join(dir, 'c3.wav');

    // Concurrent calls serialize cleanly over the same helper process.
    const [r1, r2] = await Promise.all([
      client.synthesizeToWav({ text: 'Один', voice: 'ru_f2', speed: 1.05, outPath: wav1 }),
      client.synthesizeToWav({ text: 'Два', voice: 'ru_f2', speed: 1.05, outPath: wav2 }),
    ]);
    assert.equal(r1.ok, true);
    assert.equal(r2.ok, true);
    assert.ok(fs.statSync(wav1).size > 44);
    assert.ok(fs.statSync(wav2).size > 44);

    const pidsBeforeCrash = fs.readFileSync(pidLog, 'utf8').trim().split('\n');
    assert.equal(pidsBeforeCrash.length, 2);
    assert.equal(pidsBeforeCrash[0], pidsBeforeCrash[1], 'expected single resident helper PID across chunks');

    // Simulate helper crash; client restarts once transparently.
    fs.writeFileSync(crashFlag, 'boom');
    const r3 = await client.synthesizeToWav({ text: 'Три', voice: 'ru_f2', speed: 1.05, outPath: wav3 });
    assert.equal(r3.ok, true);
    assert.ok(fs.statSync(wav3).size > 44);

    const pidsAfterCrash = fs.readFileSync(pidLog, 'utf8').trim().split('\n');
    assert.equal(pidsAfterCrash.length, 3);
    assert.notEqual(pidsAfterCrash[2], pidsAfterCrash[1], 'expected fresh PID after crash recovery');

    // Wait past idleTimeoutMs so worker shuts down cleanly; next call spawns a new PID.
    await new Promise((r) => setTimeout(r, 220));
    const wav4 = path.join(dir, 'c4.wav');
    await client.synthesizeToWav({ text: 'Четыре', voice: 'ru_f2', speed: 1.05, outPath: wav4 });
    const pidsAfterIdle = fs.readFileSync(pidLog, 'utf8').trim().split('\n');
    assert.equal(pidsAfterIdle.length, 4);
    assert.notEqual(pidsAfterIdle[3], pidsAfterIdle[2], 'expected idle shutdown and respawn');
  } finally {
    client.shutdown();
    fs.rmSync(dir, { recursive: true, force: true });
  }
});
