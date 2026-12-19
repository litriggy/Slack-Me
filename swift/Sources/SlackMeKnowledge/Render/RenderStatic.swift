// The static blocks of the two pages, copied byte for byte from the TS sources (site.ts renderSite's <style>, its
// siteSearch fallback; review-tour.ts CSS and UI). The render-* vectors check them through the whole HTML.
extension Render {
  enum Static {
    /// site.ts: the page's <style> body.
    static let siteCSS = #"""
/* VOICE work: a review write-up read by the team, findings first
   IDEA an inspection board: every PR gets a row with its verdict, every issue a failure path
   PICTURE the board of PRs with severity bars, then one step-by-step failure chain per issue
   COLOUR deep green ground up top, white below; coral for trouble, lime-white for clear
   TYPE Inter Tight 700 + Inter
   LAYOUT board across the first screen; sections stack; flows run sideways, downward on phones */
:root{color-scheme:light dark;--bg:light-dark(#ffffff,#0c1714);--ink:light-dark(#10231f,#e8f0ed);--mute:light-dark(#55665f,#9fb3ab);--line:light-dark(#d5e0dc,#27413a);--card:light-dark(#f6faf8,#12221e);--green:#00463c;--lime:#e6f5c8;--coral:#ff6f59;--major:light-dark(#f08a47,#f5a56f);--minor:light-dark(#9aa9a3,#6f857d)}
:root[data-theme=light]{color-scheme:light}
:root[data-theme=dark]{color-scheme:dark}
*{box-sizing:border-box;min-width:0}
html{scroll-padding-top:16px}
body{margin:0;background:var(--bg);color:var(--ink);font:16px/1.6 Inter,system-ui,-apple-system,"Apple SD Gothic Neo","Malgun Gothic",sans-serif;overflow-x:clip}
a{color:inherit;text-underline-offset:3px}
.band{padding-block:clamp(28px,4vw,56px);padding-left:max(5vw,16px,env(safe-area-inset-left,0px));padding-right:max(5vw,16px,env(safe-area-inset-right,0px))}
.wrap{max-width:1040px;margin:0 auto}
h1,h2,h4{font-family:"Inter Tight",Inter,sans-serif;letter-spacing:-.02em;line-height:1.1;margin:0;text-wrap:balance}
.top{background:var(--green);color:#fff}
.top h1{font-size:clamp(32px,5vw,48px)}
.top .sum{font-size:18px;margin:10px 0 24px;color:var(--lime)}
.board{list-style:none;margin:0;padding:0;display:grid;gap:8px}
.board a{display:grid;grid-template-columns:minmax(0,11em) minmax(0,1fr) auto;align-items:center;gap:14px;padding:10px 12px;border-radius:10px;background:rgba(255,255,255,.06);text-decoration:none}
.board a:hover,.board a:focus-visible{background:rgba(255,255,255,.14);outline:none}
.name{font-weight:600;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
.track{display:flex;height:16px;gap:3px;align-items:center}
.track .seg{height:100%;border-radius:4px}
.seg.blocking{background:var(--coral)}
.seg.major{background:#f5a56f}
.seg.minor{background:#b9c9c2}
.clean{font-size:13px;color:var(--lime)}
.v{display:inline-block;font-size:13px;font-weight:600;padding:3px 10px;border-radius:999px;white-space:nowrap;vertical-align:middle}
.v.bad{background:var(--coral);color:#2b0a04}
.v.warn{background:#f5a56f;color:#2b1404}
.v.ok{background:var(--lime);color:#123b17}
.v.hold{background:#d9e2de;color:#1d2b26}
.key{display:flex;flex-wrap:wrap;gap:6px 18px;margin:14px 0 0;font-size:13px;color:#cfe3dc}
.key i{display:inline-block;width:10px;height:10px;border-radius:3px;margin-right:6px;vertical-align:-1px}
.review+.review{border-top:1px solid var(--line)}
.review h2{font-size:clamp(26px,3.6vw,36px)}
.review h2 .v{margin-left:6px;font-family:Inter,sans-serif;letter-spacing:0}
.meta{color:var(--mute);font-size:14px;margin:10px 0 0}
.lead{font-size:17px;max-width:70ch;margin:16px 0}
.note{margin:0 0 14px;font-size:15px;color:var(--mute)}
.tally{margin:8px 0 24px;max-width:640px}
.tally .bar{display:flex;height:12px;border-radius:6px;overflow:hidden;background:var(--line)}
.seg.kept{background:var(--coral)}
.seg.raised{background:#f5a56f}
.seg.gone{background:var(--minor)}
.legend{display:flex;flex-wrap:wrap;gap:4px 16px;font-size:13px;color:var(--mute);margin:8px 0 0}
.legend i{display:inline-block;width:10px;height:10px;border-radius:3px;margin-right:6px;vertical-align:-1px}
i.kept{background:var(--coral)}
i.raised{background:#f5a56f}
i.gone{background:var(--minor)}
.cards{display:grid;gap:16px}
.card{background:var(--card);border:1px solid var(--line);border-radius:14px;padding:18px clamp(14px,2.4vw,24px)}
.card header{display:flex;flex-wrap:wrap;gap:8px 12px;align-items:baseline}
.card h4{font-size:20px;flex:1 1 20em}
.sev{font-size:13px;font-weight:600;padding:2px 10px;border-radius:999px;white-space:nowrap}
.blocking .sev{background:var(--coral);color:#2b0a04}
.major .sev{background:#f5a56f;color:#2b1404}
.minor .sev{background:var(--line);color:var(--ink)}
.loc{display:inline-block;margin-top:6px;font-size:14px;color:var(--mute);overflow-wrap:anywhere}
.flow{margin:16px 0 12px;overflow-x:auto}
.flow ol{list-style:none;margin:0;padding:2px;display:grid;grid-auto-flow:column;grid-auto-columns:minmax(118px,1fr) 22px;align-items:stretch}
.flow .st{border:1.5px solid var(--ink);border-radius:10px;padding:10px 12px;font-size:14px;line-height:1.4;background:var(--bg)}
.flow .st b{display:block;font-size:12px;color:var(--mute);margin-bottom:2px}
.flow .st.bad{border-color:var(--coral);background:color-mix(in srgb,var(--coral) 16%,var(--bg))}
.flow .ar{display:flex;align-items:center;justify-content:center}
.flow .ar::before{content:"";width:14px;height:2px;background:var(--ink);box-shadow:none}
.flow .ar::after{content:"";border:5px solid transparent;border-left:7px solid var(--ink);margin-left:-1px}
.flow figcaption{font-size:13px;color:var(--mute);margin-top:6px}
.fix{border-left:3px solid var(--green);padding-left:12px}
:root[data-theme=dark] .fix{border-left-color:var(--lime)}
.fix span{display:block;font-size:13px;font-weight:600;color:var(--mute)}
details{margin-top:18px;border:1px solid var(--line);border-radius:12px;padding:12px 16px}
summary{cursor:pointer;font-weight:600}
details ul{margin:10px 0 0;padding-left:18px}
details li{margin:6px 0;color:var(--mute)}
details li b{color:var(--ink);margin-right:6px}
.tag{font-size:12px;font-weight:600;background:#f5a56f;color:#2b1404;border-radius:6px;padding:1px 6px;margin-right:6px}
.fixed{margin:0 0 18px;padding:12px 16px;border-radius:12px;background:color-mix(in srgb,var(--lime) 55%,var(--bg))}
.fixed h4{font-size:15px;margin:0 0 6px;color:var(--ink)}
.fixed ul{margin:0;padding-left:18px}
.fixed li{margin:4px 0;font-size:15px}
.fixed li b{margin-right:6px}
footer{color:var(--mute);font-size:13px;border-top:1px solid var(--line)}
@media(max-width:600px){.board a{grid-template-columns:minmax(0,1fr) auto;row-gap:6px}.board .track{grid-column:1/-1;grid-row:2}.flow ol{grid-auto-flow:row;grid-auto-columns:auto;grid-auto-rows:auto}.flow .ar{height:22px}.flow .ar::before{width:2px;height:12px}.flow .ar{flex-direction:column}.flow .ar::after{border:5px solid transparent;border-top:7px solid var(--ink);margin:-1px 0 0}}
"""#

    /// site.ts: packText("siteSearch", …)'s fallback.
    static let siteSearch = #"저장소의 풀 리퀘스트 자동 리뷰 결과를 모은 페이지. 맨 위 점검판에서 PR별 판정과 심각도 막대를 보고, PR마다 실제로 문제가 되는 이슈를 실패 흐름 도해, 문제인 이유, 고치는 방법과 함께 읽는다. 걸러낸 지적과 그 이유도 접어서 담은 코드 리뷰 보고서."#

    /// review-tour.ts CSS (starts and ends with a newline).
    static let tourCSS = "\n" + #"""
:root{--bg:#fbfbfb;--fg:#09090b;--muted:#64636e;--border:#e4e4e7;--panel:#fff;--add:#e6f4ea;--del:#fdecec;--hit:#fff4c2;--accent:#2171cc}
@media (prefers-color-scheme:dark){:root{--bg:#101013;--fg:#fafafa;--muted:#9f9fa9;--border:#2a2a2d;--panel:#17171a;--add:#16301f;--del:#3a1c1c;--hit:#3d3410;--accent:#59a6ff}}
*{box-sizing:border-box}html{height:100%}body{margin:0;height:100%;display:flex;flex-direction:column;overflow:hidden;font:14px/1.5 -apple-system,system-ui,sans-serif;background:var(--bg);color:var(--fg)}
header{flex:none;padding:14px 20px;border-bottom:1px solid var(--border);display:flex;gap:12px;align-items:baseline;flex-wrap:wrap}
header h1{font-size:16px;margin:0}header .meta,.muted{color:var(--muted);font-size:12px}
a{color:var(--accent)}.tour{flex:1;min-height:0;display:grid;grid-template-columns:260px 1fr}
nav{border-right:1px solid var(--border);padding:12px 8px;overflow:auto;overscroll-behavior:contain}nav button{display:flex;gap:8px;width:100%;text-align:left;background:none;border:0;color:var(--fg);padding:7px 10px;border-radius:6px;font:inherit;cursor:pointer}
nav button:hover{background:var(--border)}nav button.on{background:var(--border);font-weight:600}nav .n{color:var(--muted);min-width:1.5em}
main{padding:0 22px 24px;min-width:0;overflow:auto;overscroll-behavior:contain}.step h2{font-size:16px;margin:0 0 6px;display:flex;gap:8px;align-items:center}.note p{margin:4px 0}
.chip{font-size:11px;padding:1px 7px;border-radius:9px;border:1px solid var(--border);color:var(--muted);font-weight:500}
.chip.blocking{color:#e7000b;border-color:#e7000b}.chip.major{color:#b98a00;border-color:#b98a00}
h3{font-size:13px;font-weight:600;margin:22px 0 8px}
.diagrams{display:grid;grid-template-columns:repeat(auto-fill,minmax(300px,1fr));gap:10px}
.diagram{display:flex;flex-direction:column;gap:8px;text-align:left;font:inherit;color:var(--fg);background:var(--panel);border:1px solid var(--border);border-left-width:3px;border-radius:8px;padding:12px;cursor:pointer}
.diagram:hover{border-color:var(--accent)}.diagram.blocking{border-left-color:#e7000b}.diagram.major{border-left-color:#b98a00}
.dhead{font-weight:600;font-size:13px;line-height:1.45}.flow{display:flex;flex-wrap:wrap;align-items:center;gap:4px}
.box{font-size:12px;line-height:1.4;background:var(--bg);border:1px solid var(--border);border-radius:6px;padding:3px 8px}.arrow{color:var(--muted);font-size:12px}
.dwhere code{font-size:11px;color:var(--muted)}
.methods{display:flex;flex-direction:column;gap:12px}.mpath code{font-size:12px;color:var(--muted)}.mpath .add{color:#1c882d;font-size:12px}.mpath .del{color:#e7000b;font-size:12px}
.mchips{display:flex;flex-wrap:wrap;gap:6px;margin-top:5px}
.mchip{font:12px ui-monospace,SFMono-Regular,Menlo,monospace;border:1px solid var(--border);border-radius:6px;padding:2px 8px;background:var(--panel);color:var(--fg)}
button.mchip{cursor:pointer}.mchip.hit{font-weight:600}.mchip.hit.blocking{border-color:#e7000b;color:#e7000b}.mchip.hit.major{border-color:#b98a00;color:#8a6700}.mchip.hit:hover{background:var(--hit)}
.mchip.gone{text-decoration:line-through;color:var(--muted)}
table.dirs td{padding:3px 12px 3px 0;font-size:12px}table.dirs td.add{color:#1c882d}table.dirs td.del{color:#e7000b}
details.allfiles{margin-top:20px}details.allfiles summary{cursor:pointer;color:var(--muted);font-size:12px}
.where code{font-size:12px;color:var(--muted)}.note code,h2 code,nav code,li code{font:0.92em ui-monospace,SFMono-Regular,Menlo,monospace;background:var(--border);padding:1px 4px;border-radius:4px}table.code{border-collapse:collapse;width:100%;font:12px/1.55 ui-monospace,SFMono-Regular,Menlo,monospace;background:var(--panel);border:1px solid var(--border);border-radius:8px;margin-top:10px}
table.code td{padding:0 8px;vertical-align:top;white-space:pre}table.code td.ln{color:var(--muted);text-align:right;user-select:none;width:1%}
td.mk{width:1%;color:var(--muted)}tr.add{background:var(--add)}tr.del{background:var(--del)}tr.hit{background:var(--hit);outline:1px solid var(--accent)}
tr.hunk td{color:var(--muted);padding:4px 8px;border-top:1px solid var(--border)}
table.files td{padding:2px 10px 2px 0;font-size:12px}td.add{color:#1c882d}td.del{color:#e7000b}
.split{display:none;grid-template-columns:1fr 1fr;gap:8px}.split-on .split{display:grid}.split-on .unified{display:none}
.tools{display:flex;gap:8px;align-items:center;position:sticky;top:0;z-index:1;background:var(--bg);padding:12px 0 10px;margin:0}.tools button{font:inherit;font-size:12px;padding:3px 10px;border:1px solid var(--border);border-radius:6px;background:var(--panel);color:var(--fg);cursor:pointer}
.js .step{display:none}.js .step.on{display:block}
.hljs-keyword,.hljs-built_in{color:#7f22fe}.hljs-string{color:#1c882d}.hljs-comment{color:var(--muted)}.hljs-number,.hljs-literal{color:#b98a00}.hljs-title,.hljs-type{color:var(--accent)}
"""# + "\n"

    /// review-tour.ts UI (starts with a newline).
    static let tourUI = "\n" + #"""
(function(){document.body.classList.add('js');var steps=[].slice.call(document.querySelectorAll('.step'));var navs=[].slice.call(document.querySelectorAll('nav button'));var cur=0;
function show(i){cur=Math.max(0,Math.min(steps.length-1,i));steps.forEach(function(s,j){s.classList.toggle('on',j===cur)});navs.forEach(function(b,j){b.classList.toggle('on',j===cur)});document.getElementById('pos').textContent=(cur+1)+' / '+steps.length;var mainEl=document.querySelector('main');if(mainEl)mainEl.scrollTop=0;if(navs[cur]&&navs[cur].scrollIntoView)navs[cur].scrollIntoView({block:'nearest'});try{history.replaceState(null,'','#s'+cur)}catch(e){}}
navs.forEach(function(b,j){b.addEventListener('click',function(){show(j)})});
[].forEach.call(document.querySelectorAll('[data-goto]'),function(el){el.addEventListener('click',function(){show(+el.getAttribute('data-goto'))})});
document.getElementById('prev').addEventListener('click',function(){show(cur-1)});document.getElementById('next').addEventListener('click',function(){show(cur+1)});
var split=document.getElementById('split');split.addEventListener('click',function(){var on=document.body.classList.toggle('split-on');split.textContent=on?'한 줄로 보기':'나란히 보기'});
document.addEventListener('keydown',function(e){if(e.key==='ArrowRight'||e.key==='j')show(cur+1);if(e.key==='ArrowLeft'||e.key==='k')show(cur-1)});
if(window.hljs){[].forEach.call(document.querySelectorAll('code[class^="language-"]'),function(el){var l=el.className.slice(9);if(hljs.getLanguage(l)){el.innerHTML=hljs.highlight(el.textContent,{language:l,ignoreIllegals:true}).value}})}
var m=/^#s([0-9]+)$/.exec(location.hash);show(m?+m[1]:0)})();
"""#
  }
}
