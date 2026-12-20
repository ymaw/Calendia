import test from 'node:test';
import assert from 'node:assert/strict';
import { isSessionExpired, SESSION_IDLE_TIMEOUT_MS } from '../src/lib/session-policy.ts';

test('vence la sesión exactamente después de una hora sin actividad', () => {
  const lastActivity = 1_000_000;
  assert.equal(isSessionExpired(false, lastActivity, lastActivity + SESSION_IDLE_TIMEOUT_MS - 1), false);
  assert.equal(isSessionExpired(false, lastActivity, lastActivity + SESSION_IDLE_TIMEOUT_MS), true);
});

test('mantener sesión iniciada evita el vencimiento por inactividad', () => {
  const lastActivity = 1_000_000;
  assert.equal(isSessionExpired(true, lastActivity, lastActivity + SESSION_IDLE_TIMEOUT_MS * 24), false);
});

test('no considera válida una marca de actividad ausente o inválida', () => {
  assert.equal(isSessionExpired(false, 0, 9_999_999), false);
  assert.equal(isSessionExpired(false, Number.NaN, 9_999_999), false);
});
