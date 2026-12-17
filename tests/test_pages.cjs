// 首页位于中间；独立音乐页的增减不能让用户正在查看的页面错位。
const vm = require('node:vm');
const fs = require('node:fs');
const assert = require('node:assert/strict');
const events = {}, scrollEvents = {};
const timers = new Set();
function idle() { for (const fn of [...timers]) { timers.delete(fn); fn(); } }
const pages = {clientWidth:1024, scrollLeft:0, style:{scrollSnapType:''}, addEventListener(name, fn){scrollEvents[name]=fn;},
  querySelectorAll(){return Object.values(sections);},
  scrollTo({left}){this.scrollLeft=left;}};
const location = {hash:''};
const sections=Object.fromEntries(['console','home','music','company','task-list'].map(id=>[id,{hidden:id==='music',style:{}}]));
vm.runInNewContext(fs.readFileSync('web/relay.js','utf8').split('// 分页导航共用现有入口，布局变化时按页面 ID 保留位置。')[1], {
  document:{querySelector(){return pages;},getElementById(id){return sections[id];}}, location,
  window:{ontouchstart:null,addEventListener(name, fn){events[name]=fn;},matchMedia(){return {matches:false};}}, requestAnimationFrame(fn){fn();},
  setTimeout(fn){timers.add(fn);return fn;}, clearTimeout(fn){timers.delete(fn);}
});
assert.equal(pages.scrollLeft,1024);
for (const [hash, expected] of [['#console',0],['#company',2048],['#home',1024],['#unknown',1024]]) {
  location.hash=hash; events.hashchange(); assert.equal(pages.scrollLeft,expected);
  pages.scrollLeft=0; events.pageshow(); assert.equal(pages.scrollLeft,expected);
}
pages.scrollLeft=2048; scrollEvents.scroll(); pages.clientWidth=768; events.resize(); assert.equal(pages.scrollLeft,1536);
pages.scrollLeft=0; scrollEvents.scroll(); pages.clientWidth=1024; events.resize(); assert.equal(pages.scrollLeft,0);
location.hash='#company';events.hashchange();
sections.music.hidden=false;events['page-layout-change']();
assert.equal(pages.scrollLeft,3072,'新增音乐页时仍停在Key页');
location.hash='#music';events.hashchange();assert.equal(pages.scrollLeft,2048);
pages.clientWidth=768;events.resize();assert.equal(pages.scrollLeft,1536,'旋转后保留音乐页');
sections.music.hidden=true;events['page-layout-change']();assert.equal(pages.scrollLeft,768,'隐藏当前音乐页后回到任务页');
location.hash='#company';events.hashchange();assert.equal(pages.scrollLeft,1536,'Key页恢复到第三页');
sections.music.hidden=false;events['page-layout-change']();assert.equal(pages.scrollLeft,2304);
pages.scrollLeft=0;scrollEvents.scroll();sections.music.hidden=true;events['page-layout-change']();assert.equal(pages.scrollLeft,0,'控制台位置保持不变');
location.hash='#music';events.pageshow();assert.equal(pages.scrollLeft,768);
scrollEvents.scroll();sections.music.hidden=false;events['page-layout-change']();assert.equal(pages.scrollLeft,1536,'刷新时等待布局快照后恢复音乐页');
sections.music.hidden=true;events.pageshow();pages.scrollLeft=0;scrollEvents.scroll();
sections.music.hidden=false;events['page-layout-change']();assert.equal(pages.scrollLeft,0,'用户主动滑离后不被迟到快照拉回');

// 模拟浏览器没有完成整页吸附，使用真实滚动终点判断应回到哪页。
function scroll(left) { pages.scrollLeft=left; scrollEvents.scroll(); }
function touch() {
  const target = new EventTarget();
  target.closest = () => sections.home;
  scrollEvents.touchstart({target,touches:[{clientX:500,clientY:300}]});
  return type => target.dispatchEvent(Object.assign(new Event(type), {touches:[]}));
}
pages.clientWidth=1080; events.resize();
scroll(1720); idle();
assert.equal(pages.scrollLeft,2160,'没有收到 scrollend 时仍能进入音乐页');
const release=touch();
scroll(1500); scrollEvents.scrollend(); idle();
assert.equal(pages.scrollLeft,1500,'手指停在屏幕上时不能抢走拖动');
release('touchend'); scroll(1300); scroll(1130);
assert.equal(pages.scrollLeft,1130,'惯性滚动途中不提前吸附');
scrollEvents.scrollend();
assert.equal(pages.scrollLeft,1080,'松手后回到最近一页');
scroll(1625);
const cancel=touch(); idle();
assert.equal(pages.scrollLeft,1625,'连续滑动时取消前一次校正');
scroll(1420); cancel('touchcancel'); idle();
assert.equal(pages.scrollLeft,1080,'反向滑动被打断后按最后位置校正');
scroll(2710); sections.music.hidden=true; events['page-layout-change'](); idle();
assert.equal(pages.scrollLeft,2160,'音乐页移除后旧校正不能拉回已隐藏的页');

