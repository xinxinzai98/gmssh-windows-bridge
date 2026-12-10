const test=require('node:test'),assert=require('node:assert/strict'),fs=require('node:fs'),path=require('node:path'),os=require('node:os');
const {NativeDesktop,nativeUri,nativeIdentity,launchRustDesk}=require('../gmssh_windows_bridge/native-desktop.cjs');
const id='a'.repeat(32),other='b'.repeat(32);
function fixture(t,launch=async()=>{}){
  const root=fs.mkdtempSync(path.join(os.tmpdir(),'gmssh-native-test-'));t.after(()=>fs.rmSync(root,{recursive:true,force:true}));
  const devices=new Map([[id,{identity:'SHA256:synthetic-device',name:'合成工作站',permissions:{view:true}}]]);
  return {root,devices,manager:new NativeDesktop({root,resolveDevice:key=>devices.get(key),launch})};
}
test('native handoff persists only target and device identity, then delegates without desktop authentication',async t=>{
  const opened=[],f=fixture(t,async target=>opened.push(target));
  assert.equal((await f.manager.invoke({action:'status',machineId:id})).target,'');
  await f.manager.invoke({action:'save',machineId:id,target:'123456789'});
  const restored=new NativeDesktop({root:f.root,resolveDevice:key=>f.devices.get(key),launch:async target=>opened.push(target)});
  assert.equal((await restored.invoke({action:'open',machineId:id})).state,'handed-off');
  assert.deepEqual(opened,['123456789']);assert.deepEqual(JSON.parse(fs.readFileSync(restored.file)),{schema:1,targets:{[id]:{identity:'SHA256:synthetic-device',target:'123456789'}}});
  assert.equal(fs.statSync(restored.file).mode&0o777,0o600);
});
test('native URI preserves the literal ID and IPv4/IPv6 address syntax RustDesk consumes',()=>{
  for(const [target,expected]of [['123456789','123456789'],['192.0.2.42','192.0.2.42'],['192.0.2.42:21118','192.0.2.42:21118'],['2001:db8::42','[2001:db8::42]'],['[2001:db8::42]:21118','[2001:db8::42]:21118']]){
    const value=nativeUri(target);assert.equal(value,'rustdesk://connection/new/'+expected);
    const uri=new URL(value);assert.equal(uri.pathname,'/new/'+expected);assert.equal(uri.hostname,'connection');assert.equal(uri.search,'');assert.equal(uri.hash,'');
  }
});
test('native URI rejects credentials, overrides, encoded delimiters and IPv6 zone identifiers',()=>{
  for(const target of ['123?password=private','123@remote','rustdesk://config/private','--password value','123/terminal','123\\terminal','123#server=bad','123%3Fpassword=bad','fe80::1%en0','[fe80::1%en0]','192.0.2.42:0','[2001:db8::42]:65536','a\nb','a\rb','a\0b','123 456',' 123456789'])assert.throws(()=>nativeUri(target),{code:'INVALID_NATIVE_TARGET'},target);
});
test('native handoff validates exact request and owned device before writing or opening',async t=>{
  let launches=0;const f=fixture(t,async()=>launches++);
  for(const value of [{action:'save',machineId:id,target:'123456789',password:'private'},{action:'open',machineId:id,command:'unexpected'},{action:'status',machineId:'invalid'},{action:'save',machineId:other,target:'123456789'}])await assert.rejects(f.manager.invoke(value));
  assert.equal(launches,0);assert.equal(fs.existsSync(f.manager.file),false);
  f.devices.get(id).permissions.view=false;
  await assert.rejects(f.manager.invoke({action:'save',machineId:id,target:'123456789'}),{code:'ACCESS_DENIED'});
});
test('device replacement or deletion cannot silently reuse a previous native target',async t=>{
  let launches=0;const f=fixture(t,async()=>launches++);
  await f.manager.invoke({action:'save',machineId:id,target:'123456789'});
  f.devices.get(id).identity='SHA256:replacement';
  assert.equal((await f.manager.invoke({action:'status',machineId:id})).identityChanged,true);
  await assert.rejects(f.manager.invoke({action:'open',machineId:id}),{code:'NATIVE_BINDING_CHANGED'});
  f.devices.delete(id);await assert.rejects(f.manager.invoke({action:'open',machineId:id}),{code:'NATIVE_DEVICE_UNAVAILABLE'});assert.equal(launches,0);
});
test('launch failure never opens an embedded viewer or retries the native connection',async t=>{
  let attempts=0;const f=fixture(t,async()=>{attempts++;throw Object.assign(Error(),{code:'NATIVE_LAUNCH_FAILED'});});
  await f.manager.invoke({action:'save',machineId:id,target:'123456789'});
  await assert.rejects(f.manager.invoke({action:'open',machineId:id}),{code:'NATIVE_LAUNCH_FAILED'});assert.equal(attempts,1);
});
test('duplicate native handoffs coalesce only while LaunchServices is pending',async t=>{
  let release,attempts=0;const f=fixture(t,()=>{attempts++;return new Promise(resolve=>{release=resolve;});});
  await f.manager.invoke({action:'save',machineId:id,target:'123456789'});
  const opening=f.manager.invoke({action:'open',machineId:id});
  await assert.rejects(f.manager.invoke({action:'open',machineId:id}),{code:'NATIVE_LAUNCH_BUSY'});
  release();await opening;assert.equal(attempts,1);
});
test('malformed or linked local configuration is preserved and cannot be used to launch',t=>{
  const f=fixture(t),file=f.manager.file;fs.writeFileSync(file,'{"schema":1,"targets":{"private":"invalid"}}');const before=fs.readFileSync(file);
  assert.throws(()=>new NativeDesktop({root:f.root,resolveDevice:()=>null}));assert.deepEqual(fs.readFileSync(file),before);
  fs.unlinkSync(file);fs.symlinkSync(path.join(f.root,'outside'),file);assert.throws(()=>new NativeDesktop({root:f.root,resolveDevice:()=>null}));
});

