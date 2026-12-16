#!/bin/bash
# Explicit Windows smoke test with disposable inputs. No personal workspace or Codex request.
set -euo pipefail
cd "$(dirname "$0")"
dir=$(mktemp -d)
node simulate.mjs "$dir"
id=$(node -e 'console.log(require("node:crypto").randomUUID().toUpperCase())')
node --input-type=module - "$dir" "$id" <<'JS'
import { Folder } from './host.mjs';
import { TestRunner } from './simulate.mjs';
const [, , root, runID] = process.argv;
new Folder(root).write(runID + '.request.json', {
  contractVersion: 1, runID, matter: 'D12', route: new TestRunner().route(),
  prompt: 'Check X', acceptance: 'A report', context: 'fixture',
  permissions: ['read','test'], restrictions: ['noProjectWrites'], requiredCapabilities: ['analysis','readOnly','tests']
});
JS
bash sofia.sh simulate "$dir" "$id"
cp "$dir/$id.events.json" "$dir/first.json"
bash sofia.sh simulate "$dir" "$id"
cmp "$dir/first.json" "$dir/$id.events.json"
node -e 'const events=require(process.argv[1]); if(events.length!==2 || events[1].runID!==process.argv[2] || events[1].state!=="Получен ответ")process.exit(1); console.log(events)' "$dir/$id.events.json" "$id"
