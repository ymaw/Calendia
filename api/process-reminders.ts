import { createRequire } from 'node:module';

const require = createRequire(import.meta.url);
const webpush = require('web-push') as typeof import('web-push');

type Env = Record<string, string | undefined>;
type Reminder = {
  id: string;
  owner_user_id: string;
  appointment_id: string;
  recipient_user_id: string;
  notification_date: string;
  recipient_kind: 'account' | 'family';
  family_member_id: string | null;
  attempt_count: number;
};
type Row = Record<string, any>;

const json = (res: any, status: number, body: Record<string, unknown>) => {
  res.status(status).setHeader('Content-Type', 'application/json; charset=utf-8');
  res.setHeader('Cache-Control', 'no-store');
  res.end(JSON.stringify(body));
};

function inFilter(values: string[]): string {
  return `in.(${values.map((value) => `"${value.replace(/"/g, '')}"`).join(',')})`;
}

async function rest(
  baseUrl: string,
  serviceKey: string,
  path: string,
  init: RequestInit = {}
): Promise<any> {
  const response = await fetch(`${baseUrl}/rest/v1/${path}`, {
    ...init,
    headers: {
      apikey: serviceKey,
      Authorization: `Bearer ${serviceKey}`,
      'Content-Type': 'application/json',
      ...(init.headers ?? {})
    }
  });
  const text = await response.text();
  if (!response.ok) throw new Error(`database_http_${response.status}`);
  return text ? JSON.parse(text) : null;
}

function isAllowedPushEndpoint(value: string): boolean {
  try {
    const url = new URL(value);
    const allowedHosts = new Set([
      'fcm.googleapis.com',
      'updates.push.services.mozilla.com',
      'push.services.mozilla.com',
      'web.push.apple.com'
    ]);
    return url.protocol === 'https:'
      && url.port === ''
      && !url.username
      && !url.password
      && allowedHosts.has(url.hostname.toLowerCase());
  } catch {
    return false;
  }
}

async function updateReminders(
  baseUrl: string,
  key: string,
  ids: string[],
  values: Record<string, unknown>
) {
  if (ids.length === 0) return;
  await rest(baseUrl, key, `appointment_reminders?id=${inFilter(ids)}`, {
    method: 'PATCH',
    headers: { Prefer: 'return=minimal' },
    body: JSON.stringify(values)
  });
}

