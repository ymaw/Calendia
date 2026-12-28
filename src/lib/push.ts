import type { SupabaseClient } from '@supabase/supabase-js';

type PushConfig = { publicKey?: string; error?: string };

function decodeApplicationServerKey(value: string): Uint8Array {
  const normalized = value.replace(/-/g, '+').replace(/_/g, '/');
  const padded = normalized.padEnd(Math.ceil(normalized.length / 4) * 4, '=');
  const raw = atob(padded);
  return Uint8Array.from(raw, (character) => character.charCodeAt(0));
}

export async function getCurrentPushSubscription(): Promise<PushSubscription | null> {
  if (!('serviceWorker' in navigator) || !('PushManager' in window)) return null;
  const registration = await navigator.serviceWorker.getRegistration('/');
  return registration?.pushManager.getSubscription() ?? null;
}

export async function isPushSubscriptionRegistered(
  client: SupabaseClient,
  userId: string
): Promise<boolean> {
  const subscription = await getCurrentPushSubscription();
  if (!subscription) return false;
  const { data, error } = await client
    .from('push_subscriptions')
    .select('id')
    .eq('user_id', userId)
    .eq('endpoint', subscription.endpoint)
    .maybeSingle();
  if (error) throw error;
  return Boolean(data?.id);
}

export async function registerPushSubscription(
  client: SupabaseClient,
  userId: string
): Promise<void> {
  if (!window.isSecureContext || !('serviceWorker' in navigator) || !('PushManager' in window)) {
    throw new Error('Este navegador o contexto no admite notificaciones push seguras.');
  }
  if (!('Notification' in window) || Notification.permission !== 'granted') {
    throw new Error('Primero necesitás permitir las notificaciones en el navegador.');
  }

  const configResponse = await fetch('/api/push-config', { headers: { Accept: 'application/json' } });
  const config = await configResponse.json() as PushConfig;
  if (!configResponse.ok || !config.publicKey) {
    throw new Error(config.error || 'El servicio de notificaciones todavía no está configurado.');
  }

  const registration = await navigator.serviceWorker.register('/sw.js', { scope: '/' });
  await navigator.serviceWorker.ready;
  let subscription = await registration.pushManager.getSubscription();
  if (!subscription) {
    subscription = await registration.pushManager.subscribe({
      userVisibleOnly: true,
      applicationServerKey: decodeApplicationServerKey(config.publicKey) as unknown as BufferSource
    });
  }

  const serialized = subscription.toJSON();
  const p256dh = serialized.keys?.p256dh;
  const auth = serialized.keys?.auth;
  if (!serialized.endpoint || !p256dh || !auth) {
    throw new Error('El navegador devolvió una suscripción incompleta.');
  }

  const { error } = await client.from('push_subscriptions').upsert({
    user_id: userId,
    endpoint: serialized.endpoint,
    p256dh_key: p256dh,
    auth_key: auth,
    expiration_time: subscription.expirationTime
      ? new Date(subscription.expirationTime).toISOString()
      : null
  }, { onConflict: 'endpoint' });
  if (error) throw new Error('No pudimos vincular este dispositivo con tu cuenta.');
}

export async function unregisterPushSubscription(
  client: SupabaseClient,
  userId: string
): Promise<void> {
  const subscription = await getCurrentPushSubscription();
  if (!subscription) return;
  const { error } = await client
    .from('push_subscriptions')
    .delete()
    .eq('user_id', userId)
    .eq('endpoint', subscription.endpoint);
  if (error) throw new Error('No pudimos desvincular este dispositivo.');
  await subscription.unsubscribe();
}
