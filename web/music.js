const musicNode = id => document.getElementById(id);
let musicSnapshot = null, musicReceived = 0, musicBusy = false;
let lyricKey = '', renderedSnapshot = null, lastLyricFrame = null, lyricCenter = 0;
const lyricAnimations = [];
let musicControlBusy = false, musicRevision = 0;
let musicControlAllowed = false;
let musicInvalidated = false;
let musicLayoutKey = '';
let appleStyle = false, artworkTrack = '', artworkSource = '';
const musicControlMessage = globalThis.controlRequiredMessage;
// 来源由 Mac 上报，只能映射到看板自己的静态资源。
const musicSourceIcons = new Map([
  ['Apple Music', './apple-music.png'],
  ['QQ 音乐', './qq-music.png'],
  ['网易云音乐', './music-note.svg']
]);

function applyMusicLayout(visible, layout, enabled) {
  const mode = ['priority', 'full'].includes(layout) ? layout : 'standard';
  const full = visible && mode === 'full';
  const priority = visible && mode === 'priority';
  appleStyle = (full || priority) && enabled === true;
  const key = `${visible}:${mode}:${appleStyle}`;
  if (key === musicLayoutKey) return;
  musicLayoutKey = key;
  lastLyricFrame = null;
  const home = musicNode('home'), page = musicNode('music'), panel = musicNode('music-panel');
  // 两种布局复用播放器，只给当前容器加样式，避免切回首页时残留全屏状态。
  page.classList.toggle('apple-style', full && appleStyle);
  home.classList.toggle('apple-style', priority && appleStyle);
  home.classList.toggle('music-hidden', !visible || full);
  home.classList.toggle('music-priority', priority);
  home.classList.toggle('music-full', full);
  panel.hidden = !visible;
  page.hidden = !full;
  musicNode('music-duration').setAttribute('aria-label', appleStyle ? '剩余时间' : '总时长');
  // 只搬动同一个播放器；每帧歌词更新不能重建控件或重新排列页面。
  const parent = full ? page : home;
  if (panel.parentElement !== parent) parent.append(panel);
  window.dispatchEvent(new Event('page-layout-change'));
}

function renderArtwork(snapshot, frame) {
  const ready = appleStyle && Number.isFinite(frame.position);
  const id = ready && /^[a-f0-9]{64}$/.test(snapshot.trackId) ? snapshot.trackId : '';
  const fallback = appleStyle ? musicSourceIcons.get(frame.source) || './app-icon.png' : '';
  if (artworkTrack && id === artworkTrack) return;
  // 快照不提供任意图片地址。只接受原生端生成的有界 JPEG，切歌和退出样式都立即清除旧图。
  const data = id && snapshot.artwork;
  const valid = typeof data === 'string' && data.length <= 196608 && /^\/9j\/[A-Za-z0-9+/]+={0,2}$/.test(data);
  const src = valid ? 'data:image/jpeg;base64,' + data : fallback;
  if (src === artworkSource) {
    // 同一张专辑切歌时图片可以相同，已缓存的曲目标识仍需前进。
    if (valid) artworkTrack = id;
    return;
  }
  const cover = musicNode('music-cover'), background = musicNode('music-backdrop');
  function show(source, isCover) {
    artworkTrack = isCover ? id : '';
    artworkSource = source;
    background.dataset.fallback = cover.dataset.fallback = String(!isCover);
    cover.onerror = isCover ? () => show(fallback, false) : null;
    for (const image of [cover, background]) {
      image.hidden = !source;
      if (source) image.setAttribute('src', source);
      else image.removeAttribute('src');
    }
  }
  show(src, valid);
}

