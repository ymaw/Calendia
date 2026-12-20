export type OfflineQueueKind = 'create' | 'update' | 'cancel';

export function isExpectedQueueRevision(
  currentRevision: number | undefined,
  expectedRevision: number | undefined
): boolean {
  return expectedRevision === undefined || (currentRevision ?? 1) === expectedRevision;
}

export function getPendingRebaseAfterConfirmation(
  currentKind: OfflineQueueKind,
  currentRevision: number | undefined,
  expectedRevision: number | undefined,
  confirmedVersion: number
): { kind: OfflineQueueKind; baseVersion: number } | null {
  if (isExpectedQueueRevision(currentRevision, expectedRevision)) return null;
  return {
    kind: currentKind === 'create' ? 'update' : currentKind,
    baseVersion: confirmedVersion
  };
}
