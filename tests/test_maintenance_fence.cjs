const test=require('node:test'),assert=require('node:assert/strict');
const fs=require('node:fs'),os=require('node:os'),path=require('node:path');
const {readFence,startupFence}=require('../gmssh_windows_bridge/maintenance-fence.cjs');
function fixture(t){const profile=fs.mkdtempSync(path.join(os.tmpdir(),'gmssh-fence-'));t.after(()=>fs.rmSync(profile,{recursive:true,force:true}));
 const executable=path.join(profile,'GMSSH');const record={schema:1,app:executable,token:'a'.repeat(32),version:'0.4.0a41',phase:'closed'};
 const file=path.join(profile,'maintenance-fence.json');return {profile,executable,record,file};}
test('missing marker allows ordinary startup; malformed and mismatched markers close admission',t=>{
 const f=fixture(t);assert.equal(readFence(f.profile,f.executable),null);
 for(const record of ['{',JSON.stringify({...f.record,app:'/unrelated/GMSSH'}),JSON.stringify({...f.record,phase:'idle'}),JSON.stringify({...f.record,token:'x'})]){
  fs.writeFileSync(f.file,record);assert.deepEqual(readFence(f.profile,f.executable),{invalid:true});}
});
test('restart reads the same durable fence and only its exact probe creates a health receipt',async t=>{
 const f=fixture(t);fs.writeFileSync(f.file,JSON.stringify(f.record));let exit,dialogs=0;
 const app={whenReady:async()=>{},exit:code=>{exit=code;}};const dialog={showMessageBox:async()=>{dialogs++;}};
 assert.equal(await startupFence({...f,app,dialog,args:['--gmssh-maintenance-probe=wrong']}),true);assert.equal(exit,1);assert.equal(dialogs,1);
 assert.equal(await startupFence({...f,app,dialog,args:['--gmssh-maintenance-probe='+f.record.token]}),true);assert.equal(exit,0);
 const receipt=JSON.parse(fs.readFileSync(path.join(f.profile,'maintenance-health-'+f.record.token+'.json')));
 assert.deepEqual(receipt,{schema:1,token:f.record.token,pid:process.pid,app:f.executable,probeOnly:true});
 assert.equal(readFence(f.profile,f.executable).token,f.record.token);
});
test('links and oversized markers fail closed',t=>{const f=fixture(t);const target=path.join(f.profile,'outside');fs.writeFileSync(target,JSON.stringify(f.record));
 fs.symlinkSync(target,f.file);assert.equal(readFence(f.profile,f.executable).invalid,true);fs.unlinkSync(f.file);
 fs.linkSync(target,f.file);assert.equal(readFence(f.profile,f.executable).invalid,true);fs.unlinkSync(f.file);
 fs.writeFileSync(f.file,' '.repeat(9000));assert.equal(readFence(f.profile,f.executable).invalid,true);
});
