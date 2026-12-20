import test from 'node:test';
import assert from 'node:assert/strict';
import { withAccountLock } from '../src/lib/account-lock.ts';

test('serializa operaciones de almacenamiento de una misma cuenta', async () => {
  const order: string[] = [];
  let releaseFirst!: () => void;
  const gate = new Promise<void>((resolve) => { releaseFirst = resolve; });
  const first = withAccountLock('account-a', 'storage', async () => {
    order.push('first-start');
    await gate;
    order.push('first-end');
  });
  const second = withAccountLock('account-a', 'storage', async () => {
    order.push('second');
  });
  await Promise.resolve();
  assert.deepEqual(order, ['first-start']);
  releaseFirst();
  await Promise.all([first, second]);
  assert.deepEqual(order, ['first-start', 'first-end', 'second']);
});

test('mantiene aislados los bloqueos entre cuentas y ámbitos', async () => {
  const order: string[] = [];
  let release!: () => void;
  const gate = new Promise<void>((resolve) => { release = resolve; });
  const blocked = withAccountLock('account-a', 'sync', async () => {
    order.push('blocked-start');
    await gate;
    order.push('blocked-end');
  });
  await withAccountLock('account-b', 'sync', async () => { order.push('other-account'); });
  await withAccountLock('account-a', 'storage', async () => { order.push('other-scope'); });
  assert.deepEqual(order, ['blocked-start', 'other-account', 'other-scope']);
  release();
  await blocked;
  assert.equal(order.at(-1), 'blocked-end');
});

test('libera el bloqueo cuando una operación falla', async () => {
  await assert.rejects(
    withAccountLock('account-a', 'storage', async () => { throw new Error('expected'); }),
    /expected/
  );
  const result = await withAccountLock('account-a', 'storage', async () => 'released');
  assert.equal(result, 'released');
});
