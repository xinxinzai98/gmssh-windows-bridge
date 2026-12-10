/* GMSSH_MAINTENANCE_FENCE_V1: checked before vendor import or backend startup. */
const fs=require('node:fs'),path=require('node:path');
function readFence(profile,executable){
  const file=path.join(profile,'maintenance-fence.json');
  try{
    const st=fs.lstatSync(file);
    if(!st.isFile()||st.isSymbolicLink()||st.size>8192||st.nlink!==1||typeof process.getuid==='function'&&st.uid!==process.getuid())throw Error();
    const value=JSON.parse(fs.readFileSync(file,'utf8'));
    if(Object.keys(value).sort().join()!=='app,phase,schema,token,version'||value.schema!==1||!/^[a-f0-9]{32}$/.test(value.token)||typeof value.app!=='string'||!path.isAbsolute(value.app)||path.resolve(value.app)!==path.resolve(executable)||typeof value.version!=='string'||!/^\d+\.\d+\.\d+(?:(?:a|b|rc)\d+)?$/.test(value.version)||!['closed','switching','recovering','healthy'].includes(value.phase))throw Error();
    return {...value,invalid:false};
  }catch(error){if(error?.code==='ENOENT')return null;return {invalid:true};}
}
async function startupFence({app,dialog,profile,executable,args=process.argv}){
  const fence=readFence(profile,executable);if(!fence)return false;
  await app.whenReady();
  if(!fence.invalid&&Array.isArray(args)&&args.includes('--gmssh-maintenance-probe='+fence.token)){
    // This process has loaded the wrapper modules but never imports vendor code,
    // opens a device, starts a bridge, or replays a queued protocol callback.
    const file=path.join(profile,'maintenance-health-'+fence.token+'.json');
    const descriptor=fs.openSync(file,'wx',0o600);
    try{fs.writeFileSync(descriptor,JSON.stringify({schema:1,token:fence.token,pid:process.pid,app:executable,probeOnly:true}));fs.fsyncSync(descriptor);}finally{fs.closeSync(descriptor);}
    app.exit(0);return true;
  }
  await dialog.showMessageBox({type:'warning',message:'更新维护尚未完成',detail:'客户端暂不连接设备。请先完成当前更新或从已验证备份恢复；不要删除维护记录绕过检查。'});
  app.exit(1);return true;
}
module.exports={readFence,startupFence};
