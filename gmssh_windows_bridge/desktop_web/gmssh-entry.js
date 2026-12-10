/* GMSSH 2.0.4 page integration; no account records or vendor files change. */
window.installGMSSHNativeDesktop=function({devices}){
  window.gmsshNativeDesktopController?.remove();
  const known=new Map(devices.map(value=>[value.machineId,value.label||'Windows']));
  const make=(tag,text)=>{const node=document.createElement(tag);if(text!==undefined)node.textContent=text;return node;};
  const errors={NATIVE_CLIENT_NOT_FOUND:'本机未找到 RustDesk，请先安装官方客户端。',NATIVE_PLATFORM_UNSUPPORTED:'此入口目前支持 Mac 客户端。',NATIVE_TARGET_REQUIRED:'请先填写这台电脑的 RustDesk ID。',INVALID_NATIVE_TARGET:'请填写 RustDesk ID，或有效的 IPv4 / IPv6 直连地址。',NATIVE_BINDING_CHANGED:'设备身份已变化，请重新核对并保存 RustDesk ID。',NATIVE_LAUNCH_FAILED:'未能打开 RustDesk，请检查本机客户端。',NATIVE_LAUNCH_BUSY:'正在打开这台设备的 RustDesk 窗口。',NATIVE_CONFIG_INVALID:'本机原生桌面配置无法读取，请保留原文件并检查配置。',ACCESS_DENIED:'当前设备授权未允许桌面访问。'};
  const call=async(action,machineId,extra={})=>{const reply=await window.electronAPI.invoke('render-to-main',{type:'gmssh-native-desktop',data:{action,machineId,...extra}});if(reply?.status!=='ok')throw Error(errors[reply?.code]||'原生桌面入口未完成，请检查本机配置。');return reply.data;};
  const dialog=make('dialog'),title=make('h2','RustDesk 连接设置'),description=make('p'),form=make('form'),label=make('label','RustDesk ID 或直连地址'),target=make('input'),hint=make('p','推荐填写 RustDesk ID；此会话使用 RustDesk 自己的密码和权限，在原生窗口中输入和记住。IPv6 直连可填写 [地址]:端口。'),note=make('p'),buttons=make('div'),cancel=make('button','取消'),save=make('button','保存'),saveOpen=make('button','保存并打开'),toast=make('div');
  dialog.setAttribute('aria-label','RustDesk 连接设置');dialog.className='gm-native-desktop-dialog';target.required=true;target.maxLength=128;target.autocomplete='off';target.spellcheck=false;target.name='rustdesk-target';target.setAttribute('aria-label','RustDesk ID 或直连地址');target.placeholder='例如 123456789';label.append(target);note.setAttribute('role','status');toast.setAttribute('role','status');toast.hidden=true;
  cancel.type='button';save.type='submit';saveOpen.type='submit';saveOpen.className='gm-native-desktop-primary';buttons.append(cancel,save,saveOpen);form.append(label,hint,note,buttons);dialog.append(title,description,form);document.body.append(dialog,toast);
  const style=make('style');style.textContent=`
.gm-native-desktop-dialog{width:min(480px,calc(100vw - 40px));margin:auto;box-sizing:border-box;background:var(--gm-surface,#202020);color:var(--gm-text,#eee);border:1px solid #555;border-radius:12px;padding:24px;font:14px system-ui;max-height:calc(100dvh - 32px);overflow-y:auto}
.gm-native-desktop-dialog::backdrop{background:#0008}
.gm-native-desktop-dialog h2{font-size:18px;margin:0 0 14px}
.gm-native-desktop-dialog label{display:block}
.gm-native-desktop-dialog input{display:block;box-sizing:border-box;width:100%;margin:8px 0;padding:10px;background:#141414;color:#eee;border:1px solid #666;border-radius:6px;font:inherit}
.gm-native-desktop-dialog p{line-height:1.6;overflow-wrap:anywhere}
.gm-native-desktop-dialog form>div{display:flex;gap:10px;justify-content:flex-end;flex-wrap:wrap}
.gm-native-desktop-dialog button{padding:8px 12px;font:inherit;color:#f3f4f6;background:#303641;border:1px solid #6b7280;border-radius:6px;cursor:pointer}
.gm-native-desktop-dialog button:hover:not(:disabled){background:#414b5a}
.gm-native-desktop-dialog button.gm-native-desktop-primary{color:#fff;background:#2563eb;border-color:#60a5fa}
.gm-native-desktop-dialog button.gm-native-desktop-primary:hover:not(:disabled){background:#1d4ed8}
.gm-native-desktop-dialog button:focus-visible{outline:2px solid #93c5fd;outline-offset:3px}
.gm-native-desktop-dialog button:disabled{color:#b0b5bf;background:#242a34;border-color:#4b5563;cursor:not-allowed}
.gm-native-desktop-dialog [role=status]{color:#ffc587}`;document.head.append(style);
  Object.assign(toast.style,{position:'fixed',bottom:'24px',right:'24px',maxWidth:'min(420px,calc(100vw - 80px))',padding:'12px 16px',background:'#252528',color:'#eee',border:'1px solid #666',borderRadius:'8px',zIndex:'2147483647',font:'14px system-ui'});
  let selected,epoch=0,disposed=false,timer;const pending=new Set();
  function activate(id){window.gmsshWindowsControllers?.get(id)?.useNative?.();window.gmsshHomeController?.nativeDesktop?.(id);}
  function notify(message){if(disposed)return;toast.textContent=message;toast.hidden=false;clearTimeout(timer);timer=setTimeout(()=>{toast.hidden=true;},6000);}
  async function launch(id){await call('open',id);notify('已交给 RustDesk；连接结果以原生窗口为准。');}
  async function open(id,configure=false){
    if(disposed||!known.has(id)||pending.has(id))return;
    const current=++epoch;pending.add(id);
    try{
      const state=await call('status',id);if(disposed||current!==epoch)return;
      if(state.target&&!configure){activate(id);await launch(id);return;}
      selected=id;description.textContent=known.get(id)+' · 原生桌面在独立窗口打开';target.value=state.target||'';note.textContent=state.identityChanged?'设备身份已变化，请重新核对目标。':'';
      if(!dialog.open)dialog.showModal();target.focus();
    }catch(error){notify(error.message);}finally{pending.delete(id);}
  }
  // Invalidate synchronously. A queued close event must not erase a newly
  // selected device when the dialog is reopened before that event arrives.
  function closeDialog(){epoch++;selected=undefined;target.value='';if(dialog.open)dialog.close();}
  cancel.onclick=closeDialog;dialog.addEventListener('cancel',event=>{event.preventDefault();closeDialog();});
  form.onsubmit=async event=>{
    event.preventDefault();if(!selected||save.disabled)return;const id=selected,current=epoch,shouldOpen=event.submitter===saveOpen;
    save.disabled=saveOpen.disabled=true;note.textContent='';
    try{
      await call('save',id,{target:target.value.trim()});if(disposed||current!==epoch)return;activate(id);
      closeDialog();if(shouldOpen)await launch(id);else notify('已保存这台设备的 RustDesk 连接目标。');
    }catch(error){if(dialog.open)note.textContent=error.message;else notify(error.message);}
    finally{save.disabled=saveOpen.disabled=false;}
  };
  return window.gmsshNativeDesktopController={open,remove(){disposed=true;closeDialog();clearTimeout(timer);dialog.remove();style.remove();toast.remove();delete window.gmsshNativeDesktopController;}};
};

