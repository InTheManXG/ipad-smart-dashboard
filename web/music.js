const musicNode = id => document.getElementById(id);
const lyricViewport = musicNode('lyric-viewport'), seekBar = musicNode('music-seek');
const skipButtons = [
  {button:musicNode('music-skip-back'), value:musicNode('music-skip-back-value'), label:'快退', direction:-1},
  {button:musicNode('music-skip-forward'), value:musicNode('music-skip-forward-value'), label:'快进', direction:1}
];
let displayedSkipSeconds = 0;
let browsingLyrics = false, followTimer, lyricPointer = null, seekPreview = null;
let lyricButtons = false;
let musicSnapshot = null, musicReceived = 0, musicBusy = false;
let lyricKey = '', renderedSnapshot = null, lastLyricFrame = null, lyricCenter = 0;
const lyricAnimations = [];
let musicControlBusy = false, musicRevision = 0;
let musicControlAllowed = false;
let musicInvalidated = false;
let musicLayoutKey = '';
let appleStyle = false, modernStyle = false, artworkTrack = '', artworkSource = '';
const musicControlMessage = globalThis.controlRequiredMessage;
// 来源由 Mac 上报，只能映射到看板自己的静态资源。
const musicSourceIcons = new Map([
  ['Apple Music', './apple-music.png'],
  ['QQ 音乐', './qq-music.png'],
  ['网易云音乐', './music-note.svg']
]);

// iPadOS 18 的 Canvas 2D 不一定支持 filter。只在小尺寸封面上分两次做高斯模糊，
// 透明边缘按预乘颜色计算，避免旋转后露出矩形黑边。
function blurArtwork(image, radius) {
  const {width, height, data} = image;
  const size = Math.ceil(radius * 3);
  const weights = Array.from({length:2 * size + 1}, (_, i) => Math.exp(-0.5 * ((i - size) / radius) ** 2));
  const total = weights.reduce((a, b) => a + b);
  const pixels = new Float32Array(data);
  for (let i = 0; i < pixels.length; i += 4) {
    for (let c = 0; c < 3; c++) pixels[i + c] *= pixels[i + 3] / 255;
  }
  function pass(input, output, step, length) {
    for (let i = 0; i < input.length; i += 4) {
      const pos = Math.floor(i / step) % length;
      for (let j = -Math.min(size, pos); j <= Math.min(size, length - pos - 1); j++) {
        const weight = weights[j + size] / total;
        for (let c = 0; c < 4; c++) output[i + c] += input[i + j * step + c] * weight;
      }
    }
  }
  const rows = new Float32Array(data.length);
  pass(pixels, rows, 4, width);
  pixels.fill(0);
  pass(rows, pixels, 4 * width, height);
  // 沿用原背景的两倍饱和度，写回 Canvas 时恢复独立的透明通道。
  for (let i = 0; i < pixels.length; i += 4) {
    const luma = .213 * pixels[i] + .715 * pixels[i+1] + .072 * pixels[i+2];
    const alpha = pixels[i+3];
    for (let c = 0; c < 3; c++) data[i+c] = alpha ? (2 * pixels[i+c] - luma) * 255 / alpha : 0;
    data[i+3] = alpha;
  }
}

