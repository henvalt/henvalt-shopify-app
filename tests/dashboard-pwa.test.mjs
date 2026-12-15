import test from 'node:test';
import assert from 'node:assert/strict';
import {readFileSync} from 'node:fs';
import vm from 'node:vm';
const read=n=>readFileSync(new URL('../dashboard/'+n,import.meta.url),'utf8');
const sw=read('sw.js'),manifest=JSON.parse(read('manifest.webmanifest'));
test('manifest links to real dashboard; correct icon dimensions and noindex',()=>{
 assert.equal(manifest.start_url,'/?intent=login');assert.equal(manifest.scope,'/');assert.equal(manifest.display,'standalone');
 for(const n of [180,192,512]){const b=readFileSync(new URL('../dashboard/icons/app-'+n+'.png',import.meta.url));assert.equal(b.readUInt32BE(16),n);assert.equal(b.readUInt32BE(20),n);}
 assert.match(read('index.html'),/rel="manifest"/);assert.match(read('index.html'),/storage:sessionStorage/);assert.match(read('_headers'),/Cache-Control: no-store/);
 assert.match(read('robots.txt'),/Disallow: \//);
});
test('worker only caches static offline page; network-only sensitive paths',async()=>{
 const handlers={},stored=new Map(),calls=[],cache={put:async(k,v)=>stored.set(k,v),match:async k=>stored.get(k)};
 let online=true;
 const self={location:{origin:'https://fixture.invalid'},clients:{claim:async()=>{}},addEventListener:(n,fn)=>handlers[n]=fn,skipWaiting(){}};
 vm.runInNewContext(sw,{self,URL,Response,caches:{open:async()=>cache,keys:async()=>[],delete:async()=>{}},fetch:async(r,o)=>{calls.push([r,o]);if(!online)throw Error('offline');return new Response(r==='/offline.html'?'public offline':'online dashboard',{headers:{'content-type':'text/html'}})}});
 let pending;handlers.install({waitUntil:p=>pending=p});await pending;assert.deepEqual([...stored.keys()],['/offline.html']);assert.equal(calls[0][1].credentials,'omit');
 const req=(path,method='GET',mode='navigate')=>({url:new URL(path,self.location.origin).href,method,mode});
 for(const r of [req('/config'),req('/api'),req('/auth/callback'),req('/','POST'),req('https://backend.invalid/functions/v1/report','GET','cors'),req('/report-scope.js','GET','cors')]){
  let response;handlers.fetch({request:r,respondWith:p=>response=p});assert.equal(response,undefined);
 }
 let response;handlers.fetch({request:req('/?intent=login'),respondWith:p=>response=p});assert.equal(await (await response).text(),'online dashboard');assert.equal(calls.at(-1)[1].cache,'no-store');
 online=false;handlers.fetch({request:req('/?intent=connect'),respondWith:p=>response=p});assert.equal(await (await response).text(),'public offline');assert.deepEqual([...stored.keys()],['/offline.html']);
});
test('offline shell contains no account access or fake numbers',()=>{const html=read('offline.html');assert.match(html,/Merchant data, sessions and recovery controls are not available offline/);assert.doesNotMatch(html,/<script|supabase\.co|access_token/i);});
