// Wimm owns case creation, assignment and durable attempt state.
export async function dispatchAttempt({ wimm, runner }, { D, runID }) {
  // This operation must validate the assignment and claim the attempt atomically.
  const claim = await wimm.claimDispatch({ D, runID });
  if (!claim.claimed) return claim.attempt;

  try {
    const { executionID } = await runner.start({ D, runID });
    return await wimm.recordExecution({ D, runID, executionID });
  } catch (error) {
    // An external start may have succeeded before its receipt was lost.
    // Leave the claim in place. Reconcile it before considering a new attempt.
    throw new Error('Dispatch claimed; reconcile before retrying the start', { cause: error });
  }
}
