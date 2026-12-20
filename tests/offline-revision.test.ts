import test from 'node:test';
import assert from 'node:assert/strict';
import { getPendingRebaseAfterConfirmation, isExpectedQueueRevision } from '../src/lib/offline-revision.ts';

test('una revisión sin cambios se puede completar sin rebase', () => {
  assert.equal(getPendingRebaseAfterConfirmation('update', 4, 4, 8), null);
});

test('una edición nueva conserva la cola y se rebasea sobre la versión confirmada', () => {
  assert.deepEqual(getPendingRebaseAfterConfirmation('update', 5, 4, 8), {
    kind: 'update',
    baseVersion: 8
  });
});

test('una alta editada durante el envío pasa a actualización sin perder su revisión', () => {
  assert.deepEqual(getPendingRebaseAfterConfirmation('create', 2, 1, 1), {
    kind: 'update',
    baseVersion: 1
  });
});

test('una cancelación más nueva se conserva como cancelación', () => {
  assert.deepEqual(getPendingRebaseAfterConfirmation('cancel', 7, 6, 9), {
    kind: 'cancel',
    baseVersion: 9
  });
});

test('una respuesta de conflicto obsoleta no puede marcar una revisión posterior', () => {
  assert.equal(isExpectedQueueRevision(9, 8), false);
  assert.equal(isExpectedQueueRevision(8, 8), true);
  assert.equal(isExpectedQueueRevision(8, undefined), true);
});
