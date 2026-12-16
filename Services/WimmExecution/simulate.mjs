import { Folder, Host } from './host.mjs';
import { join } from 'node:path';
import { pathToFileURL } from 'node:url';

export class TestRunner {
  route() {
    return { contractVersion: 1, executor: 'Synthetic runner', host: 'fixture-a', environment: 'sample',
      contextSnapshot: 'v1', capabilities: ['analysis','readOnly','tests'] };
  }
  execute() {
    return { result: 'Synthetic check complete', evidence: ['X: failed (fixture)'],
      artifacts: ['fixture://report'], sessionID: 'sample-session' };
  }
}

export class Analyst {
  route() {
    return { contractVersion: 1, executor: 'Synthetic analyst', host: 'fixture-b', environment: 'text',
      contextSnapshot: 'v1', capabilities: ['analysis','readOnly'] };
  }
  execute() { return { result: 'Synthetic analysis', evidence: ['context only'] }; }
}

if (import.meta.url === pathToFileURL(process.argv[1]).href) {
  const [, , root, id] = process.argv;
  const folder = new Folder(root);
  const adapters = [new TestRunner(), new Analyst()];
  if (!id) {
    for (const adapter of adapters) folder.publish(adapter.route());
  } else {
    const packet = folder.request(id);
    const adapter = adapters.find(a => a.route().executor === packet.route.executor);
    const host = new Host(join(root, 'synthetic.sqlite3'), folder);
    try { await host.run(packet, adapter); } finally { host.close(); }
  }
}
