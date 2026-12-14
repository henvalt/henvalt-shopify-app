// Executed only with an isolated local PostgreSQL cluster. Provider is a JS
// callback, never a network request. Exercises the same transaction adapter
// as the Edge Function and actual SQL guard/evaluator/envelope.
import postgres from "npm:postgres@3.4.7";
import {createPostgresLockedEgress} from "../supabase/functions/henvalt-mailersend-delivery/postgres-egress.mjs";
const port=Number(Deno.env.get("HENVALT_FIXTURE_PORT"));
if(!Number.isInteger(port)||port<1024||port>65535)throw Error("fixture port required");
const opts={host:"127.0.0.1",port,database:"postgres",username:"postgres",ssl:false,prepare:false,connect_timeout:3,max:1};
const db=postgres(opts),writer=postgres(opts);
const assert=(condition,label)=>{if(!condition)throw Error(label)};
const id=n=>"00000000-0000-4000-8000-"+String(n).padStart(12,"0");
const token="synthetic-token-1234567890";
let sends=0;
const egress=createPostgresLockedEgress(db);
async function mark(){
  // Reset only the fixture envelope between independent cases. Invoke real
  // generation fence for each attempt. Production does not reset this marker.
  await writer`UPDATE henvalt.delivery_requests SET provider_egress_started_at=NULL WHERE id=${id(83)}`;
  return await writer.begin(async tx=>{
    await tx`SELECT set_config('request.jwt.claim.role','service_role',true)`;
    const r=await tx`SELECT henvalt.mark_mailersend_provider_egress_started(${id(1)}::uuid,${id(83)}::uuid) AS marked`;
    return r[0].marked;
  });
}
const input={tenantId:id(1),deliveryRequestId:id(83),recipient:"a@example.invalid",sender:"recovery@example.invalid",fromName:"Fixture sender",replyTo:"recovery@example.invalid",subject:"Fixture recovery",html:"<p>Fixture recovery</p>",text:"Fixture recovery",retryJobId:null,retryWorkerId:null,generationNumber:1,claimedToken:token};
const rendered=await writer`SELECT henvalt.render_sender_identity_footer(${id(1)}::uuid,body) AS html,henvalt.render_email_plain_text(henvalt.render_sender_identity_footer(${id(1)}::uuid,body)) AS plain FROM henvalt.messages WHERE id=${id(82)}`;
input.html=rendered[0].html;input.text=rendered[0].plain;
const send=async (secret,signal)=>{assert(secret===token&&!!signal,"guard must supply current token and deadline");sends++;return {status:202}};
const cases=[
 ["connection revocation",sql=>sql`UPDATE henvalt.shopify_connections SET active=false WHERE id=${id(11)}`,sql=>sql`UPDATE henvalt.shopify_connections SET active=true WHERE id=${id(11)}`],
 ["consent revocation",sql=>sql`UPDATE henvalt.customers SET email_consent=false WHERE id=${id(21)}`,sql=>sql`UPDATE henvalt.customers SET email_consent=true WHERE id=${id(21)}`],
 ["merchant emergency stop",sql=>sql`UPDATE henvalt.tenants SET settings=jsonb_set(settings,'{henvalt_app,recoveryEnabled}','false') WHERE id=${id(1)}`,sql=>sql`UPDATE henvalt.tenants SET settings=jsonb_set(settings,'{henvalt_app,recoveryEnabled}','true') WHERE id=${id(1)}`],
 ["global emergency stop",sql=>sql`UPDATE henvalt.provider_send_control SET provider_sending_enabled=false`,sql=>sql`UPDATE henvalt.provider_send_control SET provider_sending_enabled=true`],
 ["new suppression insertion",sql=>sql`INSERT INTO henvalt.email_suppressions(tenant_id,customer_id,email_normalized,active) VALUES(${id(1)},${id(21)},'a@example.invalid',true)`,sql=>sql`DELETE FROM henvalt.email_suppressions WHERE tenant_id=${id(1)}`],
 ["provider credential rotation",sql=>sql`UPDATE vault.secrets SET secret='rotated-synthetic-token-1234567890' WHERE id=${id(84)}`,sql=>sql`UPDATE vault.secrets SET secret=${token} WHERE id=${id(84)}`],
 ["sender identity change",sql=>sql`UPDATE henvalt.sending_identities SET sender_reference='new@example.invalid' WHERE id=${id(86)}`,sql=>sql`UPDATE henvalt.sending_identities SET sender_reference='recovery@example.invalid' WHERE id=${id(86)}`],
 ["subscription cancellation",sql=>sql`UPDATE henvalt.billing_accounts SET status='CANCELLED' WHERE tenant_id=${id(1)}`,sql=>sql`UPDATE henvalt.billing_accounts SET status='ACTIVE' WHERE tenant_id=${id(1)}`],
];
try {
  assert(await mark(),"fence should mark");
  const diagnostic=await writer`SELECT henvalt.evaluate_eligibility(${id(51)}::uuid)::text AS eligibility, henvalt.provider_sending_is_enabled() AS enabled,henvalt.assert_mailersend_delivery_envelope(${id(1)}::uuid,${id(83)}::uuid,${input.recipient},${input.sender},${input.fromName},${input.replyTo},${input.subject},${input.html},${input.text}) AS envelope,
  (SELECT count(*)::int FROM henvalt.shopify_connections WHERE tenant_id=${id(1)} AND active) AS active_connections,
  (SELECT status FROM henvalt.delivery_requests WHERE id=${id(83)}) AS request_status,
  (SELECT count(*)::int FROM henvalt.email_usage_reservations WHERE tenant_id=${id(1)} AND status='RESERVED') AS reserved,
  (SELECT count(*)::int FROM vault.secrets WHERE id=${id(84)}) AS synthetic_secret_present`;
  console.log("Fixture authorization preconditions",JSON.stringify(diagnostic[0]));
  const started=performance.now();
  const valid=await egress(input,send);
  console.log("Uncontended transaction ms",Math.round(performance.now()-started));
  assert(valid?.status===202,"valid locked egress denied");
  assert(sends===1,"valid delivery count");
  for(const [label,change,reset] of cases){
    // Hold the real SQL authorization transaction through a mocked dispatch.
    assert(await mark(),"fixture fence");
    const before=sends;
    const started=performance.now();let contentionMs=0;
    const result=await egress(input,async(secret,signal)=>{
      // A competing writer must not be able to commit while provider IO is
      // inside the authorization transaction. Use short lock timeout, not sleep.
      let blocked=false;const contentionStart=performance.now();
      try{
        await writer.begin(async tx=>{
          await tx`SET LOCAL lock_timeout='120ms'`;
          await change(tx);
        });
      }catch(e){blocked=e.code==="55P03";}
      contentionMs=performance.now()-contentionStart;
      assert(blocked,label+" was not blocked by the guard transaction");
      return await send(secret,signal);
    });
    assert(result?.status===202&&sends===before+1,label+" guarded provider stub failed");
    // Once the guarded dispatch has completed, the revocation can commit.
    // Simulate an already-marked pending request: fresh authorization must deny.
    await change(writer);
    const count=sends;
    const denied=await egress(input,send);
    assert(denied===null&&sends===count,label+" denial reached provider");
    await reset(writer);
    console.log("PASS",label,"serialized with dispatch; committed revocation produced zero provider requests",JSON.stringify({contentionMs:Math.round(contentionMs),guardedAndDenialTotalMs:Math.round(performance.now()-started)}));
  }
  assert(await mark(),"fixture fence");
  const previous=sends;
  let ambiguous=false;
  try {await egress(input,async()=>{sends++;throw Error("mock provider accepted but response lost");});}
  catch{ambiguous=true;}
  assert(ambiguous&&sends===previous+1,"ambiguous response was not surfaced");
  let replayRejected=false;
  try{
    await writer.begin(async tx=>{
      await tx`SELECT set_config('request.jwt.claim.role','service_role',true)`;
      await tx`SELECT henvalt.mark_mailersend_provider_egress_started(${id(1)}::uuid,${id(83)}::uuid)`;
    });
  }catch{replayRejected=true;}
  assert(replayRejected,"durable marker lost after ambiguous response");
  assert(sends===previous+1,"duplicate provider send");
  const grants=await writer`SELECT has_function_privilege('service_role','henvalt.authorize_mailersend_locked_egress(uuid,uuid,text,text,text,text,text,text,text,uuid,text,integer)','EXECUTE') AS exposed`;
  assert(grants[0].exposed===false,"locked guard exposed to service-role REST");
  console.log("PASS ambiguous provider response retains one-way marker; duplicate fence denied; locked guard grants private");
}finally{await db.end({timeout:1});await writer.end({timeout:1});}
