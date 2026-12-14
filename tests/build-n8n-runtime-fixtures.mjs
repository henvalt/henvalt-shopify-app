// Execute unmodified candidate Code/IF nodes in n8n itself. The only
// substitutions are explicit fixture boundaries for external calls and entry
// triggers. Never run the complete candidate against a live environment.
import assert from 'node:assert/strict';
import {readFileSync,writeFileSync,mkdirSync} from 'node:fs';
import {randomUUID} from 'node:crypto';
const out=process.argv[2];
if(!out) throw Error('Provide disposable fixture output directory');
mkdirSync(out,{recursive:true});
const candidates=['HENVALT_INGEST_CANDIDATE_NO_SEND','HENVALT_RECOVERY_CANDIDATE_BILLING_STAGING_ONLY','HENVALT_DELIVERY_CANDIDATE_NO_SEND'].map(n=>JSON.parse(readFileSync('n8n/'+n+'.json','utf8')));
const [ingest,recovery,delivery]=candidates;
for(const w of candidates){
 assert.equal(w.active,false);assert.ok(w.nodes.every(n=>!n.credentials));
 writeFileSync(out+'/'+w.id+'.json',JSON.stringify(w));
}
const uid=n=>'00000000-0000-4000-8000-'+String(n).padStart(12,'0');
const claim={job_id:uid(1),worker_id:'fixture-worker',lease_id:uid(2)};
const row={job_id:claim.job_id,webhook_id:uid(3),tenant_id:uid(4),source_event_id:'signed-receipt',topic:'checkouts/update',correlation_id:uid(5),lease_expires_at:'2099-01-01T00:00:00Z',processing_status:'PROCESSING',payload:{id:'checkout-1',event_id:'wrong-event',idempotency_key:'wrong-key',customer:{id:'customer-1'}},metadata:{ingress_hmac_verified:true,shop_domain:'fixture.myshopify.com',shopify_webhook_id:'signed-receipt',shopify_connection_id:uid(6)}};
const ids=[];
const actual=(w,name)=>{
 const n=w.nodes.find(n=>n.name===name);
 assert.ok(n,'candidate node missing: '+name);
 assert.ok(['n8n-nodes-base.code','n8n-nodes-base.if','n8n-nodes-base.set'].includes(n.type),'runtime fixture attempted nonlocal node: '+name);
 assert.equal(n.credentials,undefined);
 return structuredClone(n);
};
const fixture=(name,value)=>({id:randomUUID(),name,type:'n8n-nodes-base.code',typeVersion:2,position:[0,0],parameters:{mode:'runOnceForEachItem',jsCode:'return {json:'+JSON.stringify(value)+'};'}});
const check=(name,source)=>({id:randomUUID(),name,type:'n8n-nodes-base.code',typeVersion:2,position:[0,0],parameters:{mode:'runOnceForEachItem',jsCode:source+'\nreturn {json:{runtime_acceptance:"'+name+'"}};'}});
const start={id:randomUUID(),name:'Manual Fixture Trigger',type:'n8n-nodes-base.manualTrigger',typeVersion:1,position:[0,0],parameters:{}};
const edge=name=>({node:name,type:'main',index:0});
function build(id,nodes,links){
 const workflow={id,name:'HENVALT isolated runtime '+id,active:false,nodes:[structuredClone(start),...nodes],connections:{},settings:{executionOrder:'v1',availableInMCP:false,saveDataSuccessExecution:'none',saveDataErrorExecution:'none',saveManualExecutions:false}};
 for(const [from,outputs] of Object.entries(links))workflow.connections[from]={main:outputs.map(group=>group.map(edge))};
 const names=new Set(workflow.nodes.map(n=>n.name));
 for(const [from,outputs] of Object.entries(workflow.connections)){assert.ok(names.has(from));for(const g of outputs.main)for(const e of g)assert.ok(names.has(e.node));}
 assert.ok(workflow.nodes.every(n=>['n8n-nodes-base.manualTrigger','n8n-nodes-base.code','n8n-nodes-base.if','n8n-nodes-base.set'].includes(n.type)));
 writeFileSync(out+'/'+id+'.json',JSON.stringify(workflow));ids.push(id);
}
const chain=(...names)=>Object.fromEntries(names.slice(0,-1).map((n,i)=>[n,[[names[i+1]]]]));
for(const [id,body,valid] of [['runtime-ingest-valid',row,true],['runtime-ingest-no-connection',{...row,metadata:{...row.metadata,shopify_connection_id:null}},false],['runtime-ingest-expired',{...row,lease_expires_at:'2000-01-01T00:00:00Z'},false]]){
 const end='ASSERT_'+id;
 const nodes=[fixture('Shopify Replay Entry Trigger',claim),fixture('Load Shopify Replay Row',{statusCode:200,body}),actual(ingest,'Build Shopify Replay Envelope'),actual(ingest,'Replay Envelope Valid?'),actual(ingest,'Replay Already Processed?'),actual(ingest,'Validate & Normalize')];
 const fail=check('UNEXPECTED_'+id,'throw Error("unexpected replay branch");');
 const assertion=check(end,valid?
 'if ($json.__valid !== true || $json.ingest.source_event_id !== "signed-receipt" || $json.ingest.idempotency_key !== "shopify:fixture.myshopify.com:signed-receipt" || $json.replay_context.shopify_connection_id !== "'+uid(6)+'") throw Error("signed receipt identity lost in actual engine");':
 'if ($json.__replay_invalid !== true || !String($json.__replay_reason).includes("'+(id.endsWith('expired')?'LEASE_EXPIRED':'CONNECTION_ID_INVALID')+'")) throw Error("replay accepted");');
 build(id,[...nodes,fail,assertion],{...chain(start.name,'Shopify Replay Entry Trigger','Load Shopify Replay Row','Build Shopify Replay Envelope','Replay Envelope Valid?'),
 'Replay Envelope Valid?':[[valid?'Replay Already Processed?':fail.name],[valid?fail.name:end]],
 'Replay Already Processed?':[[fail.name],['Validate & Normalize']],
 'Validate & Normalize':[[valid?end:fail.name]]});
}
const request={tenant_id:uid(4),delivery_request_id:uid(7),recovery_id:uid(8),opportunity_id:uid(9),intervention_id:uid(10),to:'synthetic@example.invalid',subject:'fixture',idempotency_key:'fixture-delivery',correlation_id:uid(5),channel:'EMAIL',text_body:'fixture only'};
for(const [id,authorized,expected] of [['runtime-delivery-denied',false,'CONSENT_REVOKED'],['runtime-delivery-blocked',true,'NO_SEND_CANDIDATE']]){
 const end='ASSERT_'+id;
 const nodes=[fixture('Fixture Request',request),actual(delivery,'Validate & Normalize'),actual(delivery,'Precheck Valid?'),fixture('Authorize & Context',{statusCode:200,body:{can_send:authorized,reason:'CONSENT_REVOKED',delivery_request_id:uid(7),provider:'mailersend'}}),actual(delivery,'Cleared to Send?'),fixture('Build Reply-To Address',{}),actual(delivery,'No-Send Provider Stub'),actual(delivery,'Classify Result'),actual(delivery,'Should Record Provider Result?'),actual(delivery,'Build Delivery Response')];
 const fail=check('UNEXPECTED_'+id,'throw Error("provider result must not be persisted");');
 const assertion=check(end,'const c=$("Classify Result").item.json; if(c.should_record_result !== false || c.state !== "REJECTED" || c.failure_category !== "'+expected+'" || $json.body.status !== "not_sent" || $json.body.provider_message_id !== null) throw Error("no-send classification failed"); if ($("No-Send Provider Stub").isExecuted !== '+authorized+') throw Error("incorrect provider-stub branch");');
 const links={...chain(start.name,'Fixture Request','Validate & Normalize','Precheck Valid?'),
 'Precheck Valid?':[['Authorize & Context'],[fail.name]],'Authorize & Context':[['Cleared to Send?']],
 'Cleared to Send?':[['Build Reply-To Address'],['Classify Result']],
 ...chain('Build Reply-To Address','No-Send Provider Stub','Classify Result','Should Record Provider Result?'),
 'Should Record Provider Result?':[[fail.name],['Build Delivery Response']], 'Build Delivery Response':[[end]]};
 build(id,[...nodes,fail,assertion],links);
}
for(const [id,worker,valid] of [['runtime-recovery-valid',claim.worker_id,true],['runtime-recovery-stale','another-worker',false]]){
 const end='ASSERT_'+id;const failure=check('UNEXPECTED_'+id,'throw Error("wrong claim branch");');
 const result=check(end,valid?'if ($json.guard_valid !== true || $json.job_id !== "'+claim.job_id+'" || $json.lease_id !== "'+claim.lease_id+'") throw Error("claim tuple lost");':'if ($json.guard_valid !== false || !String($json.guard_reason).includes("WORKER_MISMATCH")) throw Error("stale claim accepted");');
 build(id,[fixture('Init Worker',{worker_id:worker}),fixture('Claim Shopify Replay Job',{id:claim.job_id,job_type:'process_shopify_webhook',locked_by:claim.worker_id,lease_id:claim.lease_id,lease_expires_at:row.lease_expires_at,payload:{webhook_id:row.webhook_id}}),actual(recovery,'Normalize Shopify Replay Claim'),actual(recovery,'Replay Job Claimed?'),actual(recovery,'Replay Claim Valid?'),result,failure],
 {...chain(start.name,'Init Worker','Claim Shopify Replay Job','Normalize Shopify Replay Claim','Replay Job Claimed?'),'Replay Job Claimed?':[['Replay Claim Valid?'],[failure.name]],'Replay Claim Valid?':[[valid?end:failure.name],[valid?failure.name:end]]});
}
writeFileSync(out+'/runtime-ids.txt',ids.join('\n')+'\n');
console.log('Prepared '+ids.length+' offline execution scenarios from exact generated candidate nodes.');
