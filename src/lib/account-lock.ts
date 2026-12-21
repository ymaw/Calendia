type LockScope = 'storage' | 'sync';

const localQueues = new Map<string, Promise<void>>();

async function withLocalLock<T>(name: string, task: () => Promise<T>): Promise<T> {
  const previous = localQueues.get(name) ?? Promise.resolve();
  let release!: () => void;
  const current = new Promise<void>((resolve) => { release = resolve; });
  localQueues.set(name, current);
  await previous;
  try {
    return await task();
  } finally {
    release();
    if (localQueues.get(name) === current) localQueues.delete(name);
  }
}

/**
 * Serializes account-scoped work across tabs when the Web Locks API is available.
 * The in-memory fallback still serializes operations within the current tab.
 */
export function withAccountLock<T>(
  ownerUserId: string,
  scope: LockScope,
  task: () => Promise<T>
): Promise<T> {
  if (!ownerUserId) return Promise.reject(new Error('La cuenta activa no es válida.'));
  const name = `calendia:${scope}:${ownerUserId}`;
  if (typeof navigator !== 'undefined' && navigator.locks?.request) {
    return navigator.locks.request(name, { mode: 'exclusive' }, task as unknown as () => T) as unknown as Promise<T>;
  }
  return withLocalLock(name, task);
}
