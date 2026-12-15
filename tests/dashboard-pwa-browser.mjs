// Isolated real Chromium service-worker/viewport test. No live requests.
import assert from 'node:assert/strict';
import {chromium} from 'playwright';
import {createServer} from 'node:http';
import {readFile,mkdir} from 'node:fs/promises';
import {resolve} from 'node:path';
const root=resolve('dashboard');
const output=resolve('test-artifacts/pwa');
await mkdir(output,{recursive:true});
const mime={'.html':'text/html','.js':'application/javascript','.png':'image/png','.webmanifest':'application/manifest+json','.txt':'text/plain'};
const allow=new Set(['/index.html','/offline.html','/sw.js','/pwa.js','/report-scope.js','/manifest.webmanifest','/icons/app-180.png','/icons/app-192.png','/icons/app-512.png']);
let dropNetwork=false;
const server=createServer(async(req,res)=>{
 if(dropNetwork){req.socket.destroy();return;}
 const u=new URL(req.url,'http://localhost');
 let file=u.pathname==='/'?'/index.html':u.pathname;
 res.setHeader('Cache-Control','no-store');res.setHeader('X-Content-Type-Options','nosniff');
 if(file==='/config'){res.setHeader('Content-Type','application/javascript');res.end('window.HENVALT_CONFIG={enabled:true,noSend:false,supabaseUrl:"http://localhost",supabaseKey:"fixture-only",api:"/fixture-report",setup:null,billingReconciliation:null,privacyExport:null,shopifyOAuth:null};');return;}
 if(file==='/fixture-report'){res.setHeader('Content-Type','application/json');res.end('{"fixture":"not a merchant report"}');return;}
 if(!allow.has(file)){res.statusCode=404;res.end();return;}
 try{res.setHeader('Content-Type',mime[file.slice(file.lastIndexOf('.'))]||'application/octet-stream');res.end(await readFile(root+file));}catch{res.statusCode=404;res.end();}
});
await new Promise(r=>server.listen(0,'127.0.0.1',r));const origin='http://127.0.0.1:'+server.address().port;
const browser=await chromium.launch({headless:true});
let external=0;
try{
 for(const viewport of [{width:390,height:844},{width:1440,height:900}]){
  const context=await browser.newContext({viewport,reducedMotion:'reduce'});
  await context.route('**/*',route=>{
    const url=route.request().url();
    // Only replace the existing CDN dependency for this signed-out, local
    // UI test. No fake reports, live auth calls or privileged actions.
    if(url.startsWith('https://cdn.jsdelivr.net/npm/@supabase/supabase-js@2'))return route.fulfill({contentType:'application/javascript',body:'window.supabase={createClient:()=>({auth:{getSession:async()=>({data:{session:null}}),onAuthStateChange(){}}})};'});
    if(!url.startsWith(origin+'/')){external++;return route.abort();}
    return route.continue();
  });
  const page=await context.newPage(),errors=[];
  page.on('pageerror',error=>errors.push(String(error)));
  await page.goto(origin+'/?intent=login');
  await page.getByRole('button',{name:'Install HENVALT'}).waitFor();
  await page.getByRole('heading',{name:'Account',exact:true}).waitFor();
  await page.getByRole('button',{name:'Sign in securely'}).waitFor();
  await page.getByRole('button',{name:'Connect Shopify',exact:true}).first().click();
  await page.getByRole('heading',{name:'Account',exact:true}).waitFor();
  await page.evaluate(async()=>{await navigator.serviceWorker.ready;if(!navigator.serviceWorker.controller)await new Promise(r=>navigator.serviceWorker.addEventListener('controllerchange',r,{once:true}));});
  await page.getByRole('button',{name:'Install HENVALT'}).click();
  await page.getByRole('status').filter({hasText:'Add to Home Screen'}).waitFor();
  assert.equal(await page.evaluate(()=>document.documentElement.scrollWidth<=innerWidth),true,'horizontal overflow');
  assert.equal(await page.evaluate(()=>localStorage.length),0,'unexpected persistent session storage');
  const cacheEntries=()=>page.evaluate(async()=>{const result=[];for(const name of await caches.keys())for(const r of await (await caches.open(name)).keys())result.push(new URL(r.url).pathname);return result;});
  assert.deepEqual(await cacheEntries(),['/offline.html']);
  // A fetch that might represent sensitive application data must not be cached.
  await page.evaluate(async()=>{await fetch('/fixture-report');await fetch('/config');});
  assert.deepEqual(await cacheEntries(),['/offline.html']);
  assert.equal(await page.evaluate(async()=>{const i=new Image();i.src='/icons/app-512.png';await i.decode();return i.naturalWidth;}),512);
  assert.deepEqual(errors,[]);
  await page.screenshot({path:output+'/workspace-'+viewport.width+'.png',fullPage:true});
  // Chromium's emulated offline mode does not consistently affect service-worker
  // initiated fetches. Drop the actual local transport as well, and use a fresh
  // controlled navigation rather than a reload that may bypass the worker.
  dropNetwork=true;
  await context.setOffline(true);
  await page.goto(origin+'/?intent=login&offline-test=1',{waitUntil:'domcontentloaded'});
  await page.getByRole('heading',{name:"You're offline."}).waitFor();
  assert.equal(await page.locator('#revenue').count(),0,'merchant reporting leaked into offline page');
  assert.equal(await page.locator('script').count(),0,'offline page loaded scripts');
  await page.screenshot({path:output+'/offline-'+viewport.width+'.png'});
  dropNetwork=false;
  await context.setOffline(false);
  await page.getByRole('link',{name:'Reconnect to workspace'}).click();
  await page.getByRole('button',{name:'Install HENVALT'}).waitFor();
  assert.deepEqual(await cacheEntries(),['/offline.html']);
  await context.close();
  console.log('PASS actual Chromium PWA offline/reconnect/cache/install guidance at '+viewport.width+'px');
 }
 assert.equal(external,0,'unexpected external network requests');
}finally{await browser.close();await new Promise(r=>server.close(r));}
