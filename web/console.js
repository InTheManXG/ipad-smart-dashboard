const consoleList = document.getElementById('console-actions');
const consolePage = document.getElementById('console');
const consoleStatus = document.getElementById('console-status');
const consoleRefresh = document.getElementById('console-refresh');
let consoleSubmitting = false;
let consoleLoading = false;
let consoleRenderKey = '';
let consoleSelection = null;
let consoleControlAllowed = false;
let consoleSession = null;
const subscriptionFeedback = new Map();
const consoleConfirm = document.getElementById('console-confirm');
const consoleControlMessage = globalThis.controlRequiredMessage;

function setConsoleControl(allowed) {
  consoleControlAllowed = allowed;
  document.getElementById('console-confirm-run').disabled = !allowed;
  // 撤权时关闭尚未提交的确认框，不能留下看起来仍可执行的入口。
  if (!allowed) { consoleSelection = null; consoleConfirm.close(); }
}

function consoleHeaders() {
  const token = localStorage.getItem('pairing-token');
  return token ? {'X-Pairing-Token': token} : {'X-Display-Token': sessionStorage.getItem('display-token') || ''};
}
function consoleMessage(message, error = false) {
  consoleStatus.textContent = message;
  consoleStatus.className = error ? 'subscription-error' : 'note';
}
async function consoleRequest(path, body) {
  const session = consoleSession;
  if (!session) throw new Error('快捷控制台未启用');
  const headers = consoleHeaders();
  // 未配对不请求受保护接口，否则 401 会触发整页重载并再次进入未配对状态。
  if (!Object.values(headers).some(Boolean)) throw new Error('请先在工作看板中配对 Mac');
  // 旧版 Safari 支持 AbortController，但没有 AbortSignal.timeout。
  const controller = new AbortController(), timer = setTimeout(() => controller.abort(), 12000);
  session.requests.add(controller);
  try {
    const response = await fetch(path, {
      method: body ? 'POST' : 'GET', cache: 'no-store',
      headers: {...headers, ...(body ? {'Content-Type': 'application/json'} : {})},
      ...(body ? {body: JSON.stringify(body)} : {}), signal: controller.signal
    });
    if (session !== consoleSession) return;
    if (response.status === 401) globalThis.invalidatePairing?.();
    if (response.status === 403) setConsoleControl(false);
    if (!response.ok) throw new Error(response.status === 401 ? '配对已失效，请在首页重新配对' : response.status === 403 ? consoleControlMessage : response.status === 409 ? '项目不可执行或已有任务运行，请刷新后重试' : response.status === 404 ? '项目已删除，请刷新列表' : 'Mac 未连接或控制台暂不可用');
    return await response.json();
  } catch (error) {
    if (controller.signal.aborted) {
      const timeoutError = new Error('请求超时，请稍后刷新');
      timeoutError.name = 'TimeoutError';
      throw timeoutError;
    }
    throw error;
  } finally { clearTimeout(timer); session.requests.delete(controller); }
}
function renderConsole(items) {
  const busy = !consoleControlAllowed || consoleSubmitting || items.some(item => item.state === 'running');
  // 轮询内容不变时保留按钮，避免触摸/键盘操作中节点被替换。
  const renderKey = JSON.stringify([items, busy]);
  if (renderKey === consoleRenderKey) return;
  consoleRenderKey = renderKey;
  const groups = [];
  for (const [kind, title] of [['app', '应用'], ['script', '脚本'], ['command', '命令'], ['subscription', '订阅更新']]) {
    const entries = items.filter(item => item.kind === kind);
    if (!entries.length) continue;
    const group = document.createElement('section'); group.className = kind === 'subscription' ? 'console-group console-group--subscriptions' : 'console-group';
    const heading = document.createElement('h3'); heading.textContent = title;
    const grid = document.createElement('div'); grid.className = 'console-group-grid';
    for (const item of entries) {
      if (kind === 'subscription') {
        const previous = subscriptionFeedback.get(item.id);
        if (!previous || previous.state !== item.state || previous.lastUpdatedAt !== item.lastUpdatedAt) {
          // 后台成功状态会常驻；只对新完成短暂反馈，轮询不续期，旧计时器不覆盖新任务。
          const feedback = {state:item.state, lastUpdatedAt:item.lastUpdatedAt, active:Boolean(previous) && item.state === 'succeeded'};
          subscriptionFeedback.set(item.id, feedback);
          if (feedback.active) setTimeout(() => {
            if (subscriptionFeedback.get(item.id) !== feedback) return;
            feedback.active = false; consoleRenderKey = ''; loadConsole();
          }, 3000);
        }
        // 只允许独立按钮触发更新，名称与行内空白不绑定操作，避免误触。
        const row = document.createElement('div'); row.className = 'console-subscription-row';
        const info = document.createElement('div'); info.className = 'console-subscription-info';
        const name = document.createElement('strong'); name.textContent = item.name;
        info.append(name);
        const update = document.createElement('button'); update.type = 'button'; update.className = 'console-subscription-update';
        update.disabled = busy; update.textContent = item.state === 'running' ? '更新中…' : subscriptionFeedback.get(item.id).active ? '已更新' : '更新';
        update.setAttribute('aria-label', `${update.textContent}：${item.name}`);
        update.onclick = () => requestConsoleAction(item);
        // 反馈放在按钮下方；空状态仍预留同一行，避免同排按钮与更新时间跳位。
        const state = document.createElement('span'); state.className = 'console-action-state console-subscription-feedback';
        state.textContent = item.state === 'failed' ? '更新失败' : '';
        const updated = document.createElement('span'); updated.className = 'console-subscription-updated';
        if (Number.isFinite(item.lastUpdatedAt) && item.lastUpdatedAt > 0 && item.lastUpdatedAt <= 253402300799) {
          const date = new Date(item.lastUpdatedAt * 1000);
          const time = document.createElement('time'); time.dateTime = date.toISOString();
          time.textContent = date.toLocaleString('zh-CN', {year:'numeric',month:'2-digit',day:'2-digit',hour:'2-digit',minute:'2-digit',hour12:false});
          updated.textContent = '上次更新'; updated.append(time);
        } else { updated.textContent = '暂无更新记录'; }
        row.append(info, update, state, updated); grid.append(row);
        continue;
      }
      const card = document.createElement('button'); card.type = 'button'; card.className = kind === 'app' ? 'console-action console-action--app' : 'console-action'; card.disabled = busy;
      const icon = document.createElement('span'); icon.className = 'console-icon';
      icon.textContent = kind === 'app' ? '▦' : kind === 'script' ? '≡' : '>_';
      if (kind === 'app' && /^data:image\/png;base64,[A-Za-z0-9+/=]+$/.test(item.icon || '')) {
        const image = document.createElement('img'); image.src = item.icon; image.alt = '';
        icon.replaceChildren(image);
      }
      const name = document.createElement('strong'); name.textContent = item.name;
      card.onclick = () => requestConsoleAction(item);
      card.append(icon, name);
      // 应用常态只显示图标和名称；处理中及失败仍提示，避免重复点击或误判结果。
      if (kind !== 'app' || item.state === 'running' || item.state === 'failed') {
        const state = document.createElement('span'); state.className = 'console-action-state';
        state.textContent = item.state === 'running' ? '正在执行…' : item.state === 'succeeded' ? '执行完成' : item.state === 'failed' ? '执行失败或超时' : '执行';
        card.append(state);
      }
      grid.append(card);
    }
    group.append(heading, grid); groups.push(group);
  }
  consoleList.replaceChildren(...groups);
  if (!items.length) consoleList.append(Object.assign(document.createElement('p'), {className: 'empty', textContent: '在 Mac App 的「快捷控制台」中添加应用或脚本'}));
}
async function loadConsole() {
  const session = consoleSession;
  if (!session || document.hidden || consoleLoading || consoleSubmitting) return;
  consoleLoading = true;
  try {
    const permission = await consoleRequest('./api/permissions');
    if (session !== consoleSession) return;
    setConsoleControl(permission.controlAllowed === true);
    const items = await consoleRequest('./api/console');
    if (session !== consoleSession) return;
    renderConsole(items); consoleMessage(consoleControlAllowed ? '' : consoleControlMessage);
  } catch (error) {
    if (session !== consoleSession) return;
    // 离线时禁止使用旧卡片触发操作，恢复连接后再读取最新配置。
    setConsoleControl(false);
    consoleRenderKey = ''; consoleList.replaceChildren(); consoleMessage(error.message, true);
  } finally { if (session === consoleSession) consoleLoading = false; }
}
function requestConsoleAction(item) {
  if (!consoleSession) return;
  if (!consoleControlAllowed) { consoleMessage(consoleControlMessage); return; }
  if (consoleSubmitting) return;
  if (item.kind === 'app') { runConsoleAction(item); return; }
  consoleSelection = item;
  const subscription = item.kind === 'subscription';
  consoleConfirm.className = subscription ? 'console-confirm-subscription' : '';
  document.getElementById('console-confirm-name').textContent = subscription ? '更新订阅？' : `在 Mac 上执行「${item.name}」？`;
  const target = document.getElementById('console-confirm-target');
  target.hidden = !subscription; target.textContent = subscription ? item.name : '';
  document.getElementById('console-confirm-description').textContent = subscription ? '完成后会自动刷新状态与更新时间。' : '由配对的 Mac 在后台执行。';
  document.getElementById('console-confirm-run').textContent = subscription ? '确认更新' : '执行';
  consoleConfirm.showModal();
  // 触摸确认先聚焦取消，键盘回车不会在弹窗刚出现时误触发更新。
  document.getElementById('console-confirm-cancel').focus();
}
async function runConsoleAction(item) {
  const session = consoleSession;
  if (!session) return;
  if (!consoleControlAllowed) { consoleMessage(consoleControlMessage); return; }
  if (consoleSubmitting) return;
  consoleSubmitting = true; consoleRenderKey = '';
  consoleList.querySelectorAll('button').forEach(button => { button.disabled = true; });
  consoleMessage(`正在提交「${item.name}」…`);
  try {
    // 网页只发送 ID，不接受网页覆盖本机配置的命令、路径或解释器。
    await consoleRequest('./api/console/run', {id: item.id});
    if (session !== consoleSession) return;
    consoleMessage('Mac 已接收，正在更新执行状态…');
    session.reload = setTimeout(() => { consoleSubmitting = false; loadConsole(); }, 1200);
  } catch (error) {
    if (session !== consoleSession) return;
    consoleSubmitting = false;
    consoleMessage(error.name === 'TimeoutError' ? '请求超时，执行结果未确认；请刷新状态，不要重复点击' : error.message, true);
    // 失败后由刷新恢复按钮；不自动重发可能已执行的任务。
  }
}
document.getElementById('console-confirm-run').onclick = () => {
  const item = consoleSelection; consoleSelection = null; consoleConfirm.close();
  if (item) runConsoleAction(item);
};
document.getElementById('console-confirm-cancel').onclick = () => { consoleSelection = null; consoleConfirm.close(); };
consoleConfirm.addEventListener('cancel', () => { consoleSelection = null; });
consoleRefresh.onclick = loadConsole;
window.addEventListener('hashchange', loadConsole);
function stopConsole() {
  if (!consoleSession) return;
  clearInterval(consoleSession.timer);
  clearTimeout(consoleSession.reload);
  for (const request of consoleSession.requests) request.abort();
  consoleSession = null;
  consoleSubmitting = consoleLoading = false;
  subscriptionFeedback.clear(); consoleRenderKey = '';
  setConsoleControl(false); consoleList.replaceChildren(); consoleMessage('');
  for (const id of ['console-confirm-name', 'console-confirm-target', 'console-confirm-description']) document.getElementById(id).textContent = '';
}
function syncConsole() {
  if (consolePage.hidden) return stopConsole();
  if (consoleSession) return;
  // 关闭再开启后，之前的权限、执行回执和轮询结果都不能写入新页面。
  consoleSession = {requests:new Set(), timer:setInterval(() => {
    if (!document.hidden && consolePage.clientWidth > 0 &&
        Math.abs(consolePage.getBoundingClientRect().left) < consolePage.clientWidth / 2) loadConsole();
  }, 3000)};
  loadConsole();
}
window.addEventListener('dashboard-pages-change', syncConsole);
window.addEventListener('pairing-invalid', stopConsole);
document.addEventListener('visibilitychange', () => { if (!document.hidden) loadConsole(); });
syncConsole();