function makeFullBackdrop(cover, width, height) {
  // 先按原来四分之一屏的比例裁切，额外降采样并给模糊留足三倍半径。
  const scale = Math.min(.25, 512 / Math.max(width, height));
  const w = Math.max(1, Math.round(width * scale / 4)), h = Math.max(1, Math.round(height * scale / 4));
  const radius = 24 * scale, pad = Math.ceil(radius * 3);
  const small = document.createElement('canvas');
  small.width = w + 2 * pad; small.height = h + 2 * pad;
  const ctx = small.getContext('2d');
  const zoom = Math.max(w / cover.naturalWidth, h / cover.naturalHeight);
  const sw = w / zoom, sh = h / zoom;
  ctx.drawImage(cover, (cover.naturalWidth - sw) / 2, (cover.naturalHeight - sh) / 2, sw, sh, pad, pad, w, h);
  const image = ctx.getImageData(0, 0, small.width, small.height);
  blurArtwork(image, radius);
  ctx.putImageData(image, 0, 0);

  // 连同旋转、暗化和底色一起画进一张不透明位图。播放时只缩放已完成的背景。
  const canvas = document.createElement('canvas');
  canvas.className = 'music-full-backdrop';
  canvas.setAttribute('aria-hidden', 'true');
  canvas.width = w * 4; canvas.height = h * 4;
  const output = canvas.getContext('2d', {alpha:false});
  output.fillStyle = '#191a1e';
  output.fillRect(0, 0, canvas.width, canvas.height);
  output.globalAlpha = cover.dataset.fallback === 'true' ? .26 : .47;
  output.translate(canvas.width / 2, canvas.height / 2);
  output.rotate(56 * Math.PI / 180);
  output.scale(5.6, 5.6);
  output.drawImage(small, -small.width / 2, -small.height / 2);
  return canvas;
}

let fullBackdrop = null, fadingBackdrop = null;
function syncFullBackdrop() {
  const panel = musicNode('music-panel'), cover = musicNode('music-cover');
  if (!appleStyle || musicNode('music').hidden || !artworkSource) {
    fullBackdrop?.canvas.remove();
    fadingBackdrop?.remove();
    fullBackdrop = fadingBackdrop = null;
    return;
  }
  if (!cover.complete || !cover.naturalWidth || !cover.naturalHeight) return;
  const width = panel.clientWidth, height = panel.clientHeight;
  if (!width || !height || (fullBackdrop?.src === artworkSource && fullBackdrop.width === width && fullBackdrop.height === height)) return;
  const previous = fullBackdrop?.canvas;
  fadingBackdrop?.remove();
  fadingBackdrop = null;
  let canvas;
  try {
    canvas = makeFullBackdrop(cover, width, height);
  } catch {
    // 画布内存不足或读取像素失败时保留纯深色底，不能影响播放和歌词。
    previous?.remove();
    fullBackdrop = null;
    return;
  }
  musicNode('music-backdrop').after(canvas);
  fullBackdrop = {canvas, src:artworkSource, width, height};
  if (!previous) return;
  if (!previous.animate || window.matchMedia('(prefers-reduced-motion: reduce)').matches) {
    previous.remove();
    return;
  }
  // 新背景先铺满底层，再淡出旧图。连续切歌最多同时保留两张小位图。
  fadingBackdrop = previous;
  const fade = previous.animate([{opacity:1}, {opacity:0}], {duration:320, easing:'ease-out', fill:'forwards'});
  // WebKit 在页面不可见时可能挂起动画，恢复时也要及时释放上一张背景。
  const timer = setTimeout(finish, 500);
  function finish() {
    clearTimeout(timer);
    previous.remove();
    if (fadingBackdrop === previous) fadingBackdrop = null;
  }
  fade.onfinish = fade.oncancel = finish;
}

