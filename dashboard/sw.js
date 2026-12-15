/* Only the public offline document is stored. All merchant routes are online-only. */
const CACHE='henvalt-public-offline-v1';
const OFFLINE='/offline.html';
self.addEventListener('install',event=>event.waitUntil((async()=>{
 const response=await fetch(OFFLINE,{cache:'no-store',credentials:'omit',redirect:'error'});
 if(!response.ok||!response.headers.get('content-type')?.startsWith('text/html'))throw Error('Offline page unavailable');
 await (await caches.open(CACHE)).put(OFFLINE,response);
})()));
self.addEventListener('activate',event=>event.waitUntil((async()=>{
 for(const name of await caches.keys())if(name.startsWith('henvalt-public-offline-')&&name!==CACHE)await caches.delete(name);
 await self.clients.claim();
})()));
self.addEventListener('message',event=>{
 if(event.data?.type==='HENVALT_APPLY_UPDATE'&&event.source?.url&&new URL(event.source.url).origin===self.location.origin)self.skipWaiting();
});
self.addEventListener('fetch',event=>{
 const r=event.request,u=new URL(r.url);
 // API, auth, POST, config, assets and cross-origin traffic are never cached
 // or intercepted. Only the existing root dashboard document has a fallback.
 if(r.method!=='GET'||r.mode!=='navigate'||u.origin!==self.location.origin||!['/','/index.html'].includes(u.pathname))return;
 event.respondWith((async()=>{
  try{return await fetch(r,{cache:'no-store'});}
  catch{ return (await (await caches.open(CACHE)).match(OFFLINE))||
    new Response('HENVALT is offline. Reconnect and try again.',{status:503,headers:{'Content-Type':'text/plain;charset=utf-8','Cache-Control':'no-store'}}); }
 })());
});
