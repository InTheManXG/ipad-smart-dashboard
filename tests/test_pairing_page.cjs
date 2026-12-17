// 联合加载页面模块，防止未配对控制台的 401 把配对页带入重载循环。
const fs = require('node:fs');
const vm = require('node:vm');
const assert = require('node:assert/strict');

function page({storage = new Map(), session = new Map(), reject = false, permissions = {allowed:true}, status = {}, hash = '', layout} = {}) {
  const nodes = new Map(), intervals = [], requests = [], listeners = new Map();
  const item = {id:'test-app', name:'测试应用', kind:'app', state:'idle'};
  let reloads = 0;
  function node(tag = '') {
    return {tag, children:[], style:{}, classList:{toggle(){},add(){}}, dataset:{}, open:false, textContent:'', value:'',
      listeners:new Map(), setAttribute(name, value){this[name] = value;}, getAttribute(name){return this[name];},
      addEventListener(name, listener){this.listeners.set(name, listener);},
      showModal(){this.open = true;}, close(){this.open = false;}, focus(){},
      append(...children){this.children.push(...children);}, replaceChildren(...children){this.children = children;},
      querySelectorAll(tag){return this.children.flatMap(child => [...(child.tag === tag ? [child] : []), ...child.querySelectorAll(tag)]);}};
  }
  const get = id => { if (!nodes.has(id)) nodes.set(id, node()); return nodes.get(id); };
  const pages = Object.assign(node(), {clientWidth:1024, scrollLeft:0});
  for (const id of ['console','company','music']) get(id).hidden = true;
  Object.assign(get('console'), {clientWidth:1024, getBoundingClientRect(){return {left:-pages.scrollLeft};}});
  Object.assign(get('music'), {clientWidth:1024, 'aria-busy':'true',
    getBoundingClientRect(){return {left:(get('console').hidden ? 1 : 2) * pages.clientWidth - pages.scrollLeft};}});
  const location = {hash,reload(){reloads++;}};
  const context = vm.createContext({
    document:{hidden:false, getElementById:get, createElement:node, querySelector:() => pages, addEventListener(){}},
    window:{
      addEventListener(name, listener){if (!listeners.has(name)) listeners.set(name, []); listeners.get(name).push(listener);},
      dispatchEvent(event){for (const listener of listeners.get(event.type) || []) listener(event);}
    },
    navigator:{}, location, history:{replaceState(_,__,hash){location.hash=hash;}},
    localStorage:{getItem:key => storage.get(key) || null, setItem:(key, value) => storage.set(key, value), removeItem:key => storage.delete(key)},
    sessionStorage:{getItem:key => session.get(key) || null, removeItem:key => session.delete(key)},
    Event, Date, AbortController, setTimeout, clearTimeout, performance:{now(){return 0;}}, requestAnimationFrame(){},
    setInterval(callback,ms){callback.ms=ms;intervals.push(callback);return callback;},
    clearInterval(callback){intervals.splice(intervals.indexOf(callback),1);},
    fetch:async (path, options) => {
      requests.push({path, options});
      if (path.endsWith('/pairing/complete')) return {ok:true, status:200, json:async () => ({token:'paired-token'})};
      const authenticated = Boolean(options.headers['X-Pairing-Token'] || options.headers['X-Display-Token']);
      if (!authenticated || reject) return {ok:false, status:401};
      const value = path.endsWith('/permissions') ? {controlAllowed:permissions.allowed} : path.endsWith('/console') ? [item] :
        path.endsWith('/relay/keys') ? [{id:'test-key',name:'配额示例'}] :
        path.includes('/relay/usage') ? {remaining:17,updatedAt:Date.now()/1000} :
        path.endsWith('/music') ? {controlAllowed:permissions.allowed, enabled:true, state:'idle', layout} :
        {servedAt:Date.now() / 1000, controlAllowed:permissions.allowed, conversations:[], conversationsAvailable:true, quotaAvailable:false,...status};
      return {ok:true, status:200, json:async () => value};
    }
  });
  // 各文件独立作用域对应浏览器 module，失效入口仍通过 globalThis 跨模块共享。
  for (const file of ['web/app.js', 'web/relay.js', 'web/music.js', 'web/console.js']) {
    vm.runInContext(`(function () {\n${fs.readFileSync(file, 'utf8')}\n})()`, context, {filename:file});
  }
  assert.equal(vm.runInContext('typeof AbortSignal',context),'undefined','联合页面在没有 AbortSignal 静态 API 时正常加载');
  return {get, pages, storage, session, requests, intervals, permissions, status, context, reloads:() => reloads};
}
const settle = async () => { await new Promise(setImmediate); await new Promise(setImmediate); };

