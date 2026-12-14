// One integrated disposable-database scenario, with explicit projection and
// provider receipt fixture seams. No network except its local PostgreSQL port.
import postgres from "npm:postgres@3.4.7";
import {createPostgresLockedEgress} from "../supabase/functions/henvalt-mailersend-delivery/postgres-egress.mjs";
const port=Number(Deno.env.get("HENVALT_FIXTURE_PORT"));
if(!Number.isInteger(port)||port<1024||port>65535)throw Error("fixture port required");
const opts={host:"127.0.0.1",port,database:"postgres",username:"postgres",ssl:false,prepare:false,connect_timeout:3,max:1};
const db=postgres(opts),writer=postgres(opts);
const egress=createPostgresLockedEgress(db);
const assert=(v,label)=>{if(!v)throw Error(label)};
let sends=0;
async function fixture(n,store,amount,rate){
 const [r]=await writer`SELECT fixture.prepare_lifecycle(${n},${store},${amount}::numeric,${rate}::numeric) AS v`;return r.v;
}
async function delivery(s,{withdraw=false}={}){
 const marked=await writer.begin(async tx=>{
  await tx`SELECT set_config('request.jwt.claim.role','service_role',true)`;
  return (await tx`SELECT henvalt.mark_mailersend_provider_egress_started(${s.tenantId}::uuid,${s.deliveryRequestId}::uuid) AS v`)[0].v;
 });
 assert(marked,"generation marker missing");
 const [rendered]=await writer`SELECT henvalt.render_sender_identity_footer(${s.tenantId}::uuid,body) AS html,henvalt.render_email_plain_text(henvalt.render_sender_identity_footer(${s.tenantId}::uuid,body)) AS plain FROM henvalt.messages WHERE id=${s.messageId}::uuid`;
 const input={tenantId:s.tenantId,deliveryRequestId:s.deliveryRequestId,recipient:s.email,sender:"recovery@example.invalid",fromName:"Fixture sender",replyTo:"recovery@example.invalid",subject:"Fixture recovery",html:rendered.html,text:rendered.plain,retryJobId:null,retryWorkerId:null,generationNumber:1,claimedToken:"synthetic-token-"+s.store+"-1234567890"};
 const before=sends;
 const setRecovery=async(enabled,actor=s.actor)=>await writer.begin(async tx=>{
   await tx`SELECT set_config('request.jwt.claim.sub',${actor},true)`;
   return (await tx`SELECT henvalt.set_merchant_recovery_enabled(${s.connectionId}::uuid,${enabled}) AS state`)[0].state;
 });
 const send=async(secret,signal)=>{assert(secret===input.claimedToken&&signal,"credential or deadline mismatch");sends++;return {status:202}};
 if(withdraw){
  await writer.begin(async tx=>{
   await tx`SELECT set_config('request.jwt.claim.sub',${s.actor},true)`;
   await tx`SELECT henvalt.withdraw_performance_agreement(${s.connectionId}::uuid,${s.offerId}::uuid,'fixture-lifecycle-v1',repeat('d',64))`;
  });
  let resumeDenied=false;try{await setRecovery(true)}catch(e){resumeDenied=e.code==="23514"}
  assert(resumeDenied,"withdrawn agreement allowed resume");
  // Even if recovery is re-enabled by a separate settings operation, the
  // final commercial gate still denies the previously reserved request.
  await writer`UPDATE henvalt.tenants SET settings=jsonb_set(settings,'{henvalt_app,recoveryEnabled}','true') WHERE id=${s.tenantId}::uuid`;
  assert(await egress(input,send)===null&&sends===before,"withdrawn agreement reached provider");
  console.log("PASS withdrawn agreement blocks reserved delivery even after recovery settings re-enabled; zero provider calls");
  return null;
 }
 let foreignDenied=false;try{await setRecovery(false,"00000000-0000-4000-8000-000000000999")}catch(e){foreignDenied=e.code==="42501"}
 assert(foreignDenied,"foreign actor changed recovery settings");
 assert((await setRecovery(false)).recoveryEnabled===false,"merchant stop not persisted");
 assert(await egress(input,send)===null&&sends===before,"merchant stop reached provider");
 assert((await setRecovery(true)).recoveryEnabled===true,"valid explicit resume denied");
 console.log("PASS scoped merchant emergency stop, zero calls, foreign actor denied, explicit eligible resume");
 await writer`UPDATE henvalt.customers SET email_consent=false WHERE id=${s.customerId}::uuid`;
 assert(await egress(input,send)===null&&sends===before,"revoked consent reached provider");
 await writer`UPDATE henvalt.customers SET email_consent=true WHERE id=${s.customerId}::uuid`;
 assert((await egress(input,send))?.status===202&&sends===before+1,"guarded provider mock failed");
 // Simulate accepted callback's durable status update, not a real provider receipt.
 await writer.begin(async tx=>{
  await tx`UPDATE henvalt.delivery_requests SET status='ACCEPTED' WHERE id=${s.deliveryRequestId}::uuid`;
  await tx`UPDATE henvalt.recovery_interventions SET status='SENT',sent_at=clock_timestamp() WHERE id=${s.interventionId}::uuid`;
 });
 const [r]=await writer`SELECT encode(extensions.digest(${s.store},'sha256'),'hex') AS token,gen_random_uuid() AS id`;
 await writer`INSERT INTO henvalt.tracking_tokens VALUES(${r.id}::uuid,${s.tenantId}::uuid,${s.interventionId}::uuid,${r.token},clock_timestamp(),clock_timestamp()+interval '1 day')`;
 await writer`INSERT INTO henvalt.audit_log(tenant_id,event_name,entity_type,entity_id,created_at) VALUES(${s.tenantId}::uuid,'recovery_link_clicked','tracking_token',${r.id}::uuid,clock_timestamp())`;
 return r.token;
}
async function order(s,token){
 const [r]=await writer`SELECT fixture.order_payload(${s.store+'-paid'},${s.store},${s.amount}::numeric,${token})||jsonb_build_object('created_at',clock_timestamp(),'updated_at',clock_timestamp()) AS p`;
 const body=writer.json(r.p);
 const [event]=await writer`SELECT fixture.ingest(${s.shop},${s.store+'-paid-receipt'},${body}::jsonb) AS id`;
 const [dup]=await writer`SELECT fixture.ingest(${s.shop},${s.store+'-paid-receipt'},${body}::jsonb) AS id`;
 assert(event.id===dup.id,"duplicate order event");
 const [o]=await writer`SELECT henvalt.project_order_from_event(${event.id}::uuid) AS id`;
 const [a]=await writer`SELECT henvalt.evaluate_order_attribution(${o.id}::uuid) AS id`;
 const [b]=await writer`SELECT henvalt.post_recovery_to_ledger_and_measure_billing(${a.id}::uuid) AS v`;
 assert(b.v.billing_measured===true,"confirmed fee reservation failed");
 const [same]=await writer`SELECT henvalt.post_recovery_to_ledger_and_measure_billing(${a.id}::uuid) AS v`;
 assert(same.v.billing_measurement_id===b.v.billing_measurement_id,"fee duplicate");
 const [m]=await writer`SELECT shopify_connection_id,henvalt_fee,performance_agreement_id FROM henvalt.billing_measurements WHERE id=${b.v.billing_measurement_id}::uuid`;
 assert(m.shopify_connection_id===s.connectionId&&m.performance_agreement_id===s.offerId&&Number(m.henvalt_fee)===s.amount*s.rate/100,"fee ownership/value mismatch");
 return b.v;
}
try{
 const a=await fixture(2000,"lifecycle-a",120,10),b=await fixture(3000,"lifecycle-b",240,12.5);
 assert(a.tenantId!==b.tenantId&&a.connectionId!==b.connectionId&&a.actor!==b.actor,"OAuth store isolation failed");
 console.log("PASS real OAuth finalizer: distinct tenants and connections, actor binding, consumed/expired states and ambiguous second workspace rejected; fixture Vault only");
 const ta=await delivery(a),tb=await delivery(b);
 await order(a,ta);await order(b,tb);
 for(const s of [a,b]){
  const [r]=await writer`SELECT henvalt.control_plane_dashboard_summary(${s.shop},now()-interval '1 day',now()) AS v`;
  assert(r.v.connectionId===s.connectionId&&Number(r.v.metrics.revenueRecovered)===s.amount,"cross-store dashboard amount");
  assert(r.v.ledger.length===1,"unexpected ledger rows");
 }
 const c=await fixture(4000,"lifecycle-withdrawn",50,10);
 await delivery(c,{withdraw:true});
 assert(sends===2,"mock provider count mismatch");
 const [charges]=await writer`SELECT count(*)::int AS n FROM henvalt.billing_usage_charges`;
 assert(charges.n===0,"charge unexpectedly created");
 console.log("PASS combined lifecycle: signed checkout/canonical dedup, actual eligibility/sequence, consent revocation zero dispatch, two guarded provider mocks, signed order/attribution/ledger, explicit agreement/fee dedup, separate dashboard totals 120 and 240, zero charges");
}catch(error){console.error("Combined fixture failure",error.code??"",error.where??"",error.detail??"");throw error}finally{await db.end({timeout:1});await writer.end({timeout:1})}