window.installWindowsDesktopEntry = function ({ machineId, viewerUrl, label = "Windows 桌面", card, autoConnect = false, preserveSession = false, accessToken, managed = false, nativeDesktop = false }) {
  const url = new URL(viewerUrl);
  if (url.protocol !== "http:" || !["127.0.0.1", "localhost"].includes(url.hostname) ||
      url.username || url.password || url.search || url.hash ||
      (machineId !== undefined && (typeof machineId !== "string" || !machineId)) || (!machineId && !card)) {
    throw new Error("Use a loopback viewer URL and an exact machine ID");
  }
  if (accessToken !== undefined && (typeof accessToken !== "string" || !/^[A-Za-z0-9_-]{32,128}$/.test(accessToken))) {
    throw new Error("Invalid desktop session token");
  }
  if (card && (!card.host || !card.name || typeof card.host !== "string" || typeof card.name !== "string")) {
    throw new Error("A desktop-only card requires the configured device name and address");
  }
  // Exact IDs route the native blue button; other machines retain their handler.
  const boundId = machineId || "windows-desktop:" + card.host;
  const windowsIcon = new URL('ui-icons/windows.svg', url).href;
  const nativeIcons = new Map();
  let retained;
  if (preserveSession) {
    const existing = document.querySelector('#gmssh-windows-panel, section[aria-label="Windows RustDesk desktop"]');
    const frame = existing?.querySelector("iframe");
    if (frame && new URL(frame.src).origin === url.origin && new URL(frame.src).pathname === url.pathname) retained = existing;
  }
  if (retained) {
    // Dispose the previous controller without detaching its authenticated iframe.
    const remove = retained.remove;
    retained.remove = () => {};
    try { window.removeWindowsDesktopEntry?.(); } finally { retained.remove = remove; }
    retained.querySelector(":scope > header")?.remove();
    retained.style.display = "";
  } else if (!managed) window.removeWindowsDesktopEntry?.();
  if (autoConnect) url.searchParams.set("autoconnect", "1");
  let panel = retained, tab, desktopCard;
  const slot = (managed && (window.gmsshWindowsTabSlot || document.querySelector('.gmssh-windows-tabs'))) || document.createElement("div");
  if (managed) window.gmsshWindowsTabSlot = slot;
  slot.className = "gmssh-windows-tabs no-drag";
  slot.setAttribute("role", "tablist");
  slot.setAttribute("aria-label", "Windows 桌面标签");
  const style = (managed && document.getElementById('gmssh-windows-entry-style')) || document.createElement("style");
  if (managed) style.id = 'gmssh-windows-entry-style';
  style.textContent = [
    ".gmssh-windows-tabs { display:flex; flex:0 1 auto; gap:6px; max-width:45%; min-width:0; overflow-x:auto; scrollbar-width:thin; -webkit-app-region:no-drag; }",
    ".gmssh-windows-tab { display:flex; flex:0 0 auto; align-items:center; height:34px; max-width:240px; border-radius:8px; background:transparent; color:#ffffffa6; overflow:hidden; }",
    ".gmssh-windows-tab.active { background:#ffffff26; color:#fff; }",
    ".gmssh-windows-tab:hover { background:#ffffff1f; }",
    ".gmssh-windows-tab button { font:14px system-ui,sans-serif; color:inherit; border:0; background:transparent; cursor:pointer; -webkit-app-region:no-drag; }",
    ".gmssh-windows-tab [role=tab] { padding:0 8px 0 10px; height:34px; white-space:nowrap; overflow:hidden; text-overflow:ellipsis; }",
    ".gmssh-windows-tab [role=tab] { display:flex; align-items:center; gap:8px; }",
    ".gmssh-windows-tab [role=tab] img { width:18px; height:18px; }",
    ".gmssh-windows-tab .close { flex:0 0 22px; width:22px; height:22px; margin-right:6px; padding:0; border-radius:50%; font-size:18px; }",
    ".gmssh-windows-tab .close:hover { background:#ffffff26; }",
    ".gmssh-windows-tab button:focus-visible { outline:2px solid #80b5ed; outline-offset:-2px; }",
    "html[data-windows-desktop-active] .tabs-container .tab-chip--active { background:transparent!important; color:#ffffffa6!important; }",
    ".gmssh-windows-card { padding:16px; min-width:0; border-radius:8px; background:#ffffff0a; color:#ffffffd9; }",
    ".gmssh-windows-card[hidden] { display:none!important; }",
    ".gmssh-windows-card .windows-card-badge { font:12px system-ui; color:#94b9ed; margin-bottom:12px; }",
    ".gmssh-windows-card .windows-card-main { display:flex; align-items:center; gap:12px; }",
    ".gmssh-windows-card .windows-card-icon { width:44px; height:44px; border-radius:10px; object-fit:contain; }",
    ".gmssh-windows-card .windows-card-details { flex:1; min-width:0; }",
    ".gmssh-windows-card .windows-card-name { font:600 16px system-ui; margin-bottom:7px; }",
    ".gmssh-windows-card .windows-card-host { font:14px system-ui; color:#ffffffa6; overflow:hidden; text-overflow:ellipsis; white-space:nowrap; }",
    ".gmssh-windows-card .windows-card-note { margin-top:16px; font:12px system-ui; color:#ffffff80; }",
    ".gmssh-windows-card.windows-card-row { margin:8px 0; }"
  ].join("\n");
  document.head.append(style);

  function restoreIcon(image, original) {
    if (image.src !== windowsIcon) return;
    for (const key of ['src','alt']) {
      if (original[key] === null) image.removeAttribute(key); else image.setAttribute(key, original[key]);
    }
  }
  function mountTab() {
    if (!slot.isConnected) {
      const home = document.querySelector(".tabs-container > .tabs-home");
      if (home) home.after(slot);
    }
    mountCard();
    for (const [image, original] of nativeIcons) {
      if (image.isConnected && image.closest('[data-machine-id]')?.dataset.machineId === boundId) continue;
      restoreIcon(image, original); nativeIcons.delete(image);
    }
    for (const node of document.querySelectorAll('[data-machine-id]')) {
      if (node.dataset.machineId !== boundId) continue;
      for (const image of node.querySelectorAll('img.machine-icon-img')) {
        if (!nativeIcons.has(image)) nativeIcons.set(image, {src:image.getAttribute('src'), alt:image.getAttribute('alt')});
        if (image.src !== windowsIcon) image.src = windowsIcon;
        if (image.alt !== 'Windows') image.alt = 'Windows';
      }
    }
  }

  function mountCard() {
    if (machineId || !card) return;
    const template = document.querySelector('[data-machine-id]:not([data-windows-desktop-card]) [data-machine-action="desktop"]');
    const grid = document.querySelector(".machine-card-scroll .grid");
    const list = document.querySelector(".list-item-group[data-machine-id]")?.parentElement;
    const parent = grid || list;
    if (!parent || (!desktopCard && !template)) return;
    if (!desktopCard) {
      desktopCard = document.createElement("article");
      desktopCard.className = "gmssh-windows-card";
      desktopCard.setAttribute("data-machine-id", boundId);
      desktopCard.setAttribute("data-windows-desktop-card", "");
      desktopCard.setAttribute("aria-label", label);
      const text = (className, value) => {
        const node = document.createElement("div"); node.className = className; node.textContent = value; return node;
      };
      const main = document.createElement("div"); main.className = "windows-card-main";
      const details = document.createElement("div"); details.className = "windows-card-details";
      details.append(text("windows-card-name", label), text("windows-card-host", card.host + " · " + card.name));
      // Keep the native blue desktop icon and its action marker, including scoped CSS.
      const button = template.cloneNode(true);
      button.className = "machine-operate-btn machine-operate-btn-gm";
      button.type = "button"; button.removeAttribute("disabled");
      button.querySelector("i").className = "iconfont icon-a-GMmianxing";
      button.title = "进入 Windows 桌面模式";
      button.setAttribute("aria-label", "进入 " + label);
      const actions = template.closest(".machine-operate")?.cloneNode(false) || document.createElement("div");
      actions.classList.add("machine-operate");
      actions.append(button);
      const brand = document.createElement('img'); brand.className = 'windows-card-icon';
      brand.src = windowsIcon; brand.alt = 'Windows';
      main.append(brand, details, actions);
      desktopCard.append(text("windows-card-badge", "Windows · 桌面连接"), main,
        text("windows-card-note", "桌面已配置 · 暂未接入监控"));
    }
    desktopCard.classList.toggle("windows-card-row", !grid);
    if (desktopCard.parentElement !== parent) parent.prepend(desktopCard);
    const search = document.querySelector('input[placeholder="搜索机器名称、IP或备注"]');
    const keyword = search?.value.trim().toLowerCase() || "";
    desktopCard.hidden = !!keyword && !`${label} ${card.host} ${card.name}`.toLowerCase().includes(keyword);
  }
  // The native header may mount after did-finish-load or be recreated by Vue.
  const observer = new MutationObserver(mountTab);
  observer.observe(document.body, { childList: true, subtree: true, attributes: true, attributeFilter: ['src','data-machine-id'] });
  mountTab();

  function hide() {
    if (!panel) return;
    panel.hidden = true;
    tab.classList.remove("active");
    tab.querySelector('[role="tab"]').setAttribute("aria-selected", "false");
    document.documentElement.removeAttribute("data-windows-desktop-active");
  }
  function close() {
    window.gmsshWorkspaceController?.closed(boundId);
    const active = panel && !panel.hidden;
    panel?.remove(); panel = undefined;
    tab?.remove(); tab = undefined;
    if (active) { document.documentElement.removeAttribute("data-windows-desktop-active"); document.querySelector(".tab-chip--home")?.click(); }
  }
  function reserve(){
    if(nativeDesktop)return;
    if(tab)return;
      tab = document.createElement("div");
      tab.className = "gmssh-windows-tab";
      const select = document.createElement("button");
      select.type = "button";
      select.textContent = label;
      const icon = document.createElement('img'); icon.src = windowsIcon; icon.alt = ''; select.prepend(icon);
      select.setAttribute("role", "tab");
      select.setAttribute("aria-controls", managed?'gmssh-windows-panel-'+boundId:'gmssh-windows-panel');
      select.addEventListener("click", open);
      const remove = document.createElement("button");
      remove.type = "button";
      remove.className = "close";
      remove.textContent = "×";
      remove.setAttribute("aria-label", "关闭 " + label);
      remove.title = "关闭桌面并断开连接";
      remove.addEventListener("click", close);
      tab.append(select, remove);
      slot.append(tab);
  }
  function show() {
    // Showing or restoring an internal view must never launch an external app.
    if(nativeDesktop)return;
    const existing = !!panel;
    window.gmsshFilesController?.hide();
    if (managed) for (const controller of window.gmsshWindowsControllers?.values() || []) controller.hide();
    if (!panel) {
      panel = document.createElement("section");
      const frame = document.createElement("iframe");
      frame.title = label + " · RustDesk 查看器";
      frame.src = url.href;
      frame.allow = "fullscreen; clipboard-read; clipboard-write";
      frame.referrerPolicy = "no-referrer";
      panel.append(frame);
      document.body.append(panel);
    }
    panel.id = managed ? "gmssh-windows-panel-" + boundId : "gmssh-windows-panel";
    panel.dataset.windowsMachine = boundId;
    panel.setAttribute("role", "tabpanel");
    panel.setAttribute("aria-label", label);
    panel.querySelector("iframe").title = label + " · RustDesk 查看器";
    if (accessToken) {
      const frame = panel.querySelector("iframe");
      frame.onload = () => {
        const send=auth=>frame.contentWindow?.postMessage({type:'gmssh-desktop-access',token:accessToken,...(auth||{})},url.origin);
        if(managed&&window.electronAPI?.invoke)window.electronAPI.invoke('render-to-main',{type:'gmssh-pair-desktop-auth',data:{machineId:boundId}}).then(reply=>send(reply?.status==='ok'?reply.data:null)).catch(()=>send());
        else send();
      };
    }
    Object.assign(panel.style, { position: "fixed", inset: "48px 0 0", zIndex: "2147483000", background: "#13181f", border: "0", borderRadius: "0" });
    Object.assign(panel.querySelector("iframe").style, { display: "block", height: "100%", width: "100%", border: "0" });
    reserve();
    panel.hidden = false;
    tab.classList.add("active");
    tab.querySelector('[role="tab"]').setAttribute("aria-selected", "true");
    document.documentElement.setAttribute("data-windows-desktop-active", "");
    mountTab();
    if (existing && autoConnect) panel.querySelector('iframe').contentWindow?.postMessage({type:'gmssh-desktop-tool',tool:'reconnect'},url.origin);
  }
  function open(){if(nativeDesktop)return window.gmsshNativeDesktopController?.open(boundId);if(managed&&window.gmsshWorkspaceController)return window.gmsshWorkspaceController.open(boundId,'desktop');return show();}
  function click(event) {
    const target = event.target instanceof Element ? event.target : undefined;
    if (target?.closest(".tabs-container .tab-chip") && !target.closest(".tab-chip__close")) {
      hide(); // Let the native Home/terminal/desktop tab handle its own action.
      return;
    }
    const button = target?.closest('[data-machine-action="desktop"]');
    if (button?.closest('[data-machine-id]')?.getAttribute("data-machine-id") !== boundId) return;
    event.preventDefault(); event.stopImmediatePropagation(); open();
  }
  document.addEventListener("click", click, true);
  document.addEventListener("input", mountCard);
  const remove = () => {
    document.removeEventListener("click", click, true);
    document.removeEventListener("input", mountCard);
    observer.disconnect();
    for (const [image, original] of nativeIcons) restoreIcon(image, original);
    if (panel && !panel.hidden) document.documentElement.removeAttribute("data-windows-desktop-active");
    panel?.remove(); panel = undefined;
    tab?.remove(); desktopCard?.remove();
    if (!managed) { slot.remove(); style.remove(); }
  };
  if (!managed) window.removeWindowsDesktopEntry = remove;
  return { open, show, reserve, hide, close, remove, get nativeDesktop(){return nativeDesktop;},useNative(){if(!nativeDesktop){close();nativeDesktop=true;}},frame:()=>panel?.querySelector('iframe'),
    matches:device=>!!device.nativeDesktop===nativeDesktop&&device.viewerUrl===viewerUrl&&device.accessToken===accessToken&&!!device.autoConnect===autoConnect&&(device.label??'Windows 桌面')===label };
};

window.installWindowsDesktopEntries = function (devices) {
  const controllers = window.gmsshWindowsControllers ||= new Map();
  const wanted = new Set(devices.map(value=>value.machineId || 'windows-desktop:' + value.card?.host));
  for (const [id, controller] of controllers) if (!wanted.has(id)) { controller.remove(); controllers.delete(id); }
  for (const device of devices) {
    const id=device.machineId || 'windows-desktop:' + device.card?.host;
    // A restarted backend has a new local token even when its port is unchanged.
    const current=controllers.get(id);
    if(current&&!current.matches?.(device)){current.remove();controllers.delete(id);}
    if (!controllers.has(id)) controllers.set(id,window.installWindowsDesktopEntry({...device,managed:true}));
  }
  window.removeWindowsDesktopEntry = () => {
    for (const controller of controllers.values()) controller.remove();
    controllers.clear(); window.gmsshWindowsTabSlot?.remove(); delete window.gmsshWindowsTabSlot; document.getElementById('gmssh-windows-entry-style')?.remove();
  };
};
