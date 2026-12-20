export const SESSION_IDLE_TIMEOUT_MS = 60 * 60 * 1000;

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