(async () => {
  const unpaired = page();
  await settle();
  for (const tick of unpaired.intervals) tick();
  await settle();
  assert.equal(unpaired.get('settings').open, true, '未配对时保持配对窗口');
  assert.equal(unpaired.requests.length, 0, '初次加载及轮询都不能发送无凭据请求');
  assert.equal(unpaired.reloads(), 0, '未配对页面不能自动重载');

  unpaired.get('token').value = 'ABCD2345';
  await unpaired.get('settings-form').listeners.get('submit')({preventDefault(){}});
  await settle();
  const consoleRequests = unpaired.requests.filter(request => request.path.endsWith('/console'));
  assert.equal(consoleRequests.length, 1, '完成配对后立即读取控制台，不等待下次轮询');
  assert.equal(consoleRequests[0].options.headers['X-Pairing-Token'], 'paired-token');
  assert.equal(unpaired.get('console-actions').children[0].children[1].children[0].children[1].textContent, '测试应用');
  assert.equal(unpaired.reloads(), 0, '正常配对不重载页面');

  const storage = new Map([['pairing-token', 'expired-token']]);
  const session = new Map([['display-token', 'legacy-token']]);
  const expired = page({storage, session, reject:true});
  await settle();
  assert.equal(expired.reloads(), 1, '已有令牌失效仍只执行一次重载');
  assert.equal(storage.has('pairing-token'), false, '401 清除失效令牌');
  assert.equal(session.has('display-token'), false, '401 同时清除旧管理凭据，防止重载后再次触发');
  assert.equal(expired.pages.style.display, 'none', '重载前隐藏旧看板');
  assert.equal(expired.get('task-list').children.length, 0);
  assert.equal(expired.get('console-actions').children.length, 0);
  const reloaded = page({storage, session, reject:true});
  await settle();
  for (const tick of reloaded.intervals) tick();
  await settle();
  assert.equal(reloaded.requests.length, 0, '失效重载后回到无请求的配对页');
  assert.equal(reloaded.reloads(), 0, '清除令牌后的页面不会继续重载');

  const legacy = page({session:new Map([['display-token', 'legacy-token']])});
  await settle();
  assert.equal(legacy.requests.filter(request => request.path.endsWith('/console')).length, 1, '旧管理凭据仍可读取控制台');
  assert.equal(legacy.requests[0].options.headers['X-Display-Token'], 'legacy-token');
  assert.equal(legacy.reloads(), 0);
  legacy.get('settings').close();
  legacy.status.consoleEnabled = false;
  for (const tick of legacy.intervals.filter(tick => tick.ms === 1000)) tick();
  await settle();
  assert.equal(legacy.get('console').hidden, true, '旧管理会话也响应控制台开关');
  assert.equal(legacy.get('settings').open, false, '后台轮询不会反复打开配对窗口');
  const readonly = page({storage:new Map([['pairing-token','readonly']]), permissions:{allowed:false}});
  await settle();
  const permissionMessage = readonly.get('footer-note').textContent;
  assert.match(permissionMessage,/控制台尚未允许.*允许控制此 Mac/);
  assert.equal(readonly.get('console-status').textContent,permissionMessage,'快捷操作与任务页共用授权文案');
  assert.equal(readonly.get('music-control-result').textContent,permissionMessage,'音乐与任务页共用授权文案');
  assert.equal(readonly.get('console-actions').querySelectorAll('button')[0].disabled,true);
  assert.equal(readonly.get('music-next').disabled,true);
  assert.equal(readonly.requests.filter(request=>request.options.method==='POST').length,0,'仅查看不会提交控制指令');
  readonly.permissions.allowed=true;
  readonly.pages.scrollLeft=0;
  for (const tick of readonly.intervals) tick();
  await settle();
  assert.equal(readonly.get('console-status').textContent,'');
  assert.equal(readonly.get('music-control-result').textContent,'');
  assert.equal(readonly.get('footer-note').textContent,'','恢复授权后三页旧提示均清除');
  const expiredSession = new Map([['display-token', 'expired-legacy-token']]);
  const expiredLegacy = page({session:expiredSession, reject:true});
  await settle();
  assert.equal(expiredLegacy.reloads(), 1, '只有旧管理凭据时也会正确处理 401');
  assert.equal(expiredSession.has('display-token'), false);
  const reloadedLegacy = page({session:expiredSession, reject:true});
  await settle();
  assert.equal(reloadedLegacy.requests.length, 0);
  assert.equal(reloadedLegacy.reloads(), 0, '旧管理凭据失效清除后不会继续重载');
  const paired = page({storage:new Map([['pairing-token','test']]), hash:'#company',
    status:{consoleEnabled:false, relayKeysEnabled:false, quotaAvailable:true, primary:{windowDurationMins:300, usedPercent:20}}});
  const {get, context, pages, intervals, requests} = paired;
  const refresh = async changes => {
    Object.assign(paired.status, changes);
    await get('refresh').onclick();
    await settle();
  };
  const navigate = hash => {
    context.location.hash = hash;
    context.window.dispatchEvent(new Event('hashchange'));
  };
  const polls = ms => intervals.filter(tick => tick.ms === ms).length;
  const auxiliaryRequests = () => requests.filter(r => /\/(console|permissions|relay)\b/.test(r.path)).length;
  assert.equal(auxiliaryRequests(), 0, '首份快照返回前不抢先请求控制台或 Key');
  await settle();
  assert.equal(get('console').hidden, true);
  assert.equal(get('company').hidden, true);
  assert.equal(context.location.hash, '#home', '关闭页的初始链接回到首页');
  assert.equal(pages.scrollLeft, 0);
  assert.equal(get('windows').children[0].children[1].children[0].textContent, '80%', '首页账户额度不受 Key 页影响');
  await get('relay-refresh').onclick();
  await get('console-refresh').onclick();
  navigate('#console');
  assert.equal(context.location.hash, '#home');
  assert.equal(auxiliaryRequests(), 0, '关闭时手动刷新、切页均不请求');
  assert.equal(polls(3000) + polls(60000), 0);
  await refresh({relayKeysEnabled:true});
  assert.equal(pages.scrollLeft, 0, '重开 Key 不回到旧锚点');
  assert.equal(get('relay-cards').children[0].children[1].children[0].textContent, '$17.00');
  assert.equal(polls(60000), 1);
  assert.equal(polls(3000), 0);
  navigate('#company');
  assert.equal(pages.scrollLeft, 1024, '控制台关闭时 Key 为第二页');
  await refresh({consoleEnabled:true});
  assert.equal(pages.scrollLeft, 2048, '新增控制台后仍停留在 Key 页');
  assert.equal(get('console-actions').querySelectorAll('button').length, 1);
  assert.equal(polls(3000), 1);
  const count = auxiliaryRequests();
  await refresh({});
  assert.equal(auxiliaryRequests(), count, '相同快照不会重启轮询或重复刷新');
  await refresh({relayKeysEnabled:false});
  assert.equal(pages.scrollLeft, 1024, '关闭正在查看的 Key 页回首页');
  assert.equal(get('relay-cards').children.length, 0);
  assert.equal(polls(60000), 0);
  assert.equal(polls(3000), 1);
  pages.scrollLeft = 0;
  pages.listeners.get('scroll')();
  await refresh({consoleEnabled:false});
  assert.equal(pages.scrollLeft, 0, '横滑进入的控制台停用后首页成为第一页');
  assert.equal(get('console-actions').children.length, 0);
  assert.equal(polls(3000), 0);

  // 真实布局模块先后接收音乐和状态快照，锚点与横滑均按可见页位置判断。
  const music = page({storage:new Map([['pairing-token','test']]), hash:'#music', layout:'full',
    status:{suppressFullMusicAttention:true, attention:{threadId:'waiting',title:'等待处理'}, conversations:[{state:'waiting'}]}});
  await settle();
  assert.equal(music.pages.scrollLeft, 2048, '缺少字段时按旧版同时启用两页，全屏音乐为第三页');
  assert.equal(music.get('company').hidden, false);
  assert.equal(music.get('attention-dialog').open, false);
  music.status.consoleEnabled = music.status.relayKeysEnabled = false;
  await music.get('refresh').onclick();
  assert.equal(music.pages.scrollLeft, 1024, '关闭左右两页后仍在全屏音乐');
  assert.equal(music.get('music-waiting')['data-lit'], 'true', '待处理状态灯保持更新');
  assert.equal(music.get('attention-dialog').open, false, '移除控制台后音乐页仍抑制提醒');
  assert.match(fs.readFileSync('web/index.html','utf8'), /id="music-task-lights"[^>]*href="#home"/);
  music.context.location.hash = '#home';
  music.context.window.dispatchEvent(new Event('hashchange'));
  await music.get('refresh').onclick();
  assert.equal(music.pages.scrollLeft, 0, '任务灯返回新的首页位置');
  assert.equal(music.get('attention-dialog').open, true, '回到工作看板恢复待处理提醒');

  // 模拟底层请求忽略 abort。关闭、重开后，旧权限及空额度回包不能影响新会话。
  await refresh({consoleEnabled:true, relayKeysEnabled:true});
  const fetch = context.fetch;
  const held = {};
  context.fetch = (path, options) => {
    const name = path.endsWith('/permissions') ? 'console' : path.includes('relay/usage') ? 'relay' : null;
    if (!name) return fetch(path, options);
    return new Promise(resolve => { held[name] = {resolve, signal:options.signal}; });
  };
  const pending = [get('console-refresh').onclick(), intervals.find(tick => tick.ms === 60000)()];
  await settle();
  await refresh({consoleEnabled:false, relayKeysEnabled:false});
  assert.equal(held.console.signal.aborted, true);
  assert.equal(held.relay.signal.aborted, true);
  context.fetch = fetch;
  await refresh({consoleEnabled:true, relayKeysEnabled:true});
  const restoredCount = auxiliaryRequests();
  held.console.resolve({ok:false, status:401});
  held.relay.resolve({ok:true, json:async () => ({})});
  await Promise.all(pending);
  assert.equal(auxiliaryRequests(), restoredCount, '旧额度回包不会引发强制查询');
  assert.equal(paired.reloads(), 0, '旧控制台 401 不会清除重开的会话');
  assert.equal(get('console-actions').querySelectorAll('button').length, 1);
  assert.equal(get('relay-cards').children[0].children[1].children[0].textContent, '$17.00');
  console.log('配对、旧凭据、独立页面开关、全屏音乐提醒、轮询及迟到响应验证通过');
})().catch(error => { console.error(error); process.exitCode = 1; });
