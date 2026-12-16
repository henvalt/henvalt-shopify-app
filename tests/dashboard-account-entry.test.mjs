import test from 'node:test';
import assert from 'node:assert/strict';
import {readFileSync} from 'node:fs';
const html=readFileSync(new URL('../dashboard/index.html',import.meta.url),'utf8');
const source=html.slice(html.indexOf('function trustedShopifyAuthorization('),html.indexOf('$("shopifyconnectform").onsubmit='));
const validate=new Function('URL',source+'\nreturn trustedShopifyAuthorization;')(URL);
const auth='https://fixture.supabase.co/functions/v1/henvalt-shopify-oauth/auth';
const shop='example-shop.myshopify.com';
const valid=new URL('https://'+shop+'/admin/oauth/authorize');
valid.searchParams.set('client_id','fixture-client');valid.searchParams.set('scope','read_orders');valid.searchParams.set('redirect_uri',auth.replace(/auth$/,'callback'));valid.searchParams.set('state','a'.repeat(64));
test('Shopify authorization redirect is bound to exact store and OAuth callback',()=>{
 assert.equal(validate(valid.href,shop,auth),valid.href);
 for(const change of [
 u=>{u.protocol='http:'},u=>{u.hostname='other-shop.myshopify.com'},u=>{u.hostname='example-shop.myshopify.com.attacker.invalid'},
 u=>{u.username='merchant'},u=>{u.port='8443'},u=>{u.pathname='/admin'},u=>{u.hash='token'},
 u=>{u.searchParams.set('redirect_uri','https://attacker.invalid/callback')},
 u=>{u.searchParams.set('state','short')},u=>{u.searchParams.append('state','b'.repeat(64))},u=>{u.searchParams.delete('client_id')}
 ]){const u=new URL(valid.href);change(u);assert.equal(validate(u.href,shop,auth),null,u.href);}
 assert.equal(validate(valid.href,shop,'https://fixture.supabase.co/wrong-path'),null);
});
test('existing account form and sign-out are outside delivery provider form',()=>{
 const account=html.slice(html.indexOf('id="page-account"'),html.indexOf('id="page-delivery"'));
 for(const id of ['ownerlogin','ownerloginbtn','ownersignupbtn','ownerlogout','accountstatus'])assert.ok(account.includes('id="'+id+'"'),id);
 assert.ok(!html.slice(html.indexOf('id="mailerform"'),html.indexOf('</form>',html.indexOf('id="mailerform"'))).includes('ownerlogout'));
 assert.match(html,/window\.location\.assign\(authorization\)/);assert.doesNotMatch(html,/window\.location\.assign\(result\.authorize_url\)/);
});

test('sign-in handles empty credentials and network/auth failures without leaving the button stuck',()=>{\n const handler=html.slice(html.indexOf('$("ownerloginbtn").onclick='),html.indexOf('$("ownerlogout").onclick='));\n assert.match(handler,/if\(!email\|\|!password\)/);\n assert.match(handler,/try\{/);assert.match(handler,/catch\{/);assert.match(handler,/finally\{/);\n assert.match(handler,/button.disabled=true/);assert.match(handler,/button.disabled=false/);\n assert.match(handler,/sb.auth.signInWithPassword\(\{email,password\}\)/);\n});\n