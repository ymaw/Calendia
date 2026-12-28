import test from 'node:test';
import assert from 'node:assert/strict';
import processReminders from '../api/process-reminders.ts';
import pushConfig from '../api/push-config.ts';

function responseRecorder() {
  return {
    statusCode: 0,
    body: '',
    headers: {} as Record<string, string>,
    status(code: number) { this.statusCode = code; return this; },
    setHeader(name: string, value: string) { this.headers[name] = value; return this; },
    end(body: string) { this.body = body; }
  };
}

test('el procesador rechaza solicitudes sin el secreto del programador', async () => {
  const previous = process.env.CRON_SECRET;
  delete process.env.CRON_SECRET;
  const response = responseRecorder();
  try {
    await processReminders({ method: 'GET', headers: {} }, response);
    assert.equal(response.statusCode, 401);
    assert.equal(JSON.parse(response.body).error, 'No autorizado.');
  } finally {
    if (previous === undefined) delete process.env.CRON_SECRET;
    else process.env.CRON_SECRET = previous;
  }
});

test('el procesador no consulta ni envía si faltan secretos VAPID o Supabase', async () => {
  const previous = {
    CRON_SECRET: process.env.CRON_SECRET,
    SUPABASE_URL: process.env.SUPABASE_URL,
    SUPABASE_SERVICE_ROLE_KEY: process.env.SUPABASE_SERVICE_ROLE_KEY,
    VAPID_PUBLIC_KEY: process.env.VAPID_PUBLIC_KEY,
    VAPID_PRIVATE_KEY: process.env.VAPID_PRIVATE_KEY
  };
  Object.assign(process.env, { CRON_SECRET: 'cron-test-secret' });
  delete process.env.SUPABASE_URL;
  delete process.env.SUPABASE_SERVICE_ROLE_KEY;
  delete process.env.VAPID_PUBLIC_KEY;
  delete process.env.VAPID_PRIVATE_KEY;
  const response = responseRecorder();
  try {
    await processReminders({
      method: 'GET',
      headers: { authorization: 'Bearer cron-test-secret' }
    }, response);
    assert.equal(response.statusCode, 503);
    assert.equal(JSON.parse(response.body).error, 'El servicio de notificaciones no está configurado.');
  } finally {
    for (const [key, value] of Object.entries(previous)) {
      if (value === undefined) delete process.env[key];
      else process.env[key] = value;
    }
  }
});

test('la clave pública VAPID no se expone si el servidor no está configurado', () => {
  const previous = process.env.VAPID_PUBLIC_KEY;
  delete process.env.VAPID_PUBLIC_KEY;
  const response = responseRecorder();
  try {
    pushConfig({ method: 'GET' }, response);
    assert.equal(response.statusCode, 503);
    assert.equal(JSON.parse(response.body).publicKey, undefined);
  } finally {
    if (previous === undefined) delete process.env.VAPID_PUBLIC_KEY;
    else process.env.VAPID_PUBLIC_KEY = previous;
  }
});
