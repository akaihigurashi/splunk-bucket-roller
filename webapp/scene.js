/* calaguard · bucket roller — shared PS2-swarm void scene engine (scene.js) */
(function(){
  const rnd=(i)=>{const x=Math.sin(i*12.9898)*43758.5453;return x-Math.floor(x);};
  const FRAG='<i class="ft"></i><i class="fb"></i><i class="ff"></i><i class="fl"></i><i class="fr"></i><i class="fd"></i>';


  function mount(opts={}){
    const {push=46, swirl=170, scale=1, sceneOpacity=1, trailsOpacity=1,
           counts=[], inflight=false, travel=null}=opts;
    document.body.insertAdjacentHTML("afterbegin",
      `<div class="neb" aria-hidden="true"><span class="n1"></span><span class="n2"></span><span class="n3"></span><span class="n4"></span><span class="n5"></span></div>
       <div id="stage" aria-hidden="true"${sceneOpacity<1?` style="opacity:${sceneOpacity}"`:""}><div id="swirl"${swirl!==170?` style="animation-duration:${swirl}s"`:""}><div id="cam"${push!==46?` style="animation-duration:${push}s"`:""}></div></div></div>`);
    // v3.0.0 B: the ember trail (#eglow) is a MIGRATION-IN-FLIGHT focal only -
    // on an idle instance it promised motion nothing was doing.
    const trails = trailsSvg(!!inflight);
    document.body.insertAdjacentHTML("beforeend", trails);
    if(trailsOpacity<1) document.getElementById("trails").style.opacity=trailsOpacity;
    // m3 (v2.9.4): the trails' SMIL <animateMotion> ignores CSS
    // prefers-reduced-motion media queries; pause it explicitly.
    if(matchMedia("(prefers-reduced-motion: reduce)").matches){
      const tr=document.getElementById("trails");
      if(tr&&tr.pauseAnimations)tr.pauseAnimations();
    }
    const cam=document.getElementById("cam");
    let k=0;
    function block(w,h,dp,x,y,z,mig,op){
      const slot=document.createElement("div");
      slot.className="slot";slot.style.opacity=op;
      slot.style.transform=`translate3d(${Math.round(x)}px,${Math.round(y)}px,${Math.round(z)}px)`;
      const cube=document.createElement("div");
      cube.className="cube"+(mig?" mig":"");
      cube.style.cssText=`--w:${w}px;--h:${h}px;--d:${dp}px;width:${w}px;height:${h}px;`+
        `--ed:${(-(k*.7)%8).toFixed(1)}s;animation:${k%2?"rotA":"rotB"} ${(55+rnd(k)*70).toFixed(0)}s linear ${(-(k*3.1)%90).toFixed(1)}s infinite`;
      cube.innerHTML=FRAG;
      slot.appendChild(cube);cam.appendChild(slot);k++;
    }
    // v3.0.0 B: DATA, not decoration. One block per REAL legacy/migrated
    // bucket (per index, from the REST payload); scattered ONLY in the
    // central region so the text margins stay clear; zero buckets -> dust.
    const W=window.innerWidth||1440, H=window.innerHeight||900;
    // text zones in px: left stats scrim ~460px, right column from W-620px,
    // top below nav+scrim, bottom above the index-chip strip (#idxlabs).
    const zoneL=460, zoneR=Math.max(zoneL+240, W-620);
    const bandCX=(zoneL+zoneR)/2, bandHX=(zoneR-zoneL)/2-24;
    const bandCY=H*0.5+20, bandHY=H*0.30;
    const recs=[];
    counts.forEach(c=>{
      const lg=c.legacy||0, mg=c.migrated||0;
      const vbL=(c.pendingBytes||0)/Math.max(lg,1), vbM=(c.migratedBytes||0)/Math.max(mg,1);
      for(let i=0;i<lg;i++) recs.push({mig:0,vol:vbL});
      for(let i=0;i<mg;i++) recs.push({mig:1,vol:vbM});
    });
    const total=recs.length;
    let pick=recs;
    if(total>MAX_BLOCKS){ // deterministic stride sample, keep every index seen
      const stride=total/MAX_BLOCKS; pick=[]; for(let i=0;i<MAX_BLOCKS;i++) pick.push(recs[Math.round(i*stride)]);
    }
    function place(){
      // depth first, then world x/y so the PROJECTED offset stays inside the
      // band for every phase of the #cam push (worst case cam translateZ=0:
      // scale = PERSP/(PERSP-z), which is maximal at z itself).
      const z=-700-rnd(k*1.7+0.3)*1300;
      const fmax=PERSP/(PERSP-z);
      const th=rnd(k*2.3+1.1)*Math.PI*2, rr=Math.sqrt(rnd(k*3.1+2.2));
      return {x:(Math.cos(th)*rr*bandHX*0.94)/fmax, y:(Math.sin(th)*rr*bandHY*0.94)/fmax, z};
    }
    if(total===0){
      // honest empty state: minimal dust, still central-only
      for(let t=0;t<10;t++){
        const p=place();
        const d=document.createElement("div"); d.className="dust";
        d.style.transform=`translate3d(${Math.round(p.x)}px,${Math.round(p.y)}px,${Math.round(p.z)}px)`;
        cam.appendChild(d); k++;
      }
    } else {
      pick.forEach((r,i)=>{
        const p=place();
        const base=14+Math.min(34,Math.sqrt(Math.max(r.vol,0)/1e6)*2.6);
        const sf=.8+rnd(k+7.7)*.8;
        const w=Math.max(8,Math.round(base*sf*scale));
        const h=Math.max(10,Math.round((base*1.5+rnd(k+9.3)*base*.8)*sf*scale));
        const dp=Math.max(7,Math.round(Math.min(w,h)*.75));
        block(w,h,dp,p.x,p.y,p.z,r.mig,(.5+.5*rnd(k+11.9)).toFixed(2));
      });
    }
    if(inflight&&travel) ringTravel(cam,travel);
    fpsGuard();
    return cam;
  }

  // v3.0.0 perf pass: frame-budget guard + hidden-tab pause. The scene is a
  // compositor hog under remote-desktop/software rendering; MEASURE first
  // (2 s of rAF), then degrade instead of churning: < 45 fps -> body.degraded
  // (CSS drops blur, 3 of 6 cube faces, twinkle and the swirl spin).
  let _fpsRaf = 0, _degraded = false;
  function setDegraded(on) {
    if (_degraded === on) return;
    _degraded = on;
    document.body.classList.toggle("degraded", on);
  }
  function fpsGuard() {
    cancelAnimationFrame(_fpsRaf);
    let frames = 0, t0 = 0;
    function tick(now) {
      if (!t0) t0 = now;
      frames++;
      if (now - t0 < 2000) { _fpsRaf = requestAnimationFrame(tick); return; }
      setDegraded(frames / ((now - t0) / 1000) < 45);
    }
    _fpsRaf = requestAnimationFrame(tick);
  }
  function setPaused(p) {
    document.body.classList.toggle("scene-paused", p);
    const tr = document.getElementById("trails");
    if (tr && tr.pauseAnimations) {
      try {
        if (p) tr.pauseAnimations();
        else if (!matchMedia("(prefers-reduced-motion: reduce)").matches) tr.unpauseAnimations();
      } catch (e) { /* SMIL unsupported - nothing to pause */ }
    }
  }
  document.addEventListener("visibilitychange", function () { setPaused(!!document.hidden); });

  const PERSP=1000;      // must match #stage perspective in scene.css
  const MAX_BLOCKS=90;   // perf ceiling; small counts render few blocks 1:1

  function trailsSvg(inflight){
    const eglow = inflight ? `
    <g id="eglow">
      <path href="#t3" fill="none" stroke="rgba(216,35,42,.07)" stroke-width="1"/>
      <path class="trail" href="#t3" stroke="url(#egg)" stroke-width="8" stroke-dasharray="140 1600" opacity=".3"
            style="animation:sw3 15s linear -4s infinite"/>
      <path class="trail" href="#t3" stroke="url(#egg)" stroke-width="2.4" stroke-dasharray="140 1600"
            style="animation:sw3 15s linear -4s infinite;filter:drop-shadow(0 0 9px rgba(255,138,61,.8))"/>
      <circle r="4.2" fill="#ff8a3d" style="filter:drop-shadow(0 0 8px rgba(216,35,42,.9))">
        <animateMotion dur="15s" begin="-4s" repeatCount="indefinite"><mpath href="#t3"/></animateMotion></circle>
    </g>` : "";
    return `<svg id="trails" viewBox="0 0 1440 900" preserveAspectRatio="xMidYMid slice" aria-hidden="true">
  <defs>
    <path id="t1" d="M -80,150 C 340,40 820,330 1520,110"/>
    <path id="t2" d="M -80,700 C 420,830 980,520 1520,730"/>
    <linearGradient id="egg" x1="0" y1="0" x2="1" y2="0">
      <stop offset="0" stop-color="#d8232a"/><stop offset="1" stop-color="#ff8a3d"/>
    </linearGradient>
    <path id="t3" d="M 1240,-60 C 1020,260 1180,560 760,960"/>
  </defs>
  <path href="#t1" fill="none" stroke="rgba(205,184,200,.06)" stroke-width="1"/>
  <path class="trail" href="#t1" stroke="rgba(205,184,200,.5)" stroke-width="1.7" stroke-dasharray="90 1700"
        style="animation:sw1 13s linear infinite;filter:drop-shadow(0 0 4px rgba(205,184,200,.5))"/>
  <path href="#t2" fill="none" stroke="rgba(140,90,128,.09)" stroke-width="1"/>
  <path class="trail" href="#t2" stroke="rgba(140,90,128,.85)" stroke-width="2" stroke-dasharray="110 1750"
        style="animation:sw2 17s linear -6s infinite;filter:drop-shadow(0 0 5px rgba(140,90,128,.7))"/>${eglow}
  <circle class="head" r="3" fill="#cdb8c8"><animateMotion dur="13s" repeatCount="indefinite"><mpath href="#t1"/></animateMotion></circle>
  <circle class="head" r="3.2" fill="#8d5f82"><animateMotion dur="17s" begin="-6s" repeatCount="indefinite"><mpath href="#t2"/></animateMotion></circle>
  <style>
    @keyframes sw1{from{stroke-dashoffset:0}to{stroke-dashoffset:-1790}}
    @keyframes sw2{from{stroke-dashoffset:0}to{stroke-dashoffset:-1860}}
    @keyframes sw3{from{stroke-dashoffset:0}to{stroke-dashoffset:-1740}}
  </style>
</svg>`;
  }

  // ember monolith traveling the ring: db/ sector → colddb/ sector, fade in/out at the ends
  function ringTravel(cam,{from,to,dur=22}){
    const steps=20;let css="@keyframes ringtravel{";
    for(let i=0;i<=steps;i++){const t=i/steps;
      const th=from+(to-from)*t, R=460+Math.sin(t*Math.PI)*340, z=-1100+Math.sin(t*Math.PI)*500;
      const x=R*Math.cos(th), y=R*Math.sin(th)*.62;
      const op=t<.08?t/.08:t>.92?(1-t)/.08:1;
      css+=`${(t*100).toFixed(0)}%{transform:translate3d(${x.toFixed(0)}px,${y.toFixed(0)}px,${z.toFixed(0)}px) rotateY(${(t*540).toFixed(0)}deg);opacity:${op.toFixed(2)};}`;
    }
    css+="}";
    const st=document.createElement("style");st.textContent=css;document.head.appendChild(st);
    _injected.push(st); // n2 (v2.9.4): removed again by unmount()
    for(const kind of ["bloom","cube"]){
      const slot=document.createElement("div");slot.className="slot";
      slot.style.animation=`ringtravel ${dur}s linear infinite`;
      if(kind==="bloom"){const b=document.createElement("div");b.className="travelbloom";slot.appendChild(b);}
      else{const c=document.createElement("div");c.className="cube migw";
        c.style.cssText="--w:26px;--h:110px;--d:18px;width:26px;height:110px;--ed:-2s";
        c.innerHTML=FRAG;slot.appendChild(c);}
      cam.appendChild(slot);
    }
  }

  function countUps(root=document){
    const reduced=matchMedia("(prefers-reduced-motion: reduce)").matches;
    root.querySelectorAll("[data-count]").forEach((el,i)=>{
      const target=parseFloat(el.dataset.count), dec=+(el.dataset.dec||0), suf=el.dataset.suffix||"";
      const fmt=new Intl.NumberFormat("en-US",{minimumFractionDigits:dec,maximumFractionDigits:dec});
      const set=()=>el.textContent=fmt.format(target)+suf;
      if(reduced){set();return;}
      const t0=performance.now()+350+i*140;
      (function f(now){const t=Math.min(1,Math.max(0,(now-t0)/1500));const e=1-Math.pow(1-t,3);
        el.textContent=fmt.format(target*e)+suf; if(t<1)requestAnimationFrame(f);else set();})(performance.now());
    });
  }

  // M3 (v2.9.3, security): the mockup built this line's innerHTML from raw log
  // fields; log messages carry arbitrary text (echoed command strings), so all
  // three fields are escaped here. Deliberate deviation from the verbatim port.
  function esc(s){return String(s==null?"":s).replace(/[&<>"']/g,c=>({"&":"&amp;","<":"&lt;",">":"&gt;",'"':"&quot;","'":"&#39;"}[c]));}

  // m2/n2 (v2.9.4): route changes must not leave the audit interval ticking or
  // the ringTravel <style> behind - both are tracked and cleaned by unmount().
  const _timers=[], _injected=[];

  function audit(el,pool,max=3,interval=2800){
    const reduced=matchMedia("(prefers-reduced-motion: reduce)").matches;
    let cur=0;
    // m1 (v2.9.4): the pool is newest-first and the label says newest first,
    // so APPEND (prepend reversed the console); trim from the end = oldest.
    function add(it,anim){const d=document.createElement("div");d.className="line";
      if(!anim||reduced)d.style.animation="none",d.style.opacity=1;
      d.innerHTML=`<span class="t">${esc(it[0])}</span>  <span class="r">${esc(it[1])}</span>  ${esc(it[2])}`;
      el.appendChild(d);while(el.children.length>max)el.lastChild.remove();}
    pool.slice(0,max).forEach(it=>add(it,false));
    // v3.0.0 (lab bug): a missing/empty log leaves pool=[] - the ticker must
    // idle, not throw on pool[NaN%0] every interval.
    if(!reduced&&interval)_timers.push(setInterval(()=>{if(!pool.length)return;add(pool[cur%pool.length],true);cur++;},interval));
  }

  // v2.9.0 SPA reuse: the mockups mount the scene once per page; the shell
  // router mounts/unmounts per route change, so drop the injected nodes.
  function unmount(){
    cancelAnimationFrame(_fpsRaf);
    for (const sel of [".neb", "#stage", "#trails"]) {
      const el = document.querySelector(sel);
      if (el) el.remove();
    }
    for (const t of _timers.splice(0)) clearInterval(t);
    for (const st of _injected.splice(0)) st.remove();
  }

  window.CalScene={mount,unmount,countUps,audit,rnd};
})();