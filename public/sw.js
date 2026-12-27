self.addEventListener('push', (event) => {
  // Never display appointment details from a push payload.
  const title = 'Calendia';
  const options = {
    body: 'Tenés un recordatorio. Abrí Calendia para consultar tu agenda.',
    icon: '/icons/icon-192.png',
    badge: '/icons/icon-192.png',
    tag: 'calendia-reminder',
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
