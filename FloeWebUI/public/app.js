// SPDX-License-Identifier: MPL-2.0
(() => {
  'use strict';
  let fragment = location.hash.slice(1);
  if (location.hash || location.search) {
    history.replaceState(null, '', location.pathname);
    try { fragment = decodeURIComponent(fragment); } catch { fragment = ''; }
  }

  let zh = /^zh/i.test(navigator.language);
  const strings = {
    settings: ['Settings', '设置'], general: ['General', '通用'], close: ['Close', '关闭'],
    appearance: ['Appearance', '外观'], language: ['Language', '语言'], system: ['System', '跟随系统'],
    light: ['Light', '浅色'], dark: ['Dark', '深色'],
    connected: ['Connected', '已连接'], disconnect: ['Disconnect session', '断开会话'],
    disconnectHint: ['Disconnecting clears this page. Tasks keep running on the computer.', '断开后将清空此页面，电脑上的任务会继续运行。'],
    signedOut: ['Disconnected. Use a new pairing code to reconnect.', '已断开连接，使用新的配对码即可重新连接。'],
    connect: ['Connect', '连接'], ticket: ['Pairing code', '配对码'],
    pair: ['Open WebUI from the desktop app or enter a new pairing code.', '从桌面应用打开 WebUI，或输入新的配对码。'],
    pairing: ['Connecting…', '正在连接…'],
    expired: ['Session expired. Open WebUI again from the desktop app.', '会话已过期。请从桌面应用重新打开 WebUI。'],
    invalid: ['Pairing failed. Get a new code on the computer.', '配对失败，请在电脑上获取新的配对码。'],
    disconnected: ['Disconnected. Check the task on the computer before trying again.', '连接已断开。请先在电脑上核对任务，再重新连接。'],
    local: ['Open this page from the local Floe app.', '请从本机 Floe 应用打开此页面。'],
    jumpResult: ['View result', '查看结果'],
    newTask: ['New task', '新建任务'], recent: ['Recent tasks', '最近任务'], projects: ['Projects', '项目'],
    search: ['Search projects and tasks', '搜索项目和任务'], collapse: ['Hide sidebar', '收起侧栏'], expand: ['Show sidebar', '展开侧栏'],
    holidayEffects: ['Automatic holiday themes', '节日自动切换'], replay: ['Replay animation', '重播动效'],
    themeMenu: ['Theme','主题'], backTheme:['Back','返回'], weather:['Ambient effects','氛围特效'],
    displaying: ['Now showing','正在显示'], daily: ['Everyday theme','日常主题'], original:['Floe','Floe 原貌'],
    pickTheme:['Import theme','导入主题包'], removeTheme:['Remove','移除'], apply:['Apply','应用'],
    replaceTheme:['Replace and apply','替换并应用'], cancelImport:['Cancel','取消'],
    localPack:['Local file · This page only','本地文件 · 仅本页'],
    invalidTheme:['Cannot read this theme. Choose a valid file up to 256 KiB.','请选取有效的主题包，最大 256 KiB。'],
    greeting: ['What should Floe do today?', '今天想让 Floe 完成什么？'],
    choose: ['Choose a project', '选择项目'], noProjects: ['No projects available', '暂无可用项目'],
    grant: ['Allow a project in the desktop app to get started.', '请先在桌面应用中授权一个项目。'],
    empty: ['No recent tasks', '暂无最近任务'], noMatch: ['No matches', '没有匹配项'],
    send: ['Send', '发送'], message: ['Describe a task for Floe', '描述你想让 Floe 完成的任务'],
    copy: ['Copy', '复制'], copied: ['Copied', '已复制'], manual: ['Select the reply to copy it.', '请选中回复后复制。'],
    loading: ['Loading…', '正在加载…'], stop: ['Stop', '停止'], queued: ['Queued', '排队中'],
    running: ['Running', '进行中'], completed: ['Completed', '已完成'], waiting: ['Waiting for you', '等待处理'],
    cancelled: ['Cancelled', '已取消'], failed: ['Failed', '失败'], interrupted: ['Interrupted', '已中断'],
    waitingHint: ['Open Floe on the computer to answer or review the request.', '请在电脑上的 Floe 中回答问题或处理审批。'],
    unavailable: ['Access changed. Check the available projects.', '访问权限已变更，请重新查看可用项目。'],
    rejected: ['Request declined. Check the task on the computer.', '请求未通过，请在电脑上查看任务。'],
    unknown: ['No confirmation received. Check recent tasks before submitting again.', '未收到确认，请先查看最近任务，避免重复提交。'],
    submitting: ['Submitting task…', '正在提交任务…'], stopping: ['Stopping…', '正在停止…']
  };
  const t = key => strings[key][zh ? 1 : 0];
  const $ = id => document.getElementById(id);
  const article = () => document.querySelector('article');
  const compact = matchMedia('(max-width:740px)');
  const local = location.protocol === 'http:' && location.hostname === '127.0.0.1' &&
    ['/', '/index.html'].includes(location.pathname) && self === top;

  function operationID() {
    if (crypto.randomUUID) return crypto.randomUUID();
    const bytes = crypto.getRandomValues(new Uint8Array(16));
    bytes[6] = (bytes[6] & 15) | 64;
    bytes[8] = (bytes[8] & 63) | 128;
    return Array.from(bytes, (n, i) => ([4,6,8,10].includes(i) ? '-' : '') + n.toString(16).padStart(2, '0')).join('');
  }
  const statuses = ['queued', 'running', 'waiting', 'completed', 'failed', 'interrupted', 'cancelled'];
  const text = (el, value) => { if (el.textContent !== value) el.textContent = value; };
  let session = null;
  let view = 0;
  let project = null;
  let task = null;
  let detail = null;
  let state = null;
  let pending = false;
  let banner = '';
  let timer;
  const requests = new Set();
  const validID = id => typeof id === 'string' && id.length > 0 && !/[\u0000-\u001f]/.test(id);
  function validTask(item) {
    return item && validID(item.id) && !/[\/\\?#%]/.test(item.id) && !['.', '..'].includes(item.id)
      && validID(item.projectID) && typeof item.title === 'string' && statuses.includes(item.status)
      && typeof item.canStop === 'boolean'
      && ['prompt','answer','notice'].every(k => item[k] === undefined || typeof item[k] === 'string');
  }
  const taskPath = id => '/api/tasks/' + encodeURIComponent(id);
  const active = item => ['running','waiting','queued'].includes(item.status);
  const selected = () => state?.projects.find(p => p.id === project);
  const visibleTasks = () => state?.tasks.filter(item => item.projectID === project) || [];
  const current = (owner, revision) => owner === session && view === revision;

  // Theme data stays local. Parse only v1 values before allocating display resources.
  const weatherTypes = ['none','snow','petals','leaves','fireflies','confetti','fireworks','meteors','hearts'];
  const defaults = {
    motion:'none', wash:6, surface:'soft', corners:'round', durationMs:1600,
    interaction:'none', layers:[], ambient:'none', density:2, speed:100, wind:15
  };

  function requireTheme(condition) {
    if (!condition) throw new Error('Invalid theme');
  }

  // JSON.parse checks the syntax. Inspect keys and integer spelling before using its result.
  function themeObject(bytes) {
    requireTheme(bytes.byteLength > 0 && bytes.byteLength <= 262144);
    const raw = new TextDecoder('utf-8', {fatal:true, ignoreBOM:true}).decode(bytes);
    const obj = JSON.parse(raw);
    const stack = [];
    for (const [token] of raw.matchAll(/"(?:[^"\\]|\\.)*"\s*:?|[{}\[\]]|-?[0-9][0-9.eE+-]*/g)) {
      if (token === '{' || token === '[') {
        requireTheme(stack.length < 3);
        stack.push(new Set());
      } else if (token === '}' || token === ']') stack.pop();
      else if (token.endsWith(':')) {
        const name = JSON.parse(token.slice(0,-1));
        const fields = stack[stack.length-1];
        requireTheme(!fields.has(name));
        fields.add(name);
      } else if (!token.startsWith('"')) requireTheme(/^-?\d+$/.test(token));
    }
    return obj;
  }

  async function themeImage(encoded, width, height) {
    const binary = atob(encoded);
    requireTheme(btoa(binary) === encoded && binary.startsWith('\x89PNG\r\n\x1a\n'));
    const data = Uint8Array.from(binary, c => c.charCodeAt(0));
    const view = new DataView(data.buffer);
    let last = '', palette = false;
    const chunks = [], clean = [data.subarray(0,8)];
    for (let p = 8; p < data.length;) {
      const n = view.getUint32(p);
      const type = binary.slice(p+4, p+8);
      const end = p + 8 + n;
      requireTheme(end + 4 <= data.length && /^[a-zA-Z]{4}$/.test(type) && (last || type === 'IHDR'));
      let crc = -1;
      for (let i = p+4; i < end; i++) {
        crc ^= data[i];
        for (let bit = 0; bit < 8; bit++) crc = (crc >>> 1) ^ (crc & 1 ? 0xedb88320 : 0);
      }
      requireTheme((~crc >>> 0) === view.getUint32(end));
      if (type === 'IHDR') {
        requireTheme(!last && n === 13 && view.getUint32(p+8) === width && view.getUint32(p+12) === height &&
          binary.slice(p+16,end) === '\x08\x06\0\0\0');
      } else if (type === 'IDAT') {
        requireTheme(!chunks.length || last === type);
        chunks.push(data.subarray(p+8,end));
      } else if (type === 'IEND') requireTheme(n === 0 && end+4 === data.length && chunks.length);
      else if (type === 'PLTE') {
        requireTheme(n && n <= 768 && n%3 === 0 && !palette && !chunks.length);
        palette = true;
      } else requireTheme(/^[a-z]/.test(type) && !['acTL','fcTL','fdAT','tRNS'].includes(type));
      // Do not feed auxiliary metadata or embedded profiles to a platform decoder.
      if (['IHDR','IDAT','IEND'].includes(type)) clean.push(data.subarray(p,end+4));
      last = type;
      p = end + 4;
    }
    requireTheme(last === 'IEND');
    const stride = width * 4 + 1;
    const reader = new Blob(chunks).stream().pipeThrough(new DecompressionStream('deflate')).getReader();
    let offset = 0;
    try {
      while (true) {
        const {done,value} = await reader.read();
        if (done) break;
        requireTheme(offset + value.length <= stride * height);
        for (let i = (stride - offset % stride) % stride; i < value.length; i += stride) requireTheme(value[i] <= 4);
        offset += value.length;
      }
      requireTheme(offset === stride * height);
    } finally { await reader.cancel(); }
    const image = await createImageBitmap(new Blob(clean,{type:'image/png'}));
    requireTheme(image.width === width && image.height === height);
    return image;
  }

  function discardArt(style) {
    for (const field of ['ribbonPNG','badgePNG','texturePNG']) style?.[field]?.close?.();
  }

  async function parseTheme(bytes) {
    const raw = themeObject(bytes);
    const images = {ribbonPNG:[480,72],badgePNG:[128,128],texturePNG:[256,256]};
    const keys = ['format','version','id','name','nameEn','author','light','dark','primary','secondary',
      ...Object.keys(defaults), ...Object.keys(images)];
    const range = (v,min,max) => Number.isInteger(v) && v >= min && v <= max;
    const color = v => typeof v === 'string' && /^#[a-f0-9]{6}$/i.test(v);
    requireTheme(raw?.format === 'floe-theme' && raw.version === 1 && Object.keys(raw).every(k => keys.includes(k)));
    requireTheme(typeof raw.id === 'string' && raw.id.length <= 64 &&
      /^[a-z][a-z0-9_-]*(\.[a-z][a-z0-9_-]*)+$/.test(raw.id) && !/^(floe|builtin)\./.test(raw.id));
    const style = {...defaults,...raw,key:'user:'+raw.id};
    for (const field of ['name','nameEn','author']) {
      if (field !== 'name' && !(field in style)) continue;
      const s = style[field];
      requireTheme(typeof s === 'string' && s.trim() && new TextEncoder().encode(s.trim()).length <= 96 &&
        !/[\p{Cc}\p{Cs}\p{Zl}\p{Zp}\u061c\u200e\u200f\u202a-\u202e\u2066-\u2069<>]|:\/\/|(?:javascript|data|file|vbscript):/iu.test(s));
      style[field] = s.trim();
    }
    function luminance(hex) {
      return [0.2126,0.7152,0.0722].reduce((sum,w,i) => {
        const v = parseInt(hex.slice(1+2*i,3+2*i),16) / 255;
        return sum + w * (v <= 0.04045 ? v/12.92 : ((v+.055)/1.055)**2.4);
      },0);
    }
    const s = style;
    requireTheme([s.light,s.dark,s.primary,s.secondary].every(color) &&
      1.05/(luminance(s.light)+.05) >= 4.5 && (luminance(s.dark)+.05)/(luminance('#14161A')+.05) >= 4.5);
    requireTheme(['none','sway','pulse','drift'].includes(s.motion) && ['soft','outline'].includes(s.surface) &&
      ['round','compact'].includes(s.corners) && ['none','glow'].includes(s.interaction) &&
      range(s.durationMs,800,2400) && range(s.wash,0,12) && weatherTypes.includes(s.ambient) &&
      range(s.density,1,3) && range(s.speed,50,150) && range(s.wind,-100,100));
    requireTheme(Array.isArray(s.layers) && s.layers.length <= 8 && (!s.layers.length || s.motion !== 'none'));
    for (const l of s.layers) {
      requireTheme(l && Object.keys(l).length === 8 && ['spark','glow','snow','cloud'].includes(l.kind) &&
        color(l.color) && range(l.x,0,480) && range(l.y,0,72) && range(l.dx,-80,80) &&
        range(l.dy,-36,36) && range(l.size,2,64) && range(l.delay,0,70));
    }
    try {
      for (const [field,dims] of Object.entries(images)) {
        if (field in style) {
          requireTheme(typeof style[field] === 'string');
          style[field] = await themeImage(style[field], ...dims);
        }
      }
      return style;
    } catch (e) { discardArt(style); throw e; }
  }

  function glow(ctx,x,y,r,color) {
    const g = ctx.createRadialGradient(x,y,0,x,y,r);
    g.addColorStop(0,color);
    g.addColorStop(1,color+'00');
    ctx.fillStyle = g;
    ctx.fillRect(x-r,y-r,r*2,r*2);
  }

  function accent(ctx,kind,x,y,r,color) {
    if (kind === 'glow') return glow(ctx,x,y,r,color);
    ctx.beginPath();
    ctx.fillStyle = ctx.strokeStyle = color;
    if (kind === 'spark') {
      for (let i=0;i<8;i++) {
        const scale = i%2 ? r*.24 : r;
        ctx.lineTo(x+scale*Math.cos(i*Math.PI/4),y+scale*Math.sin(i*Math.PI/4));
      }
      ctx.fill();
    } else if (kind === 'cloud') {
      ctx.ellipse(x,y,r,r*.14,0,0,7);
      ctx.ellipse(x-r*.17,y-r*.08,r*.38,r*.25,0,0,7);
      ctx.fill();
    } else {
      ctx.lineWidth = Math.max(.8,r*.14);
      for (let i=0;i<6;i++) {
        const a = r*Math.cos(i*Math.PI/3), b = r*Math.sin(i*Math.PI/3);
        ctx.moveTo(x,y); ctx.lineTo(x+a,y+b);
        for (const d of [-.23,.23]) {
          ctx.moveTo(x+a*.52,y+b*.52); ctx.lineTo(x+.77*a-d*b,y+.77*b+d*a);
        }
      }
      ctx.stroke();
    }
  }

  function paintRibbon(canvas,s,progress=1,sample=false) {
    const ctx = canvas.getContext('2d');
    ctx.clearRect(0,0,480,72);
    if (!s) return;
    if (sample) {
      const g = ctx.createLinearGradient(0,0,480,72);
      g.addColorStop(0,s.primary); g.addColorStop(1,s.secondary);
      ctx.fillStyle = g; ctx.globalAlpha = .18; ctx.fillRect(0,0,480,72); ctx.globalAlpha = 1;
      if (s.texturePNG) {
        ctx.globalAlpha = .12; ctx.fillStyle = ctx.createPattern(s.texturePNG,'repeat');
        ctx.fillRect(0,0,480,72); ctx.globalAlpha = 1;
      }
    }
    if (s.ribbonPNG) ctx.drawImage(s.ribbonPNG,0,(s.slot||0)*72,480,72,0,0,480,72);
    if (sample && s.badgePNG && !s.seasonal) ctx.drawImage(s.badgePNG,210,6,60,60);
    if (progress >= 1) return;
    ctx.save();
    const lit = (x,y,delay,r,kind='spark') => {
      const t = (progress-delay)/(1-delay);
      if (t <= 0 || t >= 1) return;
      ctx.globalAlpha = Math.sin(t*Math.PI);
      glow(ctx,x+Math.sin(6*t)*2,y,r*1.6,'#ffe590');
      accent(ctx,kind,x,y,r*.57,'#fffbdc');
    };
    if (s.slot === 3 || s.slot === 2) {
      lit(86,34,0,15,'glow'); lit(37,41,.16,10,'glow');
      [[129,39],[147,37],[331,40],[368,44],[445,35]].forEach(([x,y],i) => lit(x,y,.18+i*.1,7));
    } else if (s.slot === 15) {
      lit(51,39,0,24,'glow');
      ctx.globalAlpha = .65*Math.sin(progress*Math.PI);
      accent(ctx,'cloud',24+69*progress,43-8*progress,25,'#fff7de');
      [[126,16],[153,30],[329,40],[419,22]].forEach(([x,y],i) => lit(x,y,.12+i*.14,6));
    } else if (s.slot === 21) {
      for (const x of [50,76]) lit(x+Math.sin(progress*8)*2,49,0,9,'glow');
      [[97,41],[120,42],[143,34],[342,30],[363,38],[392,44],[422,38],[456,23]].forEach(
        ([x,y],i) => lit(x,y,.09*i,8));
    } else if (s.seasonal) {
      for (let i=0;i<7;i++) {
        const x = (i%2 ? 337 : 29)+i*19;
        const y = 35+15*Math.sin(i+progress*4);
        lit(x,y,i*.085,8,s.ambient === 'snow' ? 'snow' : s.slot === 12 ? 'cloud' : 'spark');
      }
    } else if (!s.layers.length && s.motion !== 'none') {
      for (const x of [76,402]) lit(x+progress*12,33,.1,14,'glow');
    }
    for (const l of s.layers) {
      const u = (progress*100-l.delay)/(100-l.delay);
      if (u <= 0) continue;
      const f = 1-(1-u)**3;
      ctx.globalAlpha = Math.sin(Math.PI*u);
      accent(ctx,l.kind,l.x+l.dx*f,l.y+l.dy*f,l.size*.5,l.color);
    }
    ctx.restore();
  }

  // Stable per-particle samples, shared across frames. Never derive both axes from the index.
  const flakes = (() => {
    let seed = 0x5ae579;
    const sample = () => ((seed = (Math.imul(seed,1664525)+1013904223) >>> 0) / 4294967296);
    return Array.from({length:210}, () => {
      const depth = sample();
      return {
        x:sample(), y:sample(), angle:sample()*Math.PI*2, drift:sample()*.58+.32,
        radius:.72 + depth*1.68 + sample()*.55, velocity:17+depth*34+sample()*17,
        swing:6+sample()*19, alpha:.23+depth*.29+sample()*.12,
        crystal:sample()<.104, spin:.24+sample()*.37
      };
    });
  })();

  // Paint into the reading background only, with a soft exclusion zone around content.
  function atmosphere(ctx,w,h,kind,style,sec,dark,gutter,preview=false) {
    const {density,speed,wind} = style;
    const time = sec*speed/100;
    const tau = Math.PI*2;
    const clamp = x => Math.max(0,Math.min(1,x));
    ctx.save();
    if (gutter) {
      ctx.beginPath(); ctx.rect(0,0,gutter,h); ctx.rect(w-gutter,0,gutter,h); ctx.clip();
    }
    if (kind === 'fireworks') {
      for (let i=0;i<=density;i++) {
        const phase = (time+i*1.29+.5)/4.9;
        const t = (phase%1)*2.7;
        if (t>=1) continue;
        const reach = Math.min(82,w*.16,h*.19,gutter || w);
        const x = (gutter ? gutter*.5 : w*(.1+Math.floor(phase)%3*.035));
        const cx = i%2 ? w-x : x, cy = h*(.18+.18*i);
        for (let j=0;j<18;j++) {
          const a = j*tau/18+phase-i;
          const r = reach*(j%2 ? .71 : 1);
          const point = u => [cx+Math.cos(a)*r*u*(2-u),cy+r*(Math.sin(a)*u*(2-u)+u*u*.5)];
          ctx.strokeStyle = j%3 ? '#f6ad31' : '#ee5744';
          ctx.lineWidth = 1.6;
          for (let k=0;k<5;k++) {
            ctx.globalAlpha = .7*Math.sin(t*Math.PI)*(1-k/5);
            ctx.beginPath(); ctx.moveTo(...point(Math.max(0,t-k*.035)));
            ctx.lineTo(...point(Math.max(0,t-(k+1)*.035))); ctx.stroke();
          }
          ctx.globalAlpha = Math.sin(t*Math.PI)*.8;
          ctx.fillStyle = '#ffbd4e'; ctx.beginPath(); ctx.arc(...point(t),1.6,0,tau); ctx.fill();
        }
      }
      ctx.restore();
      return;
    }
    const count = density*(preview ? 15 : gutter ? 22 : Math.max(32,Math.min(70,Math.round(w*h/10500))));
    const ink = dark ? '#cbeaff' : '#486e9a';
    for (let i=0;i<count;i++) {
      const flake = flakes[i];
      const seed = flake.y, r = flake.radius;
      const travel = time*flake.velocity;
      let y = (seed*(h+24)+travel)%(h+24)-12;
      const streak = kind === 'meteors';
      if (streak) {
        const u = (time*.24+seed)%1;
        if (u>.15) continue;
        y = h*u/.15;
      }
      if (kind === 'fireflies' || kind === 'hearts') y = h-y;
      const area = gutter || w;
      const swing = Math.sin(time*flake.drift+flake.angle)*Math.min(area*.15,flake.swing);
      const drift = travel*wind*.004+swing-(streak ? y*.72 : 0);
      let x = ((area*flake.x+drift)%area+area)%area;
      const fade = gutter ? clamp((gutter-x)/(gutter*.52)) : 1;
      if (gutter && i%2) x = w-x;
      const center = Math.max(Math.abs(x/w-.5),Math.abs(y/h-.5));
      const alpha = flake.alpha*fade*(gutter || preview ? 1 : clamp((center-.13)*3.2));
      if (alpha <= .01) continue;
      ctx.globalAlpha = alpha;
      if (kind === 'snow') {
        if (flake.crystal) {
          ctx.save(); ctx.translate(x,y); ctx.rotate(time*flake.spin+flake.angle);
          accent(ctx,'snow',0,0,3+r*1.65,ink); ctx.restore();
        } else {
          if (r > 1.9) {
            ctx.globalAlpha = alpha*(dark ? .5 : .36);
            glow(ctx,x,y,r*2.75,dark ? '#bcddff' : '#87b9d9');
          }
          ctx.globalAlpha = alpha;
          ctx.fillStyle = dark ? '#eff8ff' : '#e2f4ff';
          ctx.beginPath(); ctx.arc(x,y,r,0,tau); ctx.fill();
          if (!dark) {
            ctx.strokeStyle = '#7da6bf'; ctx.lineWidth = .85; ctx.stroke();
            ctx.fillStyle = '#ffffff'; ctx.beginPath(); ctx.arc(x-r*.15,y-r*.22,r*.56,0,tau); ctx.fill();
          }
        }
      } else if (kind === 'fireflies') {
        ctx.globalAlpha *= .66+.33*Math.sin(time*2+i);
        glow(ctx,x,y,5*r,dark ? '#ffe176' : '#d69222');
        ctx.fillStyle = dark ? '#fff4b9' : '#bf7600';
        ctx.beginPath(); ctx.arc(x,y,r,0,tau); ctx.fill();
      } else if (streak) {
        const tx = x+(gutter ? 0 : 26);
        const g = ctx.createLinearGradient(x,y,tx,y-36);
        g.addColorStop(0,dark ? '#ffe7b3' : '#6658b7'); g.addColorStop(1,'#8c6bd000');
        ctx.strokeStyle = g; ctx.lineWidth = 1.7;
        ctx.beginPath(); ctx.moveTo(x,y); ctx.lineTo(tx,y-36); ctx.stroke();
      } else {
        ctx.save(); ctx.translate(x,y);
        if (kind === 'hearts') {
          ctx.fillStyle = '#ef5486'; ctx.scale(r*2,r*2); ctx.beginPath(); ctx.moveTo(0,1);
          ctx.bezierCurveTo(-2,-.3,-.5,-1.6,0,-.45); ctx.bezierCurveTo(.5,-1.6,2,-.3,0,1); ctx.fill();
        } else {
          ctx.rotate(i*1.1+time);
          ctx.fillStyle = kind==='petals' ? '#f57da7' : kind==='leaves' ? (i%2 ? '#d37931' : '#8c9f33') :
            ['#fa9964','#467ccc','#32ab93'][Math.floor(i/4)%3];
          if (kind === 'confetti') ctx.fillRect(-2*r,-r,4*r,2*r);
          else { ctx.beginPath(); ctx.ellipse(0,0,2*r,r,0,0,tau); ctx.fill(); }
        }
        ctx.restore();
      }
    }
    ctx.restore();
  }

  // Optional, page-local decoration. Never pass session or task contents to the renderer.
  let updateOrnament = () => {};
  function holidayEffects() {
    const $root = document.documentElement;
    const prefs = $('preferences'), menu = $('themePage'), toggle = $('holidayEffects');
    const short = matchMedia('(max-height:460px)');
    const reduced = matchMedia('(prefers-reduced-motion:reduce)');
    const forced = matchMedia('(forced-colors:active)');
    // app.js runs before CSS so the URL fragment can be erased before other requests.
    const sheet = document.querySelector('link[rel="stylesheet"]');
    let rule;
    sheet.addEventListener('load', () => { previous = null; update(); });
    const sourceRow = document.createElement('canvas');
    sourceRow.width = 480; sourceRow.height = 72;
    const sky = $('sky'), tile = $('ornament'), replay = $('replay');
    const preview = $('replayPreview').querySelector('canvas');
    const grain = document.createElement('canvas');
    grain.id = 'grain'; grain.hidden = true; grain.setAttribute('aria-hidden','true');
    $('sidebar').prepend(grain);
    const played = new Set(), installed = new Map();
    const original = {...defaults,key:'floe',primary:'#1261de',secondary:'#8bbaff'};
    const weather = ['fireworks','snow','fireworks','fireworks','fireflies','hearts','petals','none',
      'petals','confetti','petals','confetti','confetti','fireflies','meteors','fireflies','fireworks',
      'leaves','fireflies','leaves','snow','snow','snow','fireworks','petals'];
    const options = ['auto',...weatherTypes];
    const labels = [
      ['Follow theme','随主题'],['Off','关闭'],['Snow','飘雪'],['Petals','花瓣'],['Leaves','落叶'],
      ['Fireflies','流萤'],['Confetti','彩纸'],['Fireworks','烟花'],['Meteors','流星'],['Hearts','爱心']
    ];
    let daily = original, display = original, candidate, pendingFile = false, revision = 0;
    let assets, loading = false, unavailable = false, day, midnight, previous, raf, replayAnimation;
    let protectedArea;
    let w = 0, h = 0, margin = 0, ratio = 1, previewFrame, textureKey;
    let effect = 'none', started, flash, lastFrame, previewStart;
    const name = s => s === original ? t('original') : zh ? s.name : s.nameEn || s.name;
    const allowed = () => state && !$('shell').hidden;
    const visible = () => allowed() && !document.hidden && !forced.matches;
    const quiet = () => reduced.matches || display.slot === 7;
    const active = () => visible() && !prefs.open && !document.querySelector('main').inert;
    const keyFor = now => String(now.getFullYear()*10000+(now.getMonth()+1)*100+now.getDate());

    async function asset(name) {
      const node = $('holiday-'+name);
      const raw = node.content.textContent;
      const image = name === 'ornaments' || name === 'ribbons';
      const bytes = image ? Uint8Array.from(atob(raw),c => c.charCodeAt(0)) : new TextEncoder().encode(raw);
      const hash = new Uint8Array(await crypto.subtle.digest('SHA-256',bytes));
      requireTheme(Array.from(hash,n => n.toString(16).padStart(2,'0')).join('') === node.dataset.sha256);
      return image ? createImageBitmap(new Blob([bytes],{type:'image/png'})) : raw;
    }

    async function catalog() {
      const [table,annual,palettes,ribbonPNG,badge] = await Promise.all(
        ['dates','fixed','colors','ribbons','ornaments'].map(asset));
      requireTheme(ribbonPNG.width === 480 && ribbonPNG.height === 2088 && badge.width === 640 && badge.height === 640);
      const rows = csv => csv.trimEnd().split('\n').map(row => row.split(','));
      const themes = rows(palettes).map(([id,key,light,dark,primary,secondary,motion,name,nameEn],slot) => {
        requireTheme(id === String(slot) && name && nameEn && [light,dark,primary,secondary].every(c => /^[0-9A-F]{6}$/.test(c)));
        return {...defaults,slot,key,light:'#'+light,dark:'#'+dark,primary:'#'+primary,secondary:'#'+secondary,
          seasonal:slot < 25,motion,name,nameEn,ribbonPNG,ambient:weather[slot] || 'none',interaction:'glow',
          durationMs:slot === 15 ? 2250 : slot === 21 ? 2100 : 1900};
      });
      requireTheme(themes.length === 29);
      return {themes,dates:new Map(rows(table)),fixed:new Map(rows(annual)),badge};
    }

    function swatch(canvas,s) {
      const ctx = canvas.getContext('2d');
      const g = ctx.createLinearGradient(0,0,canvas.width,canvas.height);
      g.addColorStop(0,s.primary); g.addColorStop(1,s.secondary);
      ctx.fillStyle = g; ctx.fillRect(0,0,canvas.width,canvas.height);
    }

    function drawTexture() {
      const {texturePNG} = display;
      grain.hidden = !texturePNG;
      const width = grain.parentElement.clientWidth, height = grain.parentElement.clientHeight;
      if (!texturePNG || !width || !height) return;
      if (textureKey === texturePNG && width === grain.width && height === grain.height) return;
      textureKey = texturePNG; grain.width = width; grain.height = height;
      const c = grain.getContext('2d');
      c.fillStyle = c.createPattern(texturePNG,'repeat');
      c.fillRect(0,0,width,height);
    }

    // A holiday row has a guaranteed transparent center. Expand only that gap, never the art.
    function topRow(progress=1) {
      const dest = $('ribbon');
      if (dest.hidden) return;
      paintRibbon(sourceRow,display,progress);
      const g = dest.getContext('2d');
      g.clearRect(0,0,dest.width,72);
      g.drawImage(sourceRow,0,0,240,72,0,0,240,72);
      g.drawImage(sourceRow,240,0,240,72,dest.width-240,0,240,72);
    }

    function fitRibbon() {
      const canvas = $('ribbon');
      const width = display.seasonal && !short.matches && !task && w > 740 ? 760 : 480;
      if (canvas.width !== width) {
        canvas.width = width;
        topRow();
      }
    }

    function shell() {
      const s = display;
      if (!rule && sheet.sheet) {
        rule = Array.from(sheet.sheet.cssRules).find(r => r.selectorText === ':root[data-scene]');
      }
      if (s !== original && rule) {
        rule.style.setProperty('--day-ink',s.light);
        rule.style.setProperty('--night-ink',s.dark);
        rule.style.setProperty('--tint1',s.primary);
        rule.style.setProperty('--tint2',s.secondary);
        rule.style.setProperty('--wash',s.wash+'%');
        $root.dataset.scene = 'on';
        $root.dataset.corners = s.corners;
      } else {
        for (const key of ['--day-ink','--night-ink','--tint1','--tint2','--wash']) rule?.style.removeProperty(key);
        delete $root.dataset.scene;
        delete $root.dataset.corners;
      }
      $root.toggleAttribute('data-glow',s.interaction === 'glow');
      $root.toggleAttribute('data-outline',s.surface === 'outline');
      drawTexture();
      for (const target of [$('ribbon'),$('prefsRibbon')]) {
        target.hidden = !s.ribbonPNG && !s.layers.length;
        paintRibbon(target,s);
      }
      $('ribbon').classList.toggle('wide',!!display.seasonal && !task);
      fitRibbon(); topRow();
      tile.hidden = task || short.matches || !(s.seasonal || s.badgePNG);
      if (!tile.hidden) {
        const c = tile.getContext('2d');
        c.clearRect(0,0,128,128);
        if (s.seasonal) c.drawImage(assets.badge,s.slot%5*128,Math.floor(s.slot/5)*128,128,128,0,0,128,128);
        else c.drawImage(s.badgePNG,0,0);
      }
      replay.hidden = tile.hidden || quiet() || s.motion === 'none' || !active();
    }

    function measure() {
      const reading = $('reading');
      w = reading.clientWidth; h = reading.clientHeight;
      fitRibbon();
      margin = task ? Math.max(1,(w-article().offsetWidth)/2-2) : 0;
      if (!w || !h || sky.hidden) return;
      protectedArea = null;
      if (!task) {
        const origin = reading.getBoundingClientRect();
        const title = $('greeting').getBoundingClientRect();
        const detail = $('hint').getBoundingClientRect();
        protectedArea = [Math.min(title.left,detail.left)-origin.left-9,title.top-origin.top-6,
          Math.max(title.right,detail.right)-origin.left+9,Math.max(title.bottom,detail.bottom)-origin.top+6];
      }
      ratio = Math.min(2,devicePixelRatio || 1,3500/w,3500/h);
      sky.width = Math.ceil(w*ratio); sky.height = Math.ceil(h*ratio);
      sky.getContext('2d').setTransform(ratio,0,0,ratio,0,0);
    }

    function frame(now) {
      if (!active() || quiet()) return;
      if (now-lastFrame >= 1000/30) {
        lastFrame = now;
        if (flash !== null) {
          const p = Math.max(0,Math.min(1,(now-flash)/display.durationMs));
          topRow(p);
          if (p === 1) flash = null;
        }
        if (!sky.hidden && w && h) {
          const ctx = sky.getContext('2d');
          ctx.clearRect(0,0,w,h);
          ctx.save();
          if (protectedArea) {
            const [l,t,r,b] = protectedArea;
            ctx.beginPath(); ctx.rect(0,0,w,h); ctx.rect(l,t,r-l,b-t); ctx.clip('evenodd');
          }
          atmosphere(ctx,w,h,effect,display,(now-started)/1000,$root.dataset.theme==='dark',margin);
          ctx.restore();
        }
      }
      if (flash !== null || !sky.hidden) raf = requestAnimationFrame(frame);
    }

    function stop() {
      cancelAnimationFrame(raf);
      cancelAnimationFrame(previewFrame);
      replayAnimation?.cancel();
      sky.hidden = true;
      sky.width = sky.height = 1;
      flash = null;
    }

    function play() {
      if (!active() || quiet() || display.motion === 'none') return;
      flash = performance.now();
      if (!tile.hidden) {
        replayAnimation?.cancel();
        const transforms = display.motion === 'drift' ? ['none','translateY(-3px)','translateY(1px)','none'] :
          display.motion === 'pulse' ? ['none','scale(1.12)','scale(.97)','none'] :
            ['none','rotate(-12deg)','rotate(9deg)','rotate(-4deg)','none'];
        replayAnimation = tile.animate(transforms.map(transform => ({transform,easing:'ease-in-out'})),
          {duration:display.durationMs*.76});
      }
      cancelAnimationFrame(raf);
      raf = requestAnimationFrame(frame);
    }

    function previewPack() {
      cancelAnimationFrame(previewFrame);
      const s = candidate;
      if (!s || !visible() || !prefs.open || menu.hidden) return;
      const once = !quiet() && s.motion !== 'none';
      const looping = !quiet() && s.ambient !== 'none';
      $('replayPreview').disabled = !once;
      let last = -Infinity;
      previewStart = performance.now();
      function renderSample(now) {
        if (candidate !== s || !visible() || !prefs.open || menu.hidden) return;
        const elapsed = Math.max(0,now-previewStart);
        const p = once ? Math.min(1,elapsed/s.durationMs) : 1;
        if (now-last >= 1000/30 || (p === 1 && !looping)) {
          paintRibbon(preview,s,p,true);
          if (looping) atmosphere(preview.getContext('2d'),480,72,s.ambient,s,elapsed/1000,$root.dataset.theme==='dark',0,true);
          last = now;
        }
        if (p < 1 || looping) previewFrame = requestAnimationFrame(renderSample);
      }
      renderSample(previewStart);
    }

    function choose(s) {
      if (display.seasonal) toggle.checked = false;
      daily = s;
      previous = null;
      update();
    }

    function settings() {
      swatch($('swatch'),display);
      $('displayTheme').textContent = name(display);
      $('prefsTitle').textContent = t(menu.hidden ? 'general' : 'themeMenu');
      if (menu.hidden) return;
      const current = $('temporary');
      current.hidden = !display.seasonal;
      current.querySelector('strong').textContent = display.seasonal ? name(display) : '';
      const weatherMenu = $('weather');
      const choice = weatherMenu.value || 'auto';
      weatherMenu.replaceChildren(...options.map((value,i) => new Option(labels[i][zh?1:0],value)));
      weatherMenu.value = choice;
      const list = $('catalog');
      const focused = Array.from(list.querySelectorAll('button')).indexOf(document.activeElement);
      list.replaceChildren();
      for (const s of [original,...(assets?.themes.slice(25)||[]),...installed.values()]) {
        const line = document.createElement('div');
        line.className = 'themeLine';
        const select = document.createElement('button');
        select.setAttribute('aria-pressed',String(s === daily));
        const label = document.createElement('span');
        label.textContent = name(s);
        label.dir = 'auto';
        const pattern = document.createElement('canvas');
        pattern.width = 480; pattern.height = 72;
        pattern.setAttribute('aria-hidden','true');
        if (s !== original) paintRibbon(pattern,s,1,true);
        const check = document.createElement('em');
        check.setAttribute('aria-hidden','true');
        check.textContent = s === daily ? '✓' : '';
        const chip = document.createElement('canvas');
        chip.width = chip.height = 28;
        chip.className = 'chip';
        chip.setAttribute('aria-hidden','true');
        swatch(chip,s);
        select.append(chip,label,pattern,check);
        select.onclick = () => choose(s);
        line.append(select);
        if (installed.has(s.key)) {
          const remove = document.createElement('button');
          remove.textContent = t('removeTheme');
          remove.setAttribute('aria-label',t('removeTheme')+' '+name(s));
          remove.onclick = () => {
            installed.delete(s.key);
            if (daily === s) daily = original;
            discardArt(s);
            previous = null; update();
            $('catalog').querySelector('button').focus();
          };
          line.append(remove);
        }
        list.append(line);
      }
      if (focused >= 0) list.querySelectorAll('button')[focused]?.focus({preventScroll:true});
      $('pickTheme').hidden = !!candidate;
      $('previewTheme').hidden = !candidate;
      if (candidate) {
        swatch($('packChip'),candidate);
        $('packName').textContent = name(candidate);
        $('origin').textContent = [t('localPack'),candidate.author,candidate.id].filter(Boolean).join(' · ');
        $('apply').textContent = t(installed.has(candidate.key) ? 'replaceTheme' : 'apply');
        previewPack();
      }
    }

    function cancelImport() {
      revision++;
      pendingFile = false;
      cancelAnimationFrame(previewFrame);
      discardArt(candidate);
      candidate = null;
      $('pack').value = '';
      $('invalidTheme').hidden = $('previewTheme').hidden = true;
      $('pickTheme').hidden = false;
      $('packName').textContent = $('origin').textContent = '';
      preview.width = 480;
      $('packChip').width = 28;
    }

    function manage(open) {
      if (!open) cancelImport();
      for (const group of prefs.querySelectorAll(':scope > .group')) group.hidden = open;
      menu.hidden = $('backTheme').hidden = !open;
      prefs.scrollTop = 0;
      settings();
      if (prefs.open) (open ? $('backTheme') : $('themeMenu')).focus();
    }

    function refreshDay(now) {
      clearTimeout(midnight);
      const tomorrow = new Date(now.getFullYear(),now.getMonth(),now.getDate()+1);
      midnight = setTimeout(() => update(),Math.max(100,tomorrow-now));
    }

    function update() {
      if (!allowed()) {
        stop(); clearTimeout(midnight);
        manage(false);
        installed.forEach(discardArt); installed.clear();
        for (const key of played) if (key.startsWith("user:")) played.delete(key);
        previous = day = textureKey = null;
        display = daily = original;
        toggle.checked = true;
        $('weather').value = 'auto';
        $('catalog').replaceChildren();
        $('temporary').querySelector('strong').textContent = '';
        grain.width = tile.width = 128;
        shell(); settings();
        return;
      }
      const now = new Date(), date = keyFor(now);
      const signature = [date,now.getTimezoneOffset(),!!task,zh,$root.dataset.theme,prefs.open,
        reduced.matches,forced.matches,document.hidden,document.querySelector('main').inert,short.matches].join('/');
      if (signature === previous) return;
      previous = signature;
      day = date;
      stop();
      if (!document.hidden) refreshDay(now);
      else clearTimeout(midnight);
      if (!assets && !loading && !unavailable) {
        loading = true;
        catalog().then(data => {
          assets = data; previous = null; update();
        }).catch(() => { unavailable = true; }).finally(() => { loading = false; });
      }
      const inRange = now.getFullYear() >= 2025 && now.getFullYear() <= 2050;
      const slot = assets && Number(inRange ? assets.dates.get(date) : assets.fixed.get(date.slice(-4)));
      display = (toggle.checked && assets?.themes[slot]) || daily;
      effect = $('weather').value || 'auto';
      if (effect !== 'none' && (display.seasonal || effect === 'auto')) effect = display.ambient;
      shell(); settings();
      measure();
      if (!active() || quiet()) return;
      started = performance.now(); lastFrame = -Infinity;
      sky.hidden = effect === 'none';
      if (!sky.hidden) { measure(); frame(started); }
      const key = display.seasonal ? day : display.key;
      if (!played.has(key) && display.motion !== 'none') {
        played.add(key); play();
      }
    }

    $('themeMenu').onclick = () => manage(true);
    $('backTheme').onclick = () => manage(false);
    prefs.addEventListener('cancel',e => {
      if (!menu.hidden) { e.preventDefault(); manage(false); }
    });
    prefs.addEventListener('close',() => { manage(false); update(); });
    $('pickTheme').onclick = () => { if (!pendingFile) $('pack').click(); };
    $('pack').onchange = async () => {
      const file = $('pack').files[0];
      if (!file || !prefs.open || menu.hidden) return;
      cancelImport();
      const token = revision;
      pendingFile = true;
      try {
        requireTheme(file.size <= 262144 && /\.(json|floeTheme)$/.test(file.name));
        const s = await parseTheme(await file.arrayBuffer());
        if (token !== revision || !allowed() || !prefs.open || menu.hidden) return discardArt(s);
        candidate = s;
        settings();
        $('apply').focus();
      } catch {
        if (token === revision) $('invalidTheme').hidden = false;
      } finally { if (token === revision) pendingFile = false; }
    };
    $('cancelImport').onclick = () => { cancelImport(); $('pickTheme').focus(); };
    $('apply').onclick = () => {
      if (!candidate || !allowed() || !prefs.open || menu.hidden) return;
      const item = candidate;
      discardArt(installed.get(item.key));
      installed.set(item.key,item); played.delete(item.key); candidate = null;
      cancelImport();
      choose(item); manage(false);
    };
    toggle.onchange = $('weather').onchange = () => { previous = null; update(); };
    replay.onmousedown = e => e.preventDefault();
    replay.onclick = play;
    $('replayPreview').onclick = previewPack;
    const observer = new ResizeObserver(() => { if (allowed()) { drawTexture(); measure(); } });
    for (const id of ['reading','sidebar','greeting','hint']) observer.observe($(id));
    $('feed').addEventListener('scroll',() => { if (!task && !sky.hidden) measure(); },{passive:true});
    for (const mq of [short,reduced,forced]) mq.addEventListener('change',update);
    document.addEventListener('visibilitychange',update);
    addEventListener('pageshow',update);
    addEventListener('focus',() => { if (allowed() && !document.hidden) refreshDay(new Date()); update(); });
    return update;
  }

  function panel(open) {
    $('shell').classList.toggle('closed', !open);
    document.querySelector('main').inert = compact.matches && open;
    updateOrnament();
  }

  function wipe(reason) {
    if ($('preferences').open) $('preferences').close();
    session = null;
    view++;
    clearTimeout(timer);
    for (const controller of requests) controller.abort();
    requests.clear();
    state = detail = project = task = null;
    pending = false;
    banner = '';
    $('shell').hidden = true;
    updateOrnament();
    for (const id of ['projects','tasks','device','notice','scope','status','title','prompt','answer']) $(id).replaceChildren();
    $('choose').querySelector('span').textContent = '';
    for (const id of ['ticket','message','search']) $(id).value = '';
    $('search').hidden = true;
    $('gate').hidden = false;
    $('reason').textContent = t(reason);
    $('pair').hidden = !local || reason === 'pairing';
    if (reason === 'signedOut') $('ticket').focus();
  }

  // No cookies, persisted bearer, cross-origin redirect or application-level POST retries.
  async function api(owner, path, payload) {
    const revision = view;
    const controller = new AbortController();
    requests.add(controller);
    const timeout = setTimeout(() => controller.abort(), 12000);
    try {
      const headers = { Accept: 'application/json' };
      if (owner.token) headers.Authorization = 'Bearer ' + owner.token;
      if (payload) headers['Content-Type'] = 'application/json';
      const response = await fetch(path, {
        headers, method: payload ? 'POST' : 'GET', body: payload ? JSON.stringify(payload) : undefined,
        mode: 'same-origin', redirect: 'error', cache: 'no-store', credentials: 'omit',
        referrerPolicy: 'same-origin', signal: controller.signal
      });
      if (!response.ok) throw new Error('http', { cause: response.status });
      return await response.json();
    } catch (error) {
      if (session === owner) {
        if (!owner.token) wipe('invalid');
        else if ([401,410].includes(error.cause)) wipe('expired');
        else if (view === revision && (!error.cause || path === '/api/state')) wipe('disconnected');
      }
      throw error;
    } finally {
      clearTimeout(timeout);
      requests.delete(controller);
    }
  }

  function list(container, rows, key, icon, onSelect, fallback) {
    const buttons = new Map(Array.from(container.querySelectorAll('button'), el => [el.dataset.id, el]));
    const keep = new Set();
    for (const [index, row] of rows.entries()) {
      let button = buttons.get(row.id);
      if (!button) {
        button = document.createElement('button');
        button.dataset.id = row.id;
        if (icon) button.append($('openProjects').firstElementChild.cloneNode(true));
        button.append(document.createElement('span'));
        if (!icon) button.append(document.createElement('small'));
        button.onclick = () => onSelect(button.dataset.id);
      }
      text(button.querySelector('span'), icon ? row.name : row.title || t('newTask'));
      if (!icon) text(button.querySelector('small'), t(row.status));
      button.classList.toggle('current', key === row.id);
      button.setAttribute('aria-current', String(key === row.id));
      if (container.children[index] !== button) container.insertBefore(button, container.children[index] || null);
      keep.add(button);
    }
    for (const el of Array.from(container.children)) if (!keep.has(el)) el.remove();
    if (!rows.length) {
      const p = document.createElement('p');
      p.textContent = t(fallback);
      container.append(p);
    }
  }

  function navigation() {
    const q = $('search').value.trim().toLowerCase();
    const matches = s => s.toLowerCase().includes(q);
    $('newTask').classList.toggle('current', !task);
    list($('projects'), state.projects.filter(p => matches(p.name)), project, true,
      id => select(id, null), q ? 'noMatch' : 'noProjects');
    list($('tasks'), visibleTasks().filter(item => matches(item.title)), task, false,
      id => select(project, id), q ? 'noMatch' : 'empty');
  }

  function render() {
    if (!state) return;
    const scope = selected();
    const item = detail || visibleTasks().find(row => row.id === task);
    $('gate').hidden = true;
    $('shell').hidden = false;
    text($('device'), state.device);
    text($('title'), task ? item?.title || t('loading') : t('newTask'));
    $('empty').hidden = !!task;
    article().hidden = !task;
    $('compose').hidden = !!task;
    text($('greeting'), t('greeting'));
    $('hint').classList.toggle('busy', pending);
    text($('hint'), pending ? t('submitting') : !state.projects.length ? t('grant') : !scope ? t('choose') : '');
    text($('choose').querySelector('span'), scope?.name || t('choose'));
    $('message').disabled = !scope || pending;
    $('send').disabled = !scope || pending || !$('message').value.trim();
    text($('scope'), scope?.name || '');
    text($('status'), item ? t(item.status) : '');
    $('status').classList.toggle('busy', !!item && ['queued','running'].includes(item.status));
    $('stop').hidden = !(detail && detail.canStop && active(detail));
    $('stop').disabled = pending;
    text($('stop'), t(pending && task ? 'stopping' : 'stop'));
    $('waiting').hidden = item?.status !== 'waiting';
    const feed = $('feed');
    const follow = feed.scrollHeight - feed.clientHeight - feed.scrollTop < 48;
    text($('prompt'), item?.prompt || '');
    text($('answer'), item?.answer || '');
    $('copy').hidden = !item?.answer;
    $('jumpResult').hidden = state.platform !== 'windows' || detail?.status !== 'completed' || !detail.answer;
    const notice = banner ? t(banner) : item?.notice || state.notice || '';
    text($('notice'), notice);
    $('notice').hidden = !notice;
    navigation();
    if (follow && task) feed.scrollTop = feed.scrollHeight;
    updateOrnament();
  }

  function select(id, next) {
    view++;
    project = id;
    task = next;
    detail = null;
    pending = false;
    banner = '';
    $('message').value = '';
    $('search').value = '';
    $('search').hidden = true;
    text($('copy').querySelector('span'), t('copy'));
    $('feed').scrollTop = 0;
    if (compact.matches) panel(false);
    render();
    schedule(0);
  }

  function schedule(ms) {
    clearTimeout(timer);
    if (session?.token) timer = setTimeout(refresh, ms);
  }

  async function refresh() {
    const owner = session;
    const revision = view;
    if (!owner?.token) return;
    try {
      const next = await api(owner, '/api/state');
      if (!current(owner, revision)) return;
      if (!next || typeof next.device !== 'string' || !['windows','macos','linux'].includes(next.platform)
        || !Array.isArray(next.projects) || !Array.isArray(next.tasks)
        || !next.projects.every(p => p && validID(p.id) && typeof p.name === 'string')
        || !next.tasks.every(validTask) || (next.notice != null && typeof next.notice !== 'string')
        || new Set(next.projects.map(p => p.id)).size !== next.projects.length
        || new Set(next.tasks.map(t => t.id)).size !== next.tasks.length) return wipe('disconnected');
      const allowed = new Set(next.projects.map(p => p.id));
      next.tasks = next.tasks.filter(row => allowed.has(row.projectID));
      const initial = !state;
      state = next;
      if (project && !selected()) {
        select(null, null);
        banner = 'unavailable';
      } else if (task && !visibleTasks().some(item => item.id === task)) {
        select(project, null);
        banner = 'unavailable';
      } else if (initial && next.projects.length === 1) project = next.projects[0].id;
      render();
      if (!task || pending) return;
      const item = await api(owner, taskPath(task));
      if (!current(owner, revision)) return;
      if (!validTask(item) || item.id !== task || item.projectID !== project) return wipe('disconnected');
      detail = item;
      render();
    } catch (error) {
      if (!current(owner, revision)) return;
      if ([403,404].includes(error.cause)) select(project, null);
      banner = 'unavailable';
      render();
    } finally {
      if (current(owner, revision)) schedule(task && active(detail || {}) ? 1100 : 2200);
    }
  }

  async function mutate(stop) {
    const owner = session;
    const prompt = $('message').value.trim();
    if (!owner?.token || pending || !selected()) return;
    if (stop ? !detail?.canStop || !active(detail) : task || !prompt) return;
    const revision = ++view;
    clearTimeout(timer);
    pending = true;
    banner = '';
    render();
    try {
      const payload = { operationID: operationID() };
      if (!stop) Object.assign(payload, { projectID: project, text: prompt });
      const item = await api(owner, stop ? taskPath(task) + '/stop' : '/api/tasks', payload);
      if (!current(owner, revision)) return;
      if (!validTask(item) || item.projectID !== project || (stop && item.id !== task)) return wipe('disconnected');
      const existing = state.tasks.find(row => row.id === item.id);
      if (existing && existing.projectID !== project) return wipe('disconnected');
      state.tasks = [item, ...state.tasks.filter(row => row.id !== item.id)];
      detail = item;
      task = item.id;
      $('message').value = '';
    } catch (error) {
      if (!current(owner, revision)) return;
      if ([403,404].includes(error.cause)) select(null, null);
      banner = error.cause >= 500 ? 'unknown' : 'rejected';
      if (!stop && error.cause >= 500) $('message').value = '';
    } finally {
      if (current(owner, revision)) {
        pending = false;
        render();
        schedule(0);
      }
    }
  }

  async function pair(ticket) {
    if (!local || session || !ticket) return;
    wipe('pairing');
    const owner = session = {};
    try {
      const result = await api(owner, '/api/pair', { ticket });
      if (session !== owner) return;
      if (!validID(result?.token)) return wipe('invalid');
      owner.token = result.token;
      panel(!compact.matches);
      await refresh();
    } catch { if (session === owner) wipe('invalid'); }
  }

  addEventListener('pagehide', () => { fragment = ''; wipe('pair'); });
  function localize() {
    const language = $('language').value;
    zh = language === 'system' ? /^zh/i.test(navigator.language) : language === 'zh';
    document.documentElement.lang = zh ? 'zh-CN' : 'en';
    for (const el of document.querySelectorAll('[data-text]')) el.textContent = t(el.dataset.text);
    for (const el of document.querySelectorAll('[data-label],[data-placeholder]')) {
      const label = t(el.dataset.label || el.dataset.placeholder);
      el.setAttribute('aria-label', label);
      if (el.dataset.placeholder) el.placeholder = label;
      else el.title = label;
    }
    render();
  }

  addEventListener('DOMContentLoaded', () => {
    const dark = matchMedia('(prefers-color-scheme:dark)');
    function appearance() {
      const theme = $('theme').value;
      document.documentElement.dataset.theme = theme === 'system' ? (dark.matches ? 'dark' : 'light') : theme;
      updateOrnament();
    }
    $('theme').onchange = appearance;
    dark.addEventListener('change', appearance);
    appearance();
    $('language').onchange = localize;
    addEventListener('languagechange', localize);
    localize();
    $('settings').onclick = () => {
      if (state) { $('preferences').showModal(); updateOrnament(); }
    };
    $('closeSettings').onclick = () => $('preferences').close();
    $('disconnect').onclick = () => wipe('signedOut');
    $('pair').onsubmit = e => { e.preventDefault(); pair($('ticket').value.trim()); };
    $('compose').onsubmit = e => { e.preventDefault(); mutate(false); };
    $('message').oninput = () => { $('send').disabled = pending || !$('message').value.trim(); };
    let composing = false;
    $('message').addEventListener('compositionstart', () => { composing = true; });
    $('message').addEventListener('compositionend', () => { composing = false; });
    $('message').addEventListener('blur', () => { composing = false; });
    $('send').setAttribute('aria-keyshortcuts', 'Control+Enter Meta+Enter');
    $('message').onkeydown = e => {
      if (e.defaultPrevented || e.key !== 'Enter' || composing || e.isComposing || e.keyCode === 229) return;
      // Leave unmodified Return and Shift+Return to the multiline editor.
      if (e.ctrlKey === e.metaKey || e.altKey || e.shiftKey) return;
      e.preventDefault();
      if (!e.repeat && !pending && !$('send').disabled) $('compose').requestSubmit();
    };
    $('jumpResult').onclick = () => {
      if (!session || detail?.id !== task || detail.status !== 'completed' || !detail.answer) return;
      $('answer').focus({preventScroll:true});
      $('answer').scrollIntoView({block:'start'});
    };
    $('stop').onclick = () => mutate(true);
    $('newTask').onclick = () => { select(project, null); if (selected()) $('message').focus(); else $('choose').click(); };
    $('choose').onclick = $('openProjects').onclick = () => {
      panel(true);
      $('search').value = '';
      navigation();
      ($('projects').querySelector('button') || $('hidePanel')).focus();
    };
    $('showPanel').onclick = () => { panel(true); $('hidePanel').focus(); };
    $('hidePanel').onclick = $('shade').onclick = () => { panel(false); $('showPanel').focus(); };
    compact.addEventListener('change', () => panel(!compact.matches));
    $('searchButton').onclick = () => {
      $('search').hidden = !$('search').hidden;
      $('search').value = '';
      navigation();
      if (!$('search').hidden) $('search').focus();
    };
    $('search').oninput = navigation;
    addEventListener('keydown', e => {
      if (e.key !== 'Escape' || !state || $('preferences').open) return;
      if (!$('search').hidden) $('searchButton').click();
      else if (compact.matches) $('hidePanel').click();
    });
    $('copy').onclick = async () => {
      const rev = view;
      try {
        await navigator.clipboard.writeText($('answer').textContent);
        if (view === rev) text($('copy').querySelector('span'), t('copied'));
      } catch {
        if (view === rev) { banner = 'manual'; render(); }
      }
    };
    try { updateOrnament = holidayEffects(); } catch { /* Optional browser feature. */ }
    wipe(local ? 'pair' : 'local');
    if (local && fragment) pair(fragment);
    fragment = '';
  });
})();
