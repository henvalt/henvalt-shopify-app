import {readFileSync} from 'node:fs';
import assert from 'node:assert/strict';
const id=process.argv[2],text=readFileSync(0,'utf8');
let data;
// CLI may print startup/runner information before and after the JSON.
const lines=text.split('\n');
for(let i=0;i<lines.length;i++){
 if(lines[i].trim()!=='{')continue;
 for(let j=lines.length-1;j>i;j--){
  if(lines[j].trim()!=='}')continue;
  try{const candidate=JSON.parse(lines.slice(i,j+1).join('\n'));if(candidate.data?.resultData){data=candidate;break;}}catch{}
 }
 if(data)break;
}
assert.ok(data,'missing n8n execution result');
assert.equal(data.data.resultData.error,undefined,'workflow execution error');
const end='ASSERT_'+id;
assert.equal(data.data.resultData.lastNodeExecuted,end,'incorrect terminal node');
const executions=data.data.resultData.runData[end];
assert.ok(executions?.length===1,'assertion did not execute exactly once');
assert.equal(executions[0].data.main[0][0].json.runtime_acceptance,end,'terminal assertion output mismatch');