test('the LaunchServices boundary selects the installed client and passes only a credential-free URI',async()=>{
  const calls=[],home='/synthetic/home';
  const options={platform:'darwin',home,exists:p=>p===home+'/Applications/RustDesk.app/Contents/MacOS/RustDesk',execute:(...args)=>{calls.push(args.slice(0,3));args[3](null);}};
  await launchRustDesk('192.0.2.42:21118',options);
  await launchRustDesk('[2001:db8::42]:21118',options);
  assert.deepEqual(calls,[
    ['/usr/bin/open',['-a',home+'/Applications/RustDesk.app','rustdesk://connection/new/192.0.2.42:21118'],{timeout:8000,maxBuffer:4096}],
    ['/usr/bin/open',['-a',home+'/Applications/RustDesk.app','rustdesk://connection/new/[2001:db8::42]:21118'],{timeout:8000,maxBuffer:4096}]
  ]);
  assert.equal(Object.hasOwn(calls[0][2],'shell'),false);
  await assert.rejects(launchRustDesk('123456789',{...options,platform:'linux'}),{code:'NATIVE_PLATFORM_UNSUPPORTED'});
  await assert.rejects(launchRustDesk('123456789',{...options,exists:()=>false}),{code:'NATIVE_CLIENT_NOT_FOUND'});
  await assert.rejects(launchRustDesk('123456789',{...options,execute:(_p,_a,_o,done)=>done(Error('synthetic failure'))}),{code:'NATIVE_LAUNCH_FAILED'});
  assert.equal(calls.length,2);
});

test('identity includes the SSH peer, account, port and controller rather than an address or label',()=>{
  const original={fingerprint:'SHA256:synthetic',username:'synthetic-user',port:22,authorizationId:'controller-one'};
  const key=nativeIdentity(original);assert.match(key,/^[a-f0-9]{64}$/);
  assert.equal(nativeIdentity({...original,name:'renamed',address:'192.0.2.43'}),key);
  for(const change of [{fingerprint:'SHA256:replaced'},{username:'other-user'},{port:2222},{authorizationId:'controller-two'}])assert.notEqual(nativeIdentity({...original,...change}),key);
  assert.equal(nativeIdentity({...original,username:undefined}),null);
});

test('exact machine IDs isolate targets even when peer identities are equal; revoked views cannot read, save or open',async t=>{
  const opened=[],f=fixture(t,async target=>opened.push(target));f.devices.set(other,{...f.devices.get(id)});
  await f.manager.invoke({action:'save',machineId:id,target:'123456789'});
  assert.equal((await f.manager.invoke({action:'status',machineId:other})).target,'');
  await assert.rejects(f.manager.invoke({action:'open',machineId:other}),{code:'NATIVE_TARGET_REQUIRED'});
  await f.manager.invoke({action:'save',machineId:other,target:'987654321'});
  await f.manager.invoke({action:'open',machineId:other});assert.deepEqual(opened,['987654321']);
  f.devices.get(id).permissions={view:false};
  for(const action of ['status','save','open'])await assert.rejects(f.manager.invoke({action,machineId:id,...(action==='save'?{target:'111222333'}:{})}),{code:'ACCESS_DENIED'});
});

test('linked config directories and replaced files fail closed without modifying the linked data',t=>{
  const f=fixture(t),outside=fs.mkdtempSync(path.join(os.tmpdir(),'gmssh-native-outside-'));t.after(()=>fs.rmSync(outside,{recursive:true,force:true}));
  fs.symlinkSync(outside,path.join(f.root,'linked'));
  assert.throws(()=>new NativeDesktop({root:path.join(f.root,'linked'),resolveDevice:()=>null}),{code:'NATIVE_CONFIG_INVALID'});
  fs.writeFileSync(path.join(outside,'kept'),'unchanged');fs.symlinkSync(path.join(outside,'kept'),f.manager.file);
  assert.throws(()=>f.manager.save(id,'123456789'),{code:'NATIVE_CONFIG_INVALID'});
  assert.equal(fs.readFileSync(path.join(outside,'kept'),'utf8'),'unchanged');
  for(const target of ['[192.0.2.42]:21118','999.0.0.1','123#server=bad','123%3Fpassword=bad'])assert.throws(()=>nativeUri(target));
});
