// Real n8n subworkflow invocation and PostgreSQL nodes against the disposable
// runner's Unix socket. HTTP RPCs are adapted to parameterized SQL solely for
// this test; the original candidate's expressions and lease guards are reused.
import assert from 'node:assert/strict';
import {readFileSync,writeFileSync,mkdirSync} from 'node:fs';
import {randomUUID} from 'node:crypto';
const [out,port]=process.argv.slice(2);
assert.ok(out&&/^\d+$/.test(port));
mkdirSync(out,{recursive:true});
const read=n=>JSON.parse(readFileSync('n8n/'+n+'.json','utf8'));
const ingest=read('HENVALT_INGEST_CANDIDATE_NO_SEND');
const recovery=read('HENVALT_RECOVERY_CANDIDATE_BILLING_STAGING_ONLY');
const credential={id:'fixture-postgres-runtime',name:'Disposable socket only'};
writeFileSync(out+'/credential.json',JSON.stringify([{...credential,type:'postgres',data:{host:'/pgsocket',port:Number(port),database:'postgres',user:'service_role',password:'fixture-only-unused',ssl:'disable',allowUnauthorizedCerts:false,sshTunnel:false,maxConnections:2}}]));
const childId='runtime-db-ingest',parentId='runtime-db-parent';
const actual=(w,name)=>{
 const node=w.nodes.find(n=>n.name===name);assert.ok(node,'missing '+name);
 const copy=structuredClone(node);assert.equal(copy.credentials,undefined);
 if(copy.type==='n8n-nodes-base.postgres')copy.credentials={postgres:credential};
 return copy;
};
const code=(name,jsCode)=>({id:randomUUID(),name,type:'n8n-nodes-base.code',typeVersion:2,position:[0,0],parameters:{mode:'runOnceForEachItem',jsCode}});
const pg=(name,query,queryReplacement)=>({id:randomUUID(),name,type:'n8n-nodes-base.postgres',typeVersion:2.7,position:[0,0],credentials:{postgres:credential},parameters:{operation:'executeQuery',query,options:{queryReplacement}}});
const fail=code('Unexpected Branch','throw Error("unexpected replay branch");');
const edges=(...names)=>Object.fromEntries(names.slice(0,-1).map((n,i)=>[n,[[names[i+1]]]]));
function write(id,nodes,links){
 const connections=Object.fromEntries(Object.entries(links).map(([n,out])=>[n,{main:out.map(group=>group.map(node=>({node,type:'main',index:0})))}]));
 const names=new Set(nodes.map(n=>n.name));
 assert.equal(names.size,nodes.length);
 for(const [name,outputs] of Object.entries(connections)){assert.ok(names.has(name));for(const g of outputs.main)for(const e of g)assert.ok(names.has(e.node));}
 for(const n of nodes)assert.ok(['n8n-nodes-base.code','n8n-nodes-base.if','n8n-nodes-base.set','n8n-nodes-base.postgres','n8n-nodes-base.executeWorkflow','n8n-nodes-base.executeWorkflowTrigger','n8n-nodes-base.manualTrigger'].includes(n.type),'unsafe runtime node '+n.type);
 writeFileSync(out+'/'+id+'.json',JSON.stringify({id,name:id,active:false,nodes,connections,settings:{executionOrder:'v1',callerPolicy:'any',availableInMCP:false,saveDataSuccessExecution:'all',saveDataErrorExecution:'all',saveManualExecutions:true}}));
}
const expr=(node)=>{
 const value=node.parameters.jsonBody;
 assert.ok(value.startsWith('={{')&&value.endsWith('}}'));
 return value.slice(3,-2).trim();
};
const canonicalBody=expr(actual(ingest,'Upsert Canonical Event'));
const markerBody=expr(actual(ingest,'Mark Webhook Processed'));
const args=s=>'={{ [JSON.stringify(('+s+'))] }}';
const canonicalSql=`WITH a AS (SELECT $1::jsonb AS p)
SELECT 200 AS "statusCode",coalesce(jsonb_agg(to_jsonb(r)),'[]'::jsonb) AS body FROM a
CROSS JOIN LATERAL henvalt.upsert_canonical_event_fenced(
 (p->>'p_job_id')::uuid,p->>'p_worker_id',(p->>'p_lease_id')::uuid,(p->>'p_tenant_id')::uuid,(p->>'p_webhook_event_id')::uuid,
 p->>'p_event_type',(p->>'p_event_class')::henvalt.event_class,p->>'p_source',p->>'p_source_event_id',
 p->>'p_customer_reference',p->>'p_email',p->>'p_anonymous_reference',p->>'p_session_reference',
 (p->>'p_occurred_at')::timestamptz,(p->>'p_value_at_risk')::numeric,(p->>'p_currency')::character(3),
 p->'p_payload',p->'p_metadata',p->>'p_idempotency_key',(p->>'p_correlation_id')::uuid) r`;
const markerSql=`WITH a AS (SELECT $1::jsonb p) SELECT 200 AS "statusCode",
 henvalt.mark_webhook_processed_fenced((p->>'p_job_id')::uuid,p->>'p_worker_id',(p->>'p_lease_id')::uuid,(p->>'p_webhook_id')::uuid) AS body FROM a`;