function applyMusicLayout(visible, layout, enabled, modernEnabled) {
  const mode = ['priority', 'full'].includes(layout) ? layout : 'standard';
  const full = visible && mode === 'full';
  const priority = visible && mode === 'priority';
  appleStyle = (full || priority) && enabled === true;
  modernStyle = visible && layout === 'standard' && modernEnabled === true;
  const key = `${visible}:${mode}:${appleStyle}:${modernStyle}`;
  if (key === musicLayoutKey) return;
  musicLayoutKey = key;
  resetMusicGestures();
  lyricViewport.scrollTop = 0;
  lastLyricFrame = null;
  const home = musicNode('home'), page = musicNode('music'), panel = musicNode('music-panel');
  // 复用同一个播放器，切换布局时只应用各自保存的样式。
  panel.classList.toggle('modern-style', modernStyle);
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
  const showsArtwork = appleStyle || modernStyle;
  // 背景独立于同曲封面缓存。只换配色，不重排布局或打断正在浏览的歌词与进度拖动。
  musicNode('music-panel').classList.toggle('plain-background',
    showsArtwork && snapshot.layout !== 'full' && snapshot.backgroundEnabled !== true);
  const ready = showsArtwork && Number.isFinite(frame.position);
  const id = ready && /^[a-f0-9]{64}$/.test(snapshot.trackId) ? snapshot.trackId : '';
  const fallback = showsArtwork ? musicSourceIcons.get(frame.source) || './app-icon.png' : '';
  if (artworkTrack && id === artworkTrack) return syncFullBackdrop();
  // 快照不提供任意图片地址。只接受原生端生成的有界 JPEG，切歌和退出样式都立即清除旧图。
  const data = id && snapshot.artwork;
  const valid = typeof data === 'string' && data.length <= 196608 && /^\/9j\/[A-Za-z0-9+/]+={0,2}$/.test(data);
  const src = valid ? 'data:image/jpeg;base64,' + data : fallback;
  if (src === artworkSource) {
    // 同一张专辑切歌时图片可以相同，已缓存的曲目标识仍需前进。
    if (valid) artworkTrack = id;
    return syncFullBackdrop();
  }
  const cover = musicNode('music-cover'), background = musicNode('music-backdrop');
  function show(source, isCover) {
    artworkTrack = isCover ? id : '';
    artworkSource = source;
    background.dataset.fallback = cover.dataset.fallback = String(!isCover);
    cover.onload = syncFullBackdrop;
    cover.onerror = !source ? null : () => {
      if (artworkSource === source) show(isCover ? fallback : '', false);
    };
    for (const image of [cover, background]) {
      image.hidden = !source;
      if (source) image.setAttribute('src', source);
      else image.removeAttribute('src');
    }
    if (!source || !appleStyle || musicNode('music').hidden) syncFullBackdrop();
  }
  show(src, valid);
}

function keepCurrentLyrics(next) {
  // 只沿用同一首歌的有效时间轴。进度、权限与布局仍然取自这次快照。
  const previous = musicSnapshot;
  const hasLyrics = song => song.lyricsState === 'ready' && song.lines?.some(line => line.text.trim());
  if (next.state === 'ready' && previous?.state === 'ready' && /^[a-f0-9]{64}$/.test(next.trackId) &&
      next.trackId === previous.trackId && !hasLyrics(next) && hasLyrics(previous)) {
    return {...next, lyricsState:'ready', lines:previous.lines};
  }
  return next;
}