function lyricFrame(snapshot, elapsed) {
  if (!snapshot || elapsed > 8 || snapshot.state === 'offline') return {title:'等待音乐连接', artist:'Mac 上的音乐同步暂未连接', state:'未连接', current:'♪'};
  if (snapshot.state === 'idle') return {title:'等待音乐响起', artist:'在 Mac 上播放音乐，歌词会出现在这里', state:'未播放', current:'♪'};
  if (snapshot.state !== 'ready') return {title:'暂时无法读取音乐', artist:'正在尝试恢复播放信息', state:'连接异常', current:'♪'};
  const position = Math.min(snapshot.duration, snapshot.position + (snapshot.playing ? Math.max(0, elapsed) : 0));
  const frame = {title:snapshot.title, artist:snapshot.artist, source:snapshot.source, state:snapshot.playing ? '播放中' : '已暂停', position, duration:snapshot.duration};
  if (snapshot.lyricsState !== 'ready') return {...frame, current:{loading:'正在寻找歌词…', missing:'暂无匹配的时间轴歌词', error:'歌词获取失败，稍后重试'}[snapshot.lyricsState] || '暂无歌词'};
  const lines = snapshot.lines || [];
  // 每次按时间轴重新定位，拖动进度、切歌和恢复前台都不能沿用旧行号。
  let index = -1;
  for (let i = 0; i < lines.length && lines[i].time <= position; i++) index = i;
  return {...frame, index, previous:lines[index - 1]?.text || '', current:index < 0 ? '前奏' : lines[index]?.text || '间奏', next:lines[index + 1]?.text || ''};
}

function musicTime(seconds) {
  if (!Number.isFinite(seconds) || seconds < 0) return '--:--';
  const total = Math.floor(seconds), minutes = Math.floor(total / 60);
  return `${minutes}:${String(total % 60).padStart(2, '0')}`;
}

// 通常各行只需平移两个中心点的差值。仅在动画被打断时，才逐行读取尚未落稳的位置。
function lyricOrigins(track, active) {
  const rows = [];
  if (!track.children[active]?.animate || window.matchMedia('(prefers-reduced-motion: reduce)').matches) return rows;
  const interrupted = lyricAnimations.some(motion => motion.pending || motion.playState === 'running');
  // 上一帧最远的淡出行也要跟随，长歌词始终只处理相邻的几行。
  for (let i = Math.max(0, active - 4); i <= active + 3 && i < track.children.length; i++) {
    const line = track.children[i];
    rows.push({line, top:interrupted ? line.getBoundingClientRect().top : null, offset:i - active});
  }
  return rows;
}

function animateLyricRows(rows, distance, remaining) {
  // 先一次读完落点，再交给浏览器合成。原文、翻译和发音共用同一行的位移。
  const distances = rows.map(({line, top}) => top === null ? distance : top - line.getBoundingClientRect().top);
  // 当前句高亮时立即起步。上方各行提前落位，下方依次跟上，短句压缩整段过渡。
  const duration = 560, stagger = 50;
  const scale = Math.min(1, remaining * 1000 / (duration + 3 * stagger));
  rows.forEach(({line, offset}, i) => {
    const lead = Math.max(0, Math.min(2, -offset));
    const motion = line.animate([
      {transform:`translateY(${distances[i]}px)`}, {transform:'translateY(0px)'}
    ], {duration:(duration - lead * stagger) * scale, delay:Math.max(0, offset) * stagger * scale,
        easing:`cubic-bezier(.24,${.18 + lead * .16},.25,1)`, fill:'backwards'});
    lyricAnimations.push(motion);
  });
}

