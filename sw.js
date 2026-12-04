/* فحص.اللاب - service worker */
const CACHE='laptopcheck-v1';
const ASSETS=['./','./manifest.webmanifest','./icon-192.png','./icon-512.png'];

self.addEventListener('install',e=>{
  self.skipWaiting();
  e.waitUntil(caches.open(CACHE).then(c=>c.addAll(ASSETS).catch(()=>{})));
});

self.addEventListener('activate',e=>{
  e.waitUntil(caches.keys().then(ks=>Promise.all(ks.filter(k=>k!==CACHE).map(k=>caches.delete(k)))).then(()=>self.clients.claim()));
});

self.addEventListener('fetch',e=>{
  const req=e.request;
  if(req.method!=='GET')return;
  const url=new URL(req.url);
  if(url.origin!==location.origin)return;              /* Supabase و غيره: سيبها للشبكة */
  if(req.mode==='navigate'){
    /* الصفحة نفسها: الشبكة الأول دايمًا، والكاش بس لو مفيش نت */
    e.respondWith(
      fetch(req).then(r=>{const cp=r.clone();caches.open(CACHE).then(c=>c.put('./',cp));return r})
        .catch(()=>caches.match('./').then(r=>r||new Response('مفيش نت ومفيش نسخة محفوظة.',{status:503,headers:{'content-type':'text/html; charset=utf-8'}})))
    );
    return;
  }
  /* الأيقونات والملفات الثابتة: الكاش الأول */
  e.respondWith(caches.match(req).then(r=>r||fetch(req).then(res=>{const cp=res.clone();caches.open(CACHE).then(c=>c.put(req,cp));return res})));
});
