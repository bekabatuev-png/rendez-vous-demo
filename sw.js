// Rendez-vous service worker: lets the installed app open even with a weak connection.
// Network first, so a new version always loads when online (no stale old app).
const CACHE = "rendezvous-shell-v1";
const SHELL = ["./", "./index.html", "./legal.html", "./manifest.webmanifest", "./icons/icon-192.png"];

self.addEventListener("install", (e) => {
  e.waitUntil(caches.open(CACHE).then((c) => c.addAll(SHELL)).catch(() => {}));
  self.skipWaiting();
});
self.addEventListener("activate", (e) => {
  e.waitUntil(caches.keys().then((keys) => Promise.all(keys.filter((k) => k !== CACHE).map((k) => caches.delete(k)))));
  self.clients.claim();
});
self.addEventListener("fetch", (e) => {
  const req = e.request;
  const url = new URL(req.url);
  // only our own app files; maps, Supabase and everything else go straight to the network
  if (req.method !== "GET" || url.origin !== self.location.origin) return;
  if (url.pathname.endsWith("config.js")) return;
  e.respondWith(
    fetch(req)
      .then((res) => {
        if (res.ok) {
          const copy = res.clone();
          caches.open(CACHE).then((c) => c.put(req, copy));
        }
        return res;
      })
      .catch(() => caches.match(req).then((r) => r || caches.match("./index.html"))),
  );
});
