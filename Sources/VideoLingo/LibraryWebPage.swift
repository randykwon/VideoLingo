/// 외부 CDN 없이 사설 네트워크 안에서만 동작하는 고성능 스트리밍 웹 플레이어입니다.
enum LibraryWebPage {
    static let html = #"""
<!doctype html>
<html lang="ko">
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1,viewport-fit=cover">
<meta name="referrer" content="no-referrer">
<title>VAutoLang · 스트리밍 라이브러리</title>
<link rel="icon" type="image/png" href="app-icon.png">
<link rel="apple-touch-icon" href="app-icon.png">
<style>
*{box-sizing:border-box} [hidden]{display:none!important}
:root{
  color-scheme:dark;
  --bg:#0d0e12;--panel:#181a21;--panel2:#21242e;--line:#2d313e;--dim:#9ea3b3;--text:#f5f6fa;
  --accent:#ff5b57;--accent-soft:rgba(255,91,87,.16);--ok:#4be39a;--warn:#ffb469;
  --sub-size:100%;--sub-bg:rgba(10,11,15,.76);
}
body{background:var(--bg);color:var(--text);font:15px/1.5 -apple-system,BlinkMacSystemFont,"Segoe UI",sans-serif;margin:0;word-break:keep-all;overflow-wrap:anywhere}
button,select,input{font:inherit;color:inherit;background:var(--panel);border:1px solid var(--line);padding:7px 12px;border-radius:10px;min-height:38px;max-width:100%;transition:background .15s,border-color .15s,transform .1s}
button,select{cursor:pointer;touch-action:manipulation}
button:hover,select:hover{background:var(--panel2);border-color:#444a5d}
button:active{transform:scale(.98)}
button:disabled{opacity:.42;cursor:default;transform:none}
button[aria-pressed=true]{background:var(--text);color:#0d0e12;border-color:var(--text);font-weight:600}
:focus-visible{outline:2px solid var(--accent);outline-offset:2px}
header{position:sticky;top:0;z-index:30;border-bottom:1px solid var(--line);background:rgba(16,18,24,.88);backdrop-filter:blur(16px);-webkit-backdrop-filter:blur(16px)}
main,nav{max-width:1620px;margin:auto;padding:20px clamp(14px,3.5vw,56px)}
nav,.row{display:flex;gap:9px;align-items:center;flex-wrap:wrap}
nav{padding-block:12px;justify-content:space-between}
#brand{display:flex;align-items:center;gap:9px;font-size:20px;font-weight:750;letter-spacing:-.7px;padding:0;border:0;background:none}
#brand .brand-icon{width:30px;height:30px;border-radius:8px;object-fit:cover;display:block;box-shadow:0 3px 10px rgba(0,0,0,.38)}
#search{flex:1;min-width:180px;max-width:520px;border-radius:22px;padding-inline:18px;background:rgba(255,255,255,.04)}
small,.muted{color:var(--dim);font-size:13px}
.live{display:inline-flex;align-items:center;gap:7px;padding:4px 10px;border-radius:999px;background:rgba(255,255,255,.04);border:1px solid var(--line)}
.live:before{content:"";width:7px;height:7px;background:var(--ok);border-radius:50%;box-shadow:0 0 8px var(--ok)}
.live.off:before{background:var(--warn);box-shadow:none}
h1,h2,p{margin:0}h1{font-size:clamp(21px,2vw,28px);letter-spacing:-.7px}h2{font-size:19px;letter-spacing:-.35px}
.space{flex:1}
#filters{margin:14px 0 20px}#filters button{border-radius:20px}
#grid{display:grid;grid-template-columns:repeat(auto-fill,minmax(min(272px,100%),1fr));gap:26px 18px}
#grid.list{display:flex;flex-direction:column;gap:10px}
.item{position:relative;min-width:0;align-self:start}.item .card{width:100%}
.dl{display:inline-flex;align-items:center;justify-content:center;gap:7px;color:inherit;text-decoration:none;background:var(--panel);border:1px solid var(--line);border-radius:10px;padding:7px 12px;min-height:38px;font-size:13.5px;cursor:pointer;touch-action:manipulation}
.dl:hover{background:var(--panel2);border-color:#444a5d}
.dl svg{width:17px;height:17px;flex:none;fill:none;stroke:currentColor;stroke-width:2;stroke-linecap:round;stroke-linejoin:round}
.dl.main{background:var(--accent);border-color:var(--accent);color:#1a0605;font-weight:650}.dl.main:hover{background:#ff7a76}
.item .dl{position:absolute;top:8px;right:8px;width:40px;height:40px;padding:0;background:rgba(13,14,18,.82);border-color:rgba(255,255,255,.16);color:#fff}
.req{margin-top:8px;min-height:34px;padding:4px 12px;font-size:13px}.req.on{color:var(--ok)}.req.bad{color:var(--warn)}
.req:disabled{opacity:1;background:none;border-color:transparent;padding-inline:0}
#grid.list .item .req{margin-left:0}
.item .dl:hover{background:var(--accent);color:#1a0605}
#grid.list .item{align-self:stretch}#grid.list .item .dl{top:50%;right:12px;transform:translateY(-50%)}#grid.list .item .card{padding-right:64px}
.card{text-align:left;border:1px solid transparent;background:none;padding:0;min-width:0;align-self:start;border-radius:14px;transition:transform .16s,color .15s}
.card:hover{background:none;color:#ff9a94;transform:translateY(-2px)}
#grid.list .card{display:grid;grid-template-columns:196px 1fr;gap:14px;align-items:center;padding:8px;background:var(--panel);border-color:var(--line)}
#grid.list .card:hover{transform:none;background:var(--panel2)}
.thumb{display:grid;place-items:center;position:relative;aspect-ratio:16/9;border-radius:13px;background:linear-gradient(145deg,#2a2f3d,#15171e);overflow:hidden;border:1px solid rgba(255,255,255,.06)}
.thumb:before{content:"▶";font-size:22px;color:#7e8499}
.thumb img{position:absolute;inset:0;width:100%;height:100%;object-fit:cover;transition:transform .24s ease}
.card:hover .thumb img{transform:scale(1.04)}
.badges{position:absolute;top:8px;left:8px;display:flex;gap:5px;flex-wrap:wrap}
.badge{background:rgba(13,14,18,.82);backdrop-filter:blur(6px);color:#fff;padding:2px 7px;border-radius:6px;font-size:11px;font-weight:600;letter-spacing:.2px;border:1px solid rgba(255,255,255,.1)}
.badge.tr{background:rgba(75,227,154,.2);color:#90f7c4;border-color:rgba(75,227,154,.35)}
.thumb .dur{position:absolute;right:8px;bottom:8px;background:rgba(13,14,18,.86);color:#fff;padding:2px 7px;border-radius:6px;font-size:12px;font-variant-numeric:tabular-nums;font-weight:600}
.thumb progress{position:absolute;bottom:0;left:0;height:4px;width:100%;accent-color:var(--accent);border:0}
.meta{min-width:0}
.card strong{display:-webkit-box;-webkit-line-clamp:2;-webkit-box-orient:vertical;overflow:hidden;margin-top:10px;font-size:15.5px;line-height:1.38}
#grid.list .card strong{margin-top:0}
.submeta{display:flex;gap:8px;align-items:center;flex-wrap:wrap;margin-top:4px}
#watch{margin-bottom:30px;border-bottom:1px solid var(--line);padding-bottom:24px}
#stage{display:grid;grid-template-columns:minmax(0,1fr) minmax(290px,29%);gap:18px;margin:12px 0}
#stage.wide{grid-template-columns:1fr}
#screen{min-width:0}
#playerWrap{position:relative;border-radius:14px;overflow:hidden;background:#000;box-shadow:0 16px 40px rgba(0,0,0,.45)}
video{display:block;width:100%;background:#000;max-height:74vh;aspect-ratio:16/9}
video::cue{font-size:var(--sub-size);background:var(--sub-bg)}
#subOverlay{position:absolute;left:5%;right:5%;bottom:54px;display:flex;flex-direction:column;align-items:center;gap:4px;pointer-events:none;z-index:8;text-align:center;transition:top .2s,bottom .2s}
#subOverlay.top{bottom:auto;top:18px}
#subOverlay .sub-box{background:var(--sub-bg);color:#fff;padding:6px 14px;border-radius:10px;max-width:92%;line-height:1.42;font-size:calc(clamp(14px,1.5vw,21px) * var(--sub-size) / 100);text-shadow:0 1px 4px rgba(0,0,0,.85);backdrop-filter:blur(4px)}
#subOverlay .sub-orig{display:block;font-size:.82em;color:#cfd4e4;margin-top:2px}
#seekToast{position:absolute;top:50%;left:50%;transform:translate(-50%,-50%);background:rgba(13,14,18,.84);color:#fff;padding:10px 18px;border-radius:999px;font-weight:700;font-size:16px;pointer-events:none;opacity:0;transition:opacity .18s;z-index:12}
#seekToast.show{opacity:1}
#nextBanner{position:absolute;right:14px;bottom:64px;z-index:14;background:rgba(20,22,29,.94);border:1px solid var(--line);border-radius:12px;padding:10px 14px;display:flex;align-items:center;gap:10px;box-shadow:0 8px 24px rgba(0,0,0,.5)}
#title{margin:12px 0 8px}
#controls{gap:7px}#controls button,#controls select,details button,details select{font-size:13.5px}
#convertBar{margin-top:8px;display:flex;align-items:center;gap:10px}
#convertBar progress{flex:1;height:8px;accent-color:var(--accent)}
aside{background:var(--panel);border:1px solid var(--line);border-radius:14px;display:flex;flex-direction:column;min-height:310px;height:100%;max-height:76vh;overflow:hidden}
aside .row{padding:12px 14px}
aside .search-row{padding:0 12px 10px;display:flex;gap:6px;align-items:center}
aside .search-row input{flex:1;background:var(--bg);min-height:34px;font-size:13.5px}
#lines{overflow:auto;flex:1;min-height:180px;scrollbar-width:thin;padding:0 6px 12px;max-height:58vh}
#lines button{width:100%;border:none;background:none;display:flex;align-items:baseline;text-align:left;gap:10px;white-space:pre-line;word-break:normal;padding:7px 9px;border-radius:8px;font-size:14px}
#lines button:hover{background:rgba(255,255,255,.06)}
#lines button.active{background:var(--accent-soft);color:#ffe4e1}
#lines time{color:#ff948e;font-size:12px;font-variant-numeric:tabular-nums;flex:none}
#lines .sub2{display:block;color:var(--dim);font-size:12.5px;margin-top:2px}
details{margin:10px 0;color:#d0d3df;background:rgba(255,255,255,.02);border:1px solid var(--line);border-radius:12px;padding:4px 12px}
summary{cursor:pointer;padding:8px 0;font-weight:600;font-size:14px}
details .row{margin:8px 0}
#note,#notice{color:var(--warn);margin:8px 0;font-size:13.5px}
#extras{display:grid;grid-template-columns:repeat(auto-fit,minmax(min(300px,100%),1fr));gap:14px;margin-top:14px}
.extra{min-width:0;background:var(--panel);padding:8px;border-radius:12px;border:1px solid var(--line)}.extra button{float:right;min-height:30px;padding:3px 9px;font-size:12px}.extra p{margin-top:6px;font-size:13.5px}
#more{display:block;margin:24px auto;padding-inline:28px}
#trail{margin:14px 0 8px;gap:5px;color:var(--dim)}
#trail button{border:0;background:none;min-height:34px;padding:4px 7px;max-width:260px;overflow:hidden;white-space:nowrap;text-overflow:ellipsis}
#trail button:hover{background:var(--line)}#trail button:last-of-type{color:#fff;font-weight:650}
#folders{display:grid;grid-template-columns:repeat(auto-fill,minmax(min(210px,100%),1fr));gap:9px;max-height:185px;overflow:auto}
#folders button{display:flex;align-items:center;gap:10px;min-height:46px;text-align:left}
#folders button:before{content:"";width:21px;height:15px;flex:none;border-radius:3px;background:#86baff;clip-path:polygon(0 0,40% 0,53% 16%,100% 16%,100% 100%,0 100%)}
#folders span,.path{white-space:nowrap;text-overflow:ellipsis;overflow:hidden}
#folders small{margin-left:auto}.path{display:block;margin-top:3px}
@media(max-width:960px){#stage{grid-template-columns:1fr}aside{height:350px;min-height:0}#lines{max-height:245px}}
@media(max-width:650px){
  #search{order:3;flex-basis:100%;max-width:none}nav{padding-block:9px}main{padding-top:14px}
  #grid{gap:20px}#grid.list .card{grid-template-columns:132px 1fr;gap:10px}
  #filters{gap:6px}button,select{padding:7px 10px;min-height:40px}#stage{gap:10px}#title{font-size:17px}
  #folders{grid-template-columns:repeat(2,minmax(0,1fr));max-height:170px}#folders button{padding:7px;gap:6px;font-size:13.5px}
}
</style>
<header><nav>
<button id="brand" aria-label="라이브러리로"><img class="brand-icon" src="app-icon.png" alt="VAutoLang">VAutoLang</button>
<input type="search" id="search" placeholder="영상 제목, 폴더, 확장자 검색" aria-label="영상 제목 또는 폴더 검색">
<small class="live" id="status">연결 중</small>
</nav></header>
<main>
<section id="watch" hidden>
<div class="row">
  <button id="back">‹ 목록</button>
  <span class="space"></span>
  <button id="prev">이전</button>
  <button id="next">다음</button>
  <button id="wide" aria-pressed="false">넓게 보기</button>
</div>
<div id="stage">
  <div id="screen">
    <div id="playerWrap">
      <video id="video" controls playsinline preload="metadata"></video>
      <div id="subOverlay" hidden></div>
      <div id="seekToast" aria-hidden="true"></div>
      <div id="nextBanner" hidden>
        <span id="nextLabel">3초 후 다음 영상</span>
        <button id="nextNow">지금 재생</button>
        <button id="nextCancel">취소</button>
      </div>
    </div>
    <div id="note" role="status"></div>
    <div id="convertBar" hidden><progress id="convertProg" max="1" value="0"></progress><small id="convertPct">0%</small></div>
    <h2 id="title"></h2>
    <div class="row" id="controls">
      <button id="minus">−10초</button>
      <button id="plus">+10초</button>
      <select id="speed" aria-label="재생 속도"></select>
      <select id="lang" aria-label="자막 언어"></select>
      <button id="repeat" aria-pressed="false">반복</button>
      <button id="pip">PiP</button>
      <button id="full">전체 화면</button>
    </div>
    <div class="row" id="downloads" style="margin-top:10px">
      <a class="dl main" id="dlVideo"></a>
      <button id="dlSrt" title="선택한 자막을 영상과 같은 이름의 SRT 파일로 저장">자막 다운로드 (.srt)</button>
      <a class="dl" id="dlCompat" hidden></a>
      <button class="req" id="reqNow" style="margin-top:0" hidden></button>
    </div>
    <details id="options"><summary>재생 · 자막 · 변환 설정</summary>
      <div class="row">
        <label>화면 <select id="fit"><option value="contain">맞춤</option><option value="cover">채우기</option><option value="fill">늘이기</option></select></label>
        <label>자막 크기 <select id="size"><option value="80">80%</option><option value="100" selected>100%</option><option value="125">125%</option><option value="150">150%</option><option value="180">180%</option></select></label>
        <label>자막 위치 <select id="subPos"><option value="bottom">하단</option><option value="top">상단</option></select></label>
        <label>자막 배경 <select id="subBg"><option value="rgba(10,11,15,.76)">진하게</option><option value="rgba(10,11,15,.45)">은은하게</option><option value="rgba(0,0,0,0)">투명</option></select></label>
        <label>지연(초) <input id="offset" type="number" min="-60" max="60" value="0" step="0.1" style="width:78px"></label>
      </div>
      <div class="row">
        <button id="start">A 시작점</button>
        <button id="end">B 종료점</button>
        <button id="clear">구간 해제</button>
        <button id="auto" aria-pressed="true">자동 다음</button>
        <select id="quality" aria-label="호환 변환 화질"><option value="720">720p (빠름)</option><option value="1080">1080p (고화질)</option></select>
        <button id="convert">호환 MP4 준비</button>
        <button id="dlVtt">자막(.vtt)</button>
      </div>
      <small>단축키: Space 재생 · ←/→ 10초 · ↑/↓ 음량 · M 음소거 · F 전체화면 · C 자막 · [ / ] 배속 · 모바일 화면 좌/우 더블탭 10초 이동</small>
    </details>
  </div>
  <aside>
    <div class="row">
      <b>대본</b>
      <small id="findCount" class="muted"></small>
      <span class="space"></span>
      <button id="follow" aria-pressed="true" title="재생 위치 자동 스크롤">자동 따라가기</button>
      <button id="refresh" title="자막 다시 불러오기">새로 고침</button>
    </div>
    <div class="search-row">
      <input type="search" id="find" placeholder="대본 내용 검색" aria-label="대본 검색">
      <button id="copyLine" title="현재 대사 복사">복사</button>
    </div>
    <div id="lines"></div>
  </aside>
</div>
<div id="extras"></div>
</section>
<div class="row">
  <h1 id="heading">영상 라이브러리</h1>
  <span id="count" class="muted"></span>
  <span class="space"></span>
  <button id="viewMode" aria-pressed="false" title="그리드 / 리스트 보기 전환">리스트 보기</button>
  <select id="sort" aria-label="영상 정렬">
    <option value="default">기본 순서</option>
    <option value="recent">최근 시청순</option>
    <option value="newest">최신 파일순</option>
    <option value="title">제목순</option>
    <option value="size">용량 큰 순</option>
  </select>
</div>
<div id="trail" class="row" aria-label="현재 폴더"></div>
<div id="folders" aria-label="하위 폴더"></div>
<div id="filters" class="row">
  <button id="all" aria-pressed="true">전체</button>
  <button id="translated">번역 있음</button>
  <button id="resume">이어보기</button>
  <span class="space"></span>
  <button id="multi" aria-pressed="false" hidden>멀티 뷰 추가</button>
</div>
<p id="notice" role="status"></p>
<div id="grid"></div>
<button id="more" hidden>더 보기</button>
</main>
<script>
"use strict";
const $=id=>document.getElementById(id),v=$("video"),wrap=$("playerWrap"),
  el=(tag,text)=>{const n=document.createElement(tag);if(text!==undefined)n.textContent=text;return n};
let movies=[],filtered=[],current=null,filter="all",limit=48,epoch=0,captionRequest=0,
  track=null,lines=[],active=-1,selected="",captions={},a=null,b=null,lastSaved=0,
  auto=true,follow=true,multi=false,scrollPause=0,listMode=false,nextTimer=null,lastTap=0,toastTimer=null;

const fmtBytes=b=>{
  if(!b||b<=0)return "";
  const u=["B","KB","MB","GB","TB"];let i=0,n=b;
  while(n>=1024&&i<u.length-1){n/=1024;i++}
  return (n>=10?n.toFixed(0):n.toFixed(1))+" "+u[i];
};
const time=t=>{
  if(!Number.isFinite(t)||t<0)return "00:00";
  return [Math.floor(t/3600),Math.floor(t/60)%60,Math.floor(t)%60].slice(t>=3600?0:1).map(n=>String(n).padStart(2,"0")).join(":");
};
// 링크로 두면 재생을 멈추지 않고 브라우저의 다운로드 목록에서 진행률과 이어받기를 쓸 수 있습니다.
function downloadLink(link,href,label,text){
  link.href=href;link.setAttribute("download","");link.setAttribute("aria-label",label);link.title=label;
  link.innerHTML='<svg viewBox="0 0 24 24" aria-hidden="true"><path d="M12 4v11m0 0 4.5-4.5M12 15l-4.5-4.5M5 20h14"/></svg>';
  if(text)link.append(el("span",text));
  return link;
}
// 번역 요청은 Mac의 대량 번역 대기열로 들어갑니다.
let jobs={},reqButtons=[];
function paintRequest(button,m){
  const job=jobs[m.id],state=job?.state;
  button.hidden=!!m.translated;
  button.className="req"+(state==="failed"?" bad":state?" on":"");
  button.disabled=!!state&&state!=="failed";
  button.textContent=state==="saved"?"요청됨 · Mac에서 VAutoLang을 켜면 시작합니다":state==="waiting"?"번역 대기 중":state==="paused"?"번역 일시 정지됨"
    :state==="working"?"번역 중 "+Math.round((job.progress||0)*100)+"%":state==="failed"?"번역 실패 · 다시 요청":"번역 요청";
  button.setAttribute("aria-label",m.title+" "+button.textContent);
}
async function requestTranslation(button,m){
  button.disabled=true;button.textContent="요청 중…";
  try{
    const res=await fetch("translate/"+m.id,{method:"POST",headers:{"X-Playback":"translate"}});
    if(!res.ok)throw Error();
    jobs[m.id]={state:"waiting"};paintRequest(button,m);setTimeout(loadRequests,3000);
  }catch{button.disabled=false;button.textContent="요청 실패 · 다시 시도"}
}
async function loadRequests(){
  try{
    const res=await fetch("requests",{cache:"no-store"});if(!res.ok)return;
    jobs=await res.json();
    for(const m of movies)if(!m.translated&&jobs[m.id]?.state==="done"){m.translated=true;if(m===current)loadCaptions()}
    for(const [button,m] of reqButtons)paintRequest(button,m);
    if(current)paintRequest($("reqNow"),current);
  }catch{}
}
const localPos=m=>{try{return JSON.parse(localStorage.getItem("val-"+m.id))||{}}catch{return {}}};
function mergeProgress(local,remote){
  const la=local?.updatedAt||local?.at||0,ra=remote?.updatedAt||0;
  return ra>la?{time:remote.time,duration:remote.duration,at:ra,updatedAt:ra}:{time:local?.time||0,duration:local?.duration||0,at:la,updatedAt:la};
}
function save(syncRemote=true){
  if(!current||!Number.isFinite(v.duration)||v.currentTime<.2)return;
  const now=Date.now(),finished=v.ended||v.duration-v.currentTime<1;
  const p={at:now,updatedAt:now,time:finished?0:v.currentTime,duration:v.duration};
  current.progress=p;
  try{localStorage.setItem("val-"+current.id,JSON.stringify(p))}catch{}
  if(syncRemote){
    fetch("progress/"+current.id,{method:"POST",headers:{"Content-Type":"application/json","X-Playback":"progress"},body:JSON.stringify({time:p.time,duration:p.duration,updatedAt:now}),keepalive:true}).catch(()=>{});
  }
}
function pressed(id,on){$(id).setAttribute("aria-pressed",String(on))}
function toast(msg){
  const t=$("seekToast");t.textContent=msg;t.classList.add("show");
  clearTimeout(toastTimer);toastTimer=setTimeout(()=>t.classList.remove("show"),750);
}
function cancelNext(){clearInterval(nextTimer);nextTimer=null;$("nextBanner").hidden=true}
let folder=[],subfolders=true;
function goFolder(path){folder=path;subfolders=true;render()}
function folderList(){
  const trail=$("trail"),folders=$("folders");
  trail.replaceChildren();folders.replaceChildren();
  ["모든 폴더",...folder].forEach((label,i)=>{
    if(i)trail.append(el("span","›"));
    const item=el("button",label);item.title=label;item.onclick=()=>goFolder(folder.slice(0,i));trail.append(item);
  });
  const inside=movies.filter(m=>folder.every((name,i)=>name===m.folders[i]));
  const children=new Map();
  for(const m of inside){
    const name=m.folders[folder.length];if(name)children.set(name,(children.get(name)||0)+1);
  }
  if(folder.length&&children.size){
    const toggle=el("button","하위 폴더 포함");toggle.id="subs";trail.append(el("span"),toggle);pressed("subs",subfolders);
    toggle.onclick=()=>{subfolders=!subfolders;render()};
  }
  for(const [name,count] of [...children].sort((x,y)=>x[0].localeCompare(y[0],"ko",{numeric:true}))){
    const item=el("button");item.title=name;item.append(el("span",name),el("small",count));item.onclick=()=>goFolder([...folder,name]);folders.append(item);
  }
  return subfolders?inside:inside.filter(m=>m.folders.length===folder.length);
}
function render(reset=true){
  if(reset)limit=48;
  const query=$("search").value.trim().toLowerCase();
  filtered=folderList().filter(m=>
    [m.title,m.ext||"",...m.folders].some(t=>t.toLowerCase().includes(query))&&
    (filter==="all"||(filter==="translated"?m.translated:(m.progress?.time||0)>0))
  );
  const sort=$("sort").value;
  if(sort==="title")filtered.sort((x,y)=>x.title.localeCompare(y.title,"ko",{numeric:true}));
  else if(sort==="recent")filtered.sort((x,y)=>(y.progress?.at||0)-(x.progress?.at||0));
  else if(sort==="newest")filtered.sort((x,y)=>(y.modifiedAt||0)-(x.modifiedAt||0));
  else if(sort==="size")filtered.sort((x,y)=>(y.sizeBytes||0)-(x.sizeBytes||0));
  $("count").textContent=filtered.length+"개";
  const grid=$("grid");grid.classList.toggle("list",listMode);grid.replaceChildren();reqButtons=[];
  $("notice").textContent=filtered.length?"":"조건에 맞는 영상이 없습니다.";
  for(const m of filtered.slice(0,limit)){
    const card=el("button"),pic=el("div"),img=el("img"),meta=el("div"),badges=el("div");
    card.className="card";pic.className="thumb";meta.className="meta";badges.className="badges";
    img.alt="";img.loading="lazy";img.decoding="async";img.onerror=()=>img.remove();img.src="poster/"+m.id;pic.append(img);
    if(m.translated){const b=el("span","번역 자막");b.className="badge tr";badges.append(b)}
    if(m.ext){const b=el("span",m.ext);b.className="badge";badges.append(b)}
    if(badges.children.length)pic.append(badges);
    if(m.progress?.duration>0){const d=el("span",time(m.progress.duration));d.className="dur";pic.append(d)}
    if(m.progress?.time>0&&m.progress?.duration>0){
      const bar=el("progress");bar.max=m.progress.duration;bar.value=m.progress.time;pic.append(bar);
    }
    meta.append(el("strong",m.title));
    const sub=el("div");sub.className="submeta";
    const path=el("small",m.folders.join(" › "));path.className="path";path.title=path.textContent;sub.append(path);
    const sz=fmtBytes(m.sizeBytes);if(sz)sub.append(el("small","· "+sz));
    if(m.progress?.time>0)sub.append(el("small","· "+time(m.progress.time)+" 이어보기"));
    meta.append(sub);
    card.title=m.title;card.append(pic,meta);
    card.onclick=()=>multi?addExtra(m):play(m);
    const item=el("div"),dl=el("a");item.className="item";dl.className="dl";
    downloadLink(dl,"download/"+m.id,m.title+" 다운로드"+(sz?" ("+sz+")":""));
    item.append(card,dl);
    if(!m.translated){
      const req=el("button");req.onclick=()=>requestTranslation(req,m);paintRequest(req,m);reqButtons.push([req,m]);item.append(req);
    }
    grid.append(item);
  }
  $("more").hidden=filtered.length<=limit;navigation();
}
function navigation(){
  const i=filtered.indexOf(current);$("prev").disabled=i<=0;$("next").disabled=i<0||i+1>=filtered.length;
}
function advance(delta){cancelNext();const i=filtered.indexOf(current);if(i>=0&&filtered[i+delta])play(filtered[i+delta])}
function updateMediaSession(m){
  if(!("mediaSession" in navigator))return;
  try{
    navigator.mediaSession.metadata=new MediaMetadata({
      title:m.title,artist:m.folders.join(" › "),album:"VAutoLang",
      artwork:[{src:"poster/"+m.id,sizes:"480x270",type:"image/jpeg"}]
    });
    navigator.mediaSession.setActionHandler("play",()=>v.play().catch(()=>{}));
    navigator.mediaSession.setActionHandler("pause",()=>v.pause());
    navigator.mediaSession.setActionHandler("seekbackward",()=>seekBy(-10));
    navigator.mediaSession.setActionHandler("seekforward",()=>seekBy(10));
    navigator.mediaSession.setActionHandler("previoustrack",()=>advance(-1));
    navigator.mediaSession.setActionHandler("nexttrack",()=>advance(1));
  }catch{}
}
function source(path,at){
  v.src=path;
  v.onloadedmetadata=()=>{if(at>0&&at<v.duration)v.currentTime=at;v.playbackRate=+$("speed").value};
  v.play().catch(()=>{});
}
function play(m){
  cancelNext();save();epoch++;current=m;lastSaved=0;clearLoop();setMulti(false);
  $("watch").hidden=false;$("multi").hidden=false;$("heading").textContent="다른 영상";
  $("title").textContent=m.title;$("note").textContent="";$("find").value="";$("offset").value="0";
  $("convert").disabled=false;$("convert").textContent="호환 MP4 준비";$("convertBar").hidden=true;
  $("options").open=false;$("dlCompat").hidden=true;
  const size=fmtBytes(m.sizeBytes);
  downloadLink($("dlVideo"),"download/"+m.id,"원본 영상 다운로드",["영상 다운로드",m.ext,size].filter(Boolean).join(" · "));
  $("reqNow").onclick=()=>requestTranslation($("reqNow"),m);paintRequest($("reqNow"),m);
  v.poster="poster/"+m.id;
  source("video/"+m.id,m.progress?.time||0);
  updateMediaSession(m);loadCaptions();navigation();window.scrollTo({top:0,behavior:"smooth"});
}
function back(){
  cancelNext();save();epoch++;captionRequest++;current=null;v.pause();v.removeAttribute("src");v.load();
  $("watch").hidden=true;$("subOverlay").hidden=true;
  $("extras").replaceChildren();setMulti(false);$("multi").hidden=true;$("heading").textContent="영상 라이브러리";
  render(false);window.scrollTo(0,0);
}
function setMulti(on){multi=on;pressed("multi",on);$("multi").textContent=on?"영상 선택 중 · 완료":"멀티 뷰 추가"}
function addExtra(m){
  if($("extras").children.length>=7){$("notice").textContent="최대 8개 영상을 동시에 볼 수 있습니다.";return}
  const box=el("div"),extra=el("video"),close=el("button","닫기");
  box.className="extra";extra.controls=true;extra.muted=true;extra.playsInline=true;extra.src="video/"+m.id;
  close.onclick=()=>{extra.pause();box.remove()};box.append(extra,close,el("p",m.title));$("extras").append(box);
  extra.play().catch(()=>{});box.scrollIntoView({block:"center"});
}
function clearLoop(){a=b=null;$("start").textContent="A 시작점";$("end").textContent="B 종료점";$("end").disabled=true}
function seekBy(delta){
  v.currentTime=Math.max(0,Math.min(v.duration||Infinity,v.currentTime+delta));
  toast((delta>0?"+":"")+delta+"초");
}
function renderOverlayCue(item){
  const box=$("subOverlay");
  if(!$("lang").value||!item){box.hidden=true;box.replaceChildren();return}
  const inner=el("div");inner.className="sub-box";
  inner.append(el("span",item.text));
  if(item.orig&&item.orig!==item.text){
    const sub=el("span",item.orig);sub.className="sub-orig";inner.append(sub);
  }
  box.replaceChildren(inner);box.hidden=false;
}
function update(){
  if(b!==null&&v.currentTime>=b){v.currentTime=a;return}
  if(Date.now()-lastSaved>4000){save();lastSaved=Date.now()}
  const t=v.currentTime-Number($("offset").value);
  let lo=0,hi=lines.length;
  while(lo<hi){const mid=(lo+hi)>>1;if(lines[mid].startTime<=t)lo=mid+1;else hi=mid}
  const i=lo&&lines[lo-1].endTime>t?lo-1:-1;
  if(i===active)return;
  const rows=$("lines");rows.children[active]?.classList.remove("active");active=i;
  renderOverlayCue(i>=0?lines[i]:null);
  const row=rows.children[i];
  if(row&&!row.hidden){
    row.classList.add("active");
    if(follow&&Date.now()>scrollPause){
      rows.scrollTop+=row.getBoundingClientRect().top-rows.getBoundingClientRect().top-rows.clientHeight*.33;
    }
  }
}
function setCaptions(){
  const mode=$("lang").value;
  if(mode)selected=mode;
  lines=captions[mode||selected]||[];active=-1;
  const delay=Math.max(-60,Math.min(60,+$("offset").value||0));$("offset").value=delay;
  const panel=$("lines");panel.replaceChildren();
  if(!track)track=v.addTextTrack("subtitles","VAutoLang");
  track.mode="hidden";while(track.cues?.length)track.removeCue(track.cues[0]);
  for(const c of lines){
    const start=Math.max(0,c.startTime+delay),end=c.endTime+delay;
    const combined=c.orig&&c.orig!==c.text?c.text+"\n"+c.orig:c.text;
    if(window.VTTCue&&end>start)track.addCue(new VTTCue(start,end,combined.replaceAll("&","&amp;").replaceAll("<","&lt;")));
    const row=el("button"),body=el("span");
    body.append(el("span",c.text));
    if(c.orig&&c.orig!==c.text){const o=el("span",c.orig);o.className="sub2";body.append(o)}
    row.append(el("time",time(start)),body);
    row.onclick=()=>{v.currentTime=start;v.play().catch(()=>{})};
    panel.append(row);
  }
  // 커스텀 오버레이가 표시 중일 때는 네이티브 트랙 중복 표시를 방지(iOS 네이티브 전체화면에서는 webkitPresentationMode로 표시)
  track.mode="hidden";
  if(!lines.length)panel.textContent="표시할 대본이 없습니다.";
  $("dlVtt").disabled=$("dlSrt").disabled=!mode||!lines.length;
  searchLines();update();
}
function searchLines(){
  const q=$("find").value.trim().toLowerCase(),children=[...$("lines").children];
  let visible=0;
  for(const row of children){const hit=!q||row.textContent.toLowerCase().includes(q);row.hidden=!hit;if(hit)visible++}
  $("findCount").textContent=q&&children.length?`${visible}/${children.length}`:"";
}
async function loadCaptions(){
  const id=++captionRequest;
  $("lang").replaceChildren(new Option("자막 끄기",""));captions={};setCaptions();$("lines").textContent="자막 불러오는 중…";
  try{
    const res=await fetch("captions/"+current.id);if(!res.ok)throw Error();
    const data=await res.json();if(id!==captionRequest)return;
    const langs=Object.keys(data.translations);
    if(data.original.length){captions.original=data.original;$("lang").add(new Option("원문","original"))}
    for(const lang of langs){
      const tr=data.translations[lang];
      captions["t:"+lang]=tr;$("lang").add(new Option("번역 · "+lang,"t:"+lang));
      if(data.original.length&&tr.length===data.original.length){
        captions["dual:"+lang]=tr.map((c,idx)=>({...c,orig:data.original[idx]?.text||""}));
        $("lang").add(new Option("이중 자막 · "+lang,"dual:"+lang));
      }
    }
    if(langs.length)current.translated=true;
    const preferred=langs.find(x=>x.startsWith("ko"))||langs[0];
    const defaultMode=preferred?(captions["dual:"+preferred]?"dual:"+preferred:"t:"+preferred):(data.original.length?"original":"");
    $("lang").value=captions[selected]?selected:defaultMode;
    setCaptions();
  }catch{if(id===captionRequest)$("lines").textContent="자막을 가져올 수 없습니다. 새로 고침을 눌러 주세요."}
}
async function convert(){
  const id=epoch,q=$("quality").value,path="compatible/"+current.id+"?q="+q,at=v.currentTime;
  $("convert").disabled=true;$("convertBar").hidden=false;$("convertProg").value=0.02;$("convertPct").textContent="2%";
  $("note").textContent=`Mac에서 호환 MP4(${q}p) 준비 중…`;
  try{
    let res=await fetch(path,{method:"POST",headers:{"X-Playback":"convert"}});
    while(id===epoch&&res.status===202){
      const p=Number(res.headers.get("X-Convert-Progress")||0);
      if(p>0){$("convertProg").value=p;$("convertPct").textContent=Math.round(p*100)+"%"}
      await new Promise(r=>setTimeout(r,1200));if(id!==epoch)return;
      res=await fetch(path,{method:"HEAD"});
    }
    if(id!==epoch)return;
    if(res.status===409)throw Error("다른 영상을 변환 중입니다. 잠시 후 다시 시도하세요.");
    if(!res.ok)throw Error("호환 영상 준비 실패 · Mac의 FFmpeg 설치와 여유 공간을 확인하세요.");
    $("convertBar").hidden=true;$("note").textContent=`호환 MP4(${q}p) 스트리밍 중`;source(path,at);
    downloadLink($("dlCompat"),path+"&dl=1","변환한 MP4 다운로드",`변환한 MP4 다운로드 · ${q}p`);$("dlCompat").hidden=false;
  }catch(e){if(id===epoch){$("convertBar").hidden=true;$("note").textContent=e.message;$("convert").disabled=false}}
}
function speed(rate){
  const s=$("speed");if(![...s.options].some(o=>+o.value===rate))s.add(new Option(rate+"×",rate));
  s.value=rate;v.playbackRate=rate;
}
for(const rate of [.25,.5,.75,1,1.25,1.5,1.75,2,2.5,3])$("speed").add(new Option(rate+"×",rate));
speed(1);$("speed").onchange=()=>speed(+$("speed").value);
v.ontimeupdate=update;
v.onpause=()=>{if(v.paused&&v.readyState)save()};
v.onended=()=>{
  save();
  const idx=filtered.indexOf(current);
  if(auto&&idx>=0&&idx+1<filtered.length){
    let remain=3;$("nextLabel").textContent=`${remain}초 후 다음 영상`;$("nextBanner").hidden=false;
    clearInterval(nextTimer);
    nextTimer=setInterval(()=>{remain--;if(remain<=0){advance(1)}else{$("nextLabel").textContent=`${remain}초 후 다음 영상`}},1000);
  }
};
v.onerror=()=>{if(current){$("note").textContent="이 브라우저에서 직접 재생되지 않으면 호환 MP4를 준비하세요.";$("options").open=true}};
v.addEventListener("webkitpresentationmodechanged",()=>{
  if(track)track.mode=v.webkitPresentationMode==="fullscreen"&&$("lang").value?"showing":"hidden";
});
wrap.addEventListener("touchend",e=>{
  if(e.target.closest("button"))return;
  const now=Date.now();
  if(now-lastTap<280){
    const rect=wrap.getBoundingClientRect(),x=(e.changedTouches[0]?.clientX||0)-rect.left;
    if(x<rect.width*.38)seekBy(-10);else if(x>rect.width*.62)seekBy(10);
    lastTap=0;
  }else lastTap=now;
},{passive:true});

$("convert").onclick=convert;$("lang").onchange=setCaptions;$("refresh").onclick=loadCaptions;
$("offset").onchange=setCaptions;
$("size").onchange=()=>document.documentElement.style.setProperty("--sub-size",$("size").value);
$("subPos").onchange=()=>$("subOverlay").classList.toggle("top",$("subPos").value==="top");
$("subBg").onchange=()=>document.documentElement.style.setProperty("--sub-bg",$("subBg").value);
$("fit").onchange=()=>v.style.objectFit=$("fit").value;
for(const [id,type] of [["dlVtt","vtt"],["dlSrt","srt"]])$(id).onclick=()=>{
  if(!current||!$("lang").value)return;
  const link=el("a");link.href=type+"/"+current.id+"/"+encodeURIComponent($("lang").value)+"?dl=1";link.setAttribute("download","");
  document.body.append(link);link.click();link.remove();
};
$("copyLine").onclick=async()=>{
  const text=active>=0?lines[active]?.text:"";if(!text)return;
  try{await navigator.clipboard.writeText(text);toast("대사 복사됨")}catch{}
};
$("follow").onclick=()=>{follow=!follow;pressed("follow",follow)};
$("viewMode").onclick=()=>{listMode=!listMode;pressed("viewMode",listMode);$("viewMode").textContent=listMode?"그리드 보기":"리스트 보기";render(false)};
$("lines").onwheel=$("lines").ontouchstart=()=>scrollPause=Date.now()+7000;
$("find").oninput=searchLines;$("search").oninput=()=>render();$("sort").onchange=()=>render();
$("more").onclick=()=>{limit+=48;render(false)};
for(const key of ["all","translated","resume"])$(key).onclick=()=>{pressed(filter,false);filter=key;pressed(key,true);render()};
$("back").onclick=$("brand").onclick=back;$("next").onclick=()=>advance(1);$("prev").onclick=()=>advance(-1);
$("nextNow").onclick=()=>advance(1);$("nextCancel").onclick=cancelNext;
$("wide").onclick=()=>pressed("wide",$("stage").classList.toggle("wide"));
$("minus").onclick=()=>seekBy(-10);$("plus").onclick=()=>seekBy(10);
$("repeat").onclick=()=>{v.loop=!v.loop;pressed("repeat",v.loop)};
$("start").onclick=()=>{clearLoop();a=v.currentTime;$("start").textContent="A "+time(a);$("end").disabled=false};
$("end").onclick=()=>{if(v.currentTime>a+.2){b=v.currentTime;$("end").textContent="B "+time(b);v.currentTime=a}};
$("clear").onclick=clearLoop;$("auto").onclick=()=>{auto=!auto;pressed("auto",auto)};
$("multi").onclick=()=>setMulti(!multi);
$("pip").hidden=!document.pictureInPictureEnabled;
$("pip").onclick=async()=>{try{if(document.pictureInPictureElement)await document.exitPictureInPicture();else await v.requestPictureInPicture()}catch{$("note").textContent="화면 속 화면을 사용할 수 없습니다."}};
$("full").onclick=()=>{
  if(document.fullscreenElement)document.exitFullscreen();
  else if(wrap.requestFullscreen)wrap.requestFullscreen().catch(()=>v.webkitEnterFullscreen?.());
  else v.webkitEnterFullscreen?.();
};
document.addEventListener("keydown",e=>{
  if(!current||e.target.matches("input,select,textarea,video")||e.ctrlKey||e.metaKey||e.altKey)return;
  const key=e.key.toLowerCase();
  const action={
    " ":()=>v.paused?v.play():v.pause(),
    arrowleft:()=>seekBy(-10),arrowright:()=>seekBy(10),
    arrowup:()=>{v.volume=Math.min(1,v.volume+.05);toast("음량 "+Math.round(v.volume*100)+"%")},
    arrowdown:()=>{v.volume=Math.max(0,v.volume-.05);toast("음량 "+Math.round(v.volume*100)+"%")},
    m:()=>{v.muted=!v.muted;toast(v.muted?"음소거":"음소거 해제")},
    f:$("full").onclick,
    c:()=>{$("lang").value=$("lang").value?"":selected;setCaptions()},
    "[":()=>{const r=Math.max(.25,+(v.playbackRate-.1).toFixed(2));speed(r);toast(r+"×")},
    "]":()=>{const r=Math.min(3,+(v.playbackRate+.1).toFixed(2));speed(r);toast(r+"×")}
  }[key];
  if(typeof action==="function"){e.preventDefault();action()}
});
window.addEventListener("pagehide",()=>save(true));

async function checkHealth(){
  try{
    const res=await fetch("ping",{cache:"no-store"});
    if(!res.ok)throw Error();
    $("status").textContent="Mac 연결됨";$("status").classList.remove("off");
  }catch{
    $("status").textContent="재연결 중…";$("status").classList.add("off");
  }
}
Promise.all([
  fetch("list").then(r=>r.json()),
  fetch("progress").then(r=>r.ok?r.json():{}).catch(()=>({}))
]).then(([data,remoteProgress])=>{
  movies=data;
  for(const m of movies)m.progress=mergeProgress(localPos(m),remoteProgress[m.id]);
  $("status").textContent="Mac 연결됨";$("status").classList.remove("off");
  render();
  setInterval(checkHealth,15000);
  loadRequests();setInterval(()=>{if(!document.hidden)loadRequests()},5000);
}).catch(()=>{
  $("status").textContent="연결 끊김";$("status").classList.add("off");
  $("notice").textContent="Mac에서 공유를 시작한 뒤 이 페이지를 새로 고치세요.";
});
</script>
</html>
"""#
}