// 横滑时任务行可能已经被轮询替换，后续事件只发给起始元素。
function drag(scrollable=true) {
  const target = new EventTarget();
  target.closest = () => ({scrollHeight:scrollable?900:600,clientHeight:600});
  const point = (x,y) => ({clientX:540+x,clientY:300+y});
  scrollEvents.touchstart({target,touches:[point(0,0)],timeStamp:0});
  return (type,x,y,time=800) => {
    const event = new Event(type,{cancelable:true});
    Object.defineProperty(event,'timeStamp',{value:time});
    const finger = point(x,y);
    Object.assign(event,{touches:type==='touchmove'?[finger]:[],changedTouches:[finger]});
    target.dispatchEvent(event);
    return event.defaultPrevented;
  };
}
location.hash='#home'; events.hashchange();
const scrubber = new EventTarget();
scrubber.id = 'music-seek';
scrollEvents.touchstart({target:scrubber,touches:[{clientX:300,clientY:200}]});
scrubber.dispatchEvent(Object.assign(new Event('touchmove'), {touches:[{clientX:40,clientY:200}]}));
assert.equal(pages.scrollLeft,1080,'拖动音乐进度条不能跨页');
const slow=drag();
assert.equal(slow('touchmove',-3,2),false,'轻微抖动不抢点击');
assert.equal(slow('touchmove',-16,9),true,'横向起手锁定翻页');
assert.equal(slow('touchmove',-45,93),true,'横滑中上下摆动不能滚动列表');
slow('touchmove',-216,32); idle();
assert.equal(pages.scrollLeft,1296,'慢滑时横向跟手');
assert.equal(slow('touchend',-216,32),true,'松手不触发任务点击');
idle();
assert.equal(pages.scrollLeft,2160,'慢滑无需拖过半屏');
assert.equal(pages.style.scrollSnapType,'','翻页后恢复原生吸附');
const vertical=drag();
assert.equal(vertical('touchmove',-6,15),false,'纵向起手保留原生列表滚动');
assert.equal(vertical('touchmove',250,170),false,'纵向滑动中途左右摆动不翻页');
vertical('touchend',250,170); idle();
assert.equal(pages.scrollLeft,2160);
const flick=drag();
flick('touchmove',60,-2,65); flick('touchend',60,-2,95); idle();
assert.equal(pages.scrollLeft,1080,'快速短滑仍能切回上一页');
const short=drag();
short('touchmove',-67,0,300); short('touchend',-67,0); idle();
assert.equal(pages.scrollLeft,1080,'短距离慢拖回到原页');
const tap=drag();
assert.equal(tap('touchend',2,3),false,'普通点按不拦截');
const interrupted=drag();
interrupted('touchmove',-230,18); interrupted('touchcancel',-230,18); idle();
assert.equal(pages.scrollLeft,1080,'取消手势不强制跨页');
const empty=drag(false);
empty('touchmove',3,12,60); empty('touchmove',-180,29,570); empty('touchend',-180,29);
assert.equal(pages.scrollLeft,2160,'无纵向内容时起手偏竖也能横滑');
const edge=drag();
edge('touchmove',-230,15,150); edge('touchend',-230,15); idle();
assert.equal(pages.scrollLeft,2160,'末页向外滑不能越界');
const pinch=drag();
pinch('touchmove',170,5);
scrollEvents.touchstart({touches:[{},{}]});
assert.equal(pinch('touchend',240,10),false,'第二指加入后不继续处理单指横滑');
idle();
assert.equal(pages.scrollLeft,2160);
assert.equal(pages.style.scrollSnapType,'');

// 浏览器可能先发送上一段滚动的 scrollend，接着才开始本次动画。
let destination;
pages.scrollTo=({left})=>{destination=left;};
const first=drag();
first('touchmove',190,8,180); first('touchend',190,8);
assert.equal(destination,1080);
scrollEvents.scrollend();
assert.equal(pages.scrollLeft,1970,'迟到的结束事件不能抢先完成动画');
const reverse=drag();
reverse('touchmove',-184,14,200); reverse('touchend',-184,14);
assert.equal(destination,2160,'动画中途反向翻页回到原屏');
scroll(2150); idle();
assert.equal(pages.scrollLeft,2160,'动画被中断后仍归位');
assert.equal(pages.style.scrollSnapType,'');
pages.scrollTo=({left})=>{pages.scrollLeft=left;};
const closing=drag();
closing('touchmove',170,0);
sections.company.hidden=sections.console.hidden=true;
events['dashboard-pages-change']();
closing('touchend',170,0); idle();
assert.equal(pages.scrollLeft,0,'拖动中关闭左右两页，旧手势不会覆盖首页定位');
assert.equal(pages.style.scrollSnapType,'');
for(const dx of [-200,200]) {
  const outside=drag();
  outside('touchmove',dx,0); outside('touchend',dx,0); idle();
  assert.equal(pages.scrollLeft,0,'仅剩工作看板时不能横滑到空白页');
}
sections.music.hidden=false;events['page-layout-change']();
const intoMusic=drag();
intoMusic('touchmove',-200,0);intoMusic('touchend',-200,0);idle();
assert.equal(pages.scrollLeft,1080,'关闭左右两页后仍能横滑进入全屏音乐');
console.log('锚点、布局恢复、慢滑与快滑、横纵方向锁定、点击和中断归位验证通过');