function renderLyrics(snapshot, frame) {
  const track = musicNode('lyric-track');
  const timed = Number.isInteger(frame.index);
  let key = lyricKey;
  if (snapshot !== renderedSnapshot || !timed) {
    key = timed ? JSON.stringify([snapshot.title, snapshot.artist, snapshot.source, snapshot.duration, snapshot.lines,
      snapshot.translationEnabled === true, snapshot.phoneticEnabled === true]) : frame.current;
  }
  const changed = key !== lyricKey;
  const active = timed ? frame.index + 1 : 0;
  if (changed) {
    const lines = timed ? [{text:'前奏'}, ...snapshot.lines] : [{text:frame.current}];
    let hasDetails = false;
    track.replaceChildren(...lines.map(line => {
      const node = document.createElement('p');
      const text = line.text || '间奏';
      const details = [
        ['translation', snapshot?.translationEnabled === true],
        ['phonetic', snapshot?.phoneticEnabled === true]
      ].filter(([field, enabled]) => enabled && typeof line[field] === 'string' && line[field].trim());
      node.className = 'lyric-line';
      if (!details.length) node.textContent = text;
      else {
        hasDetails = true; node.dataset.details = 'true';
        const original = document.createElement('span');
        original.className = 'lyric-original'; original.textContent = text; node.append(original);
        for (const [field] of details) {
          const extra = document.createElement('span');
          extra.className = `lyric-extra lyric-${field}`; extra.textContent = line[field]; node.append(extra);
        }
      }
      return node;
    }));
    track.dataset.details = String(hasDetails);
  }
  // 同一首歌自然前进时移动现有歌词；切歌、跳转和断线立即定位，避免扫过无关句子。
  const smooth = !changed && timed && lastLyricFrame &&
    frame.index >= lastLyricFrame.index && frame.index <= lastLyricFrame.index + 1 &&
    Math.abs(frame.position - lastLyricFrame.position) <= 2.5;
  const motionClass = smooth ? 'smooth' : '';
  if (track.className !== motionClass) track.className = motionClass;
  const activeChanged = active !== (Number.isInteger(lastLyricFrame?.index) ? lastLyricFrame.index + 1 : 0);
  const reposition = changed || activeChanged || !lastLyricFrame;
  let origins;
  if (reposition) {
    if (appleStyle && smooth && activeChanged && snapshot.playing && frame.position - lastLyricFrame.position < .6) {
      origins = lyricOrigins(track, active);
    }
    // 拖动、切歌、旋转、切换样式时立即定位，不能留下上一句尚未开始的延时动画。
    for (const motion of lyricAnimations) motion.cancel();
    lyricAnimations.length = 0;
    // 自然换句只会影响新旧两组相邻行。跳转或布局变化时再清理远处的旧焦点。
    const start = smooth ? Math.max(0, active - 4) : 0;
    const end = smooth ? Math.min(track.children.length, active + 4) : track.children.length;
    for (let i = start; i < end; i++) {
      const line = track.children[i], distance = Math.abs(i - active);
      const className = i === active ? 'lyric-line active' : 'lyric-line';
      if (line.className !== className) line.className = className;
      // 老款 iPad 仅对当前句附近几行做模糊，避免整首歌词都创建滤镜层。
      if (appleStyle && distance > 0 && distance <= 3) line.dataset.distance = String(distance);
      else if (line.dataset.distance !== undefined) delete line.dataset.distance;
    }
  }
  if (appleStyle || track.dataset.details === 'true') {
    // 附加语言行高度各不相同，按真实位置居中，不能继续按固定行距滚动。
    if (reposition) {
      const current = track.children[active];
      const center = current.offsetTop + current.offsetHeight / 2;
      track.style.transform = `translateY(${-center}px)`;
      if (origins?.length) animateLyricRows(origins, center - lyricCenter, (snapshot.lines[active]?.time ?? Infinity) - frame.position);
      lyricCenter = center;
    }
  } else track.style.transform = `translateY(calc(${1 - active} * var(--lyric-step)))`;
  lyricKey = key; renderedSnapshot = snapshot; lastLyricFrame = frame;
}

