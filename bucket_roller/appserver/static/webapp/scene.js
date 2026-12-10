/* calaguard · bucket roller — shared PS2-swarm void scene engine (scene.js) */
(function(){
  const rnd=(i)=>{const x=Math.sin(i*12.9898)*43758.5453;return x-Math.floor(x);};
  const SECT=[["_internal",34,212,41],["main",26,188,28],["os_linux",18,96,14],
              ["summary",13,52,9],["tsidxcollections",10,25,5],["colddb",15,0,7,1]];
  const FRAG='<i class="ft"></i><i class="fb"></i><i class="ff"></i><i class="fl"></i><i class="fr"></i><i class="fd"></i>';

  const TRAILS=`<svg id="trails" viewBox="0 0 1440 900" preserveAspectRatio="xMidYMid slice" aria-hidden="true">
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
        style="animation:sw2 17s linear -6s infinite;filter:drop-shadow(0 0 5px rgba(140,90,128,.7))"/>
  <g id="eglow">
    <path href="#t3" fill="none" stroke="rgba(216,35,42,.07)" stroke-width="1"/>
    <path class="trail" href="#t3" stroke="url(#egg)" stroke-width="8" stroke-dasharray="140 1600" opacity=".3"
          style="animation:sw3 15s linear -4s infinite"/>
    <path class="trail" href="#t3" stroke="url(#egg)" stroke-width="2.4" stroke-dasharray="140 1600"
          style="animation:sw3 15s linear -4s infinite;filter:drop-shadow(0 0 9px rgba(255,138,61,.8))"/>
    <circle r="4.2" fill="#ff8a3d" style="filter:drop-shadow(0 0 8px rgba(216,35,42,.9))">
      <animateMotion dur="15s" begin="-4s" repeatCount="indefinite"><mpath href="#t3"/></animateMotion></circle>
  </g>
  <circle class="head" r="3" fill="#cdb8c8"><animateMotion dur="13s" repeatCount="indefinite"><mpath href="#t1"/></animateMotion></circle>
  <circle class="head" r="3.2" fill="#8d5f82"><animateMotion dur="17s" begin="-6s" repeatCount="indefinite"><mpath href="#t2"/></animateMotion></circle>
  <style>
    @keyframes sw1{from{stroke-dashoffset:0}to{stroke-dashoffset:-1790}}
    @keyframes sw2{from{stroke-dashoffset:0}to{stroke-dashoffset:-1860}}
    @keyframes sw3{from{stroke-dashoffset:0}to{stroke-dashoffset:-1740}}
  </style>
</svg>`;

  function mount(opts={}){
    const {push=46, swirl=170, near=22, scale=1, travel=null, sceneOpacity=1, trailsOpacity=1}=opts;
    document.body.insertAdjacentHTML("afterbegin",
      `<div class="neb" aria-hidden="true"><span class="n1"></span><span class="n2"></span><span class="n3"></span><span class="n4"></span><span class="n5"></span></div>
       <div id="stage" aria-hidden="true"${sceneOpacity<1?` style="opacity:${sceneOpacity}"`:""}><div id="swirl"${swirl!==170?` style="animation-duration:${swirl}s"`:""}><div id="cam"${push!==46?` style="animation-duration:${push}s"`:""}></div></div></div>`);
    if(trailsOpacity<1) document.body.insertAdjacentHTML("beforeend", TRAILS), document.getElementById("trails").style.opacity=trailsOpacity;
    else document.body.insertAdjacentHTML("beforeend", TRAILS);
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
    for(let pass=0;pass<2;pass++){
      const zOff=-2500*pass;
      SECT.forEach(([name,count,gb,n,mig],sec)=>{
        const vol=gb/Math.max(n,1)||4.5;
        let left=count;
        while(left>0){
          const sz=Math.min(left,3+Math.round(rnd(k)*3));left-=sz;
          const thc=(sec/SECT.length)*Math.PI*2+(rnd(k+1)-.5)*1.0;
          const dc=Math.pow(rnd(k+2),1.05);
          for(let t=0;t<sz;t++){
            const d=Math.min(.97,Math.max(.03,dc+(rnd(k+3+t*2)-.5)*.16));
            const th=thc+(rnd(k+4+t*2)-.5)*.26;
            const R=130+Math.pow(d,1.35)*1500;
            const x=R*Math.cos(th)+(rnd(k+5+t)-.5)*90;
            const y=R*Math.sin(th)*.62+(rnd(k+6+t)-.5)*70;
            const z=-2500+2300*d+zOff;
            const sf=t===0?1.15:.4+rnd(k+7+t)*.9;
            let w=Math.round((16+vol*2.2)*sf*(.8+rnd(k+8+t)*.5)*scale);
            let h=Math.round((18+vol*3.4)*sf*(.75+rnd(k+9+t)*.6)*scale);
            if(rnd(k+10+t)>.5)h=Math.round(h*(1.4+rnd(k+11+t)*1.3));
            const dp=Math.max(7,Math.round(Math.min(w,h)*.75));
            block(w,h,dp,x,y,z,mig,(.4+.6*d).toFixed(2));
          }
          k+=14;
        }
      });
      for(let t=0;t<near;t++){
        const th=rnd(k+t*3)*Math.PI*2;
        const z=-450+rnd(k+t*3+1)*950+zOff;
        const R=480+rnd(k+t*3+2)*760;
        const x=R*Math.cos(th), y=R*Math.sin(th)*.66;
        const w=Math.round((42+rnd(k+t*3+3)*62)*scale);
        let h=Math.round((32+rnd(k+t*3+4)*70)*(rnd(k+t*3+5)>.45?2.0:1)*scale);
        const dp=Math.max(12,Math.round(Math.min(w,h)*.7));
        block(w,h,dp,x,y,z,0,.95);
      }
    }
    if(travel) ringTravel(cam,travel);
    return cam;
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
    if(!reduced&&interval)_timers.push(setInterval(()=>{add(pool[cur%pool.length],true);cur++;},interval));
  }

  // v2.9.0 SPA reuse: the mockups mount the scene once per page; the shell
  // router mounts/unmounts per route change, so drop the injected nodes.
  function unmount(){
    for (const sel of [".neb", "#stage", "#trails"]) {
      const el = document.querySelector(sel);
      if (el) el.remove();
    }
    for (const t of _timers.splice(0)) clearInterval(t);
    for (const st of _injected.splice(0)) st.remove();
  }

  window.CalScene={mount,unmount,countUps,audit,rnd};
})();