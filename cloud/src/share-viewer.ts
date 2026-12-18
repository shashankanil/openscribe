/**
 * The page behind a shared meeting link (GET /share/:slug).
 *
 * Security model: the server only ever embeds the ciphertext. The key is read from
 * `location.hash` and never sent anywhere; the snapshot is decrypted with WebCrypto and every
 * piece of it reaches the DOM through `textContent`, text nodes or attributes, never HTML parsing.
 * No remote resources, fonts or analytics. The only request is `<path>/audio` (same origin), and
 * the decrypted audio plays from a blob: URL. The CSP in shares.ts allows exactly that.
 *
 * This module has no imports so it can also be loaded from Node to render review fixtures.
 */
export function viewer(box: string, expires: number, nonce: string): string {
  const sealed = box.replace(/[^A-Za-z0-9+/=]/g, "");
  const until = Number.isFinite(expires) ? Math.trunc(expires) : 0;
  return `<!doctype html>
<html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<meta name="color-scheme" content="light dark"><meta name="referrer" content="no-referrer">
<title>Shared meeting · OpenScribe</title>
<style nonce="${nonce}">${css}</style></head>
<body><div class="wrap">
<header class="bar"><span class="brand">OpenScribe</span><button class="btn" type="button" hidden id="print">Print or save PDF</button></header>
<main id="meeting"><p class="loading">Opening the shared meeting…</p></main>
<noscript><p class="failed">This page decrypts the meeting in your browser, which needs JavaScript.</p></noscript>
<footer id="expiry"></footer>
</div>
<script nonce="${nonce}">const BOX="${sealed}",EXPIRES=${until};${script}</script>
</body></html>`;
}

