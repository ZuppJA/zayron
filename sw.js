self.addEventListener('install', (event) => {
  event.waitUntil(self.skipWaiting());
});

self.addEventListener('activate', (event) => {
  event.waitUntil(self.clients.claim());
});

self.addEventListener('push', (event) => {
  let payload = {};
  try {
    payload = event.data ? event.data.json() : {};
  } catch (_) {
    payload = {};
  }
  const title = payload.title || 'ZAYRON';
  const options = {
    body: payload.body || 'Você tem uma nova notificação na ZAYRON.',
    icon: 'https://zobbsxfsyioihqggyqbg.supabase.co/storage/v1/object/public/brand/zayron-icon-192.png?v=9',
    badge: 'https://zobbsxfsyioihqggyqbg.supabase.co/storage/v1/object/public/brand/zayron-icon-192.png?v=9',
    tag: payload.tag || 'zayron-notification',
    renotify: true,
    data: {
      url: payload.url || '/zayron/?page=notifications',
      notification_id: payload.notification_id || null,
    },
  };
  event.waitUntil(self.registration.showNotification(title, options));
});

self.addEventListener('notificationclick', (event) => {
  event.notification.close();
  const target = new URL(
    (event.notification.data && event.notification.data.url) || '/zayron/?page=notifications',
    self.location.origin,
  ).href;
  event.waitUntil((async () => {
    const windows = await self.clients.matchAll({ type: 'window', includeUncontrolled: true });
    for (const client of windows) {
      if (client.url.startsWith(self.location.origin + '/zayron/')) {
        await client.focus();
        if ('navigate' in client) {
          try { await client.navigate(target); } catch (_) {}
        }
        return;
      }
    }
    await self.clients.openWindow(target);
  })());
});

self.addEventListener('pushsubscriptionchange', (event) => {
  event.waitUntil((async () => {
    const windows = await self.clients.matchAll({ type: 'window', includeUncontrolled: true });
    windows.forEach((client) => client.postMessage({ type: 'zayron-push-subscription-changed' }));
  })());
});
