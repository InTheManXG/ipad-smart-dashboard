const $ = id => document.getElementById(id);
let loading = false, refreshPending = false;
let relaySession = null;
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
  relaySession.request = controller;
  try {
    const response = await fetch(`./api/relay/${path}`, {
      headers:{'X-Pairing-Token':token}, signal:controller.signal, cache:'no-store'
    });
    if (controller.signal.aborted) throw new Error('查询超时，请稍后重试');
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
  const session = relaySession;
  if (!session || document.hidden) return;
  if (loading) { refreshPending = true; return; }
  loading = true;
  $('relay-refresh').disabled = true; $('relay-refresh').textContent = '更新中…';
  try {
    const keys = await api('keys');
    if (session !== relaySession) return;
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
        if (session !== relaySession) return;
        // 公网仅收到 Key 名单时可能尚无额度快照，不能把空对象画成查询成功。
        if (!force && !data.error && !Number.isFinite(data.updatedAt)) data = await api(`${path}&refresh=1`);
        if (session !== relaySession) return;
        renderUsage(cards[index], item, data.error || Number.isFinite(data.updatedAt) ? data : {error:'尚未收到额度，请稍后更新'});
      } catch { if (session !== relaySession) return; renderUsage(cards[index], item, {error:'查询失败，请稍后重试'}); }
    }
  } catch (error) {
    if (session !== relaySession) return;
    // 认证或网络失败时移除旧额度，避免误认为仍是当前值。
    $('relay-cards').replaceChildren();
    $('relay-message').textContent = error.message;
  } finally {
    if (session === relaySession) {
      loading = false;
      $('relay-refresh').disabled = false; $('relay-refresh').textContent = '更新';
      if (refreshPending) { refreshPending = false; refreshRelay(); }
    }
  }
}
function stopRelay() {
  if (!relaySession) return;
  clearInterval(relaySession.timer);
  relaySession.request?.abort();
  relaySession = null;
  loading = refreshPending = false;
  $('relay-refresh').disabled = false; $('relay-refresh').textContent = '更新';
  $('relay-message').textContent = '';
  $('relay-cards').replaceChildren();
}
function syncRelay() {
  if ($('company').hidden) return stopRelay();
  if (relaySession) return;
  relaySession = {timer:setInterval(refreshRelay, 60000)};
  refreshRelay();
}
// 手动更新绕过短期缓存，自动轮询仍沿用一分钟缓存。
$('relay-refresh').onclick = () => refreshRelay(true);
window.addEventListener('dashboard-pages-change', syncRelay);
window.addEventListener('pairing-invalid', stopRelay);
document.addEventListener('visibilitychange', () => { if (!document.hidden) refreshRelay(); });
syncRelay();

