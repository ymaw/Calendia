import type { SupabaseClient } from '@supabase/supabase-js';
import { withAccountLock } from './account-lock';
import {
  offlineAppointments,
  type OfflineAppointment,
  type PendingAppointmentOperation
} from './offline';

export type SyncResult = {
  synced: number;
  pending: number;
  conflicts: number;
};

type AppointmentRow = OfflineAppointment & {
  version: number;
};

const APPOINTMENT_COLUMNS =
  'id,owner_user_id,title,category,starts_at,time_zone,location,notes,status,family_member_id,transport_status,rescheduled_at,version,cancelled_at';

function isNetworkFailure(error: unknown): boolean {
  if (typeof navigator !== 'undefined' && !navigator.onLine) return true;
  if (!(error instanceof Error)) return false;
  return /fetch|network|failed to fetch|load failed|networkerror/i.test(error.message);
}

function sameAppointmentContent(remote: AppointmentRow, local: AppointmentRow): boolean {
  const fields = [
    'title', 'category', 'starts_at', 'time_zone', 'location',
    'notes', 'status', 'cancelled_at', 'family_member_id', 'transport_status', 'rescheduled_at'
  ] as const;
  return fields.every((field) => remote[field] === local[field]);
}

async function persistAppointmentLocallyUnlocked(
  ownerUserId: string,
  appointment: AppointmentRow,
  kind: PendingAppointmentOperation['kind'],
  baseVersion: number | null
): Promise<void> {
  await offlineAppointments.savePendingAppointment({
    operationId: crypto.randomUUID(),
    ownerUserId,
    appointmentId: appointment.id,
    kind,
    baseVersion,
    createdAt: new Date().toISOString(),
    payload: appointment
  });
}

async function syncPendingAppointmentsUnlocked(
  client: SupabaseClient,
  ownerUserId: string,
  isStillActive: () => boolean
): Promise<SyncResult> {
  if (!isStillActive()) {
    return { synced: 0, pending: (await offlineAppointments.listPending(ownerUserId)).length, conflicts: 0 };
  }
  if (typeof navigator !== 'undefined' && !navigator.onLine) {
    return { synced: 0, pending: (await offlineAppointments.listPending(ownerUserId)).length, conflicts: 0 };
  }

  const operations = await offlineAppointments.listPending(ownerUserId);
  let synced = 0;
  let conflicts = 0;

  for (const operation of operations) {
    if (!isStillActive()) break;
    if (operation.status === 'conflict') {
      conflicts += 1;
      continue;
    }
    if (operation.ownerUserId !== ownerUserId ||
        operation.payload.owner_user_id !== ownerUserId) continue;

    const { payload } = operation;
    let resultError: unknown = null;
    let confirmed: AppointmentRow | null = null;

    if (operation.kind === 'create') {
      const { data, error } = await client
        .from('appointments')
        .insert(payload)
        .select(APPOINTMENT_COLUMNS)
        .single();

      if (error) {
        // Un alta puede haberse confirmado aunque se haya perdido la respuesta.
        // Solo se elimina de la cola si el registro remoto coincide con el payload.
        const { data: existing, error: lookupError } = await client
          .from('appointments')
          .select(APPOINTMENT_COLUMNS)
          .eq('id', operation.appointmentId)
          .eq('owner_user_id', ownerUserId)
          .maybeSingle();

        if (lookupError) {
          resultError = lookupError;
        } else if (existing && sameAppointmentContent(
          existing as AppointmentRow, payload as AppointmentRow
        )) {
          confirmed = existing as AppointmentRow;
        } else if (existing) {
          await withAccountLock(ownerUserId, 'storage', () => offlineAppointments.markConflict(
            ownerUserId, operation.operationId, existing as AppointmentRow, operation.revision ?? 1
          ));
          conflicts += 1;
          continue;
        } else {
          resultError = error;
        }
      } else {
        confirmed = data as AppointmentRow;
      }
    } else {
      const patch = {
        title: payload.title,
        category: payload.category,
        starts_at: payload.starts_at,
        time_zone: payload.time_zone,
        location: payload.location,
        notes: payload.notes,
        status: payload.status,
        family_member_id: payload.family_member_id,
        transport_status: payload.transport_status,
        rescheduled_at: payload.rescheduled_at,
        cancelled_at: payload.cancelled_at
      };

      const { data, error } = await client
        .from('appointments')
        .update(patch)
        .eq('id', operation.appointmentId)
        .eq('owner_user_id', ownerUserId)
        .eq('version', operation.baseVersion)
        .select(APPOINTMENT_COLUMNS)
        .maybeSingle();

      if (error) resultError = error;
      else if (data) confirmed = data as AppointmentRow;
      else {
        const { data: remote, error: lookupError } = await client
          .from('appointments')
          .select(APPOINTMENT_COLUMNS)
          .eq('id', operation.appointmentId)
          .eq('owner_user_id', ownerUserId)
          .maybeSingle();

        if (!lookupError && remote && sameAppointmentContent(
          remote as AppointmentRow, payload as AppointmentRow
        )) {
          // La respuesta anterior pudo perderse después de que el servidor confirmó el cambio.
          confirmed = remote as AppointmentRow;
        } else if (!lookupError && remote) {
          await withAccountLock(ownerUserId, 'storage', () => offlineAppointments.markConflict(
            ownerUserId, operation.operationId, remote as AppointmentRow, operation.revision ?? 1
          ));
          conflicts += 1;
          continue;
        } else if (!lookupError && !remote) {
          await withAccountLock(ownerUserId, 'storage', () => offlineAppointments.markRemoteDeletionConflict(ownerUserId, operation.operationId, operation.revision ?? 1));
          conflicts += 1;
          continue;
        } else {
          resultError = lookupError;
        }
      }
    }

    if (confirmed) {
      // La operación pudo ser editada mientras esperábamos al servidor.
      // Confirmamos y quitamos de la cola solo si sigue siendo la misma revisión.
      const completed = await withAccountLock(ownerUserId, 'storage', () =>
        offlineAppointments.completePending(ownerUserId, operation, confirmed!)
      );
      if (completed) synced += 1;
      continue;
    }

    if (resultError && isNetworkFailure(resultError)) break;
    if (resultError) break;
  }

  const remaining = await offlineAppointments.listPending(ownerUserId);
  return { synced, pending: remaining.length, conflicts };
}


export function persistAppointmentLocally(
  ownerUserId: string,
  appointment: AppointmentRow,
  kind: PendingAppointmentOperation['kind'],
  baseVersion: number | null,
  isStillActive?: () => boolean
): Promise<void> {
  return withAccountLock(ownerUserId, 'storage', async () => {
    if (isStillActive && !isStillActive()) {
      throw new Error('La sesión cambió antes de guardar el turno.');
    }
    await persistAppointmentLocallyUnlocked(ownerUserId, appointment, kind, baseVersion);
  });
}

export function syncPendingAppointments(
  client: SupabaseClient,
  ownerUserId: string,
  isStillActive: () => boolean = () => true
): Promise<SyncResult> {
  return withAccountLock(ownerUserId, 'sync', async () => {
    if (!isStillActive()) {
      return { synced: 0, pending: (await offlineAppointments.listPending(ownerUserId)).length, conflicts: 0 };
    }
    return syncPendingAppointmentsUnlocked(client, ownerUserId, isStillActive);
  });
}
