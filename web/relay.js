const $ = id => document.getElementById(id);
let keys = [], loading = false, refreshPending = false;
let relayInvalidated = false;
function node(tag, className, text) {
  const value = document.createElement(tag);
  value.className = className;
  if (text !== undefined) value.textContent = text;
  return value;
}
async function api(path) {
  const token = localStorage.getItem('pairing-token') || '';
  if (!token) throw new Error('请先在工作看板中连接');
  const controller = new AbortController(), timer = setTimeout(() => controller.abort(), 18000);
  try {
    const response = await fetch(`./api/relay/${path}`, {
      headers:{'X-Pairing-Token':token}, signal:controller.signal, cache:'no-store'
    });
    if (response.status === 401) globalThis.invalidatePairing?.();
    if (!response.ok) throw new Error(response.status === 401 ? '访问口令无效，请重新连接' : '操作失败，请检查输入或稍后重试');
    return await response.json();
  } finally { clearTimeout(timer); }
}
function money(value, unit = 'USD') {
  return Number.isFinite(value) ? `${unit === 'USD' ? '$' : unit === 'CNY' ? '¥' : ''}${value.toLocaleString('zh-CN', {minimumFractionDigits:2, maximumFractionDigits:2})}` : '—';
}
function dailyRemaining(data) {
  // 进度条只使用订阅每日口径，缺失或无限额时不推算比例。
  if (!Number.isFinite(data.dailyLimit) || data.dailyLimit <= 0 || !Number.isFinite(data.dailyUsed)) return null;
  return Math.max(0, Math.min(100, (1 - data.dailyUsed / data.dailyLimit) * 100));
}
function keyHeading(item) {
  const heading = node('h3','');
  heading.append(node('span','',item.name));
  if (item.maskedKey) heading.append(node('span','relay-key-hint',item.maskedKey));
  return heading;
}
function renderUsage(card, item, data) {
  card.replaceChildren(keyHeading(item));
  if (data.error) { card.append(node('p','relay-error',data.error)); return; }
  const value = node('div','window-value');
  value.append(node('strong','relay-value',money(data.remaining, data.unit)), node('span','','剩余'));
  const left = dailyRemaining(data), track = node('div','track');
  if (left !== null) {
    const fill = node('div',left < 15 ? 'fill low' : 'fill');
    fill.style.width = `${left}%`; track.append(fill);
    track.setAttribute('role','meter'); track.setAttribute('aria-label','每日额度剩余比例');
    track.setAttribute('aria-valuemin','0'); track.setAttribute('aria-valuemax','100');
    track.setAttribute('aria-valuenow',String(left));
  } else {
    track.classList.add('unavailable'); track.setAttribute('aria-label','每日额度比例不可用');
  }
  card.append(value, track,
    node('div','reset relay-detail',`当日已用 ${money(data.dailyUsed)} / 每日额度 ${money(data.dailyLimit)}`),
    node('p','reset relay-time',`${new Date(data.updatedAt * 1000).toLocaleTimeString('zh-CN')} 更新`));
}
async function refreshRelay(force = false) {
  if (document.hidden) return;
  if (loading) { refreshPending = true; return; }
  loading = true;
  $('relay-refresh').disabled = true; $('relay-refresh').textContent = '更新中…';
  try {
    const receivedKeys = await api('keys');
    if (relayInvalidated) return;
    keys = receivedKeys;
    $('relay-message').textContent = keys.length ? '' : '尚未配置 Key';
    const cards = keys.map(item => {
      const card = node('article','relay-card');
      card.append(keyHeading(item), node('p','relay-caption','正在查询…'));
      return card;
    });
    $('relay-cards').replaceChildren(...cards);
    // 同一 Mac 的配对指令只能串行执行，并发刷新会被服务端拒绝为 device_busy。
    for (const [index, item] of keys.entries()) {
      try {
        const path = `usage?id=${encodeURIComponent(item.id)}`;
        let data = await api(`${path}${force ? '&refresh=1' : ''}`);
        if (relayInvalidated) return;
        // 公网仅收到 Key 名单时可能尚无额度快照，不能把空对象画成查询成功。
        if (!force && !data.error && !Number.isFinite(data.updatedAt)) data = await api(`${path}&refresh=1`);
        if (relayInvalidated) return;
        renderUsage(cards[index], item, data.error || Number.isFinite(data.updatedAt) ? data : {error:'尚未收到额度，请稍后更新'});
      } catch { if (relayInvalidated) return; renderUsage(cards[index], item, {error:'查询失败，请稍后重试'}); }
    }
  } catch (error) {
    // 认证或网络失败时移除旧额度，避免误认为仍是当前值。
    $('relay-cards').replaceChildren();
    $('relay-message').textContent = error.message;
  } finally {
    loading = false;
    $('relay-refresh').disabled = false; $('relay-refresh').textContent = '更新';
    if (refreshPending) { refreshPending = false; refreshRelay(); }
  }
}
// 手动更新绕过短期缓存，自动轮询仍沿用一分钟缓存。
$('relay-refresh').onclick = () => refreshRelay(true);
window.addEventListener('paired', () => refreshRelay());
window.addEventListener('pairing-invalid', () => {
  relayInvalidated = true; keys = []; refreshPending = false;
  $('relay-cards').replaceChildren();
});
document.addEventListener('visibilitychange', () => { if (!document.hidden) refreshRelay(); });
setInterval(refreshRelay, 60000);
refreshRelay();

