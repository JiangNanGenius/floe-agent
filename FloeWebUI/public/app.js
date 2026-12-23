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
    newTask: ['New task', '新建任务'], recent: ['Recent tasks', '最近任务'], projects: ['Projects', '项目'],
    search: ['Search projects and tasks', '搜索项目和任务'], collapse: ['Hide sidebar', '收起侧栏'], expand: ['Show sidebar', '展开侧栏'],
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

  function panel(open) {
    $('shell').classList.toggle('closed', !open);
    document.querySelector('main').inert = compact.matches && open;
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
    const notice = banner ? t(banner) : item?.notice || state.notice || '';
    text($('notice'), notice);
    $('notice').hidden = !notice;
    navigation();
    if (follow && task) feed.scrollTop = feed.scrollHeight;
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
    }
    $('theme').onchange = appearance;
    dark.addEventListener('change', appearance);
    appearance();
    $('language').onchange = localize;
    addEventListener('languagechange', localize);
    localize();
    $('settings').onclick = () => { if (state) $('preferences').showModal(); };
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
    wipe(local ? 'pair' : 'local');
    if (local && fragment) pair(fragment);
    fragment = '';
  });
})();