export default async function handler(req: any, res: any) {
  if (req.method !== 'GET') {
    res.setHeader('Allow', 'GET');
    return json(res, 405, { error: 'Método no permitido.' });
  }

  const env = (globalThis as typeof globalThis & { process?: { env?: Env } }).process?.env ?? {};
  const cronSecret = env.CRON_SECRET;
  const authorization = req.headers.authorization;
  if (!cronSecret || authorization !== `Bearer ${cronSecret}`) {
    return json(res, 401, { error: 'No autorizado.' });
  }

  const baseUrl = env.SUPABASE_URL?.replace(/\/$/, '');
  const serviceKey = env.SUPABASE_SERVICE_ROLE_KEY;
  const vapidPublicKey = env.VAPID_PUBLIC_KEY;
  const vapidPrivateKey = env.VAPID_PRIVATE_KEY;
  const vapidSubject = env.VAPID_SUBJECT || 'mailto:calendia2026@gmail.com';
  if (!baseUrl || !serviceKey || !vapidPublicKey || !vapidPrivateKey) {
    return json(res, 503, { error: 'El servicio de notificaciones no está configurado.' });
  }

  try {
    webpush.setVapidDetails(vapidSubject, vapidPublicKey, vapidPrivateKey);

    const claimed = await rest(baseUrl, serviceKey, 'rpc/claim_due_appointment_reminders', {
      method: 'POST',
      body: '{}'
    }) as Reminder[] | null;
    const reminders = Array.isArray(claimed) ? claimed : [];
    if (reminders.length === 0) return json(res, 200, { processed: 0, sent: 0, skipped: 0, failed: 0 });

    const ownerIds = [...new Set(reminders.map((item) => item.owner_user_id))];
    const recipientIds = [...new Set(reminders.map((item) => item.recipient_user_id))];
    const appointmentIds = [...new Set(reminders.map((item) => item.appointment_id))];
    const familyIds = [...new Set(reminders.map((item) => item.family_member_id).filter((value): value is string => Boolean(value)))];

    const [appointments, accountPreferences, familyPreferences, grants, familyMembers, subscriptions] = await Promise.all([
      rest(baseUrl, serviceKey, `appointments?select=id,owner_user_id,family_member_id,status,starts_at,time_zone&id=${inFilter(appointmentIds)}`) as Promise<Row[]>,
      rest(baseUrl, serviceKey, `notification_preferences?select=owner_user_id,push_enabled,family_member_id&owner_user_id=${inFilter(ownerIds)}&family_member_id=is.null&push_enabled=eq.true`) as Promise<Row[]>,
      familyIds.length
        ? rest(baseUrl, serviceKey, `family_notification_preferences?select=owner_user_id,family_member_id,recipient_user_id,push_enabled&owner_user_id=${inFilter(ownerIds)}&family_member_id=${inFilter(familyIds)}&recipient_user_id=${inFilter(recipientIds)}&push_enabled=eq.true`) as Promise<Row[]>
        : Promise.resolve([]),
      familyIds.length
        ? rest(baseUrl, serviceKey, `family_access_grants?select=owner_user_id,family_member_id,member_user_id,can_view,revoked_at&owner_user_id=${inFilter(ownerIds)}&family_member_id=${inFilter(familyIds)}&member_user_id=${inFilter(recipientIds)}&can_view=eq.true&revoked_at=is.null`) as Promise<Row[]>
        : Promise.resolve([]),
      familyIds.length
        ? rest(baseUrl, serviceKey, `family_members?select=id,owner_user_id,is_active&owner_user_id=${inFilter(ownerIds)}&id=${inFilter(familyIds)}&is_active=eq.true`) as Promise<Row[]>
        : Promise.resolve([]),
      rest(baseUrl, serviceKey, `push_subscriptions?select=id,user_id,endpoint,p256dh_key,auth_key&user_id=${inFilter(recipientIds)}`) as Promise<Row[]>
    ]);

    const appointmentById = new Map(appointments.map((row) => [row.id, row]));
    const subscriptionsByUser = new Map<string, Row[]>();
    for (const subscription of subscriptions) {
      const list = subscriptionsByUser.get(subscription.user_id) ?? [];
      list.push(subscription);
      subscriptionsByUser.set(subscription.user_id, list);
    }

    const groups = new Map<string, { ids: string[]; recipient: string }>();
    let skipped = 0;
    for (const reminder of reminders) {
      const appointment = appointmentById.get(reminder.appointment_id);
      const validAppointment = appointment
        && appointment.owner_user_id === reminder.owner_user_id
        && appointment.status === 'scheduled'
        && appointment.starts_at
        && new Date(appointment.starts_at).getTime() > Date.now()
        && (reminder.recipient_kind === 'account'
          ? true
          : appointment.family_member_id === reminder.family_member_id);

      let authorized = false;
      if (validAppointment && reminder.recipient_kind === 'account') {
        authorized = reminder.recipient_user_id === reminder.owner_user_id
          && accountPreferences.some((row) => row.owner_user_id === reminder.owner_user_id && row.push_enabled === true);
      } else if (validAppointment && reminder.family_member_id) {
        authorized = familyPreferences.some((row) =>
          row.owner_user_id === reminder.owner_user_id
          && row.family_member_id === reminder.family_member_id
          && row.recipient_user_id === reminder.recipient_user_id
          && row.push_enabled === true
        ) && grants.some((row) =>
          row.owner_user_id === reminder.owner_user_id
          && row.family_member_id === reminder.family_member_id
          && row.member_user_id === reminder.recipient_user_id
          && row.can_view === true
          && row.revoked_at === null
        ) && familyMembers.some((row) =>
          row.owner_user_id === reminder.owner_user_id
          && row.id === reminder.family_member_id
          && row.is_active === true
        );
      }

      if (!authorized) {
        await updateReminders(baseUrl, serviceKey, [reminder.id], {
          status: 'skipped',
          last_error_code: 'consent_or_access_inactive',
          processing_started_at: null
        });
        skipped += 1;
        continue;
      }

      const groupKey = [
        reminder.recipient_user_id,
        reminder.notification_date,
        reminder.recipient_kind,
        reminder.owner_user_id,
        reminder.family_member_id ?? 'account'
      ].join(':');
      const group = groups.get(groupKey) ?? { ids: [], recipient: reminder.recipient_user_id };
      group.ids.push(reminder.id);
      groups.set(groupKey, group);
    }

    let sent = 0;
    let failed = 0;
    for (const [groupKey, group] of groups) {
      // Re-check access, consent and appointment state immediately before delivery.
      const groupReminders = reminders.filter((item) => group.ids.includes(item.id));
      const sample = groupReminders[0];
      const groupAppointmentIds = [...new Set(groupReminders.map((item) => item.appointment_id))];
      const [freshAppointments, freshAccountPreferences, freshFamilyPreferences, freshGrants, freshFamilyMembers] = await Promise.all([
        rest(baseUrl, serviceKey, `appointments?select=id,owner_user_id,family_member_id,status,starts_at&id=${inFilter(groupAppointmentIds)}`) as Promise<Row[]>,
        sample.recipient_kind === 'account'
          ? rest(baseUrl, serviceKey, `notification_preferences?select=owner_user_id,push_enabled,family_member_id&owner_user_id=eq.${sample.owner_user_id}&family_member_id=is.null&push_enabled=eq.true`) as Promise<Row[]>
          : Promise.resolve([]),
        sample.recipient_kind === 'family'
          ? rest(baseUrl, serviceKey, `family_notification_preferences?select=owner_user_id,family_member_id,recipient_user_id,push_enabled&owner_user_id=eq.${sample.owner_user_id}&family_member_id=eq.${sample.family_member_id}&recipient_user_id=eq.${sample.recipient_user_id}&push_enabled=eq.true`) as Promise<Row[]>
          : Promise.resolve([]),
        sample.recipient_kind === 'family'
          ? rest(baseUrl, serviceKey, `family_access_grants?select=owner_user_id,family_member_id,member_user_id,can_view,revoked_at&owner_user_id=eq.${sample.owner_user_id}&family_member_id=eq.${sample.family_member_id}&member_user_id=eq.${sample.recipient_user_id}&can_view=eq.true&revoked_at=is.null`) as Promise<Row[]>
          : Promise.resolve([]),
        sample.recipient_kind === 'family'
          ? rest(baseUrl, serviceKey, `family_members?select=id,owner_user_id,is_active&owner_user_id=eq.${sample.owner_user_id}&id=eq.${sample.family_member_id}&is_active=eq.true`) as Promise<Row[]>
          : Promise.resolve([])
      ]);
      const freshAppointmentById = new Map(freshAppointments.map((row) => [row.id, row]));
      const accountConsentValid = sample.recipient_kind !== 'account' || freshAccountPreferences.some((row) =>
        row.owner_user_id === sample.owner_user_id && row.push_enabled === true
      );
      const familyConsentValid = sample.recipient_kind !== 'family' || (
        freshFamilyPreferences.some((row) => row.owner_user_id === sample.owner_user_id
          && row.family_member_id === sample.family_member_id
          && row.recipient_user_id === sample.recipient_user_id
          && row.push_enabled === true)
        && freshGrants.some((row) => row.owner_user_id === sample.owner_user_id
          && row.family_member_id === sample.family_member_id
          && row.member_user_id === sample.recipient_user_id
          && row.can_view === true && row.revoked_at === null)
        && freshFamilyMembers.some((row) => row.owner_user_id === sample.owner_user_id
          && row.id === sample.family_member_id && row.is_active === true)
      );
      const authorizedIds = groupReminders.filter((item) => {
        const appointment = freshAppointmentById.get(item.appointment_id);
        return accountConsentValid && familyConsentValid && appointment
          && appointment.owner_user_id === item.owner_user_id
          && appointment.status === 'scheduled'
          && new Date(appointment.starts_at).getTime() > Date.now()
          && (item.recipient_kind === 'account' || appointment.family_member_id === item.family_member_id);
      }).map((item) => item.id);
      const unauthorizedIds = group.ids.filter((id) => !authorizedIds.includes(id));
      if (unauthorizedIds.length) {
        await updateReminders(baseUrl, serviceKey, unauthorizedIds, {
          status: 'skipped',
          last_error_code: 'consent_or_access_inactive',
          processing_started_at: null
        });
        skipped += unauthorizedIds.length;
      }
      if (authorizedIds.length === 0) continue;

      const storedDevices = subscriptionsByUser.get(group.recipient) ?? [];
      const devices = storedDevices.filter((device) => isAllowedPushEndpoint(device.endpoint));
      const invalidDevices = storedDevices.filter((device) => !isAllowedPushEndpoint(device.endpoint));
      for (const invalidDevice of invalidDevices) {
        await rest(baseUrl, serviceKey, `push_subscriptions?id=eq.${invalidDevice.id}`, {
          method: 'DELETE',
          headers: { Prefer: 'return=minimal' }
        });
      }
      if (devices.length === 0) {
        await updateReminders(baseUrl, serviceKey, authorizedIds, {
          status: 'skipped',
          last_error_code: 'no_registered_device',
          processing_started_at: null
        });
        skipped += authorizedIds.length;
        continue;
      }

      const digest = new Uint8Array(await crypto.subtle.digest('SHA-256', new TextEncoder().encode(groupKey)));
      const topic = Array.from(digest.slice(0, 16), (byte) => byte.toString(16).padStart(2, '0')).join('');
      // The opaque tag keeps distinct recipient/origin groups separate on-device
      // while allowing retries of the same group to replace a duplicate notification.
      const payload = JSON.stringify({ tag: topic });
      let delivered = false;
      for (const device of devices) {
        try {
          await webpush.sendNotification({
            endpoint: device.endpoint,
            keys: { p256dh: device.p256dh_key, auth: device.auth_key }
          }, payload, { TTL: 3600, urgency: 'normal', topic });
          delivered = true;
        } catch (error) {
          const statusCode = (error as { statusCode?: number })?.statusCode;
          if (statusCode === 404 || statusCode === 410) {
            await rest(baseUrl, serviceKey, `push_subscriptions?id=eq.${device.id}`, {
              method: 'DELETE',
              headers: { Prefer: 'return=minimal' }
            });
          }
        }
      }

      if (delivered) {
        await updateReminders(baseUrl, serviceKey, authorizedIds, {
          status: 'sent',
          sent_at: new Date().toISOString(),
          processing_started_at: null,
          last_error_code: null
        });
        sent += authorizedIds.length;
      } else {
        const exhausted = reminders
          .filter((item) => authorizedIds.includes(item.id))
          .some((item) => item.attempt_count >= 5);
        await updateReminders(baseUrl, serviceKey, authorizedIds, {
          status: exhausted ? 'failed' : 'pending',
          last_error_code: 'push_delivery_failed',
          processing_started_at: null
        });
        failed += authorizedIds.length;
      }
    }

    return json(res, 200, { processed: reminders.length, sent, skipped, failed });
  } catch (error) {
    // Avoid logging recipients, endpoints, tokens, payloads or database response bodies.
    console.error('[push-delivery] processing failed', {
      errorName: error instanceof Error ? error.name : 'UnknownError'
    });
    return json(res, 503, { error: 'No pudimos procesar los recordatorios en este momento.' });
  }
}