// Kept as String.raw so the browser code reads as written: no backticks or interpolation inside.
const css = String.raw`
:root{color-scheme:light dark;
--bg:light-dark(#f7f6f2,#171816);--card:light-dark(#ffffff,#1f201d);--raised:light-dark(#eeece6,#2b2c28);
--ink:light-dark(#1e1f1b,#f2f1eb);--sub:light-dark(#5f6159,#aeafa5);--faint:light-dark(#86877e,#7d7e75);
--line:light-dark(#e2e0d8,#31322e);--accent:light-dark(#924b10,#f3bd72);--on-accent:light-dark(#ffffff,#23180a);
--soft:color-mix(in srgb,var(--accent) 13%,transparent);--mark:light-dark(#f6d595,#6e4c1d);
--sticky:0px;--r:14px}
*{box-sizing:border-box}
[hidden]{display:none!important}
html{-webkit-text-size-adjust:100%;text-size-adjust:100%}
body{margin:0;background:var(--bg);color:var(--ink);font:15px/1.6 system-ui,-apple-system,"Segoe UI",Roboto,sans-serif;-webkit-font-smoothing:antialiased;overflow-wrap:anywhere}
.wrap{max-width:880px;margin:0 auto;padding:0 clamp(16px,4.5vw,36px) 40px}
button,input{font:inherit;color:inherit}
button{cursor:pointer}
:focus-visible{outline:2px solid var(--accent);outline-offset:2px}
.sr{position:absolute;width:1px;height:1px;overflow:hidden;clip-path:inset(50%);white-space:nowrap}
svg.i{width:14px;height:14px;flex:none;fill:none;stroke:currentColor;stroke-width:1.6;stroke-linecap:round;stroke-linejoin:round}
svg.f{fill:currentColor;stroke:none}
.bar{display:flex;align-items:center;justify-content:space-between;gap:12px;padding:16px 0;border-bottom:1px solid var(--line)}
.brand{display:flex;align-items:center;gap:9px;font-weight:650;font-size:15px;letter-spacing:-.01em}
.brand:before{content:"";width:8px;height:17px;border-radius:8px;background:var(--accent)}
.btn{display:inline-flex;align-items:center;gap:7px;border:1px solid var(--line);background:var(--card);padding:6px 12px;border-radius:9px;font-size:13px;font-weight:550;line-height:1.4;text-decoration:none;color:var(--ink);white-space:nowrap}
.btn:hover{border-color:color-mix(in srgb,var(--accent) 55%,var(--line))}
h1{font-size:clamp(28px,5.6vw,42px);line-height:1.08;letter-spacing:-.04em;font-weight:720;margin:34px 0 10px;text-wrap:balance}
.meta{overflow:hidden;color:var(--sub);font-size:14px}
.meta>div{display:flex;flex-wrap:wrap;margin-left:-20px}
.meta span:before{content:"·";display:inline-block;width:20px;text-align:center;color:var(--faint)}
.loading,.failed{margin:48px 0;color:var(--sub)}
.player{position:sticky;top:10px;z-index:10;margin-top:24px;display:flex;align-items:center;gap:14px;padding:12px 16px 10px 12px;border:1px solid var(--line);border-radius:var(--r);background:color-mix(in srgb,var(--card) 86%,transparent);-webkit-backdrop-filter:blur(16px) saturate(1.4);backdrop-filter:blur(16px) saturate(1.4);box-shadow:0 10px 30px -18px rgba(0,0,0,.55)}
.play{position:relative;width:44px;height:44px;flex:none;border-radius:50%;border:0;background:var(--accent);color:var(--on-accent);display:grid;place-items:center;transition:transform .15s}
.play.loading{background:color-mix(in srgb,var(--accent) 22%,var(--card));color:var(--accent);cursor:progress}
.play.loading:after{content:"";position:absolute;inset:-3px;border-radius:50%;background:conic-gradient(var(--accent) var(--load,0%),color-mix(in srgb,var(--accent) 22%,transparent) 0);-webkit-mask:radial-gradient(farthest-side,transparent calc(100% - 3px),#000 calc(100% - 2.5px));mask:radial-gradient(farthest-side,transparent calc(100% - 3px),#000 calc(100% - 2.5px))}
.play svg{width:18px;height:18px}
.play:not(:disabled):active{transform:scale(.94)}
.pmain{flex:1;min-width:0}
.scrub{position:relative;height:22px;--p:0%}
.segs{position:absolute;left:0;right:0;top:8px;height:6px;border-radius:6px;background:var(--raised);overflow:hidden;pointer-events:none}
.segs i{position:absolute;top:0;bottom:0;background:color-mix(in srgb,var(--c) 38%,var(--raised));box-shadow:inset -1px 0 var(--card)}
.segs.lit{background:transparent;clip-path:inset(0 calc(100% - var(--p)) 0 0)}
.segs.lit i{background:var(--c)}
.scrub input{position:absolute;inset:0;width:100%;height:100%;margin:0;background:transparent;-webkit-appearance:none;appearance:none;cursor:pointer}
.scrub input::-webkit-slider-runnable-track{height:22px;background:transparent;border:0}
.scrub input::-webkit-slider-thumb{-webkit-appearance:none;width:14px;height:14px;margin-top:4px;border-radius:50%;background:var(--ink);border:2px solid var(--card);box-shadow:0 0 0 1px var(--line)}
.scrub input::-moz-range-track{background:transparent;border:0}
.scrub input::-moz-range-thumb{width:11px;height:11px;border-radius:50%;background:var(--ink);border:2px solid var(--card)}
.player:not([data-state=ready]) .scrub input::-webkit-slider-thumb{visibility:hidden}
.player:not([data-state=ready]) .scrub input::-moz-range-thumb{visibility:hidden}
.status{display:inline-flex;align-items:center;gap:6px;font-variant-numeric:tabular-nums}
.player[data-state=idle] .status{color:var(--ink);font-weight:560;cursor:pointer}
.player[data-state=failed] .segs{opacity:.5}
.prow{display:flex;align-items:center;flex-wrap:wrap;gap:6px 10px;margin-top:3px;font-size:12.5px;color:var(--sub);min-height:26px}
.time{font-variant-numeric:tabular-nums;color:var(--ink);font-weight:560}
.grow{flex:1}
.prow .btn{padding:2px 9px;font-size:12px;border-radius:8px}
.speed{min-width:48px;justify-content:center;font-variant-numeric:tabular-nums}
.jump{display:flex;flex-wrap:wrap;gap:8px;margin-top:22px}
.chip{display:inline-flex;align-items:center;gap:7px;border:1px solid var(--line);background:var(--card);color:var(--ink);border-radius:999px;padding:5px 13px;font-size:13px;font-weight:560}
.chip:hover{border-color:color-mix(in srgb,var(--accent) 55%,var(--line))}
.chip b{font-weight:650;color:var(--accent);font-variant-numeric:tabular-nums}
section{margin-top:40px;scroll-margin-top:calc(var(--sticky) + 16px);min-width:0}
.sh{display:flex;align-items:baseline;gap:10px;margin:0 0 12px}
h2{font-size:20px;letter-spacing:-.025em;line-height:1.2;font-weight:680;margin:0}
h2:focus{outline:none}
.count{color:var(--faint);font-size:13px;font-variant-numeric:tabular-nums}
.card{background:var(--card);border:1px solid var(--line);border-radius:var(--r);padding:18px 20px;min-width:0}
.strip{position:relative;height:8px;border-radius:8px;background:var(--raised);overflow:hidden;margin:0 2px 12px;--p:0%}
.strip i{position:absolute;top:0;bottom:0;background:var(--c);box-shadow:inset -2px 0 var(--bg)}
.strip .head{position:absolute;top:0;bottom:0;left:var(--p);width:3px;margin-left:-1px;background:var(--ink);border-radius:3px}
.topics{position:relative;display:flex;gap:10px;overflow-x:auto;scroll-snap-type:x proximity;padding:2px 2px 10px;scrollbar-width:thin;overscroll-behavior-x:contain}
.topic{flex:0 0 clamp(188px,38%,236px);scroll-snap-align:start;text-align:left;background:var(--card);border:1px solid var(--line);border-radius:12px;padding:0 14px 12px;display:flex;flex-direction:column;gap:6px;overflow:hidden;transition:background .2s,border-color .2s}
.topic:before{content:"";display:block;height:3px;margin:0 -14px 6px;background:var(--c)}
.topic:hover{border-color:color-mix(in srgb,var(--c) 55%,var(--line))}
.topic.on{border-color:var(--c);background:color-mix(in srgb,var(--c) 10%,var(--card))}
.tt{font-weight:630;font-size:14px;line-height:1.35;letter-spacing:-.012em;display:-webkit-box;-webkit-line-clamp:2;-webkit-box-orient:vertical;overflow:hidden;min-height:2.7em}
.tsum{font-size:12.5px;line-height:1.45;color:var(--sub);display:-webkit-box;-webkit-line-clamp:3;-webkit-box-orient:vertical;overflow:hidden}
.tm{margin-top:auto;font-size:12px;color:var(--sub);font-variant-numeric:tabular-nums;display:flex;justify-content:space-between;align-items:center;gap:8px}
.mood{display:inline-flex;align-items:center;gap:5px}
.mood:before{content:"";width:7px;height:7px;border-radius:50%;background:var(--c)}
.duo{display:grid;grid-template-columns:repeat(auto-fit,minmax(min(100%,330px),1fr));gap:0 16px}
.duo>section{display:flex;flex-direction:column}
.duo>section>.card{flex:1}
.talk{display:grid;gap:15px}
.tr{display:grid;grid-template-columns:34px minmax(0,1fr);gap:0 12px;align-items:center}
.top{display:flex;align-items:baseline;gap:6px;min-width:0}
.nm{font-weight:600;font-size:14px;overflow:hidden;text-overflow:ellipsis;white-space:nowrap;min-width:0}
.you{color:var(--faint);font-weight:500;font-size:13px;white-space:nowrap}
.fig{margin-left:auto;padding-left:8px;font-size:12.5px;color:var(--sub);font-variant-numeric:tabular-nums;white-space:nowrap}
.pct{display:inline-block;min-width:3.1em;text-align:right;font-weight:650;color:var(--ink)}
.tr.lead .pct{color:var(--accent)}
.track{height:6px;border-radius:6px;background:var(--raised);margin-top:6px;overflow:hidden}
.track i{display:block;height:100%;width:var(--w);background:var(--c);border-radius:6px}
.av{width:34px;height:34px;border-radius:10px;display:inline-grid;place-items:center;background:var(--c,var(--accent));color:#fff;font-size:12.5px;font-weight:700;letter-spacing:.02em;flex:none;line-height:1}
.av.sm{width:22px;height:22px;border-radius:7px;font-size:9.5px}
.av.plain{color:var(--on-accent)}
.est{margin:16px 0 0;font-size:12px;color:var(--faint)}
.quote{margin:0;display:flex;flex-direction:column;gap:16px;background:linear-gradient(160deg,color-mix(in srgb,var(--accent) 10%,var(--card)),var(--card) 60%)}
.quote blockquote{margin:0;font-size:clamp(18px,2.7vw,22px);line-height:1.42;letter-spacing:-.02em;font-weight:560;text-wrap:pretty}
.quote blockquote:before{content:"\201C";display:block;font:700 56px/1 Georgia,serif;height:30px;color:var(--accent)}
.byline{display:flex;align-items:center;flex-wrap:wrap;gap:8px;font-size:13px;color:var(--sub)}
.byline .grow{min-width:8px}
.md>:first-child{margin-top:0}.md>:last-child{margin-bottom:0}
.md h3{font-size:15.5px;letter-spacing:-.015em;font-weight:680;margin:22px 0 6px}
.md h4{font-size:14px;color:var(--sub);font-weight:650;margin:16px 0 4px}
.md p{margin:0 0 10px}
.md ul{list-style:none;padding:0;margin:4px 0 12px}
.md li{display:grid;grid-template-columns:22px minmax(0,1fr);margin:4px 0}
.md li.sub{margin-left:22px}
.mk{height:1.6em;display:flex;align-items:center}
.mk.dot:before{content:"";width:6px;height:6px;border-radius:50%;background:var(--accent)}
.mk.num{color:var(--accent);font-weight:650;font-size:13.5px;font-variant-numeric:tabular-nums}
.cb{width:16px;height:16px;border-radius:5px;border:1.5px solid var(--faint);display:grid;place-items:center;color:var(--on-accent);flex:none}
.cb svg{width:11px;height:11px;stroke-width:2.6}
.cb.on{background:var(--accent);border-color:var(--accent)}
.done>.lt,.done .atx{text-decoration:line-through;text-decoration-color:var(--faint);color:var(--sub)}
.md blockquote{margin:6px 0 12px;padding:2px 0 2px 14px;border-left:3px solid var(--accent);color:var(--sub)}
.md hr{border:0;border-top:1px solid var(--line);margin:16px 0}
strong{font-weight:680}
.list{list-style:none;margin:0;padding:0}
.list>li{display:grid;grid-template-columns:22px minmax(0,1fr);gap:0 10px;padding:13px 0;border-top:1px solid var(--line)}
.list>li:first-child{border-top:0;padding-top:0}
.list>li:last-child{padding-bottom:0}
.list.plain>li{grid-template-columns:minmax(0,1fr)}
.ico{height:1.6em;display:flex;align-items:center;color:var(--accent)}
.ico svg.i{width:15px;height:15px}
.am{display:flex;flex-wrap:wrap;align-items:center;gap:6px 10px;margin-top:7px;font-size:12.5px;color:var(--sub)}
.owner{display:inline-flex;align-items:center;gap:6px;color:var(--ink);font-weight:560}
.due{display:inline-flex;align-items:center;gap:5px;padding:2px 8px;border-radius:7px;background:var(--raised);color:var(--ink);font-weight:520}
.seek,.stamp{display:inline-flex;align-items:center;gap:5px;border:1px solid var(--line);background:transparent;color:var(--accent);border-radius:7px;padding:1px 8px;font-size:12px;line-height:1.5;font-weight:620;font-variant-numeric:tabular-nums;white-space:nowrap}
.seek svg{width:8px;height:8px}
.seek:not(:disabled):hover{background:var(--soft)}
.seek:disabled{cursor:default}
.seek:disabled,.stamp{color:var(--faint)}
.seek:disabled svg{opacity:.6}
.by{color:var(--sub)}
.pair{display:grid;grid-template-columns:repeat(auto-fit,minmax(min(100%,300px),1fr));gap:0 16px}
.pair>section{display:flex;flex-direction:column}
.pair>section>.card{flex:1}
.sh svg.i{width:16px;height:16px;color:var(--accent);align-self:center}
.txh{display:flex;flex-wrap:wrap;align-items:center;justify-content:space-between;gap:10px 16px;margin-bottom:12px}
.txh .sh{margin:0}
.search{display:flex;align-items:center;gap:8px;border:1px solid var(--line);background:var(--card);border-radius:10px;padding:0 10px;flex:1 1 220px;max-width:340px;color:var(--faint)}
.search:focus-within{border-color:var(--accent)}
.search input{border:0;background:transparent;outline:none;padding:7px 0;width:100%;min-width:0;font-size:14px}
.hits{font-size:12.5px;color:var(--faint);margin:-4px 0 10px}
.tx{padding:6px}
.passage{display:grid;grid-template-columns:62px minmax(0,1fr);gap:0 12px;padding:10px 12px;border-radius:10px;transition:background .25s}
.passage.now{background:var(--soft)}
.passage>.seek,.passage>.stamp{justify-self:start;align-self:start;margin-top:1px}
.who{font-weight:650;font-size:13.5px;letter-spacing:-.005em;color:color-mix(in srgb,var(--c,var(--sub)) 74%,var(--ink))}
.ptx{margin:1px 0 0;white-space:pre-wrap}
mark{background:var(--mark);color:inherit;border-radius:3px;padding:0 1px}
.empty{color:var(--faint);padding:12px;margin:0}
footer{margin-top:48px;padding:18px 0 0;border-top:1px solid var(--line);display:flex;flex-wrap:wrap;justify-content:space-between;gap:6px 16px;font-size:12.5px;color:var(--faint)}
footer:empty{display:none}
footer span{display:inline-flex;align-items:center;gap:6px}
@media (max-width:560px){
.card{padding:16px}
.player{top:6px;gap:10px;padding:10px 12px 8px 10px}
.play{width:40px;height:40px}
.passage{grid-template-columns:54px minmax(0,1fr);gap:0 8px;padding:10px 8px}
.tx{padding:4px}
.dl .long{display:none}
}
@media (prefers-reduced-motion:reduce){*{transition:none!important;animation:none!important;scroll-behavior:auto!important}}
@media print{
:root{color-scheme:light}
body{background:#fff;font-size:11pt}
.wrap{max-width:none;padding:0}
.player,.jump,.bar .btn,.search,.hits,.strip .head,.seek svg{display:none!important}
.card,.topic{box-shadow:none;break-inside:avoid}
.quote{background:none}
.topics{flex-wrap:wrap;overflow:visible}
.topic{flex:1 1 200px}
.tt,.tsum{display:block;-webkit-line-clamp:unset;min-height:0}
.seek,.stamp{border:0;padding:0;color:#555}
.passage{break-inside:avoid;padding:6px 0}
.passage.now,.topic.on{background:none}
mark{background:none}
h2{break-after:avoid}
}
`;

