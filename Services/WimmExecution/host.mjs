import { DatabaseSync } from 'node:sqlite';
import { createHash, randomUUID } from 'node:crypto';
import { isDeepStrictEqual } from 'node:util';
import { join } from 'node:path';
import { lstatSync, readdirSync, readFileSync, renameSync, writeFileSync } from 'node:fs';
import { dispatchAttempt } from './adapter.mjs';

export function requireThat(ok, message) {
  if (!ok) throw new Error(message);
}

export function checkID(id) {
  requireThat(typeof id === 'string' && /^[A-F0-9]{8}(?:-[A-F0-9]{4}){3}-[A-F0-9]{12}$/.test(id), 'Invalid runID');
  return id;
}

export class Folder {
  constructor(root) { this.root = root; }
  write(name, value) {
    const tmp = join(this.root, randomUUID() + '.tmp');
    const data = JSON.stringify(value);
    requireThat(Buffer.byteLength(data) <= 65536, 'Oversize packet');
    writeFileSync(tmp, data, { mode: 0o600, flag: 'wx', flush: true });
    renameSync(tmp, join(this.root, name));
  }
  routes() {
    return readdirSync(this.root).filter(name => name.endsWith('.route.json')).sort().map(name => {
      const path = join(this.root, name);
      const stat = lstatSync(path);
      requireThat(stat.isFile() && stat.size <= 8192, 'Invalid route');
      return JSON.parse(readFileSync(path, 'utf8'));
    });
  }
  publish({ host, executor, environment, ...rest }) {
    const name = createHash('sha256').update(JSON.stringify([host, executor, environment])).digest('hex');
    this.write(name + '.route.json', { host, executor, environment, ...rest });
  }
  request(id) {
    const path = join(this.root, checkID(id) + '.request.json');
    const stat = lstatSync(path);
    requireThat(stat.isFile() && stat.size <= 65536, 'Invalid packet');
    const request = JSON.parse(readFileSync(path, 'utf8'));
    requireThat(request.runID === id, 'Wrong attempt');
    return request;
  }
  receipt(id, events) { this.write(checkID(id) + '.events.json', events); }
}

function validate(request, route) {
  requireThat(request.contractVersion === 1 && route.contractVersion === 1 &&
    isDeepStrictEqual(request.route, route), 'Unsupported route or stale snapshot');
  requireThat(typeof request.matter === 'string' && /^D[1-9]\d*$/.test(request.matter), 'Invalid matter');
  if (request.parentRunID != null) checkID(request.parentRunID);
  for (const key of ['prompt', 'acceptance', 'context']) {
    requireThat(typeof request[key] === 'string' && (key === 'context' || request[key].trim()), 'Invalid input');
  }
  const tests = request.requiredCapabilities.includes('tests');
  const required = tests ? ['analysis', 'readOnly', 'tests'] : ['analysis', 'readOnly'];
  requireThat(isDeepStrictEqual(request.requiredCapabilities, required) &&
    required.every(c => route.capabilities.includes(c)), 'Unsupported capabilities');
  requireThat(isDeepStrictEqual(request.permissions, tests ? ['read','test'] : ['read']) &&
    isDeepStrictEqual(request.restrictions, ['noProjectWrites']), 'Unsupported rights');
}

function event(runID, sequence, state, { result, question, sessionID, artifacts = [], evidence = [] } = {}) {
  const time = new Date().toISOString().replace(/\.\d+Z$/, 'Z');
  return { runID, sequence, state, time, result, question, sessionID, artifacts, evidence };
}

// The receiving side owns the launch claim. A lost acknowledgement can
// replay the stored events, never the start. Only local disk holds this DB.
export class Host {
  constructor(path, delivery) {
    this.delivery = delivery;
    this.db = new DatabaseSync(path);
    this.db.exec('PRAGMA busy_timeout=5000; PRAGMA synchronous=FULL; CREATE TABLE IF NOT EXISTS attempts(id TEXT PRIMARY KEY, request TEXT, events TEXT); CREATE TABLE IF NOT EXISTS launch(route TEXT PRIMARY KEY, options TEXT)');
  }
  // What a published route starts is decided here, on this computer. A packet
  // names a route; it never carries a project path or an executable.
  remember({ host, executor, environment }, options) {
    this.db.prepare('INSERT OR REPLACE INTO launch VALUES(?,?)').run(JSON.stringify([host, executor, environment]), JSON.stringify(options));
  }
  launch({ host, executor, environment }) {
    const row = this.db.prepare('SELECT options FROM launch WHERE route=?').get(JSON.stringify([host, executor, environment]));
    return row && JSON.parse(row.options);
  }
  close() { this.db.close(); }
  read(id) {
    return this.db.prepare('SELECT request, events FROM attempts WHERE id=?').get(checkID(id));
  }
  events(id) { return JSON.parse(this.read(id)?.events ?? '[]'); }
  status(id) {
    const events = this.events(id);
    this.delivery.receipt(id, events);
    return events;
  }
  async run(request, adapter) {
    const { matter: D, runID } = structuredClone(request);
    checkID(runID);
    const packet = structuredClone(request);
    const wimm = {
      claimDispatch: () => {
        this.db.exec('BEGIN IMMEDIATE');
        try {
          const prior = this.read(runID);
          if (prior) {
            requireThat(isDeepStrictEqual(JSON.parse(prior.request), packet), 'Conflicting delivery');
          } else {
            validate(packet, adapter.route());
            this.db.prepare('INSERT INTO attempts VALUES(?,?,?)').run(runID, JSON.stringify(packet),
              JSON.stringify([event(runID, 1, 'В работе')]));
          }
          this.db.exec('COMMIT');
          return { claimed: !prior, attempt: prior && JSON.parse(prior.events) };
        } catch (error) {
          this.db.exec('ROLLBACK');
          throw error;
        }
      },
      recordExecution: () => this.read(runID),
    };
    const runner = {
      start: async () => {
        const events = this.status(runID);
        let answer;
        try {
          const result = await adapter.execute(packet);
          requireThat(typeof result.result === 'string' && result.result.trim(), 'Missing result');
          answer = event(runID, 2, 'Получен ответ', result);
          requireThat(Buffer.byteLength(JSON.stringify([...events, answer])) <= 65536, 'Oversize answer');
        } catch (error) {
          answer = event(runID, 2, 'Ошибка', { result: 'Исполнение не подтверждено · ' + error.message.slice(0, 180) });
        }
        this.db.prepare('UPDATE attempts SET events=? WHERE id=?').run(JSON.stringify([...events, answer]), runID);
        return { executionID: answer.sessionID };
      },
    };
    await dispatchAttempt({ wimm, runner }, { D, runID });
    return this.status(runID);
  }
}
