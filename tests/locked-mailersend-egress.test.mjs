import test from "node:test";
import assert from "node:assert/strict";
import {createLockedEgress,directDatabaseUrl} from "../supabase/functions/henvalt-mailersend-delivery/locked-egress.mjs";
const token="synthetic-mailersend-token-123456";
test("direct connection validator rejects pooled, cross-project, URL options and missing credentials",()=>{
  const url="https://fixture.supabase.co";
  const correct="postgresql://worker:fixture@db.fixture.supabase.co:5432/postgres";
  assert.equal(directDatabaseUrl(correct,url),correct);
  for(const wrong of [
    "postgresql://worker:fixture@pooler.supabase.com:6543/postgres",
    "postgresql://worker:fixture@db.other.supabase.co:5432/postgres",
    "postgresql://worker:fixture@db.fixture.supabase.co:6543/postgres",
    correct+"?sslmode=disable",
    "postgresql://worker@db.fixture.supabase.co/postgres"
  ]) assert.equal(directDatabaseUrl(wrong,url),null);
});
test("no stale delayed authorization or token substitution permits egress", async()=>{
  let time=0, sends=0;
  const locked=createLockedEgress({clock:()=>time,transaction:async work=>work(async()=>{time=2600;return token;})});
  assert.equal(await locked({claimedToken:token},async()=>{sends++;}),null);
  assert.equal(sends,0);
  const changed=createLockedEgress({transaction:async work=>work(async()=>token+"-rotated")});
  assert.equal(await changed({claimedToken:token},async()=>{sends++;}),null);
  assert.equal(sends,0);
});
test("an ambiguous provider result cannot cause an automatic second dispatch",async()=>{
  let sends=0,inside=false;
  const locked=createLockedEgress({transaction:async work=>{inside=true;try{return await work(async()=>token);}finally{inside=false;}}});
  await assert.rejects(locked({claimedToken:token},async()=>{assert.equal(inside,true);sends++;throw Error("response lost");}));
  assert.equal(sends,1);assert.equal(inside,false);
});
