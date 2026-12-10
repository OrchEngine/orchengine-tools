// @ts-check

/**
 * Resolves after \`ms\` milliseconds. The timer is unref'd so a grace wait
 * never keeps the bridge alive on its own; callers race it against real work
 * (child-process handles, stdio) that keeps the event loop running.
 * @param {number} ms
 * @returns {Promise<void>}
 */
export function delay(ms) {
  return new Promise((resolve) => {
    const timer = setTimeout(resolve, ms);
    timer.unref?.();
  });
}

/**
 * Resolves true when \`promise\` settles within \`ms\`, false on timeout.
 * The timer is always cleared, so losing the race never leaks a handle.
 * @template T
 * @param {Promise<T>} promise
 * @param {number} ms
 * @returns {Promise<boolean>}
 */
export async function settledWithin(promise, ms) {
  /** @type {NodeJS.Timeout | undefined} */
  let timer;
  const timeout = new Promise((resolve) => {
    timer = setTimeout(() => resolve(false), ms);
    timer.unref?.();
  });
  try {
    return await Promise.race([
      promise.then(
        () => true,
        () => true,
      ),
      timeout,
    ]);
  } finally {
    if (timer !== undefined) clearTimeout(timer);
  }
}