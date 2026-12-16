/// 외부 CDN 없이 사설 네트워크 안에서만 동작하는 플레이어입니다.
enum LibraryWebPage {
    static let html = #"""
<!doctype html>
<html lang="ko">
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1,viewport-fit=cover">
<meta name="referrer" content="no-referrer">
<title>VAutoLang · 영상 라이브러리</title>
<style>
*{box-sizing:border-box} [hidden]{display:none!important}
:root{color-scheme:dark;--bg:#101114;--panel:#1c1e23;--line:#30323a;--dim:#a7aab5;--red:#ff615b;--size:100%}
body{background:var(--bg);color:#f5f5f7;font:15px/1.5 -apple-system,BlinkMacSystemFont,"Segoe UI",sans-serif;margin:0;word-break:keep-all;overflow-wrap:anywhere}
button,select,input{font:inherit;color:inherit;background:var(--panel);border:1px solid var(--line);padding:8px 13px;border-radius:10px;min-height:40px;max-width:100%}
button,select{cursor:pointer;touch-action:manipulation}button:hover,select:hover{background:#343640}
button:disabled{opacity:.4;cursor:default}button[aria-pressed=true]{background:#f5f5f7;color:#101114}
:focus-visible{outline:3px solid var(--red);outline-offset:2px}
header{border-bottom:1px solid var(--line);background:#141519}
main,nav{max-width:1580px;margin:auto;padding:22px clamp(16px,4vw,64px)}
nav,.row{display:flex;gap:10px;align-items:center;flex-wrap:wrap}
nav{padding-block:14px;justify-content:space-between}
#brand{display:flex;align-items:center;gap:9px;font-size:21px;font-weight:750;letter-spacing:-.8px;padding:0;border:0;background:none}
#brand i{background:var(--red);border-radius:9px;width:35px;height:27px;display:grid;place-items:center}
#brand i:before{content:"";border:7px solid transparent;border-left:11px solid #fff;margin-left:9px}
#search{flex:1;min-width:180px;max-width:510px;border-radius:24px;padding-inline:20px}
small,.muted{color:var(--dim);font-size:13px}.live:before{content:"";display:inline-block;width:7px;height:7px;background:#54dd9d;margin-right:8px;border-radius:50%}
h1,h2,p{margin:0}h1{font-size:clamp(22px,2vw,30px);letter-spacing:-.8px}h2{font-size:19px;letter-spacing:-.35px}
.space{flex:1}#filters{margin:16px 0 22px}#filters button{border-radius:22px}
#grid{display:grid;grid-template-columns:repeat(auto-fill,minmax(min(265px,100%),1fr));gap:30px 20px}
.card{text-align:left;border:none;background:none;padding:0;min-width:0;align-self:start}
.card:hover{background:none;color:#ff9089}
.thumb{display:grid;place-items:center;position:relative;aspect-ratio:16/9;border-radius:14px;background:linear-gradient(140deg,#323742,#191b21);overflow:hidden}
.thumb:before{content:"▶";font-size:23px;color:#9599aa}
.thumb img{position:absolute;inset:0;width:100%;height:100%;object-fit:cover;transition:transform .2s}
.card:hover img{transform:scale(1.035)}
.thumb small{position:absolute;right:9px;bottom:9px;background:#101114e8;color:white;padding:3px 7px;border-radius:5px;font-size:12px}
.thumb progress{position:absolute;bottom:0;left:0;height:4px;width:100%;accent-color:var(--red)}
.card strong{display:-webkit-box;-webkit-line-clamp:2;-webkit-box-orient:vertical;overflow:hidden;margin-top:11px;font-size:16px;line-height:1.4}
#watch{margin-bottom:32px;border-bottom:1px solid var(--line);padding-bottom:24px}
#stage{display:grid;grid-template-columns:minmax(0,1fr) minmax(280px,28%);gap:20px;margin:14px 0}
#stage.wide{grid-template-columns:1fr}
#screen{min-width:0} video{display:block;width:100%;background:black;border-radius:14px;max-height:72vh;aspect-ratio:16/9}
video::cue{font-size:var(--size);background:rgba(0,0,0,.75)}
#title{margin:13px 0} #controls{gap:7px}#controls button,#controls select,details button,details select{font-size:14px}
aside{background:var(--panel);border-radius:14px;display:flex;flex-direction:column;min-height:310px;height:0;align-self:stretch;height:100%;max-height:76vh;overflow:hidden}
aside .row{padding:14px}aside input{margin:0 14px 10px;background:var(--bg)}
#lines{overflow:auto;flex:1;min-height:180px;scrollbar-width:thin;padding:0 6px 12px;max-height:58vh}
#lines button{width:100%;border:none;display:flex;align-items:baseline;text-align:left;gap:10px;white-space:pre-line;word-break:normal}
#lines button.active{background:#3c2b30;color:#ffddd7}#lines time{color:#ff928d;font-size:12px;font-variant-numeric:tabular-nums}
details{margin:12px 0;color:#d0d1d8}summary{cursor:pointer;padding:7px 0}details .row{margin:8px 0}
#note,#notice{color:#ffb077;margin:10px 0}#extras{display:grid;grid-template-columns:repeat(auto-fit,minmax(min(300px,100%),1fr));gap:15px}
.extra{min-width:0}.extra button{float:right}.extra p{margin-top:6px}
#more{display:block;margin:24px auto}
@media(max-width:950px){#stage{grid-template-columns:1fr}aside{height:340px;min-height:0}#lines{max-height:240px}}
@media(max-width:650px){#search{order:3;flex-basis:100%;max-width:none}nav{padding-block:9px}main{padding-top:15px}#grid{gap:22px}#filters{gap:7px}button,select{padding:8px 11px;min-height:42px}#stage{gap:8px}#title{font-size:17px}#count{order:4}}
#trail{margin:17px 0 10px;gap:6px;color:var(--dim)}
#trail button{border:0;background:none;min-height:36px;padding:4px 6px;max-width:280px;overflow:hidden;white-space:nowrap;text-overflow:ellipsis}
#trail button:hover{background:var(--line)}#trail button:last-of-type{color:#fff;font-weight:650}
#folders{display:grid;grid-template-columns:repeat(auto-fill,minmax(min(210px,100%),1fr));gap:10px;max-height:185px;overflow:auto}
#folders button{display:flex;align-items:center;gap:11px;min-height:50px;text-align:left}
#folders button:before{content:"";width:22px;height:16px;flex:none;border-radius:3px;background:#86baff;clip-path:polygon(0 0,40% 0,53% 16%,100% 16%,100% 100%,0 100%)}
#folders span,.path{white-space:nowrap;text-overflow:ellipsis;overflow:hidden}
#folders small{margin-left:auto}.path{display:block;margin-top:3px}
@media(max-width:650px){#folders{grid-template-columns:repeat(2,minmax(0,1fr));max-height:174px}#folders button{padding:8px;gap:7px;font-size:14px}}
</style>
<header><nav>
<button id="brand" aria-label="라이브러리로"><i></i>VAutoLang</button>
<input type="search" id="search" placeholder="영상 제목 또는 폴더 검색" aria-label="영상 제목 또는 폴더 검색">
<small class="live" id="status">연결 중</small>
</nav></header>
<main>
<section id="watch" hidden>
<div class="row"><button id="back">‹ 목록</button><span class="space"></span><button id="prev">이전</button><button id="next">다음</button><button id="wide" aria-pressed="false">넓게 보기</button></div>
<div id="stage">
<div id="screen">
<video id="video" controls playsinline preload="metadata"></video>
<div id="note" role="status"></div>
<h2 id="title"></h2>
<div class="row" id="controls">
<button id="minus">−10초</button><button id="plus">+10초</button>
<select id="speed" aria-label="재생 속도"></select>
<select id="lang" aria-label="자막 언어"></select>
<button id="repeat" aria-pressed="false">반복</button>
<button id="pip">화면 속 화면</button><button id="full">전체 화면</button>
</div>
<details id="options"><summary>재생 및 자막 설정</summary>
<div class="row"><label>화면 <select id="fit"><option value="contain">맞춤</option><option value="cover">채우기</option><option value="fill">늘이기</option></select></label>
<label>자막 크기 <select id="size"><option>80%</option><option selected>100%</option><option>125%</option><option>150%</option><option>200%</option></select></label>
<label>자막 지연(초) <input id="offset" type="number" min="-60" max="60" value="0" step="0.1" style="width:86px"></label></div>
<div class="row"><button id="start">A 시작점</button><button id="end">B 종료점</button><button id="clear">구간 해제</button><button id="auto" aria-pressed="false">자동 다음</button><button id="convert">호환 MP4 준비</button></div>
<small>스페이스 재생 · ← → 10초 이동 · ↑ ↓ 음량 · M 음소거 · F 전체 화면 · C 자막 · [ ] 배속</small>
</details>
</div>
<aside><div class="row"><b>대본</b><span class="space"></span><button id="refresh">자막 새로 고침</button></div>
<input type="search" id="find" placeholder="대본 검색" aria-label="대본 검색"><div id="lines"></div></aside>
</div>
<div id="extras"></div>
</section>
<div class="row"><h1 id="heading">영상 라이브러리</h1><span id="count" class="muted"></span><span class="space"></span>
<select id="sort" aria-label="영상 정렬"><option value="default">기본 순서</option><option value="title">제목순</option><option value="recent">최근 시청순</option></select></div>
<div id="trail" class="row" aria-label="현재 폴더"></div>
<div id="folders" aria-label="하위 폴더"></div>
<div id="filters" class="row"><button id="all" aria-pressed="true">전체</button><button id="translated">번역 있음</button><button id="resume">이어보기</button><span class="space"></span><button id="multi" aria-pressed="false" hidden>멀티 뷰 추가</button></div>
<p id="notice" role="status"></p><div id="grid"></div><button id="more" hidden>더 보기</button>
</main>
<script>
"use strict";
const $=id=>document.getElementById(id),v=$("video"),el=(tag,text)=>{let n=document.createElement(tag);if(text!==undefined)n.textContent=text;return n};
let movies=[],filtered=[],current=null,filter="all",limit=48,epoch=0,captionRequest=0,track=null,lines=[],active=-1,selected="",captions={},a=null,b=null,lastSaved=0,auto=false,multi=false,scrollPause=0;
const position=m=>{try{return JSON.parse(localStorage.getItem("val-"+m.id))||{}}catch{return {}}};
function save(){
 if(!current||!Number.isFinite(v.duration)||v.currentTime<.2)return;
 let p={at:Date.now(),time:v.ended||v.duration-v.currentTime<1?0:v.currentTime,duration:v.duration};
 current.progress=p;
 try{localStorage.setItem("val-"+current.id,JSON.stringify(p))}catch{}
}
const time=t=>[Math.floor(t/3600),Math.floor(t/60)%60,Math.floor(t)%60].slice(t>=3600?0:1).map(n=>String(n).padStart(2,"0")).join(":");
function pressed(id,on){$(id).setAttribute("aria-pressed",String(on))}
let folder=[],subfolders=true;
function goFolder(path){
 folder=path;subfolders=true;render()
}
function folderList(){
 const trail=$("trail"),folders=$("folders");
 trail.replaceChildren();folders.replaceChildren();
 ["모든 폴더",...folder].forEach((label,i)=>{
   if(i)trail.append(el("span","›"));
   const item=el("button",label);item.title=label;item.onclick=()=>goFolder(folder.slice(0,i));trail.append(item)
 });
 const inside=movies.filter(m=>folder.every((name,i)=>name===m.folders[i]));
 const children=new Map();
 for(const m of inside){
   const name=m.folders[folder.length];if(name)children.set(name,(children.get(name)||0)+1)
 }
 if(folder.length&&children.size){
   const toggle=el("button","하위 폴더 포함");toggle.id="subs";trail.append(el("span"),toggle);pressed("subs",subfolders);
   toggle.onclick=()=>{subfolders=!subfolders;render()}
 }
 for(const [name,count] of [...children].sort((a,b)=>a[0].localeCompare(b[0],"ko",{numeric:true}))){
   const item=el("button");item.title=name;item.append(el("span",name),el("small",count));item.onclick=()=>goFolder([...folder,name]);folders.append(item)
 }
 return subfolders?inside:inside.filter(m=>m.folders.length===folder.length)
}
function render(reset=true){
 if(reset)limit=48;
 const query=$("search").value.trim().toLowerCase();
 filtered=folderList().filter(m=>[m.title,...m.folders].some(t=>t.toLowerCase().includes(query))&&(filter==="all"|| (filter==="translated"?m.translated:m.progress.time>0)));
 if($("sort").value==="title")filtered.sort((x,y)=>x.title.localeCompare(y.title,"ko",{numeric:true}));
 if($("sort").value==="recent")filtered.sort((x,y)=>(y.progress.at||0)-(x.progress.at||0));
 $("count").textContent=filtered.length+"개";
 $("grid").replaceChildren();
 $("notice").textContent=filtered.length?"":"조건에 맞는 영상이 없습니다.";
 for(const m of filtered.slice(0,limit)){
  const card=el("button"),pic=el("div"),img=el("img");card.className="card";pic.className="thumb";
  img.alt="";img.loading="lazy";img.onerror=()=>img.remove();img.src="poster/"+m.id;pic.append(img);
  if(m.translated)pic.append(el("small","번역 자막"));
  if(m.progress.time){let bar=el("progress");bar.max=m.progress.duration;bar.value=m.progress.time;pic.append(bar)}
  card.append(pic,el("strong",m.title));card.title=m.title;
  const path=el("small",m.folders.join(" › "));path.className="path";path.title=path.textContent;card.append(path);
  if(m.progress.time)card.append(el("small",time(m.progress.time)+"부터 이어보기"));
  card.onclick=()=>multi?addExtra(m):play(m);$("grid").append(card)
 }
 $("more").hidden=filtered.length<=limit;navigation()
}
function navigation(){
 const i=filtered.indexOf(current);$("prev").disabled=i<=0;$("next").disabled=i<0||i+1>=filtered.length
}
function advance(delta){let i=filtered.indexOf(current);if(i>=0&&filtered[i+delta])play(filtered[i+delta])}
function source(path,at){
 v.src=path;
 v.onloadedmetadata=()=>{if(at>0&&at<v.duration)v.currentTime=at;v.playbackRate=+$("speed").value};
 v.play().catch(()=>{})
}
function play(m){
 save();epoch++;current=m;lastSaved=0;clearLoop();setMulti(false);
 $("watch").hidden=false;$("multi").hidden=false;$("heading").textContent="다른 영상";
 $("title").textContent=m.title;$("note").textContent="";$("find").value="";$("offset").value="0";
 $("convert").disabled=false;$("convert").textContent="호환 MP4 준비";$("options").open=false;
 v.poster="poster/"+m.id;
 source("video/"+m.id,m.progress.time);
 loadCaptions();navigation();window.scrollTo(0,0)
}
function back(){
 save();epoch++;captionRequest++;current=null;v.pause();v.removeAttribute("src");v.load();$("watch").hidden=true;
 $("extras").replaceChildren();setMulti(false);$("multi").hidden=true;$("heading").textContent="영상 라이브러리";render(false);window.scrollTo(0,0)
}
function setMulti(on){multi=on;pressed("multi",on);$("multi").textContent=on?"영상 선택 중 · 완료":"멀티 뷰 추가"}
function addExtra(m){
 if($("extras").children.length>=7){$("notice").textContent="최대 8개 영상을 볼 수 있습니다.";return}
 const box=el("div"),extra=el("video"),close=el("button","닫기");
 box.className="extra";extra.controls=true;extra.muted=true;extra.playsInline=true;extra.src="video/"+m.id;
 close.onclick=()=>{extra.pause();box.remove()};box.append(extra,close,el("p",m.title));$("extras").append(box);
 extra.play().catch(()=>{});box.scrollIntoView({block:"center"})
}
function clearLoop(){a=b=null;$("start").textContent="A 시작점";$("end").textContent="B 종료점";$("end").disabled=true}
function update(){
 if(b!==null&&v.currentTime>=b){v.currentTime=a;return}
 if(Date.now()-lastSaved>4000){save();lastSaved=Date.now()}
 let t=v.currentTime-Number($("offset").value),lo=0,hi=lines.length;
 while(lo<hi){let mid=(lo+hi)>>1;if(lines[mid].startTime<=t)lo=mid+1;else hi=mid}
 let i=lo&&lines[lo-1].endTime>t?lo-1:-1;if(i===active)return;
 const rows=$("lines");rows.children[active]?.classList.remove("active");active=i;
 const row=rows.children[i];if(row&&!row.hidden){row.classList.add("active");if(Date.now()>scrollPause)rows.scrollTop+=row.getBoundingClientRect().top-rows.getBoundingClientRect().top-rows.clientHeight*.33}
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
  if(window.VTTCue&&end>start)track.addCue(new VTTCue(start,end,c.text.replaceAll("&","&amp;").replaceAll("<","&lt;")));
  const row=el("button");row.append(el("time",time(start)),el("span",c.text));row.onclick=()=>{v.currentTime=start;v.play().catch(()=>{})};panel.append(row)
 }
 track.mode=mode?"showing":"disabled";
 if(!lines.length)panel.textContent="표시할 대본이 없습니다.";
 searchLines();update()
}
function searchLines(){let q=$("find").value.trim().toLowerCase();for(const row of $("lines").children)row.hidden=!row.textContent.toLowerCase().includes(q)}
async function loadCaptions(){
 let id=++captionRequest;
 $("lang").replaceChildren(new Option("자막 끄기",""));captions={};setCaptions();$("lines").textContent="자막 불러오는 중…";
 try{
  const res=await fetch("captions/"+current.id);if(!res.ok)throw Error();
  const data=await res.json();if(id!==captionRequest)return;
  const langs=Object.keys(data.translations);
  if(data.original.length){captions.original=data.original;$("lang").add(new Option("원문","original"))}
  for(let lang of langs){captions["t:"+lang]=data.translations[lang];$("lang").add(new Option("번역 · "+lang,"t:"+lang))}
  if(langs.length)current.translated=true;
  const preferred=langs.find(x=>x.startsWith("ko"))||langs[0];
  $("lang").value=captions[selected]?selected:preferred?"t:"+preferred:data.original.length?"original":"";
  setCaptions()
 }catch{if(id===captionRequest)$("lines").textContent="자막을 가져올 수 없습니다. 새로 고침을 눌러 주세요."}
}
async function convert(){
 const id=epoch,path="compatible/"+current.id,at=v.currentTime;
 $("convert").disabled=true;$("note").textContent="Mac에서 호환 영상 준비 중… 긴 영상은 시간이 걸립니다.";
 try{
  let res=await fetch(path,{method:"POST",headers:{"X-Playback":"convert"}});
  while(id===epoch&&res.status===202){await new Promise(r=>setTimeout(r,2000));if(id!==epoch)return;res=await fetch(path,{method:"HEAD"})}
  if(id!==epoch)return;
  if(res.status===409)throw Error("다른 영상을 변환 중입니다. 잠시 후 다시 시도하세요.");
  if(!res.ok)throw Error("호환 영상 준비 실패 · Mac의 FFmpeg 설치와 여유 공간을 확인하세요.");
  $("note").textContent="호환 MP4 사용 중";source(path,at)
 }catch(e){if(id===epoch){$("note").textContent=e.message;$("convert").disabled=false}}
}
function speed(rate){let s=$("speed");if(![...s.options].some(o=>+o.value===rate))s.add(new Option(rate+"×",rate));s.value=rate;v.playbackRate=rate}
for(const rate of [.25,.5,.75,1,1.25,1.5,1.75,2,2.5,3])$("speed").add(new Option(rate+"×",rate));
speed(1);$("speed").onchange=()=>speed(+$("speed").value);
v.ontimeupdate=update;v.onpause=()=>{if(v.paused&&v.readyState)save()};v.onended=()=>{save();if(auto)advance(1)};
v.onerror=()=>{if(current){$("note").textContent="이 브라우저에서 재생되지 않으면 호환 MP4를 준비하세요.";$("options").open=true}};
$("convert").onclick=convert;$("lang").onchange=setCaptions;$("refresh").onclick=loadCaptions;
$("offset").onchange=setCaptions;$("size").onchange=()=>document.documentElement.style.setProperty("--size",$("size").value);
$("fit").onchange=()=>v.style.objectFit=$("fit").value;
$("lines").onwheel=$("lines").ontouchstart=()=>scrollPause=Date.now()+7000;
$("find").oninput=searchLines;$("search").oninput=()=>render();$("sort").onchange=()=>render();
$("more").onclick=()=>{limit+=48;render(false)};
for(let key of ["all","translated","resume"])$(key).onclick=()=>{pressed(filter,false);filter=key;pressed(key,true);render()};
$("back").onclick=$("brand").onclick=back;$("next").onclick=()=>advance(1);$("prev").onclick=()=>advance(-1);
$("wide").onclick=()=>pressed("wide",$("stage").classList.toggle("wide"));
$("minus").onclick=()=>v.currentTime=Math.max(0,v.currentTime-10);$("plus").onclick=()=>v.currentTime+=10;
$("repeat").onclick=()=>{v.loop=!v.loop;pressed("repeat",v.loop)};
$("start").onclick=()=>{clearLoop();a=v.currentTime;$("start").textContent="A "+time(a);$("end").disabled=false};
$("end").onclick=()=>{if(v.currentTime>a+.2){b=v.currentTime;$("end").textContent="B "+time(b);v.currentTime=a}};
$("clear").onclick=clearLoop;$("auto").onclick=()=>{auto=!auto;pressed("auto",auto)};
$("multi").onclick=()=>setMulti(!multi);
$("pip").hidden=!document.pictureInPictureEnabled;
$("pip").onclick=async()=>{try{if(document.pictureInPictureElement)await document.exitPictureInPicture();else await v.requestPictureInPicture()}catch{$("note").textContent="화면 속 화면을 사용할 수 없습니다."}};
$("full").onclick=()=>{if(document.fullscreenElement)document.exitFullscreen();else if(v.requestFullscreen)v.requestFullscreen().catch(()=>v.webkitEnterFullscreen?.());else v.webkitEnterFullscreen?.()};
document.addEventListener("keydown",e=>{
 if(!current||e.target.matches("input,select,textarea,video")||e.ctrlKey||e.metaKey||e.altKey)return;
 const key=e.key.toLowerCase();
 const action={" ":()=>v.paused?v.play():v.pause(),arrowleft:$("minus").onclick,arrowright:$("plus").onclick,
 arrowup:()=>v.volume=Math.min(1,v.volume+.05),arrowdown:()=>v.volume=Math.max(0,v.volume-.05),
 m:()=>v.muted=!v.muted,f:$("full").onclick,c:()=>{$("lang").value=$("lang").value?"":selected;setCaptions()},
 "[":()=>speed(Math.max(.25,+(v.playbackRate-.1).toFixed(2))),"]":()=>speed(Math.min(3,+(v.playbackRate+.1).toFixed(2)))}[key];
 if(typeof action==="function"){e.preventDefault();action()}
});
window.addEventListener("pagehide",save);
fetch("list").then(r=>r.json()).then(data=>{
 movies=data;for(let m of movies)m.progress=position(m);$("status").textContent="Mac 연결됨";render()
}).catch(()=>{$("status").textContent="연결 끊김";$("notice").textContent="Mac에서 공유를 시작한 뒤 이 페이지를 새로 고치세요."})
</script>
</html>
"""#
}
