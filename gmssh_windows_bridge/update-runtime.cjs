/* Main-process update preparation and admission. No renderer chooses paths,
 * trust keys, idle reports, or an installation command. */
const fs = require('node:fs');
const path = require('node:path');
const {createHash, randomBytes} = require('node:crypto');
const {spawn} = require('node:child_process');
const fail = code => Object.assign(Error(code), {code});
const known = active => ({known: true, active});
const unknown = () => ({known: false, active: 0});
const preparationErrors = new Set(['UPDATE_INVALID','UPDATE_UNTRUSTED','UPDATE_INCOMPATIBLE','UPDATE_REPLAY',
  'UPDATE_BUSY','UPDATE_NOT_CONFIGURED','UPDATE_EXPIRED','UPDATE_RECOVERY_REQUIRED',
  'UPDATE_CANCELLED','UPDATE_TIMEOUT','UPDATE_PREPARE_FAILED']);

function macActivity({workspace, nativeFiles, fileActivity, backups, pairing, aiAccess, windows, ready}) {
  const sessions = [...(workspace?.live?.values() || [])];
  return {
    terminal: known(sessions.filter(s => s.channel === 'terminal').length),
    transfer: {known: !nativeFiles?.readyError, active: (nativeFiles?.activeCount() || 0) +
      (nativeFiles?.queries?.size || 0) + Number(!!nativeFiles?.dialogBusy) + [...fileActivity.values()].reduce((a,b) => a+b,0)},
    backup: known([...backups.values()].filter(b => b.busy || b.writing).length),
    pairing: {known: ready, active: Number(!!pairing?.busy)},
    configuration: known(Number(!!aiAccess?.busy) + Number(!!aiAccess?.pending.size)),
    'ai-setup': known([...(aiAccess?.children.values() || [])].reduce((n,children) => n+children.size,0)),
    ui: known([...windows].filter(w => !w.isDestroyed()).length),
    // Workspace events are useful positive evidence, but not a complete census
    // of vendor terminals, independent MCP clients, remote jobs or experiments.
    'vendor-sessions': unknown(), 'ai-command': unknown(), 'ai-desktop': unknown(),
    permissions: unknown(), experiment: unknown(),
  };
}

