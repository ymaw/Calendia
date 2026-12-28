type JsonRecord = Record<string, unknown>;

export default function handler(req: any, res: any) {
  res.setHeader('Cache-Control', 'no-store');
  res.setHeader('Content-Type', 'application/json; charset=utf-8');
  if (req.method !== 'GET') {
    res.setHeader('Allow', 'GET');
    res.status(405).end(JSON.stringify({ error: 'Método no permitido.' }));
    return;
  }
  const env = (globalThis as typeof globalThis & {
    process?: { env?: Record<string, string | undefined> };
  }).process?.env ?? {};
  const publicKey = env.VAPID_PUBLIC_KEY?.trim();
  if (!publicKey || !/^[A-Za-z0-9_-]{80,100}$/.test(publicKey)) {
    res.status(503).end(JSON.stringify({ error: 'Las notificaciones todavía no están configuradas.' } satisfies JsonRecord));
    return;
  }
  res.status(200).end(JSON.stringify({ publicKey }));
}
