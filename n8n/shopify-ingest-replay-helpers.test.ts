import { assertEquals, assertThrows } from "https://deno.land/std@0.224.0/assert/mod.ts";
import { buildShopifyReplayEnvelope } from "./shopify-ingest-replay-envelope-candidate.mjs";
import { classifyShopifyIngressAck } from "./shopify-ingest-ack-classifier-candidate.mjs";
const job="11111111-1111-4111-8111-111111111111", webhook="22222222-2222-4222-8222-222222222222", tenant="33333333-3333-4333-8333-333333333333", lease="44444444-4444-4444-8444-444444444444";
const claim={id:job,locked_by:"worker-1",lease_id:lease,lease_expires_at:"2030-01-01T00:00:00.000Z"};
const loaded={job_id:job,webhook_id:webhook,tenant_id:tenant,source_event_id:"delivery-123",topic:"checkouts/update",payload:{id:123},metadata:{ingress_hmac_verified:true,shop_domain:"demo.myshopify.com",shopify_webhook_id:"delivery-123"},processing_status:"PROCESSING",webhook_processed:false,lease_expires_at:"2030-01-01T00:00:00.000Z"};
Deno.test("trusted envelope preserves delivery ID and lease tuple",()=>{const x=buildShopifyReplayEnvelope(claim,loaded,Date.parse("2029-01-01"));assertEquals(x.body.event_id,"delivery-123");assertEquals(x.headers["x-shopify-webhook-id"],"delivery-123");assertEquals(x.replay_context.tenant_id,tenant);assertEquals(x.replay_context.lease_id,lease);assertEquals("tenant_id" in x.body,false);});
Deno.test("rejects claim mismatch, absent HMAC attestation, expired lease and processed webhook",()=>{assertThrows(()=>buildShopifyReplayEnvelope({...claim,id:tenant},loaded,0),TypeError);assertThrows(()=>buildShopifyReplayEnvelope(claim,{...loaded,metadata:{...loaded.metadata,ingress_hmac_verified:false}},0),TypeError);assertThrows(()=>buildShopifyReplayEnvelope(claim,loaded,Date.parse("2031-01-01")),TypeError);assertThrows(()=>buildShopifyReplayEnvelope(claim,{...loaded,webhook_processed:true},0),TypeError);});
Deno.test("accepts only identified active durable replay jobs",()=>{assertEquals(classifyShopifyIngressAck({http_status:200,result_status:"accepted",webhook_id:webhook,replay_job_id:job,replay_job_status:"QUEUED"}).http_status,200);assertEquals(classifyShopifyIngressAck({http_status:200,result_status:"accepted",webhook_id:webhook,replay_job_status:"QUEUED"}).http_status,503);assertEquals(classifyShopifyIngressAck({http_status:200,result_status:"accepted",webhook_id:webhook,replay_job_id:job,replay_job_status:"DEAD"}).http_status,503);});
Deno.test("duplicate succeeds only when webhook is processed",()=>{assertEquals(classifyShopifyIngressAck({http_status:200,result_status:"duplicate",processing_status:"PROCESSED"}).http_status,200);assertEquals(classifyShopifyIngressAck({http_status:200,result_status:"duplicate",processing_status:"FAILED"}).http_status,503);});
Deno.test("unknown/conflict/missing acknowledgements fail closed; explicit errors map correctly",()=>{assertEquals(classifyShopifyIngressAck({http_status:409,result_status:"conflict"}).http_status,503);assertEquals(classifyShopifyIngressAck(null).http_status,503);assertEquals(classifyShopifyIngressAck({http_status:401,result_status:"invalid_hmac"}).http_status,401);assertEquals(classifyShopifyIngressAck({http_status:404,result_status:"unknown_tenant"}).http_status,404);assertEquals(classifyShopifyIngressAck({http_status:422,result_status:"malformed_event"}).http_status,422);});

Deno.test("rejects stale lease tuple, altered delivery identity, invalid shop and invalid replay state",()=>{
  assertThrows(()=>buildShopifyReplayEnvelope({...claim,lease_id:"not-a-lease"},loaded,0),TypeError);
  assertThrows(()=>buildShopifyReplayEnvelope(claim,{...loaded,lease_expires_at:"2030-01-02T00:00:00.000Z"},0),TypeError);
  assertThrows(()=>buildShopifyReplayEnvelope(claim,{...loaded,metadata:{...loaded.metadata,shopify_webhook_id:"other-delivery"}},0),TypeError);
  assertThrows(()=>buildShopifyReplayEnvelope(claim,{...loaded,metadata:{...loaded.metadata,shop_domain:"not-a-shop.example"}},0),TypeError);
  assertThrows(()=>buildShopifyReplayEnvelope(claim,{...loaded,processing_status:"QUEUED"},0),TypeError);
});
Deno.test("matches the deployed edge-verified RPC acknowledgement row contract",()=>{
  const accepted={http_status:200,result_status:"accepted",webhook_id:webhook,replay_job_id:job,replay_job_status:"QUEUED",processing_status:"PROCESSING",correlation_id:tenant};
  assertEquals(classifyShopifyIngressAck(accepted).acknowledged,true);
  assertEquals(classifyShopifyIngressAck({...accepted,result_status:"replay_accepted",replay_job_status:"RETRY_WAIT"}).http_status,200);
  assertEquals(classifyShopifyIngressAck({...accepted,result_status:"duplicate",replay_job_id:null,replay_job_status:null,processing_status:"PROCESSED"}).outcome,"duplicate_processed");
  assertEquals(classifyShopifyIngressAck({...accepted,result_status:"duplicate",processing_status:"FAILED"}).http_status,503);
});
