// 공유 메뉴로 들어온 주소를 # 뒤로 옮깁니다. # 뒤의 내용은 GitHub 서버로 전송되지 않습니다.
self.addEventListener('install', () => self.skipWaiting());
self.addEventListener('activate', e => e.waitUntil(self.clients.claim()));
self.addEventListener('fetch', e => {
  const url = new URL(e.request.url);
  if (e.request.mode === 'navigate' && ['url', 'text', 'title'].some(k => url.searchParams.has(k))) {
    e.respondWith(Response.redirect(self.registration.scope + '#share' + url.search, 302));
  }
});