const script = String.raw`
"use strict";
const main=document.getElementById("meeting");
const reduced=matchMedia("(prefers-reduced-motion: reduce)").matches;
const PALETTE=["#ad5219","#4578b3","#4d9466","#8561ad","#bf8c33","#668c94"];
const MOODS={agreement:["#3d9e78","Agreement"],positive:["#8cbd6b","Positive"],mixed:["#db9e3d","Mixed"],neutral:["#b3ad9e","Neutral"],tense:["#d65c54","Tense"]};
const ICONS={
 play:["M4.5 2.8v10.4L13.2 8z"],pause:["M4 2.5h2.6v11H4zM9.4 2.5H12v11H9.4z"],
 calendar:["M2.75 4.25h10.5v9H2.75zM2.75 7h10.5M5.5 2.5v3M10.5 2.5v3"],
 flag:["M3.75 14V2.5M3.75 3h8l-1.9 2.9 1.9 2.85h-8"],
 download:["M8 2.5v8M4.5 7.25 8 10.75l3.5-3.5M3 13.5h10"],
 search:["M7 11.75A4.75 4.75 0 1 0 7 2.25a4.75 4.75 0 0 0 0 9.5zM10.5 10.5 13.75 13.75"],
 tick:["M3.5 8.25 6.5 11.25 12.5 4.75"],
 question:["M8 14.25A6.25 6.25 0 1 0 8 1.75a6.25 6.25 0 0 0 0 12.5zM6.25 6.25a1.85 1.85 0 1 1 2.55 1.7c-.5.22-.8.6-.8 1.15v.35M8 11.4v.1"],
 pin:["M4.75 2.25h6.5v11.5L8 11.1l-3.25 2.65z"],
 print:["M4.5 6V2.5h7V6M4.5 11.5H2.75V6.5h10.5v5H11.5M4.5 9.25h7v4.25h-7z"],
 lock:["M3.75 7.25h8.5v6.5h-8.5zM5.5 7.25v-2a2.5 2.5 0 0 1 5 0v2"],
 mute:["M2.75 6h2.5L8.5 3.25v9.5L5.25 10h-2.5zM11 6l3 4M14 6l-3 4"]
};
function el(tag,cls,text){const e=document.createElement(tag);if(cls)e.className=cls;if(text!=null)e.textContent=String(text);return e}
function put(parent,tag,cls,text){const e=el(tag,cls,text);parent.append(e);return e}
function icon(name,filled){
 const svg=document.createElementNS("http://www.w3.org/2000/svg","svg");
 svg.setAttribute("viewBox","0 0 16 16");svg.setAttribute("aria-hidden","true");svg.setAttribute("class",filled?"i f":"i");
 for(const d of ICONS[name]){const p=document.createElementNS("http://www.w3.org/2000/svg","path");p.setAttribute("d",d);svg.append(p)}
 return svg
}
const str=v=>typeof v==="string"?v.trim():"";
const num=v=>typeof v==="number"&&isFinite(v)&&v>=0?v:null;
const items=v=>Array.isArray(v)?v.filter(x=>x&&typeof x==="object"):[];
function clock(s){
 s=Math.max(0,Math.floor(s||0));const h=Math.floor(s/3600),m=Math.floor(s%3600/60),x=String(s%60).padStart(2,"0");
 return h?h+":"+String(m).padStart(2,"0")+":"+x:m+":"+x
}
function plural(n,one,many){return n+" "+(n===1?one:many)}
function initials(name){
 const w=str(name).split(/\s+/).filter(Boolean);if(!w.length)return "?";
 const first=Array.from(w[0])[0]||"",last=w.length>1?Array.from(w[w.length-1])[0]||"":"";
 return (first+last).toUpperCase()
}

// Speaker colours: talk-time order first, then transcript speakers by first appearance.
const colors=new Map();
const keyOf=n=>str(n).toLowerCase().replace(/\s+/g," ");
function assign(name){const k=keyOf(name);if(k&&!colors.has(k))colors.set(k,PALETTE[colors.size%PALETTE.length])}
function colorOf(name){
 const k=keyOf(name);if(!k)return null;if(colors.has(k))return colors.get(k);
 const first=k.split(" ")[0];let hit=null,n=0;
 for(const [key,c] of colors)if(key.split(" ")[0]===first){hit=c;n++}
 return n===1?hit:null
}
function avatar(name,small){
 const a=el("span","av"+(small?" sm":""),initials(name));a.setAttribute("aria-hidden","true");
 const c=colorOf(name);if(c)a.style.setProperty("--c",c);else a.classList.add("plain");return a
}

// Markdown subset: headings, paragraphs, bullets, numbers, checklists, quotes, rules, **bold**.
function inline(parent,text){
 let last=0;
 for(const m of text.matchAll(/\*\*(.+?)\*\*/g)){if(m.index>last)parent.append(text.slice(last,m.index));put(parent,"strong",null,m[1]);last=m.index+m[0].length}
 if(last<text.length)parent.append(text.slice(last))
}
function checkbox(on){
 const b=el("span","cb"+(on?" on":""));b.setAttribute("role","img");b.setAttribute("aria-label",on?"Done":"Not done");
 if(on)b.append(icon("tick"));return b
}
function markdown(parent,source){
 const root=put(parent,"div","md");let list=null,para=null,quote=null,qp=null;
 const reset=()=>{list=null;para=null;quote=null;qp=null};
 for(const raw of source.replace(/\r\n?/g,"\n").split("\n")){
  const line=raw.replace(/\t/g,"  ").replace(/\s+$/,""),t=line.trim(),indent=line.length-line.trimStart().length;let m;
  if(!t){reset();continue}
  if((m=t.match(/^(#{1,6})\s+(.*?)\s*#*$/))){reset();inline(put(root,m[1].length>3?"h4":"h3"),m[2]);continue}
  if(/^(-{3,}|\*{3,}|_{3,})$/.test(t)){reset();put(root,"hr");continue}
  if((m=t.match(/^>\s?(.*)$/))){
   list=null;para=null;if(!quote){quote=put(root,"blockquote");qp=null}
   if(!m[1]){qp=null;continue}
   if(qp)qp.append(el("br"));else qp=put(quote,"p");
   inline(qp,m[1]);continue
  }
  let kind=null,body,done=false,n="";
  if((m=t.match(/^[-*+•]\s+\[([ xX])\]\s+(.*)$/))){kind="check";done=m[1]!==" ";body=m[2]}
  else if((m=t.match(/^[-*+•]\s+(.*)$/))){kind="dot";body=m[1]}
  else if((m=t.match(/^(\d{1,3})[.)]\s+(.*)$/))){kind="num";n=m[1]+".";body=m[2]}
  if(kind){
   para=null;quote=null;qp=null;if(!list)list=put(root,"ul");
   const li=put(list,"li",(indent>=2?"sub":"")+(done?" done":""));
   if(kind==="check")put(li,"span","mk").append(checkbox(done));else put(li,"span","mk "+kind,n);
   inline(put(li,"span","lt"),body);continue
  }
  list=null;quote=null;qp=null;
  if(para)para.append(el("br"));else para=put(root,"p");
  inline(para,t)
 }
}

// The v1 transcript: "[mm:ss] Speaker\ntext" passages separated by blank lines.
function parseTranscript(text){
 const out=[];
 for(const block of text.replace(/\r\n?/g,"\n").split(/\n{2,}/)){
  const lines=block.split("\n"),m=lines[0].match(/^\[(\d+):(\d{2})(?::(\d{2}))?\]\s*(.*)$/);
  if(!m){if(out.length&&block.trim())out[out.length-1].text+="\n\n"+block.trim();else if(block.trim())out.push({start:null,speaker:"",text:block.trim()});continue}
  const start=m[3]!==undefined?+m[1]*3600+ +m[2]*60+ +m[3]:+m[1]*60+ +m[2];
  out.push({start,speaker:m[4].trim(),text:lines.slice(1).join("\n").trim()})
 }
 return out.filter(p=>p.text||p.speaker)
}

let audioState="none";
const timeListeners=[];
let player=null;
function seekChip(at,label){
 if(audioState==="none")return el("span","stamp",clock(at));
 const b=el("button","seek");b.type="button";
 b.append(icon("play",true),el("span",null,clock(at)));
 b.setAttribute("aria-label","Play from "+clock(at)+(label?", "+label:""));
 b.addEventListener("click",()=>player&&player.request(at));return b
}
function scrollToEl(node,block){node.scrollIntoView({behavior:reduced?"auto":"smooth",block:block||"start"})}
function section(parent,id,heading,count,iconName){
 const s=put(parent,"section");s.id=id;s.setAttribute("aria-labelledby",id+"-h");
 const head=put(s,"div","sh");if(iconName)head.append(icon(iconName));
 const h=put(head,"h2",null,heading);h.id=id+"-h";h.tabIndex=-1;
 if(count!=null)put(head,"span","count",count);
 return s
}
function paintSegments(node,topics,total,fallback){
 node.replaceChildren();
 const parts=topics.length&&total?topics:[{start:0,end:total||1,color:fallback}];
 const span=total||1;
 for(const t of parts){
  const i=put(node,"i");const left=Math.min(100,t.start/span*100),width=Math.max(0,Math.min(100-left,(t.end-t.start)/span*100));
  i.style.left=left+"%";i.style.width=width+"%";i.style.setProperty("--c",t.color)
 }
}
function size(bytes){return bytes>=1e6?(bytes/1e6).toFixed(bytes<1e7?1:0)+" MB":Math.max(1,Math.round(bytes/1e3))+" KB"}
// A tenth of a second of silence, played inside the first tap so browsers that want a gesture
// per media element still let the recording start once it has downloaded and decrypted.
function silence(){
 const n=800,b=new Uint8Array(44+n),v=new DataView(b.buffer),w=(o,t)=>{for(let i=0;i<t.length;i++)b[o+i]=t.charCodeAt(i)};
 w(0,"RIFF");v.setUint32(4,36+n,true);w(8,"WAVEfmt ");v.setUint32(16,16,true);v.setUint16(20,1,true);v.setUint16(22,1,true);
 v.setUint32(24,8000,true);v.setUint32(28,8000,true);v.setUint16(32,1,true);v.setUint16(34,8,true);w(36,"data");v.setUint32(40,n,true);b.fill(128,44);
 return new Blob([b],{type:"audio/wav"})
}

// The recording loads on demand: the first press of play, a timestamp, a topic or the scrubber
// fetches <path>/audio, decrypts it with the link's key and then plays from that point.
function buildPlayer(meta,title,topics,duration,key){
 const bytes=num(meta.bytes),idle="Play recording"+(bytes?" · "+size(bytes):"");
 const box=put(main,"div","player");box.setAttribute("role","region");box.setAttribute("aria-label","Meeting audio");box.dataset.state="idle";
 const play=put(box,"button","play");play.type="button";play.setAttribute("aria-label",idle);play.append(icon("play",true));
 const pm=put(box,"div","pmain"),scrub=put(pm,"div","scrub");
 const base=put(scrub,"div","segs"),lit=put(scrub,"div","segs lit");
 const range=put(scrub,"input");range.type="range";range.min="0";range.step="1";range.value="0";range.setAttribute("aria-label","Seek");
 const row=put(pm,"div","prow");
 const time=put(row,"span","time");time.hidden=true;
 const status=put(row,"span","status",idle);status.setAttribute("role","status");
 const retry=put(row,"button","btn retry","Retry");retry.type="button";retry.hidden=true;
 put(row,"span","grow");
 const speed=put(row,"button","btn speed","1×");speed.type="button";speed.hidden=true;speed.setAttribute("aria-label","Playback speed 1×");
 const dl=put(row,"a","btn dl");dl.hidden=true;dl.append(icon("download"),el("span",null,"Download"),el("span","long"," audio"));
 const audio=put(box,"audio");audio.preload="auto";
 let total=duration,dragging=false,lastSec=-1,frame=0,pending=null,hush="",url="";
 const ready=()=>audioState==="ready";
 const paint=()=>{paintSegments(base,topics,total,"var(--accent)");paintSegments(lit,topics,total,"var(--accent)");range.max=String(Math.max(1,Math.ceil(total)))};
 paint();
 const sticky=()=>document.documentElement.style.setProperty("--sticky",(box.isConnected?box.offsetHeight+10:0)+"px");
 sticky();if(window.ResizeObserver)new ResizeObserver(sticky).observe(box);
 function tick(){
  const t=audio.currentTime||0,p=total?Math.min(100,t/total*100):0;
  scrub.style.setProperty("--p",p+"%");
  if(!dragging)range.value=String(Math.floor(t));
  const s=Math.floor(t);
  if(s!==lastSec){lastSec=s;time.textContent=clock(t)+" / "+clock(total);range.setAttribute("aria-valuetext",clock(t)+" of "+clock(total))}
  for(const f of timeListeners)f(t,p)
 }
 function loop(){tick();frame=audio.paused?0:requestAnimationFrame(loop)}
 function setPlaying(on){play.replaceChildren(icon(on?"pause":"play",true));play.setAttribute("aria-label",on?"Pause":"Play")}
 function setState(next){audioState=next;box.dataset.state=next}
 audio.addEventListener("play",()=>{if(!ready())return;setPlaying(true);if(!frame)frame=requestAnimationFrame(loop)});
 audio.addEventListener("pause",()=>{if(ready()){setPlaying(false);tick()}});
 audio.addEventListener("ended",()=>{if(ready())setPlaying(false)});
 audio.addEventListener("seeked",()=>{if(ready())tick()});
 audio.addEventListener("timeupdate",()=>{if(ready()&&audio.paused)tick()});
 play.addEventListener("click",()=>{if(!ready())request(null);else if(audio.paused)audio.play().catch(()=>{});else audio.pause()});
 status.addEventListener("click",()=>{if(audioState==="idle")request(null)});
 retry.addEventListener("click",()=>request(null));
 range.addEventListener("input",()=>{dragging=true;if(ready()){audio.currentTime=+range.value;tick()}});
 range.addEventListener("change",()=>{dragging=false;if(!ready())request(+range.value)});
 range.addEventListener("keydown",e=>{
  const d={ArrowLeft:-5,ArrowDown:-5,ArrowRight:5,ArrowUp:5,PageDown:-30,PageUp:30}[e.key];
  if(d&&ready()){e.preventDefault();audio.currentTime=Math.max(0,Math.min(total,audio.currentTime+d));tick()}
 });
 const speeds=[1,1.25,1.5,2];
 speed.addEventListener("click",()=>{
  const next=speeds[(speeds.indexOf(audio.playbackRate)+1)%speeds.length]||1;
  audio.playbackRate=next;speed.textContent=next+"×";speed.setAttribute("aria-label","Playback speed "+next+"×")
 });
 function request(at){
  if(ready()){if(at!=null){audio.currentTime=Math.max(0,Math.min(at,total||at));tick()}audio.play().catch(()=>{});return}
  if(at!=null)pending=at;
  if(audioState==="loading")return;
  try{hush=URL.createObjectURL(silence());audio.src=hush;const p=audio.play();if(p)p.then(()=>{if(audio.src===hush)audio.pause()},()=>{})}catch(e){}
  load()
 }
 function progress(pct,text){play.style.setProperty("--load",pct+"%");status.textContent=text}
 async function load(){
  setState("loading");retry.hidden=true;
  play.classList.add("loading");play.setAttribute("aria-busy","true");play.setAttribute("aria-label","Loading recording");
  progress(0,"Loading recording…");
  try{
   const res=await fetch(location.pathname.replace(/\/+$/,"")+"/audio",{cache:"no-store",credentials:"same-origin"});
   if(!res.ok||!res.body)throw Error("audio "+res.status);
   const expected=Number(res.headers.get("Content-Length"))||(bytes||0)+28;
   const reader=res.body.getReader(),chunks=[];let got=0,shown=-1;
   for(;;){
    const r=await reader.read();if(r.done)break;chunks.push(r.value);got+=r.value.byteLength;
    const pct=Math.min(99,Math.floor(got/expected*100));
    if(expected&&pct!==shown){shown=pct;progress(pct,"Loading recording… "+pct+"%")}
   }
   if(got<29)throw Error("short");
   progress(100,"Decrypting audio…");
   const data=new Uint8Array(got);let at=0;for(const c of chunks.splice(0)){data.set(c,at);at+=c.byteLength}
   const plain=await crypto.subtle.decrypt({name:"AES-GCM",iv:data.subarray(0,12)},key,data.subarray(12));
   const type=/^audio\/[a-z0-9.+-]+$/i.test(str(meta.type))?str(meta.type).toLowerCase():"audio/mp4";
   url=URL.createObjectURL(new Blob([plain],{type}));
   await new Promise((ok,no)=>{
    const done=e=>{if(audio.src!==url)return;audio.removeEventListener("loadedmetadata",done);audio.removeEventListener("error",done);if(e.type==="error")no(Error("media"));else ok()};
    audio.addEventListener("loadedmetadata",done);audio.addEventListener("error",done);audio.src=url
   });
   if(hush){URL.revokeObjectURL(hush);hush=""}
   if(isFinite(audio.duration)&&audio.duration>0){total=audio.duration;paint()}
   const ext={"audio/mp4":"m4a","audio/x-m4a":"m4a","audio/m4a":"m4a","audio/aac":"aac","audio/mpeg":"mp3","audio/wav":"wav","audio/x-wav":"wav","audio/webm":"webm","audio/ogg":"ogg","audio/flac":"flac"}[type]||"m4a";
   dl.href=url;dl.download=(title.replace(/[\x00-\x1f\\\/:*?"<>|]+/g," ").replace(/\s+/g," ").trim().slice(0,80)||"Meeting")+"."+ext;
   setState("ready");play.classList.remove("loading");play.removeAttribute("aria-busy");setPlaying(false);
   status.hidden=true;time.hidden=false;speed.hidden=false;dl.hidden=false;
   if("mediaSession" in navigator&&window.MediaMetadata)navigator.mediaSession.metadata=new MediaMetadata({title,artist:"OpenScribe"});
   const start=pending;pending=null;
   if(start!=null)audio.currentTime=Math.max(0,Math.min(start,total));
   lastSec=-1;tick();sticky();
   audio.play().catch(()=>{})
  }catch(e){
   setState("failed");play.classList.remove("loading");play.removeAttribute("aria-busy");play.setAttribute("aria-label","Retry loading the recording");
   for(const u of [hush,url])if(u)URL.revokeObjectURL(u);hush="";url="";audio.removeAttribute("src");
   status.replaceChildren(icon("mute"),el("span",null,"Audio unavailable"));retry.hidden=false
  }
 }
 player={request}
}

function buildTimeline(parent,topics,total){
 const s=section(parent,"timeline","Timeline",plural(topics.length,"topic","topics"));
 const strip=put(s,"div","strip");strip.setAttribute("aria-hidden","true");
 for(const t of topics){
  const i=put(strip,"i"),span=total||1,left=Math.min(100,t.start/span*100);
  i.style.left=left+"%";i.style.width=Math.max(0,Math.min(100-left,(t.end-t.start)/span*100))+"%";i.style.setProperty("--c",t.color)
 }
 const head=put(strip,"span","head");head.hidden=true;
 const row=put(s,"div","topics");row.setAttribute("role","group");row.setAttribute("aria-label","Topics");
 let active=-1;
 const cards=topics.map((t,n)=>{
  const c=put(row,"button","topic");c.type="button";c.style.setProperty("--c",t.color);
  put(c,"span","tt",t.title);if(t.summary)put(c,"span","tsum",t.summary);
  const tm=put(c,"span","tm");put(tm,"span",null,clock(t.start)+" – "+clock(t.end));put(tm,"span","mood",MOODS[t.mood][1]);
  c.setAttribute("aria-label",t.title+", "+clock(t.start)+" to "+clock(t.end)+", "+MOODS[t.mood][1]);
  c.addEventListener("click",()=>{mark(n,false);if(player)player.request(t.start)});
  return c
 });
 function mark(n,follow){
  if(n===active)return;if(cards[active]){cards[active].classList.remove("on");cards[active].removeAttribute("aria-current")}
  active=n;const c=cards[n];if(!c)return;c.classList.add("on");c.setAttribute("aria-current","true");
  if(follow&&(c.offsetLeft<row.scrollLeft||c.offsetLeft+c.offsetWidth>row.scrollLeft+row.clientWidth))row.scrollTo({left:c.offsetLeft-2,behavior:reduced?"auto":"smooth"})
 }
 timeListeners.push(t=>{
  head.hidden=false;strip.style.setProperty("--p",Math.min(100,t/(total||1)*100)+"%");
  let n=-1;for(let k=0;k<topics.length;k++)if(t>=topics[k].start&&t<topics[k].end)n=k;
  if(n>=0)mark(n,true)
 })
}

function buildTalk(parent,talk,estimated){
 const s=section(parent,"talk","Talk time",plural(talk.length,"speaker","speakers"));
 const card=put(s,"div","card talk");
 const sum=talk.reduce((a,t)=>a+t.seconds,0)||1,top=Math.max(...talk.map(t=>t.seconds));
 for(const t of talk){
  const share=t.share!=null?Math.min(1,t.share):t.seconds/sum,pct=Math.round(share*100);
  const row=put(card,"div","tr"+(t.seconds===top?" lead":""));row.append(avatar(t.name));
  const body=put(row,"div"),head=put(body,"div","top");
  put(head,"span","nm",t.name);if(t.you)put(head,"span","you","(you)");
  const fig=put(head,"span","fig",clock(t.seconds)+" ");put(fig,"span","pct",pct+"%");
  const bar=put(put(body,"div","track"),"i");bar.style.setProperty("--w",(share*100).toFixed(1)+"%");bar.style.setProperty("--c",colorOf(t.name)||PALETTE[0]);
  const track=bar.parentNode;track.setAttribute("role","img");track.setAttribute("aria-label",t.name+" spoke "+pct+"% of the time, "+clock(t.seconds))
 }
 if(estimated)put(card,"p","est","Estimated by audio source");
}

function buildQuote(parent,q){
 const s=section(parent,"quote","Key quote");
 const fig=put(s,"figure","card quote");put(fig,"blockquote",null,str(q.text));
 const cap=put(fig,"figcaption","byline");const who=str(q.speaker);
 if(who){cap.append(avatar(who,true));put(cap,"span",null,who)}
 if(num(q.at)!=null){put(cap,"span","grow");cap.append(seekChip(num(q.at),"key quote"))}
 if(!cap.childNodes.length)cap.remove()
}

function buildActions(parent,actions){
 const done=actions.filter(a=>a.done===true).length;
 const s=section(parent,"actions","Action items",actions.length+(done?" · "+done+" done":""));
 const ul=put(put(s,"div","card"),"ul","list");
 for(const a of actions){
  const li=put(ul,"li",a.done===true?"done":"");put(li,"span","ico").append(checkbox(a.done===true));
  const body=put(li,"div");put(body,"div","atx",str(a.text));
  const meta=el("div","am"),owner=str(a.owner),due=str(a.due),at=num(a.at);
  if(owner){const o=put(meta,"span","owner");o.append(avatar(owner,true),el("span",null,owner))}
  if(due){const d=put(meta,"span","due");d.append(icon("calendar"),el("span",null,due));d.setAttribute("aria-label","Due "+due)}
  if(at!=null)meta.append(seekChip(at));
  if(meta.childNodes.length)body.append(meta)
 }
}

function buildDecisions(parent,decisions){
 const s=section(parent,"decisions","Decisions",decisions.length);
 const ul=put(put(s,"div","card"),"ul","list");
 for(const d of decisions){
  const li=put(ul,"li");put(li,"span","ico").append(icon("flag"));
  const body=put(li,"div");put(body,"div","atx",str(d.text));
  const by=Array.isArray(d.by)?d.by.map(str).filter(Boolean):[],at=num(d.at),meta=el("div","am");
  if(by.length)put(meta,"span","by","by "+by.join(", "));
  if(at!=null)meta.append(seekChip(at));
  if(meta.childNodes.length)body.append(meta)
 }
}

function buildNotes(parent,id,heading,iconName,entries){
 const s=section(parent,id,heading,entries.length,iconName);
 const ul=put(put(s,"div","card"),"ul","list plain");
 for(const q of entries){
  const li=put(ul,"li"),body=put(li,"div");put(body,"div","atx",str(q.text));
  const by=str(q.by),at=num(q.at),meta=el("div","am");
  if(by)put(meta,"span","by","by "+by);if(at!=null)meta.append(seekChip(at));
  if(meta.childNodes.length)body.append(meta)
 }
}

function buildTranscript(parent,passages){
 const s=section(parent,"transcript","Transcript",plural(passages.length,"passage","passages"));
 const head=el("div","txh");head.append(s.firstChild);s.prepend(head);
 const search=put(head,"label","search");search.append(icon("search"));
 const input=put(search,"input");input.type="search";input.placeholder="Search transcript";input.setAttribute("aria-label","Search transcript");input.autocomplete="off";input.spellcheck=false;
 const hits=put(s,"p","hits");hits.setAttribute("role","status");hits.hidden=true;
 const card=put(s,"div","card tx");
 const rows=passages.map(p=>{
  const row=put(card,"div","passage");
  if(p.start!=null)row.append(seekChip(p.start,p.speaker));else put(row,"span");
  const body=put(row,"div");let who=null;
  if(p.speaker){who=put(body,"div","who",p.speaker);const c=colorOf(p.speaker);if(c)who.style.setProperty("--c",c)}
  const text=put(body,"p","ptx",p.text);
  return {row,who,text,p}
 });
 const empty=put(card,"p","empty","No passages match.");empty.hidden=true;
 function paint(node,text,re){
  node.replaceChildren();if(!re){node.textContent=text;return 0}
  let last=0,n=0;
  for(const m of text.matchAll(re)){if(!m[0])break;if(m.index>last)node.append(text.slice(last,m.index));put(node,"mark",null,m[0]);last=m.index+m[0].length;n++}
  node.append(text.slice(last));return n
 }
 let timer=0,query="";
 function apply(){
  const q=input.value.trim();if(q===query)return;query=q;
  const re=q?new RegExp(q.replace(/[.*+?^$(){}|[\]\\]/g,"\\$&"),"gi"):null;let total=0,shown=0;
  for(const r of rows){
   const n=paint(r.text,r.p.text,re)+(r.who?paint(r.who,r.p.speaker,re):0);
   r.row.hidden=!!re&&!n;total+=n;if(n)shown++
  }
  hits.hidden=!q;hits.textContent=total?plural(total,"match","matches")+" in "+plural(shown,"passage","passages"):"No matches";
  empty.hidden=!q||shown>0
 }
 input.addEventListener("input",()=>{clearTimeout(timer);timer=setTimeout(apply,120)});
 input.addEventListener("keydown",e=>{if(e.key==="Escape"&&input.value){input.value="";apply()}});
 addEventListener("beforeprint",()=>{if(input.value){input.value="";apply()}});
 // Follow playback, but only while the reader is looking at the transcript and hasn't scrolled lately.
 let scrolledAt=0,current=null;
 const scrolled=()=>{scrolledAt=Date.now()};
 addEventListener("wheel",scrolled,{passive:true});addEventListener("touchmove",scrolled,{passive:true});
 addEventListener("keydown",e=>{if(["ArrowUp","ArrowDown","PageUp","PageDown","Home","End"," "].includes(e.key))scrolled()});
 const timed=rows.filter(r=>r.p.start!=null);
 timeListeners.push(t=>{
  let lo=0,hi=timed.length-1,at=-1;
  while(lo<=hi){const mid=(lo+hi)>>1;if(timed[mid].p.start<=t+.25){at=mid;lo=mid+1}else hi=mid-1}
  const next=timed[at]||null;if(next===current)return;
  const prev=current;current=next;
  if(prev){prev.row.classList.remove("now");prev.row.removeAttribute("aria-current")}
  if(!next)return;next.row.classList.add("now");next.row.setAttribute("aria-current","true");
  if(Date.now()-scrolledAt<4000||next.row.hidden)return;
  const box=(prev&&!prev.row.hidden?prev.row:next.row).getBoundingClientRect();
  if(box.bottom>0&&box.top<innerHeight)scrollToEl(next.row,"center")
 })
}

function render(obj,key){
 if(!obj||typeof obj!=="object")throw Error("payload");
 const title=str(obj.title)||"Shared meeting";document.title=title+" · OpenScribe";
 const talk=items(obj.talkTime).map(t=>({name:str(t.name),seconds:num(t.seconds)||0,share:num(t.share),you:t.you===true})).filter(t=>t.name);
 talk.forEach(t=>assign(t.name));
 let passages=items(obj.passages).map(p=>({start:num(p.start),speaker:str(p.speaker),text:str(p.text)})).filter(p=>p.text);
 if(!passages.length&&typeof obj.transcript==="string")passages=parseTranscript(obj.transcript);
 passages.forEach(p=>assign(p.speaker));
 const lastPassage=passages.reduce((a,p)=>Math.max(a,p.start||0),0);
 const raw=items(obj.topics).filter(t=>str(t.title)&&num(t.start)!=null).sort((a,b)=>a.start-b.start);
 const duration=num(obj.durationSeconds)||Math.max(lastPassage,...raw.map(t=>num(t.end)||t.start))||0;
 const topics=raw.map((t,i)=>{
  const mood=Object.prototype.hasOwnProperty.call(MOODS,t.sentiment)?t.sentiment:"neutral";
  const next=raw[i+1]?raw[i+1].start:duration,end=num(t.end)!=null&&t.end>t.start?t.end:next;
  return {title:str(t.title),summary:str(t.summary),start:t.start,end:Math.max(end,t.start),mood,color:MOODS[mood][0]}
 });
 const actions=items(obj.actionItems).filter(a=>str(a.text));
 const decisions=items(obj.decisions).filter(d=>str(d.text));
 const questions=items(obj.openQuestions).filter(q=>str(q.text));
 const parking=items(obj.parkingLot).filter(q=>str(q.text));
 const quote=obj.keyQuote&&typeof obj.keyQuote==="object"&&str(obj.keyQuote.text)?obj.keyQuote:null;
 const summary=str(obj.summary),notes=str(obj.notes);
 const audioMeta=obj.audio&&typeof obj.audio==="object"?obj.audio:null;
 const speakers=talk.length||new Set(passages.map(p=>keyOf(p.speaker)).filter(Boolean)).size;

 main.replaceChildren();
 put(main,"h1",null,title);
 const meta=put(put(main,"div","meta"),"div");
 for(const part of [str(obj.date),str(obj.duration),speakers?plural(speakers,"speaker","speakers"):""])if(part)put(meta,"span",null,part);
 if(audioMeta){audioState="idle";buildPlayer(audioMeta,title,topics,duration,key)}
 const jump=put(main,"nav","jump");jump.setAttribute("aria-label","Jump to section");
 const links=[];
 if(topics.length)buildTimeline(main,topics,duration);
 if(talk.length||quote){
  const duo=put(main,"div","duo");
  if(talk.length)buildTalk(duo,talk,obj.talkTimeEstimated===true);
  if(quote)buildQuote(duo,quote);
 }
 if(summary){markdown(put(section(main,"summary","Summary"),"div","card"),summary);links.push(["summary","Summary"])}
 if(actions.length){buildActions(main,actions);links.push(["actions","Actions",actions.length])}
 if(decisions.length){buildDecisions(main,decisions);links.push(["decisions","Decisions",decisions.length])}
 if(questions.length||parking.length){
  const pair=put(main,"div","pair");
  if(questions.length)buildNotes(pair,"questions","Open questions","question",questions);
  if(parking.length)buildNotes(pair,"parking","Parking lot","pin",parking);
 }
 if(notes)markdown(put(section(main,"notes","My notes"),"div","card"),notes);
 if(passages.length){buildTranscript(main,passages);links.push(["transcript","Transcript"])}
 for(const [id,label,count] of links){
  const b=put(jump,"button","chip",label);b.type="button";if(count!=null)put(b,"b",null,count);
  b.addEventListener("click",()=>{const target=document.getElementById(id);scrollToEl(target);const h=target.querySelector("h2");if(h)h.focus({preventScroll:true})})
 }
 if(links.length<2)jump.remove();
 if(!main.querySelector("section"))put(main,"p","loading","The sender didn’t include any sections in this snapshot.");
 const foot=document.getElementById("expiry");
 put(foot,"span",null,"Shared snapshot · Link expires "+new Date(EXPIRES).toLocaleString([],{dateStyle:"medium",timeStyle:"short"}));
 const lock=put(foot,"span");lock.append(icon("lock"),"End-to-end encrypted");
 const print=document.getElementById("print");print.prepend(icon("print"));print.hidden=false;print.addEventListener("click",()=>window.print());
}

(async()=>{
 const encoded=location.hash.slice(1);
 if(!/^[A-Za-z0-9_-]{43}$/.test(encoded))throw Error("key");
 const bytes=s=>Uint8Array.from(atob(s),c=>c.charCodeAt(0));
 const key=await crypto.subtle.importKey("raw",bytes(encoded.replaceAll("-","+").replaceAll("_","/")+"="),"AES-GCM",false,["decrypt"]);
 const data=bytes(BOX);
 const plain=await crypto.subtle.decrypt({name:"AES-GCM",iv:data.slice(0,12)},key,data.slice(12));
 render(JSON.parse(new TextDecoder().decode(plain)),key)
})().catch(()=>{main.replaceChildren(el("p","failed","Couldn’t open this meeting. Ask the sender for the complete link, including the part after #."))});
`;
