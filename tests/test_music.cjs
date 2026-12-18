// 覆盖暂停、拖动、前奏、间奏和断线，不依赖真实播放器。
const vm = require('node:vm');
const fs = require('node:fs');
const assert = require('node:assert/strict');
const nodes = new Map();
const permissionMessage = '控制台尚未允许此网页控制 Mac，请在 Mac「iPad 控制台 → 连接与配对」中开启「允许控制此 Mac」。';
const node = () => ({textContent:'',className:'',classList:{toggle(name,on){this[name]=on;}},style:{},dataset:{},children:[],offsetTop:0,offsetHeight:32,getAttribute(name){return this[name] ?? null;},setAttribute(name,value){this[name]=value;this.attributeWrites=(this.attributeWrites||0)+1;},removeAttribute(name){delete this[name];},replaceChildren(...children){this.children=children;},append(child){if(child.parentElement)child.parentElement.children=child.parentElement.children.filter(item=>item!==child);child.parentElement=this;this.children.push(child);}});
const layoutEvents = [], windowEvents = new Map();
const context = vm.createContext({document:{hidden:false,addEventListener(){},createElement:node,getElementById(id){if(!nodes.has(id))nodes.set(id,node());return nodes.get(id);}},window:{addEventListener(name,handler){windowEvents.set(name,handler);},dispatchEvent(event){layoutEvents.push(event.type);}},Event,sessionStorage:{getItem(){return '';}},localStorage:{getItem(){return '';},setItem(){},removeItem(){}},performance:{now(){return 0;}},setInterval(){},requestAnimationFrame(){},setTimeout,clearTimeout,AbortController});
context.controlRequiredMessage = permissionMessage;
vm.runInContext(fs.readFileSync('web/music.js','utf8'),context);
for (const [snapshot, visible] of [[null,false],[{state:'offline',enabled:false},false],[{state:'idle',enabled:true},true],[{state:'offline',enabled:true},true],[{state:'unavailable',enabled:true},true],[{state:'idle'},true]]) {
  context.visibilitySnapshot = snapshot;
  vm.runInContext('musicSnapshot = visibilitySnapshot; renderMusic()', context);
  assert.equal(nodes.get('music-panel').hidden, !visible, '按启用状态控制整个音乐区域');
  assert.equal(nodes.get('home').classList['music-hidden'], !visible, '停用时任务扩展布局');
}
for (const [layout, parent, priority, full] of [['standard','home',false,false],['priority','home',true,false],['full','music',false,true],['unknown','home',false,false]]) {
  context.visibilitySnapshot = {state:'idle',enabled:true,layout};
  vm.runInContext('musicSnapshot = visibilitySnapshot; renderMusic()',context);
  assert.equal(nodes.get('music-panel').parentElement,nodes.get(parent),'切换布局复用同一播放器');
  assert.equal(nodes.get('home').classList['music-priority'],priority);
  assert.equal(nodes.get('home').classList['music-full'],full);
  assert.equal(nodes.get('music').hidden,!full,'独立音乐页仅在全屏音乐模式出现');
  const count=layoutEvents.length;
  vm.runInContext('renderMusic(); renderMusic()',context);
  assert.equal(layoutEvents.length,count,'逐帧歌词渲染不能反复重排分页');
}
context.visibilitySnapshot={state:'offline',enabled:false,layout:'full'};
vm.runInContext('musicSnapshot = visibilitySnapshot; renderMusic()',context);
assert.equal(nodes.get('music').hidden,true,'关闭音乐时移除独立音乐页');
assert.equal(nodes.get('home').classList['music-hidden'],true);
const frame = (snapshot, elapsed = 0) => context.lyricFrame(snapshot, elapsed);
const song = {state:'ready',enabled:true,layout:'full',trackId:'a'.repeat(64),title:'歌',artist:'歌手',source:'网易云音乐',position:0,duration:100,playing:true,lyricsState:'ready',lines:[{time:2,text:'第一句'},{time:5,text:'第二句'},{time:8,text:''},{time:12,text:'第三句'}]};
// 旧配置仍使用原页面。切换全屏样式时同一播放器和歌词节点必须保留，不需要重新配对。
{
  const show = snapshot => {
    context.sample = snapshot;
    vm.runInContext('musicSnapshot = sample; renderMusic()',context);
  };
  const styled = {...song,appleStyleEnabled:true,position:5,album:'专辑',artwork:'/9j/AA=='};
  show(song);
  const active = nodes.get('lyric-track').children[2], panel = nodes.get('music-panel');
  assert.equal(nodes.get('music').classList['apple-style'],false);
  show(styled);
  const cover = nodes.get('music-cover'), backdrop = nodes.get('music-backdrop');
  assert.equal(panel.classList['plain-background'],false,'全屏音乐保留原有背景');
  for (const image of [cover,backdrop]) image.removeAttribute = function(name){ delete this[name]; };
  assert.equal(nodes.get('music').classList['apple-style'],true);
  assert.equal(nodes.get('music-artist').textContent,'歌手 — 专辑');
  assert.equal(nodes.get('music-duration').textContent,'−1:35');
  assert.equal(nodes.get('music-duration')['aria-label'],'剩余时间');
  assert.equal(cover.src,'data:image/jpeg;base64,/9j/AA==');
  assert.equal(backdrop.src,cover.src);
  assert.equal(active,nodes.get('lyric-track').children[2]);
  assert.equal(nodes.get('lyric-track').children[1].dataset.distance,'1');
  assert.equal(nodes.get('lyric-viewport').scrollTop,16,'仅原文也按真实行高定位');
  const writes = cover.attributeWrites;
  show({...styled,artwork:undefined});
  assert.equal(cover.attributeWrites,writes,'已缓存封面不随心跳重复设置');
  show({...styled,layout:'priority',artwork:undefined});
  assert.equal(nodes.get('home').classList['apple-style'],true);
  assert.equal(nodes.get('home').classList['music-priority'],true);
  assert.equal(nodes.get('home').classList['music-hidden'],false);
  assert.equal(nodes.get('music').hidden,true,'音乐优先不能额外占用一个整页');
  assert.equal(nodes.get('music').classList['apple-style'],false);
  assert.equal(panel.parentElement,nodes.get('home'));
  assert.equal(cover.attributeWrites,writes,'布局切换复用现有封面');
  assert.equal(panel.classList['plain-background'],true,'音乐优先未传开关时默认白底');
  const priorityEvents = layoutEvents.length;
  show({...styled,layout:'priority',backgroundEnabled:true,artwork:undefined});
  assert.equal(panel.classList['plain-background'],false);
  show({...styled,layout:'priority',backgroundEnabled:false,artwork:undefined});
  assert.equal(panel.classList['plain-background'],true);
  assert.equal(cover.attributeWrites,writes,'同曲切换背景不重新设置封面');
  assert.equal(layoutEvents.length,priorityEvents,'切换背景不能触发布局重置');
  assert.equal(active,nodes.get('lyric-track').children[2],'复用原文和附加歌词');
  assert.equal(nodes.get('music-artist').textContent,'歌手 — 专辑');
  show({...styled,layout:'priority',appleStyleEnabled:false});
  assert.equal(cover.hidden,true);
  assert.equal(nodes.get('home').classList['apple-style'],false);
  show({...styled,layout:'priority'});
  assert.equal(cover.src,'data:image/jpeg;base64,/9j/AA==','音乐优先可独立开启专辑封面');
  show(styled);
  assert.equal(nodes.get('home').classList['apple-style'],false,'回到全屏后首页恢复任务布局');
  assert.equal(nodes.get('music').classList['apple-style'],true);
  show({...styled,trackId:'b'.repeat(64),artwork:'https://untrusted.invalid/img.jpg'});
  assert.equal(cover.src,'./music-note.svg','切歌和非法地址均不保留旧图');
  show({...styled,state:'offline'});
  assert.equal(cover.src,'./app-icon.png');
  // 切换标准样式只改变布局和封面。即便上游误带定位能力，标准控制栏也不能扩展。
  const modern = {...styled,layout:'standard',modernStyleEnabled:true,seekSupported:true,skipSeconds:15};
  show(modern);
  assert.equal(panel.classList['modern-style'],true);
  assert.equal(panel.classList['plain-background'],true,'现代样式未传开关时默认白底');
  show({...modern,backgroundEnabled:true,artwork:undefined});
  assert.equal(panel.classList['plain-background'],false,'现代样式可以单独恢复专辑背景');
  show({...modern,backgroundEnabled:'true'});
  assert.equal(panel.classList['plain-background'],true,'只接受明确的布尔开关');
  assert.equal(nodes.get('lyric-track').children[1].dataset.distance,'1');
  assert.equal(nodes.get('lyric-track').children[3].dataset.distance,'1');
  assert.equal(nodes.get('lyric-track').children[4].dataset.distance,undefined);
  assert.equal(nodes.get('music-artist').textContent,'歌手');
  assert.equal(nodes.get('music-duration').textContent,'1:40');
  assert.equal(nodes.get('music-source').textContent,'网易云音乐');
  assert.equal(nodes.get('music-seek').hidden,true);
  assert.equal(nodes.get('music-skip-back').hidden,true);
  assert.equal(cover.src,'data:image/jpeg;base64,/9j/AA==');
  assert.equal(backdrop.src,cover.src);
  show({...modern,artwork:undefined,position:5.1});
  assert.equal(cover.src,'data:image/jpeg;base64,/9j/AA==','同曲省略图片时不闪烁');
  const modernLine = nodes.get('lyric-track').children[2];
  modernLine.clientWidth = 320; modernLine.scrollWidth = 400;
  windowEvents.get('resize')();
  assert.equal(modernLine.dataset.long,'true','旋转后按新宽度调整长句');
  modernLine.clientWidth = 500;
  windowEvents.get('resize')();
  assert.equal(modernLine.dataset.long,undefined,'恢复宽屏后还原字号');
  show({...modern,trackId:'c'.repeat(64),artwork:undefined});
  assert.equal(cover.src,'./music-note.svg','现代样式缺少封面时显示当前来源');
  show({...modern,modernStyleEnabled:false});
  assert.equal(panel.classList['plain-background'],false,'切回简洁清理配色');
  assert.equal(panel.classList['modern-style'],false);
  assert.equal(cover.src,undefined,'切回简洁不留封面');
  for (const layout of ['full','priority','standard']) {
    show({...styled,layout,appleStyleEnabled:layout==='standard',modernStyleEnabled:layout!=='standard'});
    assert.equal(panel.classList['modern-style'],false);
    assert.equal(nodes.get('music').classList['apple-style'],false);
    assert.equal(nodes.get('home').classList['apple-style'],false);
    assert.equal(nodes.get('music-panel'),panel);
    assert.equal(nodes.get('music-duration').textContent,'1:40');
    assert.equal(nodes.get('music-artist').textContent,'歌手');
    assert.equal(cover.hidden,true);
    assert.equal(backdrop.src,undefined);
    assert.equal(nodes.get('lyric-track').children[1].dataset.distance,undefined);
  }
  show(styled);
  show(null);
  assert.equal(cover.src,undefined,'取消配对必须移除图片数据');
}
// 只有全屏 Apple Music 才把封面合成静态背景。模拟异步图片加载、切歌和旋转。
{
  const panel = nodes.get('music-panel'), cover = nodes.get('music-cover'), backdrop = nodes.get('music-backdrop');
  const canvases = new Set(), fades = [];
  const create = context.document.createElement, match = context.window.matchMedia;
  const styled = {...song, appleStyleEnabled:true, artwork:'/9j/AA=='};
  const show = snapshot => {
    context.sample = snapshot;
    vm.runInContext('musicSnapshot = sample; renderMusic()',context);
  };
  Object.assign(panel,{clientWidth:1080,clientHeight:810});
  Object.assign(cover,{complete:false,naturalWidth:640,naturalHeight:640});
  backdrop.after = layer => canvases.add(layer);
  context.window.matchMedia = () => ({matches:false});
  context.document.createElement = name => name === 'canvas' ? {
    ...node(),remove(){canvases.delete(this);},animate(){const fade={}; fades.push(fade); return fade;},
    getContext(){return {drawImage(){},getImageData(x,y,width,height){return {width,height,data:new Uint8ClampedArray(width*height*4)};},
      putImageData(){},fillRect(){},translate(){},rotate(){},scale(){}};}
  } : create(name);
  show(styled);
  assert.equal(canvases.size,0,'封面未就绪不能画进背景');
  cover.complete = true; cover.onload();
  const [first] = canvases;
  assert.deepEqual([first.width,first.height],[272,204]);
  show({...styled,position:5,artwork:undefined});
  show({...styled,trackId:'b'.repeat(64)});
  assert.deepEqual([...canvases],[first],'进度更新、心跳和同专辑切歌复用已有背景');
  cover.complete = false;
  show({...styled,trackId:'c'.repeat(64),artwork:'/9j/AQ=='});
  assert.deepEqual([...canvases],[first],'新封面加载前保留已渲染的背景');
  cover.complete = true; cover.onload();
  assert.equal(canvases.size,2,'换图时先画新背景再淡出原背景');
  Object.assign(panel,{clientWidth:810,clientHeight:1080});
  windowEvents.get('resize')();
  assert.equal(canvases.size,2,'连续更换背景时最多保留两层');
  fades[0].onfinish();
  assert.equal(canvases.size,2,'过期动画不能清除当前过渡');
  fades[1].onfinish();
  assert.deepEqual([...canvases].map(c=>[c.width,c.height]),[[204,272]]);
  show({...styled,layout:'priority'});
  cover.onload();
  assert.equal(canvases.size,0,'离开全屏后迟到的加载事件不应影响音乐优先');
  show(styled);
  assert.equal(canvases.size,1,'同一封面重新进入全屏时生成背景');
  show(null);
  assert.equal(canvases.size,0,'配对取消时清理封面和背景');
  context.document.createElement = create;
  context.window.matchMedia = match;
  delete backdrop.after;
  delete cover.complete;
  // 单像素红色脉冲应向两轴均匀扩散，透明边缘保留原色，不得出现黑边。
  const data = new Uint8ClampedArray(9*9*4);
  data[40*4] = data[40*4+3] = 255;
  context.blurArtwork({data,width:9,height:9},1);
  assert.equal(data[41*4],255);
  assert.ok(data[40*4+3]>data[41*4+3] && data[41*4+3]>0);
  assert.equal(data[41*4+3],data[49*4+3]);
}
// 用不同的行高模拟原文、双语和换行歌词，核对换句时的起点、次序和中断行为。
{
  const track = nodes.get('lyric-track'), motions = [];
  const lines = Array.from({length:16}, (_, i) => ({time:i * 2, text:'原文' + i, phonetic:'注音'}));
  lines[12].time = 22.4;
  const styled = {...song,lines,appleStyleEnabled:true,phoneticEnabled:true};
  const draw = (position, options={}) => {
    const value = {...styled,position,...options};
    context.renderLyrics(value,frame(value));
  };
  let reduced = false;
  context.window.matchMedia = () => ({matches:reduced});
  context.applyMusicLayout(true,'full',true);
  draw(7.9);
  let top = 0, measured = 0;
  for (const line of track.children) {
    line.offsetTop = top;
    line.offsetHeight = top % 3 === 0 ? 88 : 104;
    top += line.offsetHeight;
    line.getBoundingClientRect = () => {
      measured++;
      return {top:line.offsetTop - nodes.get('lyric-viewport').scrollTop + (line.movingOffset || 0)};
    };
    line.animate = (keys,options) => {
      const task = {line,keys,options,playState:'finished',cancel(){this.cancelled=true;line.movingOffset=0;}};
      motions.push(task);
      return task;
    };
  }
  draw(4); draw(7.9); draw(8.01);
  assert.equal(motions.length,8,'只移动前后两帧可见的歌词行');
  const current = motions.find(m => m.line === track.children[5]);
  const delta = (track.children[4].offsetHeight + track.children[5].offsetHeight) / 2;
  assert.equal(current.keys[0].transform,`translateY(${delta}px)`,'从原来的显示位置衔接');
  assert.equal(current.line.children.length,2,'原文和发音同一组移动');
  assert.equal(current.options.delay,0,'高亮与当前句位移同时开始');
  assert.equal(measured,0,'上一句已落稳时不逐行读取屏幕坐标');
  assert.ok(motions[2].options.duration < motions[3].options.duration && motions[3].options.duration < current.options.duration,'上方歌词依次提前落位');
  assert.deepEqual(motions.slice(4).map(m=>m.options.delay),[0,50,100,150],'当前句下方逐行跟随');
  assert.equal(current.options.fill,'backwards','延迟期间保持起点');
  assert.equal(track.children[1].dataset.distance,undefined,'离开可见范围的行释放模糊层');
  assert.equal(track.children[8].dataset.distance,'3','进入可见范围的行接上模糊层');
  draw(8.02);
  assert.equal(motions.length,8,'轮询不重启动画');
  assert.ok(!current.cancelled);
  // 进度在句尾提前对齐到下一句，正在移动的行接着当前位置走，不能突然退回。
  draw(9.92);
  current.playState = 'running';
  current.line.movingOffset = 13;
  draw(10.01);
  const resumed = motions.slice(8).find(m=>m.line===current.line);
  const nextDelta = (track.children[5].offsetHeight + track.children[6].offsetHeight) / 2;
  assert.equal(resumed.keys[0].transform,`translateY(${nextDelta+13}px)`,'被打断时从屏幕上的位置续接');
  assert.equal(motions.length,16);
  draw(16);
  assert.ok(motions.every(m=>m.cancelled),'跳转时取消未结束的动画');
  reduced = true;
  draw(17.9); draw(18.01);
  assert.equal(motions.length,16,'减少动态效果时直接定位');
  reduced = false;
  draw(19.9); draw(20.01,{playing:false});
  assert.equal(motions.length,16,'暂停拖动时直接定位');
  motions.length = 0;
  draw(21.9); draw(22.01);
  assert.ok(motions.length>0 && motions.every(m=>m.options.duration + m.options.delay <= 390.01),'密集短句在下次换句前落稳');
  context.applyMusicLayout(true,'full',false);
  draw(22.02,{appleStyleEnabled:false});
  assert.ok(motions.every(m=>m.cancelled),'切换回原布局不能残留逐行位移');
}
assert.equal(frame(song).current,'前奏');
assert.equal(frame(song,3).current,'第一句');
assert.equal(frame(song,5).current,'第二句');
assert.equal(frame({...song,controlAllowed:true,position:8}).current,'间奏');
assert.equal(frame({...song,controlAllowed:true,position:12}).current,'第三句');
assert.equal(frame({...song,controlAllowed:true,position:2,playing:false},6).current,'第一句');
assert.equal(frame(song,9).state,'未连接');
assert.equal(frame({...song,lyricsState:'missing'}).current,'暂无匹配的时间轴歌词');
assert.equal(frame({...song,state:'idle'}).current,'♪');
assert.equal(frame({...song,controlAllowed:true,position:5}).previous,'第一句');
assert.equal(frame({...song,controlAllowed:true,position:2}).next,'第二句');
assert.equal(context.musicTime(65.9),'1:05');
assert.equal(context.musicTime(3600),'60:00');
assert.equal(context.musicTime(undefined),'--:--');
assert.equal(context.musicTime(-1),'--:--');
assert.equal(frame({...song,controlAllowed:true,position:99},5).position,100);
assert.equal(frame({...song,controlAllowed:true,position:25,playing:false},5).position,25);
assert.equal(frame({...song,lyricsState:'missing',position:25},1).position,26);
assert.equal(frame(song,9).position,undefined);
context.testSong = {...song,lyricsState:'missing',position:25};
vm.runInContext('musicSnapshot = testSong; renderMusic()',context);
assert.equal(nodes.get('music-progress').value,25);
assert.equal(nodes.get('music-progress').max,100);
assert.equal(nodes.get('music-elapsed').textContent,'0:25');
assert.equal(nodes.get('music-duration').textContent,'1:40');
assert.equal(nodes.get('music-source').textContent,'网易云音乐');
assert.equal(nodes.get('music-source-logo').hidden,false);
assert.equal(nodes.get('music-source-logo').src,'./music-note.svg');
context.testSong = {...song,source:'QQ 音乐'};
vm.runInContext('musicSnapshot = testSong; renderMusic()',context);
assert.equal(nodes.get('music-source-logo').hidden,false,'QQ 音乐显示来源图标');
assert.equal(nodes.get('music-source-logo').src,'./qq-music.png');
context.testSong = {...song,source:'Apple Music',position:5.4,playing:false};
vm.runInContext('musicSnapshot = testSong; renderMusic()',context);
assert.equal(nodes.get('music-source').textContent,'Apple Music');
assert.equal(nodes.get('music-source-logo').hidden,false,'Apple Music 暂停时保留图标');
assert.equal(nodes.get('music-source-logo').src,'./apple-music.png');
assert.equal(nodes.get('music-progress').value,5.4);
{
  // 相同进度的暂停帧只需保留现有控件，不能反复写入触发 WebKit 重绘。
  const progress = nodes.get('music-progress');
  const snapshot = {max:progress.max,value:progress.value};
  const writes = [];
  for (const key of Object.keys(snapshot)) {
    Object.defineProperty(progress,key,{configurable:true,get:()=>snapshot[key],set:value=>{writes.push(key);snapshot[key]=value;}});
  }
  vm.runInContext('renderMusic(); renderMusic()',context);
  assert.deepEqual(writes,[]);
  vm.runInContext('musicSnapshot = {...testSong, position:5.6}; renderMusic()',context);
  assert.deepEqual(writes,['value'],'进度更新不重写总时长');
  for (const key of Object.keys(snapshot)) Object.defineProperty(progress,key,{value:snapshot[key],writable:true});
}
assert.equal(nodes.get('lyric-track').children[2].className,'lyric-line active','Apple Music 按歌曲进度定位歌词');
const iconWrites = nodes.get('music-source-logo').attributeWrites;
vm.runInContext('renderMusic(); renderMusic()',context);
assert.equal(nodes.get('music-source-logo').attributeWrites,iconWrites,'逐帧渲染不重复设置图标地址');
vm.runInContext('musicSnapshot = {...testSong, state:"offline"}; renderMusic()',context);
assert.equal(nodes.get('music-source-logo').hidden,true,'断线时隐藏 Apple Music 图标');
assert.equal(nodes.get('music-source').textContent,'音乐播放器');
context.testSong = song;
vm.runInContext('musicSnapshot = testSong; renderMusic()',context);
assert.equal(nodes.get('music-source-logo').src,'./music-note.svg','切回网易云时同步恢复其来源图标');
context.testSong = {...song,source:'未知播放器'};
vm.runInContext('musicSnapshot = testSong; renderMusic()',context);
assert.equal(nodes.get('music-source-logo').hidden,true,'未知来源不保留其他播放器图标');
vm.runInContext('musicSnapshot = null; renderMusic()',context);
assert.equal(nodes.get('music-source-logo').hidden,true);
assert.equal(nodes.get('music-progress').value,0);
assert.equal(nodes.get('music-elapsed').textContent,'--:--');
assert.equal(nodes.get('music-duration').textContent,'--:--');
const draw = position => context.renderLyrics(song,frame({...song,position}));
draw(4.9);
const track = nodes.get('lyric-track'), first = track.children[1];
draw(5.1);
assert.equal(track.className,'smooth');
assert.equal(track.children[1],first);
assert.equal(track.children[2].className,'lyric-line active');
assert.equal(track.style.transform,'translateY(calc(-1 * var(--lyric-step)))');
context.renderLyrics({...song},frame({...song,controlAllowed:true,position:5.2}));
assert.equal(track.children[1],first, '轮询不能重建歌词节点');
draw(12);
assert.equal(track.className,'','拖动跳过多行时直接定位');
draw(2);
assert.equal(track.className,'','向后拖动直接定位');
context.renderLyrics({...song,controlAllowed:true,title:'新歌'},frame({...song,controlAllowed:true,title:'新歌',position:2}));
assert.equal(track.className,'');
assert.notEqual(track.children[1],first);
context.renderLyrics(null,frame(null));
assert.equal(track.children.length,1);
assert.equal(track.children[0].textContent,'♪');
// 翻译和注音由 Mac 分别控制，只展示数据源已有内容，外部文字不能成为 HTML。
const languageSong = {...song,title:'语言显示测试',lines:[
  {time:2,text:'Original lyric',translation:'中文翻译',phonetic:'fəˈnetɪk'},
  {time:5,text:'No extra line',translation:' ',phonetic:''},
  {time:8,text:'Safe text',translation:'<img src=x onerror=alert(1)>',phonetic:'注音内容'}
]};
for (const [translationEnabled,phoneticEnabled,expected] of [
  [false,false,[]], [true,false,['中文翻译']], [false,true,['fəˈnetɪk']], [true,true,['中文翻译','fəˈnetɪk']]
]) {
  const snapshot = {...languageSong,translationEnabled,phoneticEnabled};
  context.renderLyrics(snapshot,frame({...snapshot,position:2}));
  const line = track.children[1];
  assert.equal(line.children.length,expected.length ? expected.length + 1 : 0,'翻译和注音分别开关');
  if (expected.length) {
    assert.equal(line.children[0].textContent,'Original lyric','原文保留在第一行');
    assert.deepEqual(Array.from(line.children).slice(1).map(item=>item.textContent),expected);
  } else assert.equal(line.textContent,'Original lyric','关闭附加语言恢复原文布局');
  assert.equal(track.children[2].children.length,0,'没有对应内容不创建空行');
  assert.equal(track.children[2].textContent,'No extra line');
}
const languageSnapshot = {...languageSong,translationEnabled:true,phoneticEnabled:true,position:5.1};
context.renderLyrics(languageSnapshot,frame({...languageSnapshot,position:8}));
assert.equal(track.children[3].children[1].textContent,'<img src=x onerror=alert(1)>','翻译作为纯文本渲染');
assert.equal(track.children[3].children[1].innerHTML,undefined);
context.renderLyrics({...song,translationEnabled:true,phoneticEnabled:true},frame({...song,position:2}));
assert.equal(track.dataset.details,'false','整首歌没有附加语言时保留原有行距');
context.testSong = languageSnapshot;
vm.runInContext('musicSnapshot = testSong; musicReceived = performance.now(); renderMusic()',context);
const languageLine = track.children[2];
languageLine.offsetTop = 116; languageLine.offsetHeight = 32;
windowEvents.get('resize')();
assert.equal(track.style.transform,'translateY(-132px)','混合行高按当前歌词的真实位置居中');
languageLine.offsetTop = 210; languageLine.offsetHeight = 64;
vm.runInContext('renderMusic()',context);
assert.equal(track.style.transform,'translateY(-132px)','逐帧播放无需重新测量未变化的行');
windowEvents.get('resize')();
assert.equal(track.style.transform,'translateY(-242px)','窗口变化后重新测量附加歌词行高');
assert.equal(track.children[2],languageLine,'窗口变化不重建歌词节点');
for (const [layout,offset] of [['standard',280],['priority',360],['full',440]]) {
  languageLine.offsetTop = offset;
  context.testSong = {...languageSnapshot,layout};
  vm.runInContext('musicSnapshot = testSong; renderMusic()',context);
  assert.equal(track.style.transform,`translateY(${-offset - 32}px)`,'切换布局后重新居中多行歌词');
  assert.equal(track.children[2],languageLine,'切换布局复用同一首歌的节点');
}
(async () => {
  let now = 1000;
  context.performance.now = () => now;
  context.localStorage.getItem = () => 'test-only';
  // Apple Music 对同一首歌给出过两种时长精度。重新查词时不能清空正在浏览的歌词。
  {
    const current = {...song,source:'Apple Music',duration:214.533,position:2,controlAllowed:true,appleStyleEnabled:true,seekSupported:true};
    const missing = {...current,position:5,lyricsState:'missing',lines:[]};
    const next = {...current,trackId:'b'.repeat(64),title:'另一首',lines:[{time:1,text:'另一首的歌词'}]};
    const viewport = nodes.get('lyric-viewport');
    let response, finish;
    context.fetch = async url => url.endsWith('/control') ? new Promise(resolve=>{finish=resolve;}) : {ok:true,json:async()=>response};
    async function poll(value) { response = value; await context.refreshMusic(); }
    await poll(current);
    const firstLine = track.children[1];
    viewport.scrollTop = 360; viewport.onscroll();
    const precise = {...current,duration:214.53333333333333};
    await poll(precise);
    assert.equal(track.children[1],firstLine,'时长精度变化不重建歌词');
    assert.equal(nodes.get('music-progress').max,precise.duration,'进度条仍使用真实时长');
    for (const lyricsState of ['loading','missing','error','ready']) {
      await poll({...missing,lyricsState});
      assert.equal(track.children[1],firstLine,'同曲查词未得到有效结果时复用歌词');
      assert.equal(track.children[2].className,'lyric-line active','保留歌词时仍跟随新进度');
      assert.equal(viewport.scrollTop,360,'查词不打断手动浏览');
    }
    await poll({...current,lines:[{time:0,text:' '}]});
    assert.equal(track.children[1],firstLine,'只有空白占位行不算有效歌词');
    const updated = {...current,lines:[{time:1,text:'更新后的歌词'}]};
    await poll(updated);
    assert.equal(track.children[1].textContent,'更新后的歌词');
    const pause = context.controlMusic('pause');
    finish({ok:true,json:async()=>({ok:true,snapshot:{...missing,playing:false}})});
    await pause;
    assert.equal(nodes.get('music-toggle').dataset.playing,'false');
    assert.equal(track.children[1].textContent,'更新后的歌词','暂停回执缺歌词仍保留新版本');
    for (const boundary of [next,{state:'offline',enabled:true},{state:'idle',enabled:true}]) {
      await poll(current);
      await poll(boundary);
      await poll(missing);
      assert.equal(track.children[0].textContent,'暂无匹配的时间轴歌词','切歌、断线或停止后不能跨曲复用');
    }
    await poll({...current,trackId:''});
    await poll({...missing,trackId:''});
    assert.equal(track.children[0].textContent,'暂无匹配的时间轴歌词','缺少曲目标识不能认作同曲');

    // 控制结果在较新的轮询之后才返回，不能把新歌、歌词或播放状态改回去。
    async function delayed(action, newer, older, position) {
      await poll(current);
      const command = context.controlMusic(action,position);
      await poll(newer);
      finish({ok:true,json:async()=>({ok:true,snapshot:older})});
      await command;
    }
    await delayed('next',next,{...next,position:0,lyricsState:'missing',lines:[]});
    assert.equal(track.children[1].textContent,'另一首的歌词');
    assert.equal(nodes.get('music-progress').value,next.position,'迟到切歌回执不能回退进度');
    await delayed('pause',next,{...current,playing:false});
    assert.equal(nodes.get('music-title').textContent,next.title,'迟到暂停回执不能恢复旧歌');
    await delayed('pause',{...updated,playing:false,position:7},{...current,playing:false});
    assert.equal(track.children[1].textContent,'更新后的歌词','较旧的非空歌词也不能回滚');
    assert.equal(nodes.get('music-progress').value,7);
    await delayed('pause',updated,{...current,playing:false,position:4});
    assert.equal(track.children[1].textContent,'更新后的歌词');
    assert.equal(nodes.get('music-toggle').dataset.playing,'false','轮询仍在播放时立即确认暂停');
    assert.equal(nodes.get('music-progress').value,4);
    await delayed('next',updated,next);
    assert.equal(nodes.get('music-title').textContent,next.title,'轮询仍在原曲时立即确认切歌');
    for (const action of ['seek','seekPlay','replay']) {
      const target = action === 'replay' ? 0 : 60;
      await delayed(action,{...updated,position:target+2},{...current,position:target},action === 'replay' ? undefined : target);
      assert.equal(track.children[1].textContent,'更新后的歌词');
      assert.equal(nodes.get('music-progress').value,target+2,'定位和重播回执晚到时不倒退');
    }
    await delayed('pause',{...current,controlAllowed:false},{...current,playing:false});
    assert.equal(nodes.get('music-control-result').textContent,permissionMessage,'回执不能覆盖撤权提示');
    await delayed('pause',{state:'offline',enabled:true},{...current,playing:false});
    assert.equal(nodes.get('music-title').textContent,'等待音乐连接','回执不能恢复已断线的歌曲');
  }
  // 屏幕每秒收到新快照。浏览歌词、预览进度和服务端确认分别处理，互不覆盖。
  {
    const viewport = nodes.get('lyric-viewport'), bar = nodes.get('music-seek');
    const styled = {...song,appleStyleEnabled:true,seekSupported:true,controlAllowed:true,playing:false,position:5};
    const sent = [];
    let current = styled;
    context.fetch = async (url, options) => {
      if (!url.endsWith('/control')) return {ok:true,json:async()=>current};
      const cmd = JSON.parse(options.body);
      sent.push(cmd);
      current = {...current,position:cmd.position,playing:cmd.action==='seekPlay'};
      return {ok:true,json:async()=>({ok:true,snapshot:current})};
    };
    const pointer = {button:0,isPrimary:true,pointerId:1,clientX:60,clientY:15};
    bar.getBoundingClientRect = () => ({left:10,width:200});
    bar.style.setProperty = () => {};
    bar.setPointerCapture = () => {};
    await context.refreshMusic();
    assert.equal(bar.hidden,false);
    assert.equal(track.children[0].dataset.time,undefined);
    assert.equal(track.children[3].dataset.time,undefined,'间奏占位不响应点播');
    viewport.scrollTop = 380; viewport.onscroll();
    current = {...current,position:12};
    await context.refreshMusic();
    assert.equal(viewport.scrollTop,380,'换句不抢手动浏览位置');
    const click = {detail:1,target:{closest:()=>track.children[1]}};
    viewport.onpointerdown(pointer);
    viewport.onpointermove({...pointer,clientY:50});
    viewport.onpointerup(pointer);
    viewport.onclick(click);
    assert.equal(sent.length,0,'滑动不点播');
    viewport.onpointerdown(pointer); viewport.onpointerup(pointer); viewport.onclick(click);
    await new Promise(resolve=>setImmediate(resolve));
    assert.deepEqual(sent,[{action:'seekPlay',trackId:song.trackId,position:2}]);
    assert.equal(viewport.dataset.browsing,undefined);
    assert.equal(nodes.get('music-toggle').dataset.playing,'true');
    bar.onpointerdown(pointer);
    bar.onpointermove({...pointer,clientX:160});
    await context.refreshMusic();
    assert.equal(nodes.get('music-progress').value,75,'拖动预览不被心跳覆盖');
    assert.equal(nodes.get('music-duration').textContent,'−0:25');
    assert.equal(sent.length,1);
    bar.onpointerup({...pointer,clientX:160});
    await new Promise(resolve=>setImmediate(resolve));
    assert.deepEqual(sent[1],{action:'seek',trackId:song.trackId,position:75});
    bar.onpointerdown(pointer); bar.onpointercancel(pointer);
    assert.equal(nodes.get('music-progress').value,75,'取消恢复真实进度');
    bar.onpointerdown(pointer);
    current = {...current,trackId:'b'.repeat(64)};
    await context.refreshMusic(); bar.onpointerup(pointer);
    assert.equal(sent.length,2,'拖动中切歌不能跳新歌');
    for (const change of [{controlAllowed:false},{seekSupported:undefined},{appleStyleEnabled:false}]) {
      current = {...styled,...change};
      await context.refreshMusic();
      assert.equal(bar.hidden,true);
      assert.equal(track.children[1].dataset.time,undefined);
      bar.onpointerdown(pointer); bar.onpointerup(pointer);
      assert.equal(sent.length,2,'只读、旧版或标准样式不开启定位');
    }
  }
  // 两端的秒数按钮共用一档，关闭、只读和旧版设备都不改变原控制栏。
  {
    const back = nodes.get('music-skip-back'), forward = nodes.get('music-skip-forward');
    const styled = {...song,appleStyleEnabled:true,seekSupported:true,controlAllowed:true,playing:false,position:40.25};
    const sent = [];
    let current = styled;
    context.fetch = async (url, options) => {
      if (!url.endsWith('/control')) return {ok:true,json:async()=>current};
      const cmd = JSON.parse(options.body);
      sent.push(cmd);
      current = {...current,position:cmd.position};
      return {ok:true,json:async()=>({ok:true,snapshot:current})};
    };
    await context.refreshMusic();
    assert.ok(back.hidden && forward.hidden && !nodes.get('music-seek').hidden);
    for (const seconds of [5,15,30]) {
      current = {...styled,layout:seconds===5?'priority':'full',skipSeconds:seconds};
      await context.refreshMusic();
      assert.ok(!back.hidden && !forward.hidden && nodes.get('music-panel').classList['has-skip']);
      assert.equal(back['aria-label'],'快退 '+seconds+' 秒');
      assert.equal(forward['aria-label'],'快进 '+seconds+' 秒');
      for (const direction of ['back','forward']) {
        const value = nodes.get('music-skip-'+direction+'-value');
        assert.equal(value.textContent,String(seconds));
        assert.equal(value.dataset.seconds,String(seconds),'换档时两侧同步更新数字的对齐样式');
      }
      const jumping = forward.onclick();
      assert.ok(back.disabled && forward.disabled);
      await back.onclick();
      await jumping;
      assert.deepEqual(sent.at(-1),{action:'seek',trackId:song.trackId,position:40.25+seconds});
      await back.onclick();
      assert.equal(sent.at(-1).position,40.25);
      assert.equal(nodes.get('music-toggle').dataset.playing,'false');
    }
    assert.equal(sent.length,6,'等待定位回执时不重复发送');
    current = {...styled,playing:true,skipSeconds:15};
    await context.refreshMusic();
    now += 750;
    await forward.onclick();
    assert.equal(sent.at(-1).position,56,'播放中从点击瞬间的进度跳转');
    current = {...styled,position:2,skipSeconds:30};
    await context.refreshMusic();
    await back.onclick();
    assert.equal(sent.at(-1).position,0);
    current = {...current,position:98};
    await context.refreshMusic();
    await forward.onclick();
    assert.equal(sent.at(-1).position,99.75,'快进到末尾保留本曲最后一小段');
    const bar = nodes.get('music-seek'), pointer = {button:0,isPrimary:true,pointerId:7,clientX:42};
    bar.onpointerdown(pointer); await back.onclick(); bar.onpointercancel(pointer);
    now += 8100;
    await back.onclick();
    for (const change of [{skipSeconds:undefined},{skipSeconds:'5'},{skipSeconds:10},{controlAllowed:false},
                          {seekSupported:false},{layout:'standard'},{appleStyleEnabled:false},{state:'offline'}]) {
      current = {...styled,skipSeconds:15,...change};
      await context.refreshMusic();
      assert.ok(back.hidden && forward.hidden && !nodes.get('music-panel').classList['has-skip']);
      await forward.onclick();
    }
    assert.equal(sent.length,9,'拖动、过期和不支持的快照不能触发跳转');
  }
  // 模拟往返一秒的网络，服务端进度为请求中点的位置。
  context.fetch = async () => {now += 1000; return {ok:true,json:async()=>({...song,controlAllowed:true,position:25})};};
  await context.refreshMusic();
  assert.equal(nodes.get('music-progress').value,25.5,'播放中补偿回程的半秒');
  assert.equal(nodes.get('music-toggle')['aria-label'],'暂停');
  assert.equal(nodes.get('music-next').disabled,false);
  now += 500;
  context.animateMusic();
  assert.equal(nodes.get('music-elapsed').textContent,'0:26','跨秒更新不等待网络轮询');
  context.fetch = async () => {now += 1000; return {ok:true,json:async()=>({...song,controlAllowed:true,position:25,playing:false})};};
  await context.refreshMusic();
  assert.equal(nodes.get('music-progress').value,25,'暂停不能补偿成继续播放');
  assert.equal(nodes.get('music-toggle')['aria-label'],'播放');
  let resolveCommand, sent, stateRequests = 0;
  const stateFetch = context.fetch;
  context.fetch = async (url, options) => {
    if (url.endsWith('/control')) {sent=JSON.parse(options.body);return new Promise(resolve=>{resolveCommand=resolve;});}
    stateRequests++; return stateFetch();
  };
  const command = context.controlMusic('play');
  assert.equal(sent.action,'play');
  assert.equal(sent.trackId,song.trackId);
  assert.equal(nodes.get('music-next').disabled,true,'等待回执时禁用连点');
  await context.controlMusic('next');
  assert.equal(sent.action,'play','连点不产生第二个请求');
  resolveCommand({ok:true,json:async()=>({ok:true,snapshot:{...song,playing:true}})});
  await command;
  assert.equal(nodes.get('music-control-result').textContent,'');
  assert.equal(stateRequests,0,'确认后不再额外请求播放状态');
  assert.equal(nodes.get('music-toggle')['aria-label'],'暂停');
  let resolveOldPoll;
  context.fetch = async (url) => url.endsWith('/control')
    ? {ok:true,json:async()=>({ok:true,snapshot:{...song,playing:false,position:13}})}
    : new Promise(resolve=>{resolveOldPoll=resolve;});
  const oldPoll = context.refreshMusic();
  await context.controlMusic('pause');
  assert.equal(nodes.get('music-toggle')['aria-label'],'播放');
  resolveOldPoll({ok:true,json:async()=>({...song,playing:true,position:12})});
  await oldPoll;
  assert.equal(nodes.get('music-toggle')['aria-label'],'播放','旧轮询不能覆盖已确认的暂停');
  assert.equal(nodes.get('music-progress').value,13);
  context.fetch = async()=>({ok:false});
  await context.controlMusic('next');
  assert.match(nodes.get('music-control-result').textContent,/未能确认/);
  context.fetch = async () => {now += 1000; return {ok:true,json:async()=>({...song,controlAllowed:true,title:'新歌',position:0})};};
  await context.refreshMusic();
  assert.equal(nodes.get('music-progress').value,.5,'切歌使用新时间轴');
  now += 9000;
  context.animateMusic();
  assert.equal(nodes.get('music-elapsed').textContent,'--:--','断线不持续外推');
  assert.equal(nodes.get('music-next').disabled,true,'断线禁用控制');
  context.fetch=async()=>({ok:true,json:async()=>({...song,controlAllowed:false})});
  await context.refreshMusic();
  assert.equal(nodes.get('music-next').disabled,true,'只读会话禁用音乐控制');
  assert.equal(nodes.get('music-control-result').textContent,permissionMessage,'只读播放器直接显示授权入口');
  let controlled=false;context.fetch=async()=>{controlled=true;throw Error('must not call');};
  for (const action of ['previous','replay','play','pause','next']) await context.controlMusic(action);
  assert.equal(controlled,false);
  assert.equal(nodes.get('music-control-result').textContent,permissionMessage);
  context.fetch=async()=>({ok:true,json:async()=>({...song,controlAllowed:true})});
  await context.refreshMusic();
  assert.equal(nodes.get('music-control-result').textContent,'','授权恢复后清除旧提示');
  for (const action of ['previous','replay','toggle','next']) assert.equal(nodes.get(`music-${action}`).disabled,false);
  // 控制请求被拒绝时，较早的已授权轮询不能重新启用按钮。
  context.fetch=async url=>url.endsWith('/control') ? {ok:false,status:403} : new Promise(resolve=>{resolveOldPoll=resolve;});
  const stalePermissionPoll=context.refreshMusic();
  await context.controlMusic('next');
  resolveOldPoll({ok:true,json:async()=>({...song,controlAllowed:true})});
  await stalePermissionPoll;
  assert.equal(nodes.get('music-control-result').textContent,permissionMessage);
  for (const action of ['previous','replay','toggle','next']) assert.equal(nodes.get(`music-${action}`).disabled,true);
  context.fetch=async()=>({ok:false,status:503});await context.refreshMusic();
  assert.notEqual(nodes.get('music-control-result').textContent,permissionMessage,'连接失败不能显示成尚未授权');
  assert.equal(nodes.get('music').hidden,false,'暂时断线保留全屏音乐页');
  assert.equal(nodes.get('music-title').textContent,'等待音乐连接','断线不残留旧歌名');
  console.log('歌词时间轴、动画、网络耗时补偿、暂停及跨秒显示验证通过');
})().catch(error=>{console.error(error);process.exitCode=1;});
