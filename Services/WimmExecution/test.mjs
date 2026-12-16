import assert from 'node:assert/strict';
import test from 'node:test';
import { dispatchAttempt } from './adapter.mjs';

// Synthetic Wimm port. The map stands in for the authoritative case store.
function fixture() {
  const cases = new Map();
  const attempts = new Map();
  const key = ({ D, runID }) => JSON.stringify([D, runID]);
  const wimm = {
    createCase(D, operands) { cases.set(D, { operands }); },
    assign(ids, executor) {
      assert(cases.has(ids.D));
      assert(!attempts.has(key(ids)));
      attempts.set(key(ids), { state: 'assigned', executor });
    },
    async claimDispatch(ids) {
      const attempt = attempts.get(key(ids));
      assert(attempt && attempt.executor === 'synthetic-agent');
      const claimed = attempt.state === 'assigned';
      if (claimed) attempt.state = 'dispatching';
      return { claimed, attempt: { ...attempt } };
    },
    async recordExecution({ D, runID, executionID }) {
      const attempt = attempts.get(key({ D, runID }));
      attempt.executionID = executionID;
      // A fast worker can write its result before the receipt is recorded.
      if (attempt.state === 'dispatching') attempt.state = 'started';
      return { ...attempt };
    },
    async getContext(ids) {
      assert(['dispatching', 'started'].includes(attempts.get(key(ids))?.state));
      return cases.get(ids.D).operands;
    },
    async submitResult({ D, runID, result }) {
      const attempt = attempts.get(key({ D, runID }));
      assert(attempt);
      if (attempt.state === 'succeeded') {
        assert.equal(attempt.result, result);
        return;
      }
      assert(['dispatching', 'started'].includes(attempt.state));
      Object.assign(attempt, { state: 'succeeded', result });
    },
    readAttempt(ids) { return attempts.get(key(ids)); },
  };
  const ids = { D: 'D-SYNTHETIC-104', runID: 'fixture-attempt-1' };
  wimm.createCase(ids.D, [718, 426]);
  wimm.assign(ids, 'synthetic-agent');
  return { ids, wimm };
}

test('only IDs cross dispatch; worker looks up context and returns result to same attempt', async () => {
  const { ids, wimm } = fixture();
  let starts = 0;
  const runner = {
    async start(received) {
      starts += 1;
      assert.deepEqual(received, ids);
      const [a, b] = await wimm.getContext(received);
      await wimm.submitResult({ ...received, result: a + b });
      return { executionID: 'fixture-execution-1' };
    },
  };
  const send = () => dispatchAttempt({ wimm, runner }, ids);
  await Promise.all([send(), send()]);
  const replay = await send();
  assert.equal(starts, 1);
  assert.deepEqual(replay, {
    executor: 'synthetic-agent', state: 'succeeded', result: 1144,
    executionID: 'fixture-execution-1',
  });
  assert.deepEqual(wimm.readAttempt(ids), replay);
  await wimm.submitResult({ ...ids, result: 1144 });
  await assert.rejects(wimm.submitResult({ ...ids, result: 0 }));
  await assert.rejects(wimm.getContext({ ...ids, runID: 'other' }));
});

test('lost start receipt leaves the claim in place and redelivery does not start twice', async () => {
  const { ids, wimm } = fixture();
  let starts = 0;
  const runner = {
    async start() {
      starts += 1;
      throw new Error('simulated lost receipt');
    },
  };
  await assert.rejects(dispatchAttempt({ wimm, runner }, ids), /reconcile/);
  const replay = await dispatchAttempt({ wimm, runner }, ids);
  assert.equal(replay.state, 'dispatching');
  assert.equal(starts, 1);
});