class UpdateRuntime {
  constructor({observe, configuration, spawnWorker=spawn, clock=Date.now}) {
    Object.assign(this,{observe,configuration,spawnWorker,clock});
    this.activities=new Map(); this.lease=null; this.child=null; this.closed=false;
    this.preparation={phase:'not-configured',canInstall:false};
  }
  snapshot() {
    let sources;
    try {sources=this.observe();} catch {sources={runtime:unknown()};}
    const blocked=Object.entries(sources).filter(([,v])=>v?.known!==true || !Number.isSafeInteger(v.active) || v.active!==0).map(([name,v])=>({source:name,reason:v?.known===true?'active':'unknown'}));
    for(const [name,n] of this.activities)if(n)blocked.push({source:name,reason:'active'});
    return {automaticInstall:false,canInstall:false,at:this.clock(),sources,blocked,preparation:{...this.preparation,canCancel:!!this.child&&!this.closed&&this.preparation.phase!=='cancelling'},observationLimits:{experiment:'external-experiments-not-observed','vendor-sessions':'vendor-sessions-not-fully-observed'}};
  }
  begin(name) {
    if(this.closed || this.lease)throw fail('UPDATE_DEFERRED');
    this.activities.set(name,(this.activities.get(name)||0)+1);
    let done=false;return ()=>{if(!done){done=true;this.activities.set(name,this.activities.get(name)-1);}};
  }
  async activity(name, callback) {const end=this.begin(name);try{return await callback();}finally{end();}}
  reserve(start,end) {
    const now=this.clock();
    if(this.closed||this.lease||!Number.isFinite(start)||!Number.isFinite(end)||now<start||now>=end||this.snapshot().blocked.length)throw fail('UPDATE_DEFERRED');
    this.lease={id:randomBytes(16).toString('hex'),expires:Math.min(end,now+5000)};
    return {...this.lease};
  }
  async consume(lease, callback) {
    if(!lease||!this.lease||lease.id!==this.lease.id||this.clock()>=this.lease.expires||this.snapshot().blocked.length){this.release(lease?.id);throw fail('UPDATE_LEASE_INVALID');}
    // Remain fenced for the entire asynchronous switch, including rollback.
    // Expiry never silently reopens admission while a transaction is in flight.
    try{return await callback();}finally{this.release(lease.id);}
  }
  release(id){if(this.lease?.id===id)this.lease=null;}
  startPreparation() {
    if(this.closed)throw fail('UPDATE_DEFERRED');
    if(this.child)throw fail('UPDATE_BUSY');
    const c=this.configuration;
    if(!c||c.enabled!==true)throw fail('UPDATE_NOT_CONFIGURED');
    if(!['worker','policy','cache'].every(k=>typeof c[k]==='string'&&path.isAbsolute(c[k]))||!/^https:\/\//.test(c.manifestURL||'')||!/^[a-f0-9]{64}$/.test(c.workerSHA256||''))throw fail('UPDATE_NOT_CONFIGURED');
    const st=fs.lstatSync(c.worker);
    if(!st.isFile()||st.isSymbolicLink()||st.size>64*1024*1024||createHash('sha256').update(fs.readFileSync(c.worker)).digest('hex')!==c.workerSHA256)throw fail('UPDATE_UNTRUSTED');
    const child=this.spawnWorker(c.worker,['prepare','--cache',c.cache,'--policy',c.policy,'--manifest-url',c.manifestURL],{stdio:['ignore','pipe','pipe'],windowsHide:true});
    this.child=child;this.preparation={phase:'preparing',canInstall:false};
    let body='',diagnostic='',bodyBytes=0,diagnosticBytes=0,failureCode='',settled=false;
    const finish=code=>{if(settled)return;settled=true;clearTimeout(timer);this.child=null;
      if(this.closed||this.preparation.phase==='cancelling'){this.preparation={phase:'cancelled',code:'UPDATE_CANCELLED',canInstall:false};return;}
      if(failureCode||code!==0){
        const safeCode=failureCode||(diagnosticBytes<=128&&preparationErrors.has(diagnostic.trim())?diagnostic.trim():'UPDATE_PREPARE_FAILED');
        this.preparation={phase:safeCode==='UPDATE_CANCELLED'?'cancelled':'failed',code:safeCode,canInstall:false};return;
      }
      try {
        const reply=JSON.parse(body);
        if(diagnosticBytes||reply?.phase!=='prepared'||reply.canInstall!==false||typeof reply.release!=='string'||
          !/^[0-9A-Za-z][0-9A-Za-z.+-]{0,63}$/.test(reply.release)||typeof reply.digest!=='string'||!/^[a-f0-9]{64}$/.test(reply.digest))throw Error();
        this.preparation={phase:'prepared',release:reply.release,digest:reply.digest,canInstall:false};
      }catch{this.preparation={phase:'failed',code:'UPDATE_INVALID',canInstall:false};}
    };
    const timer=setTimeout(()=>{if(!failureCode)failureCode='UPDATE_TIMEOUT';child.kill('SIGTERM');},11*60*1000);timer.unref?.();
    child.stdout.on('data',data=>{
      if(bodyBytes>65536)return;
      bodyBytes+=Buffer.byteLength(data);
      if(bodyBytes>65536){failureCode='UPDATE_INVALID';body='';child.kill('SIGTERM');}
      else if(!failureCode)body+=data;
    });
    child.stderr.on('data',data=>{
      diagnosticBytes=Math.min(129,diagnosticBytes+Buffer.byteLength(data));
      diagnostic=diagnosticBytes<=128?diagnostic+data:'';
    });
    // A failed stop signal does not mean a running child has exited.
    child.on('error',()=>{if(!child.pid){failureCode='UPDATE_UNAVAILABLE';finish(1);}});child.once('close',finish);
    return this.snapshot();
  }
  cancelPreparation() {
    const child=this.child;
    if(!child||this.closed||this.preparation.phase==='cancelling')return this.snapshot();
    const previous=this.preparation;
    this.preparation={phase:'cancelling',canInstall:false};
    try{if(child.kill('SIGTERM')===false)throw Error();}
    catch{this.preparation=previous;throw fail('UPDATE_CANCEL_FAILED');}
    return this.snapshot();
  }
  close(){this.closed=true;this.child?.kill('SIGTERM');}
}
module.exports={UpdateRuntime,macActivity};
