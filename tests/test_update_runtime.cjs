const test=require('node:test');
const assert=require('node:assert/strict');
const fs=require('node:fs'),os=require('node:os'),path=require('node:path');
const {EventEmitter}=require('node:events');
const {spawn}=require('node:child_process');
const {once}=require('node:events');
const {createHash}=require('node:crypto');
const {UpdateRuntime,macActivity}=require('../gmssh_windows_bridge/update-runtime.cjs');
test('Mac observations count committing transfers, pending dialogs, backups, pairing, configuration and workers without inventing remote idle',()=>{
 const input={workspace:{live:new Map([[1,{channel:'terminal'}]])},nativeFiles:{activeCount:()=>1,queries:new Set([1]),dialogBusy:true},fileActivity:new Map([[1,2]]),backups:new Map([[1,{writing:true}]]),pairing:{busy:true},aiAccess:{busy:true,pending:new Map([[1,1]]),children:new Map([[1,new Set([1,2])]])},windows:new Set(),ready:true};
 const s=macActivity(input);
 assert.equal(s.transfer.active,5);assert.equal(s.terminal.active,1);assert.equal(s.backup.active,1);assert.equal(s.pairing.active,1);assert.equal(s.configuration.active,2);assert.equal(s['ai-setup'].active,2);
 for(const k of ['vendor-sessions','ai-command','ai-desktop','permissions','experiment'])assert.equal(s[k].known,false);
 input.nativeFiles.readyError=Error('journal invalid');assert.equal(macActivity(input).transfer.known,false);
});
test('real activity admission serializes reservation and stays fenced through asynchronous rollback',async()=>{
 let now=1000;const r=new UpdateRuntime({observe:()=>({experiment:{known:true,active:0}}),clock:()=>now});
 const end=r.begin('backup');assert.throws(()=>r.reserve(0,10000),{code:'UPDATE_DEFERRED'});end();end();
 const lease=r.reserve(0,10000);let finish;const operation=r.consume(lease,()=>new Promise(resolve=>finish=resolve));
 now=20000;assert.throws(()=>r.begin('transfer'),{code:'UPDATE_DEFERRED'});
 finish();await operation;r.begin('transfer')();await assert.rejects(r.consume(lease,()=>assert.fail()),{code:'UPDATE_LEASE_INVALID'});
});
test('unknown, changed and expired observations prevent switching',async()=>{
 let sources={experiment:{known:false,active:0}},now=1000;
 const r=new UpdateRuntime({observe:()=>sources,clock:()=>now});
 assert.throws(()=>r.reserve(0,10000),{code:'UPDATE_DEFERRED'});
 sources={experiment:{known:true,active:0}};let lease=r.reserve(0,10000);
 sources.experiment.active=1;await assert.rejects(r.consume(lease,()=>assert.fail()),{code:'UPDATE_LEASE_INVALID'});
 sources.experiment.active=0;lease=r.reserve(0,10000);now=10000;
 await assert.rejects(r.consume(lease,()=>assert.fail()),{code:'UPDATE_LEASE_INVALID'});
});
test('preparation has no defaults, checks worker hash, uses fixed argv and rejects duplicate requests',async()=>{
 const root=fs.mkdtempSync(path.join(os.tmpdir(),'gmssh-update-runtime-'));
 try{
  const worker=path.join(root,'worker');fs.writeFileSync(worker,'synthetic executable');
  const c={enabled:true,worker,workerSHA256:createHash('sha256').update(fs.readFileSync(worker)).digest('hex'),policy:path.join(root,'policy.json'),cache:path.join(root,'cache'),manifestURL:'https://example.invalid/manifest'};
  const spawned=[];const spawnWorker=(program,args)=>{const child=new EventEmitter();child.stdout=new EventEmitter();child.stderr=new EventEmitter();child.kill=()=>spawned.push('cancel');spawned.push({program,args});return child;};
  const r=new UpdateRuntime({observe:()=>({experiment:{known:false,active:0}}),spawnWorker});
  assert.throws(()=>r.startPreparation(),{code:'UPDATE_NOT_CONFIGURED'});
  r.configuration={...c,workerSHA256:'0'.repeat(64)};assert.throws(()=>r.startPreparation(),{code:'UPDATE_UNTRUSTED'});assert.equal(spawned.length,0);
  r.configuration=c;r.startPreparation();assert.throws(()=>r.startPreparation(),{code:'UPDATE_BUSY'});
  assert.deepEqual(spawned[0].args,['prepare','--cache',c.cache,'--policy',c.policy,'--manifest-url',c.manifestURL]);
  r.child.stdout.emit('data',JSON.stringify({phase:'prepared',release:'0.4.0a41',digest:'a'.repeat(64),canInstall:false}));r.child.emit('close',0);
  assert.equal(r.snapshot().preparation.phase,'prepared');assert.equal(r.snapshot().canInstall,false);assert.equal(r.snapshot().blocked[0].source,'experiment');
  r.startPreparation();const child=r.child;r.close();child.emit('close',1);assert.equal(r.snapshot().preparation.phase,'cancelled');
 }finally{fs.rmSync(root,{recursive:true,force:true});}
});
test('cancel preparation stays busy until exit, ignores late success and preserves completed cache state',()=>{
 const root=fs.mkdtempSync(path.join(os.tmpdir(),'gmssh-update-cancel-'));
 try{
  const worker=path.join(root,'worker');fs.writeFileSync(worker,'synthetic executable');
  const configuration={enabled:true,worker,workerSHA256:createHash('sha256').update(fs.readFileSync(worker)).digest('hex'),policy:path.join(root,'policy.json'),cache:path.join(root,'cache'),manifestURL:'https://example.invalid/manifest'};
  let rejectKill=false,kills=0;
  const r=new UpdateRuntime({configuration,observe:()=>({experiment:{known:false,active:0}}),spawnWorker:()=>{
   const child=new EventEmitter();child.pid=123;child.stdout=new EventEmitter();child.stderr=new EventEmitter();
   child.kill=()=>{kills++;if(rejectKill){child.emit('error',Error('synthetic stop failure'));return false;}return true;};return child;
  }});
  assert.equal(r.cancelPreparation().preparation.phase,'not-configured');
  r.startPreparation();const child=r.child;
  assert.equal(r.snapshot().preparation.canCancel,true);
  rejectKill=true;assert.throws(()=>r.cancelPreparation(),{code:'UPDATE_CANCEL_FAILED'});
  assert.equal(r.child,child);assert.equal(r.snapshot().preparation.phase,'preparing');
  rejectKill=false;assert.equal(r.cancelPreparation().preparation.phase,'cancelling');
  r.cancelPreparation();assert.equal(kills,2);assert.equal(r.snapshot().preparation.canCancel,false);
  assert.throws(()=>r.startPreparation(),{code:'UPDATE_BUSY'});
  child.stdout.emit('data',JSON.stringify({phase:'prepared',release:'0.4.0a41',canInstall:false}));child.emit('close',0);
  assert.equal(r.snapshot().preparation.phase,'cancelled');assert.equal(r.child,null);
  assert.equal(r.snapshot().canInstall,false);assert.equal(r.snapshot().sources.experiment.known,false);
  r.startPreparation();r.child.stdout.emit('data',JSON.stringify({phase:'prepared',release:'0.4.0a41',digest:'a'.repeat(64),canInstall:false}));r.child.emit('close',0);
  assert.equal(r.cancelPreparation().preparation.phase,'prepared');
  assert.equal(r.snapshot().preparation.canCancel,false);r.close();
 }finally{fs.rmSync(root,{recursive:true,force:true});}
});
test('cancel preparation actually ends its owned child and allows a new preparation',async()=>{
 const root=fs.mkdtempSync(path.join(os.tmpdir(),'gmssh-update-cancel-process-'));
 let r,child;
 try{
  const worker=path.join(root,'worker');fs.writeFileSync(worker,'synthetic executable');
  const configuration={enabled:true,worker,workerSHA256:createHash('sha256').update(fs.readFileSync(worker)).digest('hex'),policy:path.join(root,'policy.json'),cache:path.join(root,'cache'),manifestURL:'https://example.invalid/manifest'};
  r=new UpdateRuntime({configuration,observe:()=>({}),spawnWorker:()=>spawn(process.execPath,['-e',"process.stdout.write('ready');setInterval(()=>{},1000)"],{stdio:['ignore','pipe','pipe']})});
  r.startPreparation();child=r.child;await once(child.stdout,'data');
  const closed=once(child,'close');r.cancelPreparation();await closed;
  assert.equal(r.child,null);assert.equal(r.snapshot().preparation.phase,'cancelled');
  r.startPreparation();child=r.child;const again=once(child,'close');r.cancelPreparation();await again;
  assert.equal(r.snapshot().preparation.phase,'cancelled');
 }finally{if(child&&child.exitCode===null&&child.signalCode===null){child.kill();await once(child,'close');}r?.close();fs.rmSync(root,{recursive:true,force:true});}
});
test('preparation exposes only fixed failure codes and rejects incomplete or contradictory success',()=>{
 const root=fs.mkdtempSync(path.join(os.tmpdir(),'gmssh-update-feedback-'));
 try{
  const worker=path.join(root,'worker');fs.writeFileSync(worker,'synthetic executable');
  const configuration={enabled:true,worker,workerSHA256:createHash('sha256').update(fs.readFileSync(worker)).digest('hex'),policy:path.join(root,'policy.json'),cache:path.join(root,'cache'),manifestURL:'https://example.invalid/manifest'};
  const r=new UpdateRuntime({configuration,observe:()=>({}),spawnWorker:()=>{
   const child=new EventEmitter();child.stdout=new EventEmitter();child.stderr=new EventEmitter();child.kill=()=>true;return child;
  }});
  for(const code of ['UPDATE_INVALID','UPDATE_UNTRUSTED','UPDATE_INCOMPATIBLE','UPDATE_REPLAY','UPDATE_BUSY','UPDATE_NOT_CONFIGURED','UPDATE_EXPIRED','UPDATE_RECOVERY_REQUIRED','UPDATE_CANCELLED','UPDATE_TIMEOUT','UPDATE_PREPARE_FAILED']){
   r.startPreparation();r.child.stderr.emit('data',code.slice(0,7));r.child.stderr.emit('data',code.slice(7)+'\r\n');r.child.emit('close',1);
   assert.equal(r.snapshot().preparation.code,code);
   assert.equal(r.snapshot().preparation.phase,code==='UPDATE_CANCELLED'?'cancelled':'failed');
   assert.equal(r.snapshot().canInstall,false);
  }
  for(const text of ['UPDATE_UNTRUSTED\n/synthetic-private-path','UPDATE_UNKNOWN','update_timeout','UPDATE_TIMEOUT'+' '.repeat(129)]){
   r.startPreparation();r.child.stderr.emit('data',text);r.child.emit('close',1);
   assert.equal(r.snapshot().preparation.code,'UPDATE_PREPARE_FAILED');
   assert.equal(JSON.stringify(r.snapshot()).includes('synthetic-private-path'),false);
  }
  const valid={phase:'prepared',release:'0.4.0a41',digest:'a'.repeat(64),canInstall:false};
  for(const reply of [{...valid,digest:undefined},{...valid,release:'invalid release'},{...valid,canInstall:0},null]){
   r.startPreparation();r.child.stdout.emit('data',JSON.stringify(reply));r.child.emit('close',0);
   assert.equal(r.snapshot().preparation.phase,'failed');assert.equal(r.snapshot().preparation.code,'UPDATE_INVALID');
  }
  r.startPreparation();r.child.stdout.emit('data',JSON.stringify(valid));r.child.stderr.emit('data','UPDATE_UNTRUSTED');r.child.emit('close',0);
  assert.equal(r.snapshot().preparation.code,'UPDATE_INVALID');
  r.startPreparation();r.child.stdout.emit('data',JSON.stringify(valid));r.child.emit('close',0);
  assert.equal(r.snapshot().preparation.phase,'prepared');assert.equal(r.snapshot().preparation.code,undefined);r.close();
 }finally{fs.rmSync(root,{recursive:true,force:true});}
});
test('output overflow and the local preparation deadline cannot publish a late success',()=>{
 const root=fs.mkdtempSync(path.join(os.tmpdir(),'gmssh-update-deadline-'));
 const realTimer=global.setTimeout;
 try{
  const worker=path.join(root,'worker');fs.writeFileSync(worker,'synthetic executable');
  const configuration={enabled:true,worker,workerSHA256:createHash('sha256').update(fs.readFileSync(worker)).digest('hex'),policy:path.join(root,'policy.json'),cache:path.join(root,'cache'),manifestURL:'https://example.invalid/manifest'};
  let expire,kills=0;global.setTimeout=callback=>{expire=callback;return {unref(){}};};
  const r=new UpdateRuntime({configuration,observe:()=>({}),spawnWorker:()=>{
   const child=new EventEmitter();child.stdout=new EventEmitter();child.stderr=new EventEmitter();child.kill=()=>{kills++;return true;};return child;
  }});
  const valid=JSON.stringify({phase:'prepared',release:'0.4.0a41',digest:'a'.repeat(64),canInstall:false});
  r.startPreparation();r.child.stdout.emit('data',valid);r.child.stdout.emit('data',' '.repeat(65536));r.child.emit('close',0);
  assert.equal(r.snapshot().preparation.code,'UPDATE_INVALID');
  r.startPreparation();r.child.stdout.emit('data',valid);expire();r.child.emit('close',0);
  assert.equal(r.snapshot().preparation.phase,'failed');assert.equal(r.snapshot().preparation.code,'UPDATE_TIMEOUT');
  assert.equal(kills,2);r.close();
 }finally{global.setTimeout=realTimer;fs.rmSync(root,{recursive:true,force:true});}
});
