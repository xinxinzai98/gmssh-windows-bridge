/* Native RustDesk handoff only; no desktop packets or credentials pass here. */
const fs=require('node:fs'),path=require('node:path'),os=require('node:os');
const {isIP}=require('node:net'),{randomUUID,createHash}=require('node:crypto'),{execFile}=require('node:child_process');
const ID=/^[a-f0-9]{32}$/i;
const fail=code=>Object.assign(Error(code),{code});
function nativeTarget(value){
  if(typeof value!=='string'||value.length>128||value!==value.trim()||value.includes('%'))throw fail('INVALID_NATIVE_TARGET');
  if(/^[A-Za-z0-9_-]{3,64}$/.test(value))return value;
  if(isIP(value))return isIP(value)===6?'['+value+']':value;
  if(value.startsWith('[')&&value.endsWith(']')&&isIP(value.slice(1,-1))===6)return value;
  const address=value.match(/^(\[[0-9a-fA-F:]+\]|[0-9.]+):([0-9]{1,5})$/);
  if(address&&isIP(address[1].replace(/^\[|\]$/g,''))===(address[1].startsWith('[')?6:4)&&Number(address[2])>0&&Number(address[2])<=65535)return value;
  throw fail('INVALID_NATIVE_TARGET');
}
// RustDesk consumes the path literally; only the validated target may enter it.
function nativeUri(target){return 'rustdesk://connection/new/'+nativeTarget(target);}
function nativeIdentity({fingerprint,username,port,authorizationId=null}){
  if(typeof fingerprint!=='string'||!fingerprint||typeof username!=='string'||!username||!Number.isInteger(port)||port<1||port>65535||authorizationId!==null&&typeof authorizationId!=='string')return null;
  return createHash('sha256').update(JSON.stringify([fingerprint,username,port,authorizationId])).digest('hex');
}
function launchRustDesk(target,{platform=process.platform,home=os.homedir(),exists=fs.existsSync,execute=execFile}={}){
  if(platform!=='darwin')return Promise.reject(fail('NATIVE_PLATFORM_UNSUPPORTED'));
  const bundle=['/Applications/RustDesk.app',path.join(home,'Applications/RustDesk.app')].find(p=>exists(path.join(p,'Contents/MacOS/RustDesk')));
  if(!bundle)return Promise.reject(fail('NATIVE_CLIENT_NOT_FOUND'));
  return new Promise((resolve,reject)=>execute('/usr/bin/open',['-a',bundle,nativeUri(target)],{timeout:8000,maxBuffer:4096},error=>error?reject(fail('NATIVE_LAUNCH_FAILED')):resolve()));
}
class NativeDesktop{
  constructor({root,resolveDevice,launch=launchRustDesk}){
    this.root=root;this.file=path.join(root,'rustdesk-targets.json');this.resolveDevice=resolveDevice;this.launch=launch;this.targets={};this.opening=new Set();
    this.checkRoot();
    const stat=fs.lstatSync(this.file,{throwIfNoEntry:false});
    if(stat){
      if(!stat.isFile()||stat.isSymbolicLink()||stat.size>65536)throw fail('NATIVE_CONFIG_INVALID');
      let value;try{value=JSON.parse(fs.readFileSync(this.file,'utf8'));}catch{throw fail('NATIVE_CONFIG_INVALID');}
      if(value?.schema!==1||Object.keys(value).sort().join()!=='schema,targets'||!value.targets||typeof value.targets!=='object'||Array.isArray(value.targets)||Object.keys(value.targets).length>200)throw fail('NATIVE_CONFIG_INVALID');
      for(const [id,entry]of Object.entries(value.targets)){
        if(!ID.test(id)||!entry||Object.keys(entry).sort().join()!=='identity,target'||typeof entry.identity!=='string'||!entry.identity||entry.identity.length>512)throw fail('NATIVE_CONFIG_INVALID');
        this.targets[id]={identity:entry.identity,target:nativeTarget(entry.target)};
      }
    }
  }
  checkRoot(){
    const stat=fs.lstatSync(this.root,{throwIfNoEntry:false});
    if(stat&&(!stat.isDirectory()||stat.isSymbolicLink()))throw fail('NATIVE_CONFIG_INVALID');
  }
  device(machineId){
    if(typeof machineId!=='string'||!ID.test(machineId))throw fail('INVALID_NATIVE_REQUEST');
    const device=this.resolveDevice(machineId);
    if(!device||typeof device.identity!=='string'||!device.identity||device.identity.length>512)throw fail('NATIVE_DEVICE_UNAVAILABLE');
    if(device.permissions?.view===false)throw fail('ACCESS_DENIED');
    return device;
  }
  status(machineId){
    const device=this.device(machineId),entry=this.targets[machineId];
    return {machineId,name:device.name,target:entry?.identity===device.identity?entry.target:'',identityChanged:!!entry&&entry.identity!==device.identity};
  }
  save(machineId,target){
    const device=this.device(machineId),entry={identity:device.identity,target:nativeTarget(target)};
    if(!Object.hasOwn(this.targets,machineId)&&Object.keys(this.targets).length>=200)throw fail('NATIVE_CONFIG_LIMIT');
    const targets={...this.targets,[machineId]:entry},body=JSON.stringify({schema:1,targets});
    if(Buffer.byteLength(body)>65536)throw fail('NATIVE_CONFIG_LIMIT');
    this.checkRoot();fs.mkdirSync(this.root,{recursive:true,mode:0o700});
    const stat=fs.lstatSync(this.file,{throwIfNoEntry:false});
    if(stat&&(!stat.isFile()||stat.isSymbolicLink()))throw fail('NATIVE_CONFIG_INVALID');
    const temp=this.file+'.'+randomUUID()+'.tmp';let fd;
    try{fd=fs.openSync(temp,'wx',0o600);fs.writeFileSync(fd,body);fs.fsyncSync(fd);fs.closeSync(fd);fd=undefined;fs.renameSync(temp,this.file);this.targets=targets;}
    finally{if(fd!==undefined)fs.closeSync(fd);if(fs.existsSync(temp))fs.unlinkSync(temp);}
    return this.status(machineId);
  }
  async invoke(value){
    if(!value||Array.isArray(value)||typeof value!=='object'||!['status','save','open'].includes(value.action)||Object.keys(value).sort().join()!==(value.action==='save'?'action,machineId,target':'action,machineId'))throw fail('INVALID_NATIVE_REQUEST');
    if(value.action==='status')return this.status(value.machineId);
    if(value.action==='save')return this.save(value.machineId,value.target);
    const status=this.status(value.machineId);
    if(status.identityChanged)throw fail('NATIVE_BINDING_CHANGED');
    if(!status.target)throw fail('NATIVE_TARGET_REQUIRED');
    if(this.opening.has(value.machineId))throw fail('NATIVE_LAUNCH_BUSY');
    this.opening.add(value.machineId);
    try{await this.launch(status.target);return {machineId:value.machineId,client:'RustDesk',state:'handed-off'};}
    finally{this.opening.delete(value.machineId);}
  }
}
module.exports={NativeDesktop,nativeTarget,nativeUri,nativeIdentity,launchRustDesk};
