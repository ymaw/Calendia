self.addEventListener('push', (event) => {
  // Never display appointment details from a push payload.
  const title = 'Calendia';
  // Accept only an opaque group identifier; ignore all other payload fields.
  let notificationTag = 'calendia-reminder';
  try {
    const payload = event.data?.json();
    if (typeof payload?.tag === 'string' && /^[a-f0-9]{32}$/.test(payload.tag)) {
      notificationTag = `calendia-${payload.tag}`;
    }
  } catch {
    // A malformed payload falls back to a generic tag and message.
  }
  const options = {
    body: 'Tenés un recordatorio. Abrí Calendia para consultar tu agenda.',
    tag: notificationTag,
    renotify: false,
    data: { url: '/' }
  };
  event.waitUntil(self.registration.showNotification(title, options));
});

self.addEventListener('notificationclick', (event) => {
  event.notification.close();
  event.waitUntil((async () => {
    const clientsList = await self.clients.matchAll({ type: 'window', includeUncontrolled: true });
    for (const client of clientsList) {
      if ('focus' in client) {
        await client.focus();
        if ('navigate' in client) await client.navigate('/');
        return;
      }
    }
    await self.clients.openWindow('/');
  })());
});