const childNodes=[
 actual(ingest,'Shopify Replay Entry Trigger'),
 pg('Load Shopify Replay Row','SELECT 200 AS "statusCode",to_jsonb(r) AS body FROM henvalt.load_shopify_webhook_replay_job($1::uuid,$2,$3::uuid) r','={{ [$json.job_id,$json.worker_id,$json.lease_id] }}'),
 ...['Build Shopify Replay Envelope','Replay Envelope Valid?','Replay Already Processed?','Validate & Normalize'].map(n=>actual(ingest,n)),
 pg('Resolve Shopify Tenant','SELECT 200 AS "statusCode",henvalt.resolve_shopify_tenant($1)::text AS body','={{ [$( "Validate & Normalize" ).item.json.verification.shop_domain] }}'),
 ...['Bind Tenant Context','Is Valid','Engine Config','Classify Result'].map(n=>actual(ingest,n)),
 pg('Upsert Canonical Event',canonicalSql,args(canonicalBody)),
 code('Verify Canonical Result','const r=$json.body?.[0]; if($json.statusCode!==200||!r?.event_id||r.is_duplicate!==false)throw Error("canonical persistence not confirmed"); return {json:$json};'),
 pg('Mark Webhook Processed',markerSql,args(markerBody)),actual(ingest,'Processed Marker Confirmed?'),
 code('Receipt Slice Completed','return {json:{mark_webhook_processed:true,canonical_event_id:$("Upsert Canonical Event").item.json.body[0].event_id,tenant_id:$("Validate & Normalize").item.json.replay_context.tenant_id,source_event_id:$("Validate & Normalize").item.json.ingest.source_event_id}};'),
 structuredClone(fail)
];
write(childId,childNodes,{
 ...edges('Shopify Replay Entry Trigger','Load Shopify Replay Row','Build Shopify Replay Envelope','Replay Envelope Valid?'),
 'Replay Envelope Valid?':[['Replay Already Processed?'],[fail.name]],'Replay Already Processed?':[[fail.name],['Validate & Normalize']],
 ...edges('Validate & Normalize','Resolve Shopify Tenant','Bind Tenant Context','Is Valid'),
 'Is Valid':[['Engine Config'],[fail.name]],
 ...edges('Engine Config','Classify Result','Upsert Canonical Event','Verify Canonical Result','Mark Webhook Processed','Processed Marker Confirmed?'),
 'Processed Marker Confirmed?':[['Receipt Slice Completed'],[fail.name]]
});
const call=actual(recovery,'Call HENVALT_INGEST Replay Entry');
assert.equal(call.parameters.workflowId.value,ingest.id);
call.parameters.workflowId.value=childId;
const staleCall=structuredClone(call);staleCall.name='Replay Completed Lease Again';staleCall.id=randomUUID();
const parentNodes=[
 {id:randomUUID(),name:'Manual Fixture Trigger',type:'n8n-nodes-base.manualTrigger',typeVersion:1,position:[0,0],parameters:{}},
 code('Init Worker','return {json:{worker_id:"fixture-n8n-db-worker"}};'),
 ...['Claim Shopify Replay Job','Normalize Shopify Replay Claim','Replay Job Claimed?','Replay Claim Valid?','Load Shopify Replay Job','Replay Load Valid?','Replay Already Processed?'].map(n=>actual(recovery,n)),
 call,...['Replay Ingest Processed?','Complete Shopify Replay Job','Replay Completion Accepted?'].map(n=>actual(recovery,n)),staleCall,
 code('ASSERT_'+parentId,'const r=$("Call HENVALT_INGEST Replay Entry").item.json; if(!r.mark_webhook_processed||!r.canonical_event_id||!String(r.source_event_id).startsWith("n8n-db-runtime-"))throw Error("child did not persist receipt"); return {json:{runtime_acceptance:"ASSERT_'+parentId+'",canonical_event_id:r.canonical_event_id,tenant_id:r.tenant_id}};'),
 structuredClone(fail)
];
write(parentId,parentNodes,{
 ...edges('Manual Fixture Trigger','Init Worker','Claim Shopify Replay Job','Normalize Shopify Replay Claim','Replay Job Claimed?'),
 'Replay Job Claimed?':[['Replay Claim Valid?'],[fail.name]],'Replay Claim Valid?':[['Load Shopify Replay Job'],[fail.name]],
 'Load Shopify Replay Job':[['Replay Load Valid?'],[fail.name]],'Replay Load Valid?':[['Replay Already Processed?'],[fail.name]],'Replay Already Processed?':[[fail.name],[call.name]],
 [call.name]:[['Replay Ingest Processed?'],[fail.name]],'Replay Ingest Processed?':[['Complete Shopify Replay Job'],[fail.name]],
 'Complete Shopify Replay Job':[['Replay Completion Accepted?'],[fail.name]],'Replay Completion Accepted?':[[staleCall.name],[fail.name]],
 [staleCall.name]:[[fail.name],['ASSERT_'+parentId]]
});
console.log('Built real replay claim -> actual Execute Workflow -> fenced canonical SQL -> completion, with stale lease replay denial.');