function renderMusic() {
  // 未配置或已停用时不占位；启用但暂时未播放仍保留音乐区域。
  const visible = !!musicSnapshot && (musicSnapshot.enabled === true || (musicSnapshot.enabled !== false && musicSnapshot.state !== 'offline'));
  applyMusicLayout(visible, musicSnapshot?.layout, musicSnapshot?.appleStyleEnabled);
  const frame = lyricFrame(musicSnapshot, (performance.now() - musicReceived) / 1000);
  if (musicSnapshot !== renderedSnapshot || !lastLyricFrame || frame.state !== lastLyricFrame.state) renderArtwork(musicSnapshot, frame);
  // 仅按已知来源选本地图标，切换播放器和断线时不残留上一来源的标识。
  const sourceLogo = musicNode('music-source-logo');
  const iconPath = musicSourceIcons.get(frame.source);
  if (iconPath && sourceLogo.getAttribute('src') !== iconPath) sourceLogo.setAttribute('src', iconPath);
  sourceLogo.hidden = !iconPath;
  const album = appleStyle && frame.source ? musicSnapshot.album : '';
  const artist = album ? [frame.artist, album].filter(Boolean).join(' — ') : frame.artist;
  const duration = appleStyle && Number.isFinite(frame.duration) ? '−' + musicTime(Math.ceil(frame.duration - frame.position)) : musicTime(frame.duration);
  const values = {'music-title':frame.title, 'music-artist':artist, 'music-source':frame.source || '音乐播放器',
    'music-elapsed':musicTime(frame.position), 'music-duration':duration};
  for (const [id, value] of Object.entries(values)) {
    const node = musicNode(id);
    // 歌词来自外部服务，只写文本；不重复改写同一句，减少屏幕闪动。
    if (node.textContent !== value) node.textContent = value;
  }
  // 无歌词也显示真实播放进度；断线清零，不能继续推演旧歌曲的位置。
  const progress = musicNode('music-progress');
  const total = frame.duration > 0 ? frame.duration : 1;
  const position = Number.isFinite(frame.position) ? frame.position : 0;
  // 播放中通常只有进度变化，避免逐帧重写总时长或暂停时重复触发绘制。
  if (progress.max !== total) progress.max = total;
  if (progress.value !== position) progress.value = position;
  const available = musicControlAllowed && Number.isFinite(frame.position) && !!musicSnapshot?.trackId;
  for (const action of ['previous', 'replay', 'toggle', 'next']) musicNode(`music-${action}`).disabled = musicControlBusy || !available;
  const notice = musicNode('music-control-result');
  // 仅明确的只读响应显示授权指引；连接失败不能冒充用户未授权。
  if (musicSnapshot?.controlAllowed === false) {
    if (notice.textContent !== musicControlMessage) notice.textContent = musicControlMessage;
  } else if (notice.textContent === musicControlMessage) notice.textContent = '';
  const toggle = musicNode('music-toggle'), playing = musicSnapshot?.playing === true;
  if (toggle.dataset.playing !== String(playing)) {
    toggle.dataset.playing = String(playing);
    toggle.setAttribute('aria-label', playing ? '暂停' : '播放');
    toggle.title = playing ? '暂停' : '播放';
  }
  renderLyrics(musicSnapshot, frame);
}

