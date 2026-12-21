export const SESSION_IDLE_TIMEOUT_MS = 60 * 60 * 1000;

export function latestActivityTimestamp(storedAt: number, inMemoryAt: number): number {
  const validStoredAt = Number.isFinite(storedAt) && storedAt > 0 ? storedAt : 0;
  const validInMemoryAt = Number.isFinite(inMemoryAt) && inMemoryAt > 0 ? inMemoryAt : 0;
  return Math.max(validStoredAt, validInMemoryAt);
}

export function isSessionExpired(
  keepSessionSignedIn: boolean,
  lastActivityAt: number,
  now = Date.now()
): boolean {
  return !keepSessionSignedIn &&
    Number.isFinite(lastActivityAt) &&
    lastActivityAt > 0 &&
    now - lastActivityAt >= SESSION_IDLE_TIMEOUT_MS;
}
