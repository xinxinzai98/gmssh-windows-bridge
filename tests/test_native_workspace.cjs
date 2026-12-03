// Execute the real workspace module with a small DOM; no browser or device.
const test=require('node:test'),assert=require('node:assert/strict'),fs=require('node:fs'),path=require('node:path'),vm=require('node:vm');
const source=fs.readFileSync(process.env.GMSSH_TEST_WORKSPACE_SCRIPT||path.join(__dirname,'../desktop-web/public/gmssh-workspace.js'),'utf8');
const id='a'.repeat(32),flush=()=>new Promise(resolve=>setImmediate(resolve));
class Element{
  constructor(){this.children=[];this.attributes={};this.style={getPropertyValue:()=>'',getPropertyPriority:()=>'',setProperty(){},removeProperty(){}};this.classList={toggle(){},add(){},remove(){}};}
  append(...nodes){this.children.push(...nodes);}
  replaceChildren(...nodes){this.children=nodes;}
  setAttribute(key,value){this.attributes[key]=String(value);}
  getAttribute(key){return this.attributes[key]??null;}
  removeAttribute(key){delete this.attributes[key];}
  getBoundingClientRect(){return {left:0,top:48,width:1200,height:700};}
  querySelector(){return null;}
  addEventListener(){} remove(){}
}
async function fixture(t,layout,permissions){
  const intervals=[],opened=[],terminals=[],saved=[];
  const document={head:new Element(),body:new Element(),createElement:()=>new Element(),querySelector:()=>null,querySelectorAll:()=>[],addEventListener(){},removeEventListener(){}};
  const window={addEventListener(){},removeEventListener(){},
    gmsshHomeController:{filesDevices:()=>[{id,name:'Synthetic device',windows:true,permissions}],workspaceOverview:()=>new Element(),openNative:(_id,channel)=>terminals.push(channel)},
    gmsshWindowsControllers:new Map([[id,{nativeDesktop:true,open:async()=>opened.push(id),frame:()=>null,hide(){},reserve(){}}]]),
    electronAPI:{invoke:async(_channel,request)=>{
      if(request.data.action==='get')return {status:'ok',data:{tabs:[id],selected:id,devices:{[id]:{layout,ratio:.6,zoom:'fit',quality:'balanced',display:0}}}};
      if(request.data.action==='layout')saved.push(JSON.parse(JSON.stringify(request.data.data)));
      return {status:'ok',data:{}};
    }}};
  vm.runInNewContext(source,{window,document,Element,URL,console,
    MutationObserver:class{observe(){}disconnect(){}},
    setInterval:fn=>{intervals.push(fn);return intervals.length;},clearInterval(){}});
  const controller=window.installGMSSHWorkspace({viewerUrl:'http://127.0.0.1:23456/'});
  t.after(()=>controller.remove());await flush();
  return {controller,opened,terminals,saved,restore:async()=>{assert.equal(intervals.length,1);intervals[0]();await flush();}};
}
for(const layout of ['terminal','split'])test('restoring '+layout+' with revoked terminal access stays in overview without native handoff',async t=>{
  const f=await fixture(t,layout,{view:true,terminal:false});await f.restore();
  assert.deepEqual(f.opened,[]);assert.deepEqual(f.terminals,[]);assert.equal(f.saved.at(-1).devices[id].layout,'overview');
});
for(const mode of ['terminal','split'])test('explicit '+mode+' permission fallback is not a desktop request',async t=>{
  const f=await fixture(t,'desktop',{view:true,terminal:false});await f.controller.open(id,mode);
  assert.deepEqual(f.opened,[]);assert.deepEqual(f.terminals,[]);assert.equal(f.saved.at(-1).devices[id].layout,'overview');
});
test('explicit desktop hands off exactly once and view denial cannot hand off',async t=>{
  const permissions={view:true,terminal:false},f=await fixture(t,'terminal',permissions);
  await f.controller.open(id,'desktop');assert.deepEqual(f.opened,[id]);
  permissions.view=false;await f.controller.open(id,'desktop');assert.deepEqual(f.opened,[id]);assert.equal(f.saved.at(-1).devices[id].layout,'overview');
});
test('an explicitly requested permitted terminal keeps its original entry',async t=>{
  const f=await fixture(t,'desktop',{view:true,terminal:true});await f.controller.open(id,'terminal');
  assert.deepEqual(f.opened,[]);assert.deepEqual(f.terminals,['terminal']);
});
test('restoring a permitted terminal preserves its layout without native handoff',async t=>{
  const f=await fixture(t,'terminal',{view:true,terminal:true});await f.restore();
  assert.deepEqual(f.opened,[]);assert.deepEqual(f.terminals,['terminal']);assert.equal(f.saved.at(-1).devices[id].layout,'terminal');
});