function lyricFrame(snapshot, elapsed, preview) {
  if (!snapshot || elapsed > 8 || snapshot.state === 'offline') return {title:'等待音乐连接', artist:'Mac 上的音乐同步暂未连接', state:'未连接', current:'♪'};
  if (snapshot.state === 'idle') return {title:'等待音乐响起', artist:'在 Mac 上播放音乐，歌词会出现在这里', state:'未播放', current:'♪'};
  if (snapshot.state !== 'ready') return {title:'暂时无法读取音乐', artist:'正在尝试恢复播放信息', state:'连接异常', current:'♪'};
  const position = preview ?? Math.min(snapshot.duration, snapshot.position + (snapshot.playing ? Math.max(0, elapsed) : 0));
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

function renderLyrics(snapshot, frame, interactive = false) {
  const track = musicNode('lyric-track');
  const timed = Number.isInteger(frame.index);
  let key = lyricKey;
  if (snapshot !== renderedSnapshot || !timed) {
    // 时长精度变化不能打断手动浏览。旧版没有曲目标识时才使用时长辅助区分。
    key = timed ? JSON.stringify([snapshot.trackId || snapshot.duration, snapshot.title, snapshot.artist, snapshot.source, snapshot.lines,
      snapshot.translationEnabled === true, snapshot.phoneticEnabled === true]) : frame.current;
  }
  const changed = key !== lyricKey;
  const active = timed ? frame.index + 1 : 0;
  if (changed) {
    stopBrowsing();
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
  // 复用原有歌词节点。前奏、间奏占位和超出本曲的时间戳没有可点播的歌词。
  const buttons = interactive && timed;
  if (changed || buttons !== lyricButtons) {
    lyricButtons = buttons;
    for (let i = 1; i < track.children.length; i++) {
      const line = track.children[i], item = snapshot.lines[i - 1];
      if (buttons && item.text.trim() && item.time >= 0 && item.time < snapshot.duration) {
        line.dataset.time = String(item.time);
        line.setAttribute('role', 'button');
        line.tabIndex = 0;
      } else if (line.dataset.time !== undefined) {
        delete line.dataset.time;
        line.removeAttribute('role');
        line.removeAttribute('tabindex');
      }
    }
  }
  // 同一首歌自然前进时移动现有歌词；切歌、跳转和断线立即定位，避免扫过无关句子。
  const smooth = !changed && timed && !seekPreview && lastLyricFrame &&
    frame.index >= lastLyricFrame.index && frame.index <= lastLyricFrame.index + 1 &&
    Math.abs(frame.position - lastLyricFrame.position) <= 2.5;
  const motionClass = smooth ? 'smooth' : '';
  if (track.className !== motionClass) track.className = motionClass;
  const activeChanged = active !== (Number.isInteger(lastLyricFrame?.index) ? lastLyricFrame.index + 1 : 0);
  const reposition = changed || activeChanged || !lastLyricFrame;
  let origins;
  if (reposition) {
    if (appleStyle && !browsingLyrics && smooth && activeChanged && snapshot.playing && frame.position - lastLyricFrame.position < .6) {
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
      if ((appleStyle && distance > 0 && distance <= 3) || (modernStyle && distance === 1)) line.dataset.distance = String(distance);
      else if (line.dataset.distance !== undefined) delete line.dataset.distance;
      if (!smooth && line.dataset.long !== undefined) delete line.dataset.long;
    }
    if (modernStyle) {
      // 只量可见的三句，用实际字宽识别长句。旋转或切换布局后按新宽度重算。
      const longLines = [];
      for (let i = Math.max(0, active - 1); i <= Math.min(track.children.length - 1, active + 1); i++) {
        const line = track.children[i], original = line.firstElementChild || line;
        if (!line.dataset.long && original.scrollWidth > original.clientWidth) longLines.push(line);
      }
      for (const line of longLines) line.dataset.long = 'true';
    }
  }
  if (appleStyle || modernStyle || track.dataset.details === 'true') {
    // 附加语言行高度各不相同，按真实位置居中，不能继续按固定行距滚动。
    if (reposition) {
      const current = track.children[active];
      const center = current.offsetTop + current.offsetHeight / 2;
      if (appleStyle) {
        // 使用同一条原生滚动轴，手动浏览时只更新高亮，不抢走滚动位置。
        track.style.transform = '';
        if (!browsingLyrics) lyricViewport.scrollTop = center;
      } else track.style.transform = `translateY(${-center}px)`;
      if (origins?.length) animateLyricRows(origins, center - lyricCenter, (snapshot.lines[active]?.time ?? Infinity) - frame.position);
      lyricCenter = center;
    }
  } else track.style.transform = `translateY(calc(${1 - active} * var(--lyric-step)))`;
  lyricKey = key; renderedSnapshot = snapshot; lastLyricFrame = frame;
}

function renderSkipButtons(interactive) {
  const seconds = interactive && [5, 15, 30].includes(musicSnapshot.skipSeconds) ? musicSnapshot.skipSeconds : 0;
  const disabled = !seconds || musicControlBusy || !!seekPreview;
  if (seconds !== displayedSkipSeconds) musicNode('music-panel').classList.toggle('has-skip', !!seconds);
  for (const {button, value, label} of skipButtons) {
    if (button.disabled !== disabled) button.disabled = disabled;
    if (button.hidden !== !seconds) button.hidden = !seconds;
    if (!seconds || seconds === displayedSkipSeconds) continue;
    value.textContent = String(seconds);
    value.dataset.seconds = value.textContent;
    button.title = `${label} ${seconds} 秒`;
    button.setAttribute('aria-label', button.title);
  }
  displayedSkipSeconds = seconds;
}

function renderMusic() {
  // 未配置或已停用时不占位；启用但暂时未播放仍保留音乐区域。
  const visible = !!musicSnapshot && (musicSnapshot.enabled === true || (musicSnapshot.enabled !== false && musicSnapshot.state !== 'offline'));
  applyMusicLayout(visible, musicSnapshot?.layout, musicSnapshot?.appleStyleEnabled, musicSnapshot?.modernStyleEnabled);
  const elapsed = (performance.now() - musicReceived) / 1000;
  const interactive = appleStyle && musicControlAllowed && musicSnapshot?.seekSupported === true &&
    musicSnapshot.state === 'ready' && !!musicSnapshot.trackId && musicSnapshot.duration > 0 && elapsed <= 8;
  if (seekPreview && (!interactive || seekPreview.trackId !== musicSnapshot.trackId)) clearSeek();
  renderSkipButtons(interactive);
  const frame = lyricFrame(musicSnapshot, elapsed, seekPreview?.position);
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
  if (seekBar.hidden !== !interactive) {
    seekBar.hidden = !interactive;
    progress.setAttribute('aria-hidden', String(interactive));
  }
  if (interactive) {
    const current = String(Math.floor(position));
    if (seekBar.getAttribute('aria-valuemax') !== String(total)) seekBar.setAttribute('aria-valuemax', String(total));
    if (seekBar.getAttribute('aria-valuenow') !== current) {
      seekBar.setAttribute('aria-valuenow', current);
      seekBar.setAttribute('aria-valuetext', musicTime(position));
    }
  }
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
  renderLyrics(musicSnapshot, frame, interactive);
}

async function controlMusic(action, position) {
  if (!musicControlAllowed) { musicNode('music-control-result').textContent = musicControlMessage; return; }
  if (musicControlBusy || !musicSnapshot?.trackId || (performance.now() - musicReceived) / 1000 > 8) return;
  const token = localStorage.getItem('pairing-token');
  if (!token) return;
  const before = musicSnapshot, trackId = before.trackId;
  if (action === 'seek' || action === 'seekPlay') {
    if (seekBar.hidden || !Number.isFinite(position) || position < 0 || position >= musicSnapshot.duration) return;
    stopBrowsing();
    seekPreview = {trackId, position};
    lastLyricFrame = null;
  }
  musicControlBusy = true;
  musicNode('music-control-result').textContent = '';
  renderMusic();
  const controller = new AbortController(), timeout = setTimeout(() => controller.abort(), 12000);
  try {
    const response = await fetch('./api/music/control', {method:'POST',headers:{'Content-Type':'application/json','X-Pairing-Token':token},
      body:JSON.stringify({action,trackId,position}),signal:controller.signal});
    if (response.status === 401) { globalThis.invalidatePairing?.(); return; }
    if (response.status === 403) {
      musicControlAllowed = false; musicRevision++;
      if (musicSnapshot) musicSnapshot.controlAllowed = false;
      throw new Error('read-only');
    }
    if (!response.ok) throw new Error('unconfirmed');
    const result = await response.json();
    if (musicInvalidated) return;
    // 切歌、断线或撤权后，迟到的定位回执不能把旧歌恢复到屏幕上。
    if (position !== undefined && (!seekPreview || result.snapshot?.trackId !== trackId)) return;
    if (result.ok !== true) throw new Error('unconfirmed');
    musicNode('music-control-result').textContent = '';
    if (result.snapshot) {
      let next = result.snapshot;
      if (musicSnapshot !== before) {
        // 操作期间已收到轮询。切歌、掉线或撤权后，迟到的回执不能恢复原曲。
        if (!musicControlAllowed || musicSnapshot?.state !== 'ready' || musicSnapshot.trackId !== trackId) return;
        if (action === 'pause' || action === 'play') {
          if (musicSnapshot.playing === next.playing) return;
          // 轮询仍在操作前的状态，只接收确认的播放变化，避免覆盖刚更新的歌词。
          next = {...musicSnapshot, playing:next.playing, position:next.position};
        } else if (position !== undefined || action === 'replay') {
          // 定位可能向前也可能向后，无法按进度判断先后，只读确认一次。
          await refreshMusic();
          return;
        }
      }
      // 回执已经包含真实状态；旧轮询晚到时不能把暂停按钮和进度改回去。
      musicRevision++;
      musicSnapshot = keepCurrentLyrics(next);
      musicReceived = performance.now();
    } else await refreshMusic();
  } catch (error) {
    // 超时不自动重试，避免上一曲/下一曲在回执丢失时执行两次。
    musicNode('music-control-result').textContent = error.message === 'read-only' || !musicControlAllowed ? musicControlMessage : '未能确认操作，请检查播放器后重试';
  } finally {
    clearTimeout(timeout);
    if (position !== undefined) clearSeek();
    musicControlBusy = false; renderMusic();
  }
}
for (const action of ['previous', 'replay', 'next']) musicNode(`music-${action}`).onclick = () => controlMusic(action);
musicNode('music-toggle').onclick = () => controlMusic(musicSnapshot?.playing ? 'pause' : 'play');
for (const {button, direction} of skipButtons) {
  button.onclick = () => {
    if (button.hidden || button.disabled || seekBar.hidden || seekPreview) return;
    // 播放中要按点击时的进度计算，不能从上一次轮询的旧位置起跳。沿用拖动定位以保留暂停状态。
    const elapsed = (performance.now() - musicReceived) / 1000;
    const {position} = lyricFrame(musicSnapshot, elapsed);
    if (Number.isFinite(position)) return controlMusic('seek', seekPosition(position + direction * displayedSkipSeconds));
  };
}

function stopBrowsing() {
  clearTimeout(followTimer);
  browsingLyrics = false;
  delete lyricViewport.dataset.browsing;
  lyricPointer = null;
}

function resumeLyricsLater() {
  clearTimeout(followTimer);
  if (!browsingLyrics || lyricPointer?.held) return;
  followTimer = setTimeout(() => {
    stopBrowsing();
    lastLyricFrame = null;
    renderMusic();
  }, 4000);
}

lyricViewport.onscroll = () => {
  if (!appleStyle || !Number.isInteger(lastLyricFrame?.index) || seekPreview) return;
  // 自动居中也会触发 scroll，允许浏览器把滚动位置取整。
  if (!browsingLyrics && Math.abs(lyricViewport.scrollTop - lyricCenter) <= 1) return;
  browsingLyrics = true;
  lyricViewport.dataset.browsing = 'true';
  for (const motion of lyricAnimations) motion.cancel();
  lyricAnimations.length = 0;
  resumeLyricsLater();
};
lyricViewport.onpointerdown = event => {
  if (!appleStyle || !event.isPrimary || event.button !== 0) return;
  clearTimeout(followTimer);
  lyricPointer = {id:event.pointerId, x:event.clientX, y:event.clientY, top:lyricViewport.scrollTop, held:true};
};
lyricViewport.onpointermove = event => {
  const p = lyricPointer;
  if (!p?.held || p.id !== event.pointerId) return;
  const dy = event.clientY - p.y;
  if (Math.max(Math.abs(event.clientX - p.x), Math.abs(dy)) >= 8) p.moved = true;
  // 触摸和触控板交给原生滚动，鼠标按住拖动时单独跟随。
  if (p.moved && event.pointerType === 'mouse') {
    lyricViewport.setPointerCapture(p.id);
    lyricViewport.scrollTop = p.top - dy;
  }
};
lyricViewport.onpointerup = lyricViewport.onpointercancel = event => {
  if (event.pointerId !== lyricPointer?.id) return;
  lyricPointer.held = false;
  if (event.type === 'pointercancel') lyricPointer.moved = true;
  resumeLyricsLater();
};
lyricViewport.onclick = event => {
  // 纵滑、横向翻页和浏览器取消的触摸不能触发松手后的合成点击。
  if (event.detail && lyricPointer?.moved) return;
  const line = event.target.closest('[data-time]');
  if (line && lyricButtons) controlMusic('seekPlay', Number(line.dataset.time));
};
lyricViewport.onkeydown = event => {
  if (!['Enter', ' '].includes(event.key) || event.target.dataset.time === undefined) return;
  event.preventDefault();
  if (!event.repeat) event.target.click();
};

function clearSeek() {
  seekPreview = null;
  delete seekBar.dataset.dragging;
}
function resetMusicGestures() {
  stopBrowsing();
  clearSeek();
}
function seekPosition(value) {
  // 拖到最右侧也保留最后一小段，避免把定位误当成自然结束而切歌。
  return Math.max(0, Math.min(musicSnapshot.duration - .25, value));
}
function previewSeek(event) {
  const drag = seekPreview;
  if (!drag || drag.pointerId !== event.pointerId) return;
  const fraction = Math.max(0, Math.min(1, (event.clientX - drag.left) / drag.width));
  drag.position = seekPosition(fraction * musicSnapshot.duration);
  seekBar.style.setProperty('--seek-percent', fraction * 100 + '%');
  renderMusic();
}
seekBar.onpointerdown = event => {
  if (seekBar.hidden || musicControlBusy || !event.isPrimary || event.button !== 0) return;
  const {left, width} = seekBar.getBoundingClientRect();
  if (!width) return;
  stopBrowsing();
  seekBar.setPointerCapture(event.pointerId);
  seekBar.dataset.dragging = 'true';
  seekPreview = {trackId:musicSnapshot.trackId, pointerId:event.pointerId, left, width};
  previewSeek(event);
};
seekBar.onpointermove = previewSeek;
seekBar.onpointerup = event => {
  if (event.pointerId !== seekPreview?.pointerId) return;
  previewSeek(event);
  if (!seekPreview) return;
  const {position} = seekPreview;
  clearSeek();
  controlMusic('seek', position);
};
seekBar.onpointercancel = seekBar.onlostpointercapture = event => {
  if (event.pointerId !== seekPreview?.pointerId) return;
  clearSeek();
  renderMusic();
};
seekBar.onkeydown = event => {
  if (seekBar.hidden || seekPreview) return;
  const position = lastLyricFrame.position;
  const target = {ArrowLeft:position - 5, ArrowDown:position - 5, ArrowRight:position + 5, ArrowUp:position + 5,
    Home:0, End:musicSnapshot.duration}[event.key];
  if (!Number.isFinite(target)) return;
  event.preventDefault();
  controlMusic('seek', seekPosition(target));
};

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
    musicSnapshot = keepCurrentLyrics(snapshot);
    const received = performance.now();
    // 服务器进度在响应发出前计算；用半个往返耗时估计回程延迟，不依赖设备时钟一致。
    musicReceived = musicSnapshot.state === 'ready' && musicSnapshot.playing ? (started + received) / 2 : received;
  } catch {
    // 断线只清除歌曲信息，保留已同步的布局与开关，避免整页突然消失。
    if (revision === musicRevision) musicSnapshot = musicSnapshot ? {state:'offline', enabled:musicSnapshot.enabled, layout:musicSnapshot.layout,
      appleStyleEnabled:musicSnapshot.appleStyleEnabled, modernStyleEnabled:musicSnapshot.modernStyleEnabled,
      backgroundEnabled:musicSnapshot.backgroundEnabled} : null;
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
document.addEventListener('visibilitychange', () => {
  if (document.hidden) { resetMusicGestures(); lastLyricFrame = null; }
  else refreshMusic();
});
refreshMusic();

if (typeof window !== 'undefined') window.addEventListener('paired', () => refreshMusic());
if (typeof window !== 'undefined') window.addEventListener('resize', () => { resetMusicGestures(); lastLyricFrame = null; renderMusic(); });
if (typeof window !== 'undefined') window.addEventListener('pairing-invalid', () => {
  musicInvalidated = true; musicRevision++; musicSnapshot = null; musicControlAllowed = false;
  renderMusic();
});