async function controlMusic(action) {
  if (!musicControlAllowed) { musicNode('music-control-result').textContent = musicControlMessage; return; }
  if (musicControlBusy || !musicSnapshot?.trackId || (performance.now() - musicReceived) / 1000 > 8) return;
  const token = localStorage.getItem('pairing-token');
  if (!token) return;
  musicControlBusy = true;
  musicNode('music-control-result').textContent = '';
  renderMusic();
  const controller = new AbortController(), timeout = setTimeout(() => controller.abort(), 12000);
  try {
    const response = await fetch('./api/music/control', {method:'POST',headers:{'Content-Type':'application/json','X-Pairing-Token':token},
      body:JSON.stringify({action,trackId:musicSnapshot.trackId}),signal:controller.signal});
    if (response.status === 401) { globalThis.invalidatePairing?.(); return; }
    if (response.status === 403) {
      musicControlAllowed = false; musicRevision++;
      if (musicSnapshot) musicSnapshot.controlAllowed = false;
      throw new Error('read-only');
    }
    if (!response.ok) throw new Error('unconfirmed');
    const result = await response.json();
    if (musicInvalidated) return;
    if (result.ok !== true) throw new Error('unconfirmed');
    musicNode('music-control-result').textContent = '';
    if (result.snapshot) {
      // 回执已经包含真实状态；旧轮询晚到时不能把暂停按钮和进度改回去。
      musicRevision++;
      musicSnapshot = result.snapshot;
      musicReceived = performance.now();
    } else await refreshMusic();
  } catch (error) {
    // 超时不自动重试，避免上一曲/下一曲在回执丢失时执行两次。
    musicNode('music-control-result').textContent = error.message === 'read-only' || !musicControlAllowed ? musicControlMessage : '未能确认操作，请检查播放器后重试';
  } finally { clearTimeout(timeout); musicControlBusy = false; renderMusic(); }
}
for (const action of ['previous', 'replay', 'next']) musicNode(`music-${action}`).onclick = () => controlMusic(action);
musicNode('music-toggle').onclick = () => controlMusic(musicSnapshot?.playing ? 'pause' : 'play');

async function refreshMusic() {
  if (musicBusy || document.hidden) return;
  const token = localStorage.getItem('pairing-token');
  if (!token) { musicSnapshot = null; musicControlAllowed = false; renderMusic(); return; }
  musicBusy = true;
  const started = performance.now(), revision = musicRevision;
  const controller = new AbortController(), timer = setTimeout(() => controller.abort(), 5000);
  try {
    const headers = {'X-Pairing-Token':token};
    if (artworkTrack) headers['X-Music-Artwork'] = artworkTrack;
    const response = await fetch('./api/music', {headers, cache:'no-store', signal:controller.signal});
    if (response.status === 401) { globalThis.invalidatePairing?.(); return; }
    if (!response.ok) throw new Error('music unavailable');
    const snapshot = await response.json();
    if (revision !== musicRevision) return;
    musicControlAllowed = snapshot.controlAllowed === true;
    musicSnapshot = snapshot;
    const received = performance.now();
    // 服务器进度在响应发出前计算；用半个往返耗时估计回程延迟，不依赖设备时钟一致。
    musicReceived = musicSnapshot.state === 'ready' && musicSnapshot.playing ? (started + received) / 2 : received;
  } catch {
    // 断线只清除歌曲信息，保留已同步的布局与开关，避免整页突然消失。
    if (revision === musicRevision) musicSnapshot = musicSnapshot ? {state:'offline', enabled:musicSnapshot.enabled, layout:musicSnapshot.layout, appleStyleEnabled:musicSnapshot.appleStyleEnabled} : null;
  } finally {
    clearTimeout(timer); musicBusy = false; renderMusic();
    // 直接恢复全屏时，任务可能先于音乐返回。首轮结束后，即使未启用音乐也要恢复看板提醒。
    const page = musicNode('music');
    if (page.getAttribute('aria-busy') === 'true') page.setAttribute('aria-busy', 'false');
  }
}

setInterval(refreshMusic, 1000);
function animateMusic() {
  // 按显示帧推进，避免 200ms 定时器把跨秒显示继续拖后；隐藏页面交给浏览器暂停。
  if (!document.hidden) renderMusic();
  requestAnimationFrame(animateMusic);
}
requestAnimationFrame(animateMusic);
document.addEventListener('visibilitychange', () => { if (!document.hidden) refreshMusic(); });
refreshMusic();

if (typeof window !== 'undefined') window.addEventListener('paired', () => refreshMusic());
if (typeof window !== 'undefined') window.addEventListener('resize', () => { lastLyricFrame = null; renderMusic(); });
if (typeof window !== 'undefined') window.addEventListener('pairing-invalid', () => {
  musicInvalidated = true; musicRevision++; musicSnapshot = null; musicControlAllowed = false;
  renderMusic();
});
