/* Synthetic browser acceptance. Native launches are recorded, never executed. */
const http=require('node:http'),fs=require('node:fs'),path=require('node:path'),os=require('node:os');
const {NativeDesktop}=require('../gmssh_windows_bridge/native-desktop.cjs');
const {Workspace}=require('../gmssh_windows_bridge/workspace.cjs');
const folder=fs.mkdtempSync(path.join(os.tmpdir(),'gmssh-native-ui-')),id='a'.repeat(32),second='b'.repeat(32);
const devices=new Map([[id,{identity:'synthetic-a',name:'设计工作站'}],[second,{identity:'synthetic-b',name:'实验工作站'}]]);
const opened=[],requests=[];let failNext=false,attempts=0,mediaRequests=0;
const native=new NativeDesktop({root:path.join(folder,'native'),resolveDevice:key=>devices.get(key),launch:async target=>{attempts++;if(failNext){failNext=false;throw Object.assign(Error(),{code:'NATIVE_LAUNCH_FAILED'});}opened.push(target);}});
const workspace=new Workspace({root:path.join(folder,'workspace')});
workspace.invoke('layout',{tabs:[id],selected:id,devices:{[id]:{layout:'desktop',ratio:.6,zoom:'fit',quality:'balanced',display:0}}});
const page=`<!doctype html><html lang="zh-CN"><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>GMSSH 原生 RustDesk 入口 · 隔离验收</title><link rel="stylesheet" href="/gmssh-theme.css"><style>body{margin:0;background:#171719;color:#eee;font:14px system-ui}.tabs-container{height:48px;display:flex;align-items:center;gap:16px;padding:0 20px}.tabs-container button{padding:8px}main{padding:20px}.gm-device-details{width:auto}</style>
<div class="tabs-container"><button class="tab-chip tab-chip--home">首页</button><button id="run">运行原生入口验收</button><span id="result">待运行 · 仅合成设备</span></div>
<main><h1>原生 RustDesk 入口</h1><p>本地隔离夹具：只记录原生启动请求，不启动 RustDesk，不连接真实设备。</p><div class="machine-body"><div class="machine-card-scroll">
<article data-machine-id="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"><span class="machine-name">设计工作站</span><span class="machine-ip">192.0.2.42</span><button data-machine-action="desktop">桌面</button><button data-machine-action="terminal">终端</button></article>
<article data-machine-id="bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"><span class="machine-name">实验工作站</span><span class="machine-ip">2001:db8::43</span><button data-machine-action="desktop">桌面</button><button data-machine-action="terminal">终端</button></article>
<article data-machine-id="cccccccccccccccccccccccccccccccc"><span class="machine-name">Linux 服务器</span><span class="machine-ip">192.0.2.44</span><button data-machine-action="desktop">桌面</button><button data-machine-action="terminal">终端</button></article>
</div></div></main>
<script src="/gmssh-entry.js"></script><script src="/gmssh-home.js"></script><script src="/gmssh-workspace.js"></script><script>
const id='a'.repeat(32),second='b'.repeat(32),linux='c'.repeat(32),calls=[];let terminalCalls=0,linuxCalls=0,websockets=0;
window.WebSocket=class{constructor(){websockets++;throw Error('No media WebSocket allowed');}};
document.querySelector('[data-machine-id="'+linux+'"] [data-machine-action="desktop"]').onclick=()=>linuxCalls++;
for(const button of document.querySelectorAll('[data-machine-action="terminal"]'))button.onclick=()=>terminalCalls++;
window.electronAPI={invoke:async(_channel,request)=>{
 calls.push(request);
 if(request.type==='gmssh-native-desktop'||request.type==='gmssh-workspace')return fetch(request.type==='gmssh-native-desktop'?'/native':'/workspace',{method:'POST',headers:{'content-type':'application/json'},body:JSON.stringify(request.data)}).then(r=>r.json());
 if(request.type==='gmssh-route-info')return {status:'ok',data:[]};
 return {status:'error',code:'SYNTHETIC_NO_REMOTE'};
}};
const devices=[{machineId:id,label:'设计工作站',target:'192.0.2.42',nativeDesktop:true},{machineId:second,label:'实验工作站',target:'2001:db8::43',nativeDesktop:false}].map(value=>({...value,viewerUrl:location.origin+'/readonly/'}));
if(typeof installGMSSHNativeDesktop==='function')installGMSSHNativeDesktop({devices});installWindowsDesktopEntries(devices);
window.gmsshHomeController=installGMSSHHome({viewerUrl:location.origin+'/',devices});
let c=installGMSSHWorkspace({viewerUrl:location.origin+'/'});const wait=async fn=>{for(let i=0;i<200;i++){if(await fn())return;await new Promise(r=>setTimeout(r,20));}throw Error('等待界面结果超时');},state=()=>fetch('/state').then(r=>r.json());
document.getElementById('run').onclick=async()=>{
 const out=document.getElementById('result'),checks=[],assert=(ok,note)=>{if(!ok)throw Error(note);checks.push(note);};
 const button=(root,text)=>[...root.querySelectorAll('button')].find(b=>b.textContent===text),dialog=()=>document.querySelector('.gm-native-desktop-dialog'),input=()=>dialog().querySelector('input');
 try{
  await new Promise(r=>setTimeout(r,700));assert((await state()).attempts===0,'恢复工作区不自动唤起 RustDesk');assert(!document.querySelector('[data-windows-machine] iframe'),'恢复工作区不创建内嵌桌面');
  window.gmsshWindowsControllers.get(second).show();assert(!!window.gmsshWindowsControllers.get(second).frame(),'未配置的旧设备仍能打开原内嵌查看器');window.gmsshWindowsControllers.get(second).close();
  button(document.querySelector('.gm-workspace-body'),'打开原生 RustDesk').click();await wait(()=>dialog().open);
  assert(dialog().textContent.includes('设计工作站'),'首页桌面入口按准确设备打开配置');
  input().value='123456789';button(dialog(),'保存并打开').click();await wait(async()=>(await state()).opened.length===1);
  assert((await state()).opened[0]==='123456789','保存后只把对应 ID 交给原生启动器');
  window.gmsshWindowsControllers.get(id).show();window.gmsshHomeController.refresh();await c.open(id);await new Promise(r=>setTimeout(r,100));
  assert((await state()).attempts===1&&!window.gmsshWindowsControllers.get(id).frame(),'刷新和 show/恢复 API 不误唤起或创建媒体查看器');
  c.hide();button(document.querySelector('#gmssh-machine-workspace .gm-device-details'),'打开原生 RustDesk').click();await wait(async()=>(await state()).opened.length===2);
  assert(!dialog().open,'再次打开复用已保存的目标');
  button(document.querySelector('#gmssh-machine-workspace .gm-device-details'),'RustDesk 连接设置').click();await wait(()=>dialog().open);input().value='[2001:db8::42]:21118';button(dialog(),'保存').click();await wait(()=>!dialog().open);
  assert((await state()).attempts===2,'仅保存 IPv6 目标不发起连接');
  await window.gmsshNativeDesktopController.open(second);await wait(()=>dialog().open);assert(dialog().textContent.includes('实验工作站'),'第二台设备有独立目标');button(dialog(),'取消').click();
  assert((await state()).attempts===2,'取消配置不启动原生会话');assert(!window.gmsshWindowsControllers.get(second).nativeDesktop,'未配置设备保留原入口');
  await window.gmsshNativeDesktopController.open(second);input().value='456789123';button(dialog(),'保存').click();await wait(()=>!dialog().open);assert(window.gmsshWindowsControllers.get(second).nativeDesktop,'保存目标只切换指定设备的桌面入口');
  await window.gmsshNativeDesktopController.open(id,true);input().value='123?password=synthetic';button(dialog(),'保存并打开').click();await wait(()=>dialog().querySelector('[role=status]').textContent.includes('请填写'));
  assert((await state()).attempts===2,'拒绝通过目标夹带密码或 URI 参数');
  await fetch('/fail-next',{method:'POST'});input().value='987654321';button(dialog(),'保存并打开').click();await wait(async()=>(await state()).attempts===3);
  assert(!document.querySelector('[data-windows-machine] iframe')&&websockets===0,'原生启动失败不回退到桥接或 WebSocket');
  await c.open(id,'desktop');await wait(async()=>(await state()).opened.length===3);assert((await state()).opened.at(-1)==='987654321','工作区桌面按钮同样直达原生启动器');
  await c.open(id,'overview');assert(button(document.querySelector('.gm-workspace-modes'),'分屏').disabled,'原生外部窗口不显示可用的内嵌分屏');
  const beforeFiles=(await state()).attempts;button(document.querySelector('.gm-workspace-body'),'文件互传').click();await new Promise(r=>setTimeout(r,80));assert((await state()).attempts===beforeFiles,'文件中心不可用时不误唤起原生桌面');
  await c.open(id,'terminal');assert(terminalCalls>0,'GMSSH 终端保留原入口');
  document.querySelector('[data-machine-id="'+linux+'"] [data-machine-action="desktop"]').click();assert(linuxCalls===1,'其他类型设备的原桌面处理保留');
  assert(!calls.some(value=>value.type==='gmssh-pair-desktop-auth'),'原生桌面不触发监控重连或自有桌面认证');
  assert((await state()).mediaRequests===0,'全流程未请求自有桌面媒体接口');
  assert(!((await state()).sessions||[]).some(s=>s.state==='connected'),'交接不记录为原生桌面已连接');
  const originalDevices=window.gmsshHomeController.filesDevices;let allowView=true,allowTerminal=false;
  window.gmsshHomeController.filesDevices=()=>originalDevices().map(d=>d.id===id?{...d,permissions:{view:allowView,terminal:allowTerminal,files:true}}:d);
  const beforePermissions=(await state()).attempts;
  for(const layout of ['terminal','split']){
   c.remove();
   await window.electronAPI.invoke('render-to-main',{type:'gmssh-workspace',data:{action:'layout',data:{tabs:[id],selected:id,devices:{[id]:{layout,ratio:.6,zoom:'fit',quality:'balanced',display:0}}}}});
   c=installGMSSHWorkspace({viewerUrl:location.origin+'/'});
   await wait(async()=> (await state()).attempts!==beforePermissions||!!document.querySelector('.gm-workspace-modes button[aria-pressed="true"]'));
   assert((await state()).attempts===beforePermissions,'恢复已配置设备的 '+layout+' 布局且 terminal 被禁用时不唤起');
   assert(document.querySelector('.gm-workspace-body .gm-device-details')&&!window.gmsshWindowsControllers.get(id).frame(),'权限回退恢复 '+layout+' 时只显示安全概览');
  }
  for(const mode of ['terminal','split']){await c.open(id,mode);assert((await state()).attempts===beforePermissions,'显式非桌面 '+mode+' 权限回退不唤起');}
  allowTerminal=true;const terminalsBeforeRestore=terminalCalls;c.remove();
  await window.electronAPI.invoke('render-to-main',{type:'gmssh-workspace',data:{action:'layout',data:{tabs:[id],selected:id,devices:{[id]:{layout:'terminal',ratio:.6,zoom:'fit',quality:'balanced',display:0}}}}});
  c=installGMSSHWorkspace({viewerUrl:location.origin+'/'});await wait(()=>terminalCalls>terminalsBeforeRestore);
  assert(terminalCalls>terminalsBeforeRestore,'保存的获准终端布局恢复原终端入口');
  assert((await state()).attempts===beforePermissions,'获准终端恢复不唤起原生桌面');
  assert((await window.electronAPI.invoke('render-to-main',{type:'gmssh-workspace',data:{action:'get',data:{}}})).data.devices[id].layout==='terminal','获准终端恢复不覆盖 terminal 偏好');
  allowTerminal=false;
  await c.open(id,'desktop');assert((await state()).attempts===beforePermissions+1,'保留 view 权限时明确打开桌面恰好交接一次');
  allowView=false;await c.open(id,'desktop');assert((await state()).attempts===beforePermissions+1,'失去 view 权限时明确桌面请求也不交接');
  window.gmsshHomeController.filesDevices=originalDevices;
  out.textContent=checks.length+' checks passed';window.fixtureResult={passed:checks.length,checks};
 }catch(error){out.textContent='FAIL '+error.message;window.fixtureResult={error:error.message,checks};}
 await fetch('/result',{method:'POST',headers:{'content-type':'application/json'},body:JSON.stringify(window.fixtureResult)});
 c.hide();await window.gmsshNativeDesktopController.open(id,true);
};
</script></html>`;
const server=http.createServer(async(req,res)=>{
 const url=new URL(req.url,'http://127.0.0.1');
 try{
  if(req.method==='POST'){
   if(req.headers.origin!=='http://127.0.0.1:'+server.address().port)throw Error('origin');
   let raw='';for await(const chunk of req){raw+=chunk;if(raw.length>65536)throw Error('limit');}
   const value=raw?JSON.parse(raw):{};let data;
   if(url.pathname==='/native'){requests.push(value);data=await native.invoke(value);}
   else if(url.pathname==='/workspace')data=value.action==='session'?workspace.event('fixture',value.data):workspace.invoke(value.action,value.data);
   else if(url.pathname==='/fail-next'){failNext=true;data={};}
   else if(url.pathname==='/result'){if(process.argv[2])fs.writeFileSync(process.argv[2],JSON.stringify(value,null,2));data={};}
   else throw Error('route');
   res.setHeader('content-type','application/json');res.end(JSON.stringify({status:'ok',data}));return;
  }
  if(url.pathname==='/state'){res.setHeader('content-type','application/json');res.end(JSON.stringify({opened,attempts,requests,mediaRequests,sessions:workspace.view().sessions}));return;}
  if(url.pathname==='/'){res.setHeader('content-type','text/html; charset=utf-8');res.end(page);return;}
  if(url.pathname==='/readonly/'){res.setHeader('content-type','text/html');res.end('<!doctype html><title>合成只读工具</title>');return;}
  if(url.pathname==='/favicon.ico'){res.writeHead(204);res.end();return;}
  const name=url.pathname.slice(1),allowed=new Set(['gmssh-entry.js','gmssh-home.js','gmssh-workspace.js','gmssh-theme.css']);
  const defaultAssets=path.join(__dirname,'../gmssh_windows_bridge/desktop_web');
  const assets=process.env.GMSSH_NATIVE_TEST_ASSETS&&fs.existsSync(path.join(process.env.GMSSH_NATIVE_TEST_ASSETS,name))?process.env.GMSSH_NATIVE_TEST_ASSETS:defaultAssets;
  if(!allowed.has(name)&&!/^ui-icons\/[a-z-]+\.svg$/.test(name)&&!/^brand\/gmssh\.png$/.test(name)){if(/^\/(?:ws|desktop|v2\/controller)(?:\/|$)/.test(url.pathname))mediaRequests++;res.writeHead(404);res.end();return;}
  res.setHeader('content-type',name.endsWith('.js')?'application/javascript':name.endsWith('.css')?'text/css':name.endsWith('.svg')?'image/svg+xml':'image/png');res.end(fs.readFileSync(path.join(assets,name)));
 }catch(error){res.setHeader('content-type','application/json');res.end(JSON.stringify({status:'error',code:error.code||'FIXTURE_ERROR'}));}
});
server.on('upgrade',(_req,socket)=>{mediaRequests++;socket.destroy();});
server.listen(0,'127.0.0.1',()=>console.log(JSON.stringify({url:'http://127.0.0.1:'+server.address().port+'/',syntheticOnly:true})));
process.on('SIGTERM',()=>server.close(()=>{fs.rmSync(folder,{recursive:true,force:true});process.exit(0);}));