// 分页导航共用现有入口，布局变化时按页面 ID 保留位置。
const pages = document.querySelector('.pages');
const pageIds = ['console', 'home', 'music', 'company'];
let currentPage = 'home';
let pendingPage = null;
let touchingPages = false, snapTimer;
function visiblePageIds() { return pageIds.filter(id => !document.getElementById(id).hidden); }
function showPage(id) {
  clearTimeout(snapTimer);
  const visible = visiblePageIds();
  currentPage = visible.includes(id) ? id : 'home';
  pages.scrollLeft = visible.indexOf(currentPage) * pages.clientWidth;
}
function restorePage() {
  const id = location.hash.slice(1);
  // 音乐布局由稍后抵达的快照决定，先记住刷新前的音乐页位置。
  pendingPage = id === 'music' && document.getElementById(id).hidden ? id : null;
  showPage(pageIds.includes(id) ? id : 'home');
}
// 首页位于中间，加载和恢复页面时必须明确定位，不能默认露出左侧控制台。
restorePage();
window.addEventListener('pageshow', () => requestAnimationFrame(restorePage));
window.addEventListener('hashchange', restorePage);
window.addEventListener('page-layout-change', () => {
  if (pendingPage && visiblePageIds().includes(pendingPage)) {
    showPage(pendingPage); pendingPage = null;
  } else showPage(currentPage);
});
function trackPage() {
  const width = pages.clientWidth;
  if (!width) return;
  const visible = visiblePageIds();
  // iPad 边缘回弹时，滚动位置可能短暂超出首尾页。
  const index = Math.max(0, Math.min(visible.length - 1, Math.round(pages.scrollLeft / width)));
  currentPage = visible[index];
  if (currentPage !== 'home') pendingPage = null;
  return index * width;
}
function settlePage() {
  clearTimeout(snapTimer);
  if (touchingPages) return;
  const left = trackPage();
  if (left === undefined || Math.abs(pages.scrollLeft - left) < 1) return;
  const reduced = window.matchMedia('(prefers-reduced-motion: reduce)').matches;
  pages.scrollTo({left, behavior:reduced ? 'auto' : 'smooth'});
}
function scheduleSnap() {
  // 原生吸附被打断时可能没有 scrollend，等最后一次惯性滚动结束再补齐。
  clearTimeout(snapTimer);
  if (!touchingPages) snapTimer = setTimeout(settlePage, 180);
}
function endPageTouch(event) {
  if (event.targetTouches?.length) return;
  event.currentTarget.removeEventListener('touchend', endPageTouch);
  event.currentTarget.removeEventListener('touchcancel', endPageTouch);
  touchingPages = event.touches.length > 0;
  scheduleSnap();
}
pages.addEventListener('touchstart', event => {
  touchingPages = true;
  clearTimeout(snapTimer);
  // 轮询可能替换手指按住的任务行，直接在起始元素上接收松手和取消事件。
  event.target.addEventListener('touchend', endPageTouch, {passive:true});
  event.target.addEventListener('touchcancel', endPageTouch, {passive:true});
}, {passive:true});
pages.addEventListener('scroll', () => {
  trackPage();
  scheduleSnap();
}, {passive:true});
pages.addEventListener('scrollend', settlePage);
// 旋转屏幕后按页定位，避免停留在两页之间。
window.addEventListener('resize', () => showPage(currentPage));