// 分页导航共用现有入口，布局变化时按页面 ID 保留位置。
const pages = document.querySelector('.pages');
const pageIds = ['console', 'home', 'music', 'company'];
let currentPage = 'home';
let pendingPage = null;
let pageTouch = null, snapTimer, snapTarget = null;
const pageSnapStyle = pages.style.scrollSnapType;
function visiblePageIds() { return pageIds.filter(id => !document.getElementById(id).hidden); }
function showPage(id) {
  clearTimeout(snapTimer);
  // 页面增减或旋转后，旧手势记录的起点和页宽都已失效。
  clearPageTouch();
  restoreSnap();
  const visible = visiblePageIds();
  currentPage = visible.includes(id) ? id : 'home';
  pages.scrollLeft = visible.indexOf(currentPage) * pages.clientWidth;
  // 已关闭页的深链也要清除，避免重新开启后由 pageshow 或刷新意外跳回。
  const hash = location.hash.slice(1);
  if (globalThis.dashboardPagesReady && (hash === 'console' || hash === 'company') && !visible.includes(hash)) {
    history.replaceState(history.state, '', '#' + currentPage);
  }
}
function restorePage() {
  const id = location.hash.slice(1);
  // 音乐布局与页面开关由两份独立快照决定，只保留尚未确认的锚点。
  const waiting = id === 'music' || ((id === 'console' || id === 'company') && !globalThis.dashboardPagesReady);
  pendingPage = waiting && document.getElementById(id).hidden ? id : null;
  showPage(pageIds.includes(id) ? id : 'home');
}
// 首页位于中间，加载和恢复页面时必须明确定位，不能默认露出左侧控制台。
restorePage();
window.addEventListener('pageshow', () => requestAnimationFrame(restorePage));
window.addEventListener('hashchange', restorePage);
function updatePageLayout() {
  if (pendingPage && (!document.getElementById(pendingPage).hidden ||
      (pendingPage !== 'music' && globalThis.dashboardPagesReady))) {
    showPage(pendingPage); pendingPage = null;
  } else showPage(currentPage);
}
window.addEventListener('page-layout-change', updatePageLayout);
window.addEventListener('dashboard-pages-change', updatePageLayout);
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
function restoreSnap() {
  snapTarget = null;
  pages.style.scrollSnapType = pageSnapStyle;
}
function settlePage() {
  clearTimeout(snapTimer);
  if (pageTouch) return;
  if (snapTarget !== null) {
    // 平滑滚动被系统打断时，停稳后仍以松手时选中的页面为准。
    if (Math.abs(pages.scrollLeft - snapTarget) >= 1) pages.scrollLeft = snapTarget;
    restoreSnap();
  }
  const left = trackPage();
  if (left === undefined || Math.abs(pages.scrollLeft - left) < 1) return;
  scrollToPage(left);
}
function scrollToPage(left) {
  const reduced = window.matchMedia('(prefers-reduced-motion: reduce)').matches;
  pages.scrollTo({left, behavior:reduced ? 'auto' : 'smooth'});
}
function scheduleSnap() {
  // 原生吸附被打断时可能没有 scrollend，等最后一次惯性滚动结束再补齐。
  clearTimeout(snapTimer);
  if (!pageTouch) snapTimer = setTimeout(settlePage, 180);
}
function clearPageTouch() {
  if (!pageTouch) return;
  const {target} = pageTouch;
  target.removeEventListener('touchmove', movePageTouch);
  target.removeEventListener('touchend', endPageTouch);
  target.removeEventListener('touchcancel', endPageTouch);
  pageTouch = null;
}
function movePageTouch(event) {
  const touch = pageTouch;
  if (event.touches.length !== 1) return;
  const finger = event.touches[0];
  const dx = touch.x - finger.clientX, dy = touch.y - finger.clientY;
  if (!touch.horizontal) {
    // 起手的轻微抖动仍按点击处理。一旦确定方向，本次拖动不再换轴。
    if (Math.max(Math.abs(dx), Math.abs(dy)) < 8) return;
    if (Math.abs(dy) >= Math.abs(dx)) {
      // 长列表交给原生纵向滚动，不再拦截后续移动。短列表允许略偏竖向起手。
      if (touch.canScrollY) touch.target.removeEventListener('touchmove', movePageTouch);
      return;
    }
    touch.horizontal = true;
    touch.time = event.timeStamp;
    // 原生吸附会把逐帧写入的 scrollLeft 拉回原页，等翻页完成再恢复。
    pages.style.scrollSnapType = 'none';
  }
  if (event.cancelable) event.preventDefault();
  pages.scrollLeft = touch.left + dx;
}
function endPageTouch(event) {
  const touch = pageTouch;
  clearPageTouch();
  const width = pages.clientWidth;
  if (!width) return restoreSnap();
  if (touch.horizontal) {
    const dx = touch.x - (event.changedTouches?.[0]?.clientX ?? touch.x);
    const distance = Math.abs(dx);
    // 大屏慢拖无需超过半屏。快甩从开始移动计时，按住等待的时间不影响速度。
    const flick = distance >= 32 && distance >= (event.timeStamp - touch.time) * .4;
    const turn = event.type === 'touchend' && (distance >= Math.min(128, width * .2) || flick);
    const index = turn ? touch.index + Math.sign(dx) : Math.round(pages.scrollLeft / width);
    snapTarget = Math.max(0, Math.min(visiblePageIds().length - 1, index)) * width;
    if (event.cancelable) event.preventDefault();
    scrollToPage(snapTarget);
  }
  scheduleSnap();
}
pages.addEventListener('touchstart', event => {
  clearTimeout(snapTimer);
  clearPageTouch();
  if (event.touches.length !== 1 || !pages.clientWidth) {
    // 多指交给系统缩放，不把第二根手指当作翻页起点。
    restoreSnap();
    scheduleSnap();
    return;
  }
  const {target} = event, finger = event.touches[0];
  // 进度条独占这次横拖。歌词区保留横滑翻页，纵向起手后交给它自己的惯性滚动。
  if (target.id === 'music-seek') { restoreSnap(); return; }
  const area = target.closest('#task-list, .apple-style .lyric-lines, .dashboard-page');
  const left = pages.scrollLeft;
  // 连续反向滑动从上一次目标页算起，避免动画未过半时多退一页。
  const index = Math.round((snapTarget ?? left) / pages.clientWidth);
  if (snapTarget !== null) pages.scrollLeft = left;
  pageTouch = {target, left, index, x:finger.clientX, y:finger.clientY,
    canScrollY:area && area.scrollHeight > area.clientHeight};
  // 任务轮询会替换按住的行，移动、松手和取消都要在原元素上监听。
  target.addEventListener('touchmove', movePageTouch, {passive:false});
  target.addEventListener('touchend', endPageTouch, {passive:false});
  target.addEventListener('touchcancel', endPageTouch, {passive:true});
}, {passive:true});
// 只在手势处理就绪后限制原生横滑。嵌套滚动区各自决定触摸行为，保留纵向惯性与双指缩放。
if ('ontouchstart' in window) {
  for (const area of [pages, ...pages.querySelectorAll('.dashboard-page, #task-list')]) {
    area.style.touchAction = 'pan-y pinch-zoom';
  }
}
pages.addEventListener('scroll', () => {
  trackPage();
  scheduleSnap();
}, {passive:true});
pages.addEventListener('scrollend', () => {
  // 松手后可能先收到最后一次拖动的结束事件，不能打断已经启动的翻页。
  if (snapTarget === null || Math.abs(pages.scrollLeft - snapTarget) < 1) settlePage();
});
// 旋转屏幕后按页定位，避免停留在两页之间。
window.addEventListener('resize', () => showPage(currentPage));
