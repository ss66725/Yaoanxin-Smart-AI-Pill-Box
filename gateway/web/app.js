/* AI 智能药盒 · 手机 Web UI（无构建，原生 JS） */
(function () {
  'use strict';

  const API_ROOT = '/api';
  const USER_STORAGE_KEY = 'medbox.currentUserId';
  const SUMMARY_DAYS_KEY = 'medbox.summaryDays';
  const state = {
    tab: 'home',
    dashboard: null,
    medicines: [],
    events: [],
    deletedMedicines: [],
    // v0.2 多用药人
    currentUserId: 1,
    users: [],
    defaultUserId: 1,
    userEpoch: 0,
    refreshSeq: 0,
    // 软删除撤销条
    undoDelete: null,
    undoTimer: null,
    busyRestore: {},
    // AI 对话
    chatMessages: null,
    chatLoading: false,
    chatError: null,
    chatSending: false,
    chatPendingText: '',
    chatSeq: 0,
    // 用药小结
    summaryDays: 7,
    summary: null,
    summaryLoading: false,
    summaryError: null,
    summarySeq: 0,
    busy: { open: false, reminder: false, vision: false, health: false, med: false, event: false, toggle: false, cameraScan: false, user: false, undo: false, chatClear: false },
    // 三仓舵机：按仓位记录正在提交的动作（'open' / 'close'），用于按钮 disable
    servoBusy: {},
    vision: null,
    lastError: null,
    toastTimer: null,
    pollTimer: null,
    dueSignature: '',
    duePlayingId: null,
    busyDue: {},
  };

  const $ = (sel, root) => (root || document).querySelector(sel);
  const $$ = (sel, root) => Array.from((root || document).querySelectorAll(sel));

  function esc(value) {
    return String(value == null ? '' : value).replace(/[&<>"']/g, (ch) => ({
      '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;',
    }[ch]));
  }

  function sleep(ms) { return new Promise((resolve) => setTimeout(resolve, ms)); }

  async function api(path, options) {
    const opts = Object.assign({ timeout: 65000 }, options || {});
    const timeout = opts.timeout;
    delete opts.timeout;
    const controller = new AbortController();
    const timer = setTimeout(() => controller.abort(), timeout);
    try {
      const response = await fetch(API_ROOT + path, Object.assign({}, opts, { signal: controller.signal }));
      const raw = await response.text();
      let data;
      try {
        data = raw ? JSON.parse(raw) : {};
      } catch (_) {
        const err = new Error(`网关返回格式异常（HTTP ${response.status}）`);
        err.payload = { raw: raw.slice(0, 4000) };
        throw err;
      }
      if (!response.ok || data.ok === false) {
        let message = data.error || data.message || '';
        if (!message && data.detail) {
          message = typeof data.detail === 'string' ? data.detail : JSON.stringify(data.detail);
        }
        const err = new Error(message || `请求失败（HTTP ${response.status}）`);
        err.payload = data;
        throw err;
      }
      return data;
    } catch (err) {
      if (err && err.name === 'AbortError') {
        throw new Error('请求超时：确认手机和电脑在同一 WiFi / 热点，且网关正在运行');
      }
      if (err instanceof TypeError) {
        throw new Error('连不上网关：确认同一 WiFi / 热点、电脑 IP 和 8000 端口是否填对');
      }
      throw err;
    } finally {
      clearTimeout(timer);
    }
  }

  function isUserScopedPath(path) {
    return path === '/medicines' || path.startsWith('/medicines/') || path === '/events'
      || path === '/chat' || path === '/reminders/trigger' || path === '/device/open';
  }

  // 给 GET / DELETE 等请求拼接当前用药人（默认 1）
  function withUser(path) {
    const separator = path.indexOf('?') === -1 ? '?' : '&';
    return path + separator + 'user_id=' + encodeURIComponent(state.currentUserId);
  }

  function uget(path, options) {
    return api(withUser(path), options);
  }

  function storageGet(key) {
    try { return window.localStorage.getItem(key); } catch (_) { return null; }
  }

  function storageSet(key, value) {
    try { window.localStorage.setItem(key, String(value)); } catch (_) { /* 隐私模式等场景忽略 */ }
  }

  function postJson(path, body) {
    const payload = Object.assign({}, body || {});
    // 用户相关的 JSON 写入都带上 user_id（后端也允许缺省为 1）
    if (isUserScopedPath(path) && payload.user_id == null) payload.user_id = state.currentUserId;
    return api(path, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify(payload),
    });
  }

  function toast(message, type, duration) {
    const el = $('#toast');
    if (!el) return;
    clearTimeout(state.toastTimer);
    el.textContent = message;
    el.className = 'toast' + (type ? ' ' + type : '');
    if (undoVisible()) el.classList.add('raised');
    el.hidden = false;
    state.toastTimer = setTimeout(() => { el.hidden = true; }, duration || 3400);
  }

  function setConnection(ok, text) {
    const dot = $('#connDot');
    const label = $('#connText');
    if (dot) dot.className = 'dot ' + (ok === true ? 'ok' : ok === false ? 'err' : '');
    if (label) label.textContent = text || (ok === true ? '已连接' : ok === false ? '未连接' : '连接中');
  }

  function parseTimes(input) {
    // 兼容全角冒号/数字/逗号：NFKC 归一化后再解析，输出始终是 HH:MM
    let raw = String(input == null ? '' : input);
    if (typeof raw.normalize === 'function') raw = raw.normalize('NFKC');
    raw = raw.trim();
    if (!raw) return [];
    const parts = raw.split(/[\s,，、;；]+/).filter(Boolean);
    const out = [];
    for (const part of parts) {
      if (!/^\d{1,2}:\d{2}$/.test(part)) {
        throw new Error(`时间格式不对：“${part}”，请用 08:00 这样的 24 小时制`);
      }
      const [h, m] = part.split(':').map(Number);
      if (h > 23 || m > 59) throw new Error(`时间超出范围：“${part}”`);
      out.push(String(h).padStart(2, '0') + ':' + String(m).padStart(2, '0'));
    }
    return Array.from(new Set(out)).sort();
  }

  function formatDateTime(value) {
    if (!value) return '';
    const date = new Date(value);
    if (Number.isNaN(date.getTime())) return String(value);
    try {
      return date.toLocaleString('zh-CN', { month: 'numeric', day: 'numeric', hour: '2-digit', minute: '2-digit' });
    } catch (_) {
      return String(value);
    }
  }

  function formatClock(value) {
    if (!value) return '';
    const date = new Date(value);
    if (Number.isNaN(date.getTime())) return '';
    try {
      return date.toLocaleTimeString('zh-CN', { hour: '2-digit', minute: '2-digit' });
    } catch (_) {
      return '';
    }
  }

  function medicineName(id) {
    const med = state.medicines.find((item) => Number(item.id) === Number(id));
    return med ? med.name : '';
  }

  function eventMeta(ev) {
    const names = { taken: '已服用', missed: '漏服', reminder: '提醒', opened: '已开盖' };
    const icons = { taken: '✓', missed: '!', reminder: '♫', opened: '⌃' };
    const type = ev.type || 'taken';
    const label = names[type] || type;
    // 事件里快照的 medicine_name 优先：药品被软删除后旧记录仍能显示药名
    const medName = ev.medicine_name || (ev.medicine_id ? medicineName(ev.medicine_id) : '');
    let title;
    if (type === 'opened') title = medName ? `${medName} · 已开盖` : '药盒已开盖';
    else if (type === 'reminder') title = medName ? `${medName} · 提醒` : '用药提醒';
    else title = medName ? `${medName} · ${label}` : label;
    const when = formatDateTime(ev.scheduled_at || ev.created_at);
    let meta = when;
    if (ev.scheduled_at && ev.created_at) {
      const created = formatDateTime(ev.created_at);
      if (created && created !== when) meta = `${when} · 记录 ${created}`;
    }
    if (!medName && ev.medicine_id) meta += ` · 药品 #${ev.medicine_id}`;
    return {
      type,
      icon: icons[type] || '·',
      title,
      meta: meta || '时间未知',
    };
  }

  function eventRowHtml(ev) {
    const info = eventMeta(ev);
    return `<article class="event-row ${esc(info.type)}">
      <span class="event-icon" aria-hidden="true">${esc(info.icon)}</span>
      <div class="event-main">
        <p class="event-title">${esc(info.title)}</p>
        <p class="event-meta">${esc(info.meta)}</p>
      </div>
    </article>`;
  }

  function renderEventRows(container, events, emptyTitle, emptyHint) {
    if (!container) return;
    if (!events || !events.length) {
      container.innerHTML = `<div class="empty"><strong>${esc(emptyTitle)}</strong>${esc(emptyHint || '')}</div>`;
      return;
    }
    container.innerHTML = events.map(eventRowHtml).join('');
  }

  function countdownText(next) {
    if (!next || typeof next.in_minutes !== 'number') return '';
    const mins = next.in_minutes;
    if (mins <= 0) return '已到服药时间';
    if (mins < 60) return `约 ${mins} 分钟后`;
    const h = Math.floor(mins / 60);
    const m = mins % 60;
    if (h < 24) return `约 ${h} 小时${m ? ` ${m} 分钟` : ''}后`;
    return `约 ${Math.floor(h / 24)} 天后`;
  }

  // ---------------------------------------------------------------------------
  // 到点自动提醒横幅（dashboard.due_reminders）
  // ---------------------------------------------------------------------------
  function currentDueReminders() {
    const dash = state.dashboard;
    return dash && Array.isArray(dash.due_reminders) ? dash.due_reminders : [];
  }

  function dueItemHtml(rem) {
    const id = esc(rem.id);
    const name = esc(rem.name || '（药品已删除）');
    const play = rem.audio_url
      ? `<button class="btn due-play" type="button" data-due-play="${id}" aria-label="播放 ${name} 的提醒语音">▶ 播放</button>`
      : '<span class="due-no-audio">暂无语音，请查看上方文字提醒。</span>';
    return `<article class="due-item" data-due-id="${id}">
      <div class="due-item-top">
        <span class="due-time">${esc(rem.scheduled_time || '')}</span>
        <strong class="due-name">${name}</strong>
      </div>
      <p class="due-text">${esc(rem.text || '')}</p>
      <div class="due-actions">
        ${play}
        <button class="btn due-taken" type="button" data-due-taken="${id}">✓ 已服用</button>
        <button class="btn due-ack" type="button" data-due-ack="${id}" aria-label="关闭 ${name} 的提醒">关闭</button>
      </div>
    </article>`;
  }

  function stopDueAudio() {
    const player = $('#dueAudio');
    const box = $('#duePlayer');
    if (player) {
      try { player.pause(); } catch (_) { /* ignore */ }
      if (player.getAttribute('src')) {
        player.removeAttribute('src');
        try { player.load(); } catch (_) { /* ignore */ }
      }
    }
    if (box) box.hidden = true;
    state.duePlayingId = null;
  }

  function renderDueBanner() {
    const banner = $('#dueBanner');
    const list = $('#dueList');
    if (!banner || !list) return;
    const due = currentDueReminders();
    if (!due.length) {
      const hadDue = state.dueSignature !== '';
      state.dueSignature = '';
      if (list.innerHTML) list.innerHTML = '';
      banner.hidden = true;
      if (hadDue || state.duePlayingId != null) stopDueAudio();
      return;
    }
    banner.hidden = false;
    // 内容不变就不重建 DOM：不打断正在播放的语音、也不抢走按钮焦点。
    const signature = JSON.stringify(due.map((rem) => [
      rem.id, rem.audio_url || '', rem.text || '', rem.scheduled_time || '', rem.name || '', rem.scheduled_for || '',
    ]));
    if (signature !== state.dueSignature) {
      state.dueSignature = signature;
      list.innerHTML = due.map(dueItemHtml).join('');
    }
    const count = $('#dueCount');
    if (count) count.textContent = `${due.length} 条待确认`;
    if (state.duePlayingId != null && !due.some((rem) => Number(rem.id) === Number(state.duePlayingId))) {
      stopDueAudio();
    }
    // 列表重建后，正在提交的那条提醒的按钮继续保持禁用，避免重复提交。
    $$('.due-item').forEach((item) => {
      const busy = state.busyDue[item.dataset.dueId];
      if (!busy) return;
      const btn = busy === 'taken' ? $('[data-due-taken]', item) : $('[data-due-ack]', item);
      if (!btn) return;
      btn.disabled = true;
      btn.textContent = busy === 'taken' ? '记录中…' : '关闭中…';
    });
  }

  async function playDueAudio(id) {
    const rem = currentDueReminders().find((item) => Number(item.id) === Number(id));
    const player = $('#dueAudio');
    const box = $('#duePlayer');
    const now = $('#dueNow');
    if (!rem || !rem.audio_url || !player) {
      toast('这条提醒没有可播放的语音，请查看文字提醒', 'error');
      return;
    }
    if (now) now.textContent = `${rem.scheduled_time || ''} · ${rem.name || ''}`;
    if (box) box.hidden = false;
    state.duePlayingId = Number(rem.id);
    player.src = new URL(rem.audio_url, window.location.origin).href;
    try {
      await player.play();
    } catch (_) {
      // 自动播放被浏览器拦截或音频不可用时：播放器仍显示，可点原生播放键重试。
      toast('语音已就绪；若未自动播放，请点播放器上的播放键', 'success', 4200);
    }
  }

  async function handleDueAction(id, taken, button) {
    if (state.busyDue[id]) return;
    const rem = currentDueReminders().find((item) => Number(item.id) === Number(id));
    if (!rem) {
      toast('这条提醒已处理，正在刷新…', 'success');
      await refreshAll({ silent: true });
      return;
    }
    state.busyDue[id] = taken ? 'taken' : 'ack';
    if (button) {
      button.disabled = true;
      button.textContent = taken ? '记录中…' : '关闭中…';
    }
    let takenRecorded = false;
    try {
      if (taken) {
        // 先记 taken 事件，再 ack 提醒；taken 失败时不会把提醒关掉。
        await postJson('/events', {
          medicine_id: rem.medicine_id,
          type: 'taken',
          scheduled_at: rem.scheduled_for || null,
        });
        takenRecorded = true;
      }
      await postJson('/reminders/ack', { id: rem.id });
      // 先本地移除，网络慢/后续刷新失败时也不会让已确认的提醒继续“待确认”。
      if (state.dashboard && Array.isArray(state.dashboard.due_reminders)) {
        state.dashboard.due_reminders = state.dashboard.due_reminders.filter((item) => Number(item.id) !== Number(rem.id));
      }
      if (Number(state.duePlayingId) === Number(rem.id)) stopDueAudio();
      renderDueBanner();
      toast(taken
        ? `已记录服用：${rem.name || '药品'}，提醒已关闭`
        : `已关闭提醒：${rem.name || '药品'}`, 'success');
      await refreshAll({ silent: true });
    } catch (err) {
      toast(takenRecorded
        ? '已记录“已服用”，但提醒关闭失败，请再点一次“关闭”'
        : err.message, 'error', 5200);
      console.error('[due reminder]', err);
      await refreshAll({ silent: true });
    } finally {
      delete state.busyDue[id];
      if (button) {
        button.disabled = false;
        button.textContent = taken ? '✓ 已服用' : '关闭';
      }
    }
  }

  // ---------------------------------------------------------------------------
  // 三仓药盒（左/中/右独立舵机）与温湿度环境
  // 数据只来自 dashboard.servo_states / environment / environment_alerts；
  // 旧网关没有这些字段时显示“网关暂不支持 / 尚未上报”，不报错也不本地假装状态。
  // ---------------------------------------------------------------------------
  const SERVO_SLOTS = [
    { slot: 1, label: '左仓' },
    { slot: 2, label: '中仓' },
    { slot: 3, label: '右仓' },
  ];
  const ENV_ALERT_HINT = '环境超出设定范围，请检查药盒存放环境（非医疗诊断）';

  function dashHas(dash, key) {
    return !!(dash && typeof dash === 'object' && Object.prototype.hasOwnProperty.call(dash, key));
  }

  function envValue(value, unit) {
    if (value === null || value === undefined || value === '') return '—';
    const num = Number(value);
    if (!Number.isFinite(num)) return '—';
    const text = Number.isInteger(num) ? String(num) : (Math.round(num * 10) / 10).toFixed(1);
    return text + unit;
  }

  function servoStateMeta(state) {
    if (state === 'open') return { text: '已打开', cls: 'open' };
    if (state === 'closed') return { text: '已关闭', cls: 'closed' };
    return { text: '尚未上报', cls: 'unknown' };
  }

  function servoRowHtml(meta) {
    const dash = state.dashboard;
    const rows = dash && Array.isArray(dash.servo_states) ? dash.servo_states : [];
    const row = rows.find((item) => item && Number(item.slot) === meta.slot) || null;
    const info = servoStateMeta(row ? row.state : null);
    const busyAction = state.servoBusy[meta.slot] || '';
    const parts = [];
    if (row && row.angle !== null && row.angle !== undefined && Number.isFinite(Number(row.angle))) {
      parts.push(`角度 ${Math.round(Number(row.angle) * 10) / 10}°`);
    }
    if (row && row.updated_at) parts.push(`${formatDateTime(row.updated_at)} 更新`);
    const metaText = parts.length ? parts.join(' · ') : (row ? '角度尚未上报' : '等待药盒上报状态');
    const disabled = busyAction ? ' disabled' : '';
    const openText = busyAction === 'open' ? '发送中…' : '打开';
    const closeText = busyAction === 'close' ? '发送中…' : '关闭';
    return `<div class="servo-slot">
      <div class="servo-head">
        <span class="servo-name">${esc(meta.label)}</span>
        <span class="servo-state ${info.cls}">${esc(info.text)}</span>
      </div>
      <p class="servo-meta">${esc(metaText)}</p>
      <div class="servo-actions">
        <button class="btn small primary" type="button" data-servo-slot="${meta.slot}" data-servo-action="open" aria-label="打开${esc(meta.label)}仓门"${disabled}>${esc(openText)}</button>
        <button class="btn small ghost" type="button" data-servo-slot="${meta.slot}" data-servo-action="close" aria-label="关闭${esc(meta.label)}仓门"${disabled}>${esc(closeText)}</button>
      </div>
    </div>`;
  }

  function renderServoCard() {
    const list = $('#servoList');
    const badge = $('#servoBadge');
    if (!list) return;
    const dash = state.dashboard;
    const supported = dashHas(dash, 'servo_states');
    const rows = supported && Array.isArray(dash.servo_states) ? dash.servo_states : [];
    if (badge) {
      if (!dash) {
        badge.className = 'badge';
        badge.textContent = '—';
      } else if (!supported) {
        badge.className = 'badge';
        badge.textContent = '暂不支持';
      } else if (!rows.length) {
        badge.className = 'badge';
        badge.textContent = '尚未上报';
      } else {
        const opened = rows.filter((item) => item && item.state === 'open').length;
        badge.className = 'badge ' + (opened ? 'open' : 'closed');
        badge.textContent = opened ? `${opened}/3 已打开` : '全部关闭';
      }
    }
    if (!dash) {
      list.innerHTML = '<p class="muted small">正在读取药盒仓位…</p>';
      return;
    }
    if (!supported) {
      list.innerHTML = '<div class="empty"><strong>网关暂不支持三仓状态</strong>当前网关版本没有返回 servo_states，升级网关后这里会显示左/中/右仓的开关状态。</div>';
      return;
    }
    if (!rows.length) {
      list.innerHTML = '<div class="empty"><strong>仓位状态尚未上报</strong>药盒连接并上报后，这里会显示左/中/右仓的开关状态与角度。</div>';
      return;
    }
    list.innerHTML = SERVO_SLOTS.map(servoRowHtml).join('');
  }

  function envAlertsHtml(alerts) {
    const items = Array.isArray(alerts) ? alerts.slice() : [];
    if (!items.length) return '<p class="env-alerts-empty">暂无告警</p>';
    const sorted = items.sort((a, b) => String((b && b.created_at) || '').localeCompare(String((a && a.created_at) || '')));
    const rows = sorted.slice(0, 5).map((item) => {
      const kind = item && item.kind === 'recovered' ? 'recovered' : 'alert';
      const label = kind === 'recovered' ? '恢复' : '告警';
      const message = (item && item.message) || (kind === 'recovered' ? '环境已恢复正常' : ENV_ALERT_HINT);
      const when = item && item.created_at ? formatDateTime(item.created_at) : '';
      return `<li class="env-alert-row ${kind}">
        <span class="env-alert-kind">${esc(label)}</span>
        <span class="env-alert-msg">${esc(message)}</span>
        ${when ? `<span class="env-alert-time">${esc(when)}</span>` : ''}
      </li>`;
    }).join('');
    return `<div class="env-alerts"><p class="env-alerts-title">最近告警</p><ul class="env-alert-list">${rows}</ul></div>`;
  }

  function renderEnvCard() {
    const box = $('#envBody');
    const badge = $('#envBadge');
    if (!box) return;
    const dash = state.dashboard;
    const supported = dashHas(dash, 'environment');
    const env = supported && dash.environment && typeof dash.environment === 'object' ? dash.environment : null;
    const alerts = dash && Array.isArray(dash.environment_alerts) ? dash.environment_alerts : [];
    if (!dash) {
      if (badge) { badge.className = 'badge'; badge.textContent = '—'; }
      box.innerHTML = '<p class="muted small">正在读取温湿度…</p>';
      return;
    }
    if (!supported) {
      if (badge) { badge.className = 'badge'; badge.textContent = '暂不支持'; }
      box.innerHTML = '<div class="empty"><strong>网关暂不支持环境数据</strong>当前网关版本没有返回 environment，升级网关后这里会显示温度、湿度与阈值。</div>';
      return;
    }
    if (!env) {
      if (badge) { badge.className = 'badge'; badge.textContent = '尚未上报'; }
      box.innerHTML = '<div class="empty"><strong>温湿度尚未上报</strong>药盒上报环境数据后，这里会显示温度、湿度、阈值与告警记录。</div>'
        + envAlertsHtml(alerts);
      return;
    }
    const alert = env.alert === true;
    const reasons = Array.isArray(env.reasons) ? env.reasons.filter((item) => item != null && String(item).trim() !== '') : [];
    const th = env.thresholds && typeof env.thresholds === 'object' ? env.thresholds : null;
    const thParts = [];
    if (th) {
      const tempRange = `温度 ${envValue(th.temp_min_c, '°C')} ~ ${envValue(th.temp_max_c, '°C')}`;
      const humRange = `湿度 ${envValue(th.humidity_min_pct, '%')} ~ ${envValue(th.humidity_max_pct, '%')}`;
      if (tempRange.indexOf('—') === -1 || th.temp_min_c != null || th.temp_max_c != null) thParts.push(tempRange);
      if (th.humidity_min_pct != null || th.humidity_max_pct != null) thParts.push(humRange);
    }
    if (badge) {
      badge.className = 'badge ' + (alert ? 'offline' : 'open');
      badge.textContent = alert ? '环境异常' : '正常';
    }
    const reasonsHtml = reasons.length
      ? `<ul class="env-reasons">${reasons.map((item) => `<li>${esc(item)}</li>`).join('')}</ul>`
      : '';
    box.innerHTML = `
      <div class="env-metrics">
        <div class="env-metric ${alert ? 'alert' : 'ok'}"><span class="env-label">温度</span><strong>${esc(envValue(env.temp_c, '°C'))}</strong></div>
        <div class="env-metric ${alert ? 'alert' : 'ok'}"><span class="env-label">湿度</span><strong>${esc(envValue(env.humidity_pct, '%'))}</strong></div>
      </div>
      <p class="env-status ${alert ? 'alert' : 'ok'}">${alert ? '⚠ 环境超出设定范围' : '✓ 环境正常'}</p>
      ${reasonsHtml}
      ${alert ? `<p class="env-note">${esc(ENV_ALERT_HINT)}</p>` : ''}
      ${thParts.length ? `<p class="env-thresholds">设定范围：${esc(thParts.join(' · '))}</p>` : ''}
      <p class="env-updated">${env.updated_at ? `最近更新：${esc(formatDateTime(env.updated_at))}` : '最近更新：—'}</p>
      ${envAlertsHtml(alerts)}`;
  }

  // refreshAll / 定时刷新 / 开盖后都会走 renderHome，这里统一重绘，避免旧内容残留
  function renderDevicePanels() {
    renderServoCard();
    renderEnvCard();
  }

  async function pollServoState(slot, action, epoch) {
    // 只轮询 dashboard，等药盒自己上报；拿不到就停，绝不本地改成“已打开”
    for (let i = 0; i < 4; i += 1) {
      await sleep(900);
      if (epoch !== state.userEpoch) return;
      try {
        const dash = await uget('/dashboard');
        if (epoch !== state.userEpoch) return;
        if (!dashHas(dash, 'servo_states')) return; // 旧网关：不轮询
        state.dashboard = dash;
        state.lastError = null;
        setConnection(true, '已连接');
        renderHome();
        const row = Array.isArray(dash.servo_states)
          ? dash.servo_states.find((item) => item && Number(item.slot) === slot)
          : null;
        if (row && row.state === action) return;
      } catch (_) {
        return;
      }
    }
  }

  function servoErrorText(err) {
    const message = (err && err.message) || '';
    // 网关正常时给的是中文提示；旧网关 404 之类会回英文，兜底成中文再附原文
    if (/[\u4e00-\u9fff]/.test(message)) return message;
    return '发送仓位命令失败，请稍后重试' + (message ? `（${message}）` : '');
  }

  async function handleServoAction(slot, action) {
    const key = String(slot);
    const which = action === 'close' ? 'close' : 'open';
    if (state.servoBusy[key]) return;
    state.servoBusy[key] = which;
    renderServoCard();
    const epoch = state.userEpoch;
    try {
      await postJson('/device/servo', { slot: Number(slot), action: which });
      toast('命令已发送，等待药盒执行', 'success', 4200);
      pollServoState(Number(slot), which, epoch);
    } catch (err) {
      toast(servoErrorText(err), 'error', 4800);
      console.error('[servo]', err);
    } finally {
      delete state.servoBusy[key];
      renderServoCard();
    }
  }

  function renderHome() {
    const content = $('#nextContent');
    const dash = state.dashboard;
    renderDueBanner();
    // 三仓药盒 / 温湿度：放在最前面，dashboard 为 null（离线、切换用药人）时也要重绘
    renderDevicePanels();
    if (!content) return;

    if (!dash) {
      const message = state.lastError
        ? `<p class="hero-empty"><strong>连不上网关</strong><span>${esc(state.lastError)}</span></p><button class="btn" type="button" data-action="retry-load">重新连接</button>`
        : '<p class="loading-text">正在读取用药计划…</p>';
      content.innerHTML = message;
      const badge = $('#deviceBadge');
      if (badge) { badge.className = 'badge offline'; badge.textContent = state.lastError ? '离线' : '—'; }
      const lidText = $('#lidText');
      if (lidText) lidText.textContent = state.lastError ? '未连接' : '—';
      const faceEl = $('#lastFaceCheckin');
      if (faceEl) faceEl.textContent = '最近人脸识别：—';
      return;
    }

    const next = dash.next;
    if (next) {
      const spec = next.spec ? `<span class="next-meta">规格：${esc(next.spec)}</span>` : '';
      const usage = next.usage ? `<p class="next-usage">${esc(next.usage)}</p>` : '';
      const countdown = countdownText(next);
      content.innerHTML = `<div class="next-info">
        <div>
          <p class="next-name">${esc(next.name)}</p>
          ${spec}
          ${usage}
        </div>
        <div class="next-time">
          <div>${esc(next.time || '')}</div>
          ${countdown ? `<div class="next-countdown">${esc(countdown)}</div>` : ''}
        </div>
      </div>`;
    } else {
      content.innerHTML = `<div class="hero-empty">
        <strong>还没有下一次用药</strong>
        <p>${dash.medicines_count ? '药品还没有设置提醒时间，或者当前时间不在计划内。' : '先添加药品和每日时间，或拍一张药盒照片。'}</p>
        <button class="btn" type="button" data-action="go-meds">去添加药品</button>
      </div>`;
    }

    const dev = dash.device || {};
    const lid = dev.lid === 'open' ? 'open' : 'closed';
    const online = dev.online !== false;
    const badge = $('#deviceBadge');
    if (badge) {
      badge.className = 'badge ' + (!online ? 'offline' : lid === 'open' ? 'open' : 'closed');
      badge.textContent = !online ? '离线' : lid === 'open' ? '已打开' : '已关闭';
    }
    const lidIcon = $('#lidIcon');
    if (lidIcon) lidIcon.classList.toggle('open', lid === 'open' && online);
    const lidText = $('#lidText');
    if (lidText) lidText.textContent = !online ? '设备离线' : lid === 'open' ? '盖子已打开' : '盖子已关闭';
    const deviceMeta = $('#deviceMeta');
    if (deviceMeta) {
      const mode = dev.mode === 'mock' ? '模拟设备' : '真机';
      const seen = dev.last_seen ? ` · ${formatClock(dev.last_seen)} 更新` : '';
      deviceMeta.textContent = `${mode} · ${online ? '在线' : '离线'}${seen}`;
    }
    const faceEl = $('#lastFaceCheckin');
    if (faceEl) {
      const face = dash.last_face_checkin;
      faceEl.textContent = face
        ? `最近人脸识别：${face.name || ('ID ' + face.face_id)} · 相似度 ${Number(face.similarity || 0).toFixed(2)} · ${formatClock(face.created_at)}`
        : '最近人脸识别：—';
    }

    const openBtn = $('#openBtn');
    if (openBtn) {
      openBtn.disabled = state.busy.open;
      openBtn.textContent = state.busy.open ? '开盖中…' : '开盖';
    }
    const remindBtn = $('#remindBtn');
    if (remindBtn) {
      remindBtn.disabled = !next || state.busy.reminder;
      remindBtn.textContent = state.busy.reminder ? '生成提醒中…' : '模拟提醒';
    }
    const takenBtn = $('#takenBtn');
    if (takenBtn) takenBtn.disabled = !next;

    renderEventRows(
      $('#todayEvents'),
      dash.today_events || [],
      '今天还没有记录',
      '用上面的按钮拍照识药、开盖或标记已服用。'
    );
  }

  function renderMeds() {
    const list = $('#medList');
    const count = $('#medCount');
    if (count) count.textContent = String(state.medicines.length);
    if (!list) return;
    if (!state.medicines.length) {
      list.innerHTML = '<div class="empty"><strong>还没有药品</strong>在“添加药品”里填写药名和提醒时间，或回首页拍照识药。</div>';
      return;
    }
    list.innerHTML = state.medicines.map((med) => {
      const times = Array.isArray(med.times) ? med.times : [];
      const active = med.active !== false;
      const chips = times.length
        ? times.map((time) => `<span class="time-chip${active ? '' : ' off'}">${esc(time)}</span>`).join('')
        : '<span class="time-chip off">不提醒</span>';
      return `<article class="med-card">
        <div class="med-main">
          <p class="med-title">${esc(med.name)}${med.spec ? `<span class="med-spec">${esc(med.spec)}</span>` : ''}</p>
          ${med.usage ? `<p class="med-usage">${esc(med.usage)}</p>` : ''}
          <div class="times">${chips}</div>
        </div>
        <div class="med-actions">
          <span class="med-active">${active ? '已启用' : '已停用'}</span>
          <button class="btn small ${active ? 'ghost' : 'primary'}" type="button" data-toggle-med="${esc(med.id)}" aria-pressed="${active}"${state.busy.toggle ? ' disabled' : ''}>${active ? '停用' : '启用'}</button>
          <button class="btn small danger-ghost" type="button" data-delete-med="${esc(med.id)}">删除</button>
        </div>
      </article>`;
    }).join('');
  }

  function renderDeletedMeds() {
    const count = $('#deletedMedCount');
    const list = $('#deletedMedList');
    if (count) count.textContent = String(state.deletedMedicines.length);
    if (!list) return;
    if (!state.deletedMedicines.length) {
      list.innerHTML = '<div class="empty"><strong>回收站是空的</strong>删除的药品会出现在这里，可随时恢复。</div>';
      return;
    }
    list.innerHTML = state.deletedMedicines.map((med) => {
      const times = Array.isArray(med.times) ? med.times : [];
      const busy = !!state.busyRestore[med.id];
      const chips = times.length
        ? times.map((time) => `<span class="time-chip off">${esc(time)}</span>`).join('')
        : '<span class="time-chip off">不提醒</span>';
      return `<article class="med-card deleted">
        <div class="med-main">
          <p class="med-title">${esc(med.name || '（未命名药品）')}${med.spec ? `<span class="med-spec">${esc(med.spec)}</span>` : ''}</p>
          ${med.usage ? `<p class="med-usage">${esc(med.usage)}</p>` : ''}
          <div class="times">${chips}</div>
          <p class="deleted-at">已删除${med.deleted_at ? '：' + esc(formatDateTime(med.deleted_at)) : ''}${med.active === false ? ' · 删除前已停用' : ''}</p>
        </div>
        <div class="med-actions">
          <span class="med-active">已删除</span>
          <button class="btn small primary" type="button" data-restore-med="${esc(med.id)}"${busy ? ' disabled' : ''}>${busy ? '恢复中…' : '恢复'}</button>
        </div>
      </article>`;
    }).join('');
  }

  // ---------------------------------------------------------------------------
  // 软删除撤销条：删除后几秒内可撤销（调用 restore），过期自动收起
  // ---------------------------------------------------------------------------
  function undoVisible() {
    const bar = $('#undoBar');
    return !!(bar && !bar.hidden);
  }

  function hideUndoBar() {
    clearTimeout(state.undoTimer);
    state.undoTimer = null;
    state.undoDelete = null;
    const bar = $('#undoBar');
    if (bar) bar.hidden = true;
    const toastEl = $('#toast');
    if (toastEl) toastEl.classList.remove('raised');
  }

  function showUndoBar(med) {
    const bar = $('#undoBar');
    const text = $('#undoText');
    const btn = $('#undoDeleteBtn');
    if (!bar) return;
    state.undoDelete = { id: med.id, name: med.name || ('药品 #' + med.id) };
    if (text) text.textContent = `已删除：${med.name || ('药品 #' + med.id)}（记录保留）`;
    if (btn) { btn.disabled = false; btn.textContent = '撤销'; }
    bar.hidden = false;
    const toastEl = $('#toast');
    if (toastEl && !toastEl.hidden) toastEl.classList.add('raised');
    clearTimeout(state.undoTimer);
    state.undoTimer = setTimeout(() => { hideUndoBar(); }, 10000);
  }

  async function undoDelete() {
    const info = state.undoDelete;
    if (!info || state.busy.undo) return;
    const btn = $('#undoDeleteBtn');
    state.busy.undo = true;
    if (btn) { btn.disabled = true; btn.textContent = '恢复中…'; }
    try {
      const data = await api(withUser(`/medicines/${encodeURIComponent(info.id)}/restore`), { method: 'POST' });
      const name = (data.item && data.item.name) || info.name;
      hideUndoBar();
      toast(`已恢复：${name}`, 'success');
      await refreshAll({ silent: true });
    } catch (err) {
      toast(err.message, 'error', 4500);
      console.error('[undo delete]', err);
    } finally {
      state.busy.undo = false;
      if (btn) { btn.disabled = false; btn.textContent = '撤销'; }
    }
  }

  async function restoreMedicine(id, button) {
    if (state.busyRestore[id]) return;
    state.busyRestore[id] = true;
    if (button) { button.disabled = true; button.textContent = '恢复中…'; }
    try {
      const data = await api(withUser(`/medicines/${encodeURIComponent(id)}/restore`), { method: 'POST' });
      delete state.busyRestore[id];
      const name = (data.item && data.item.name) || `药品 #${id}`;
      if (state.undoDelete && Number(state.undoDelete.id) === Number(id)) hideUndoBar();
      toast(`已恢复：${name}`, 'success');
      await refreshAll({ silent: true });
    } catch (err) {
      delete state.busyRestore[id];
      toast(err.message, 'error', 4500);
      console.error('[restore]', err);
      renderDeletedMeds();
    }
  }

  function renderEvents() {
    renderEventRows($('#eventList'), state.events, '还没有记录', '在上面的表单里手动记录，或在首页操作。');
  }

  function selectedEventMedicine() {
    const select = $('#eventMedicine');
    if (!select || !select.value) return null;
    return state.medicines.find((med) => String(med.id) === String(select.value)) || null;
  }

  function eventStatusLabel() {
    const statusEl = $('#eventStatus');
    return statusEl && statusEl.value === 'missed' ? '漏服' : '已服用';
  }

  function renderEventPreview() {
    const el = $('#eventPreview');
    if (!el) return;
    const med = selectedEventMedicine();
    if (!med) {
      el.textContent = '将记录：先到“药品”页添加一个药品';
      return;
    }
    el.textContent = `将记录：${med.name} · ${eventStatusLabel()}`;
  }

  function renderEventSelect() {
    const select = $('#eventMedicine');
    if (!select) return;
    const previous = select.value;
    if (!state.medicines.length) {
      select.innerHTML = '<option value="">先添加一个药品</option>';
      select.disabled = true;
      renderEventPreview();
      return;
    }
    select.disabled = false;
    select.innerHTML = state.medicines.map((med) => `<option value="${esc(med.id)}">${esc(med.name)}${med.spec ? ' · ' + esc(med.spec) : ''}</option>`).join('');
    if (previous && state.medicines.some((med) => String(med.id) === String(previous))) select.value = previous;
    renderEventPreview();
  }

  async function refreshAll(options) {
    const silent = !!(options && options.silent);
    const epoch = state.userEpoch;
    const seq = ++state.refreshSeq;
    if (!silent) setConnection(null, '连接中');
    try {
      const results = await Promise.all([
        uget('/dashboard'),
        uget('/medicines'),
        uget('/events?limit=50'),
        uget('/medicines/deleted').catch(() => null),
      ]);
      if (epoch !== state.userEpoch || seq !== state.refreshSeq) return; // 已切换用药人 / 有更新的刷新
      state.dashboard = results[0];
      state.medicines = results[1].items || [];
      state.events = results[2].items || [];
      state.deletedMedicines = results[3] && Array.isArray(results[3].items) ? results[3].items : [];
      state.lastError = null;
      setConnection(true, '已连接');
      renderHome();
      renderMeds();
      renderDeletedMeds();
      renderEvents();
      renderEventSelect();
    } catch (err) {
      if (epoch !== state.userEpoch || seq !== state.refreshSeq) return;
      state.lastError = err.message;
      setConnection(false, '未连接');
      renderHome();
      if (!silent) toast(err.message, 'error', 4800);
      console.error('[refreshAll]', err);
    }
  }

  function applyDevice(device) {
    if (!state.dashboard || !device) return;
    state.dashboard.device = device;
    renderHome();
  }

  // ---------------------------------------------------------------------------
  // ESP32 板载摄像头：实时预览（约 1.3 秒自动刷新）+ 板子抓图识药
  // ---------------------------------------------------------------------------
  const CAMERA_POLL_MS = 1300;
  const CAMERA_TIMEOUT_MS = 9000;
  const camera = {
    timer: null,
    inFlight: false,
    seq: 0,
    loaded: false,
    failCount: 0,
  };

  function setCameraStatus(text, cls) {
    const el = $('#cameraStatus');
    if (!el) return;
    if (el.textContent !== text) el.textContent = text;
    el.className = 'camera-status' + (cls ? ' ' + cls : '');
  }

  function cameraCanRun() {
    const modal = $('#visionModal');
    return document.visibilityState === 'visible'
      && state.tab === 'home'
      && !state.busy.cameraScan
      && !(modal && !modal.hidden);
  }

  function pauseCamera() {
    clearTimeout(camera.timer);
    camera.timer = null;
    camera.seq += 1; // 还在路上的旧响应作废
    camera.inFlight = false;
  }

  function scheduleCamera(delay) {
    clearTimeout(camera.timer);
    camera.timer = null;
    if (!cameraCanRun()) return;
    camera.timer = setTimeout(() => { refreshCamera(false); }, Math.max(150, delay));
  }

  function showCameraPlaceholder(text) {
    const placeholder = $('#cameraPlaceholder');
    if (!placeholder) return;
    placeholder.textContent = text;
    placeholder.hidden = false;
  }

  function refreshCamera(manual) {
    const img = $('#cameraPreview');
    if (!img || !cameraCanRun()) return;
    if (camera.inFlight) {
      if (manual) toast('画面正在读取，请稍等', 'success', 1600);
      return;
    }
    clearTimeout(camera.timer);
    camera.timer = null;
    camera.inFlight = true;
    const token = ++camera.seq;
    const startedAt = Date.now();
    const probe = new Image();
    let settled = false;
    let guard = null;
    const finish = (ok) => {
      if (settled) return;
      settled = true;
      clearTimeout(guard);
      if (token !== camera.seq) return; // 已暂停 / 已作废
      camera.inFlight = false;
      if (ok) {
        img.src = probe.src;
        camera.loaded = true;
        camera.failCount = 0;
        const placeholder = $('#cameraPlaceholder');
        if (placeholder) placeholder.hidden = true;
        setCameraStatus('实时预览中', 'live');
      } else {
        camera.failCount += 1;
        if (camera.loaded) {
          // 已有画面时保留最后一帧，避免闪烁，只用状态条提示
          setCameraStatus('板子暂时没响应，重试中…', 'error');
        } else {
          showCameraPlaceholder(camera.failCount >= 2 ? '暂时没读到板子画面，正在自动重试…' : '正在等待板子画面…');
          setCameraStatus('等待板子画面', 'error');
        }
      }
      // 按固定节拍安排下一次；页面隐藏 / 不在首页 / 识药中不继续
      scheduleCamera(CAMERA_POLL_MS - (Date.now() - startedAt));
    };
    probe.onload = () => finish(true);
    probe.onerror = () => finish(false);
    guard = setTimeout(() => finish(false), CAMERA_TIMEOUT_MS);
    probe.src = '/api/camera/snapshot.png?t=' + Date.now();
  }

  function resumeCamera() {
    if (!cameraCanRun()) return;
    if (!camera.inFlight && !camera.timer) refreshCamera(false);
  }

  function scanFieldText(value) {
    return value == null || value === '' ? '—' : String(value);
  }

  async function scanMedicineWithBoard() {
    if (state.busy.cameraScan) return;
    const btn = $('#cameraScanBtn');
    const refreshBtn = $('#cameraRefreshBtn');
    const result = $('#scanResult');
    const errorBox = $('#scanError');
    const errorText = $('#scanErrorText');
    const errorRaw = $('#scanErrorRaw');
    const rawDetails = $('#scanRawDetails');
    const rawPre = $('#scanRaw');
    state.busy.cameraScan = true;
    pauseCamera(); // 板子 HTTP 服务通常一次只处理一个连接：识药期间先停预览
    if (btn) { btn.disabled = true; btn.textContent = '板子抓图识别中…'; }
    if (refreshBtn) refreshBtn.disabled = true;
    if (result) result.hidden = true;
    if (errorBox) errorBox.hidden = true;
    if (rawDetails) rawDetails.open = false;
    if (rawPre) rawPre.textContent = '';
    try {
      const data = await api('/device/medicine_scan', { method: 'POST', timeout: 130000 });
      const med = data.medicine || {};
      const nameEl = $('#scanName');
      const specEl = $('#scanSpec');
      const usageEl = $('#scanUsage');
      if (nameEl) nameEl.textContent = scanFieldText(med.name);
      if (specEl) specEl.textContent = scanFieldText(med.spec);
      if (usageEl) usageEl.textContent = scanFieldText(med.usage);
      if (rawPre && data.raw) rawPre.textContent = String(data.raw);
      if (rawDetails) rawDetails.hidden = !(rawPre && rawPre.textContent);
      if (result) result.hidden = false;
    } catch (err) {
      // 不弹吵闹的 toast：只在卡片内显示一行错误；有模型原文时折叠展示
      if (errorText) errorText.textContent = (err && err.message) || '识药失败，请稍后重试';
      const raw = err && err.payload && err.payload.raw;
      if (errorRaw) {
        if (raw) { errorRaw.textContent = String(raw); errorRaw.hidden = false; }
        else { errorRaw.textContent = ''; errorRaw.hidden = true; }
      }
      if (errorBox) errorBox.hidden = false;
      console.error('[medicine_scan]', err);
    } finally {
      state.busy.cameraScan = false;
      if (btn) { btn.disabled = false; btn.textContent = '用板子拍药盒'; }
      if (refreshBtn) refreshBtn.disabled = false;
      if (cameraCanRun()) refreshCamera(false);
    }
  }

  function openView(tab) {
    state.tab = tab;
    $$('.tab-panel').forEach((panel) => panel.classList.toggle('active', panel.id === 'tab-' + tab));
    $$('.nav-item').forEach((item) => item.classList.toggle('active', item.dataset.tab === tab));
    if (tab === 'home') resumeCamera(); else pauseCamera();
    window.scrollTo(0, 0);
    if (tab === 'chat') loadChat();
    else if (tab === 'summary') loadSummary();
  }

  function openVisionModal(file) {
    const modal = $('#visionModal');
    const loading = $('#visionLoading');
    const body = $('#visionBody');
    const error = $('#visionError');
    const preview = $('#visionPreview');
    const raw = $('#visionRaw');
    const errorRaw = $('#visionErrorRaw');
    if (!modal) return;
    pauseCamera();
    modal.hidden = false;
    document.body.style.overflow = 'hidden';
    loading.hidden = false;
    body.hidden = true;
    error.hidden = true;
    if (errorRaw) { errorRaw.hidden = true; errorRaw.textContent = ''; }
    if (raw) raw.textContent = '';
    if (preview) preview.src = '';
    state.vision = { file, previewUrl: URL.createObjectURL(file), data: null };
    if (preview) preview.src = state.vision.previewUrl;
    const form = $('#visionForm');
    if (form) form.reset();
    const fields = ['#visionName', '#visionSpec', '#visionUsage', '#visionTimes'];
    fields.forEach((sel) => { const el = $(sel); if (el) el.value = ''; });
    const submit = $('#visionForm button[type="submit"]');
    if (submit) { submit.disabled = true; submit.textContent = '确认保存'; }
  }

  function closeVisionModal() {
    const modal = $('#visionModal');
    if (!modal || modal.hidden) return;
    modal.hidden = true;
    document.body.style.overflow = '';
    if (state.vision && state.vision.previewUrl) URL.revokeObjectURL(state.vision.previewUrl);
    state.vision = null;
    resumeCamera();
  }

  function showVisionError(message, rawText) {
    const loading = $('#visionLoading');
    const body = $('#visionBody');
    const error = $('#visionError');
    const text = $('#visionErrorText');
    const raw = $('#visionErrorRaw');
    if (loading) loading.hidden = true;
    if (body) body.hidden = true;
    if (error) error.hidden = false;
    if (text) text.textContent = message || '识别失败，请重拍或手动填写。';
    if (raw) {
      if (rawText) { raw.textContent = String(rawText); raw.hidden = false; }
      else { raw.hidden = true; raw.textContent = ''; }
    }
  }

  async function recognizePhoto(file) {
    if (!file) return;
    openVisionModal(file);
    const loading = $('#visionLoading');
    const body = $('#visionBody');
    const error = $('#visionError');
    const submit = $('#visionForm button[type="submit"]');
    try {
      const formData = new FormData();
      formData.append('file', file, file.name || 'photo.jpg');
      const data = await api('/vision', { method: 'POST', body: formData, timeout: 120000 });
      if (!data.medicine) throw new Error('没有读到药品信息，请重拍清晰完整的标签。');
      if (!state.vision) return;
      state.vision.data = data;
      const med = data.medicine;
      $('#visionName').value = med.name == null ? '' : med.name;
      $('#visionSpec').value = med.spec == null ? '' : med.spec;
      $('#visionUsage').value = med.usage == null ? '' : med.usage;
      $('#visionRaw').textContent = data.raw ? String(data.raw) : JSON.stringify(data, null, 2);
      if (loading) loading.hidden = true;
      if (error) error.hidden = true;
      if (body) body.hidden = false;
      if (submit) { submit.disabled = false; submit.textContent = '确认保存'; }
      const note = $('#visionBody .notice');
      if (note) {
        note.innerHTML = '<strong>模型只做辅助识别，必须人工核对。</strong> 不确定的字段请留空或手动改，不要猜；看不清就重拍。';
      }
      $('#visionName').focus({ preventScroll: true });
    } catch (err) {
      console.error('[vision]', err);
      const raw = err && err.payload && (err.payload.raw || err.payload.error);
      showVisionError(err.message, raw);
    }
  }

  function retryPhoto() {
    closeVisionModal();
    setTimeout(() => {
      const input = $('#cameraInput');
      if (input) { input.value = ''; input.click(); }
    }, 80);
  }

  async function handleMedSubmit(event) {
    event.preventDefault();
    if (state.busy.med) return;
    const nameEl = $('#medName');
    const specEl = $('#medSpec');
    const usageEl = $('#medUsage');
    const timesEl = $('#medTimes');
    const name = (nameEl && nameEl.value || '').trim();
    if (!name) {
      toast('请填写药名', 'error');
      if (nameEl) nameEl.focus();
      return;
    }
    let times;
    try {
      times = parseTimes(timesEl && timesEl.value);
    } catch (err) {
      toast(err.message, 'error', 4200);
      if (timesEl) timesEl.focus();
      return;
    }
    const form = $('#medForm');
    const button = form && form.querySelector('button[type="submit"]');
    const epoch = state.userEpoch;
    state.busy.med = true;
    if (button) { button.disabled = true; button.textContent = '保存中…'; }
    try {
      await postJson('/medicines', {
        name,
        spec: (specEl && specEl.value || '').trim(),
        usage: (usageEl && usageEl.value || '').trim(),
        times,
        active: true,
      });
      if (epoch !== state.userEpoch) return; // 保存途中切换了用药人
      if (form) form.reset();
      const details = $('#addMedDetails');
      if (details) details.open = false;
      toast(times.length ? `已保存：${name}（提醒时间 ${times.join('、')}）` : `已保存：${name}（未设置提醒时间）`, 'success', 4200);
      await refreshAll({ silent: true });
    } catch (err) {
      toast(err.message, 'error', 4500);
      console.error('[med submit]', err);
    } finally {
      state.busy.med = false;
      if (button) { button.disabled = false; button.textContent = '保存药品'; }
    }
  }

  async function handleVisionSubmit(event) {
    event.preventDefault();
    if (state.busy.vision) return;
    const name = ($('#visionName').value || '').trim();
    if (!name) {
      toast('药名不能为空；看不清就重拍或手动填', 'error');
      $('#visionName').focus();
      return;
    }
    const timesEl = $('#visionTimes');
    let times;
    try {
      times = parseTimes(timesEl && timesEl.value);
    } catch (err) {
      toast(err.message, 'error', 4200);
      if (timesEl) timesEl.focus();
      return;
    }
    const button = $('#visionForm button[type="submit"]');
    state.busy.vision = true;
    if (button) { button.disabled = true; button.textContent = '保存中…'; }
    try {
      await postJson('/medicines', {
        name,
        spec: ($('#visionSpec').value || '').trim(),
        usage: ($('#visionUsage').value || '').trim(),
        times,
        active: true,
      });
      if (times.length) {
        toast(`已保存：${name}（每天 ${times.join('、')} 提醒）`, 'success', 4200);
      } else {
        // 不再静默按 08:00 保存：留空就是不提醒，并明确告知去哪里补时间
        toast('未设置时间：只保存药品，不会提醒；可到药品页补时间', 'success', 5600);
      }
      closeVisionModal();
      openView('meds');
      await refreshAll({ silent: true });
    } catch (err) {
      toast(err.message, 'error', 4500);
      console.error('[vision save]', err);
    } finally {
      state.busy.vision = false;
      if (button) { button.disabled = false; button.textContent = '确认保存'; }
    }
  }

  async function handleEventSubmit(event) {
    event.preventDefault();
    if (state.busy.event) return;
    const med = selectedEventMedicine();
    const type = $('#eventStatus') ? $('#eventStatus').value : 'taken';
    if (!med) {
      toast('先到“药品”页添加一个药品', 'error', 3800);
      return;
    }
    const button = $('#eventForm button[type="submit"]');
    state.busy.event = true;
    if (button) { button.disabled = true; button.textContent = '记录中…'; }
    try {
      await postJson('/events', { medicine_id: med.id, type });
      // 成功提示写清归属：药品名 + 本次状态（如“已记录：示例药 · 漏服”）
      toast(`已记录：${med.name} · ${type === 'missed' ? '漏服' : '已服用'}`, 'success');
      await refreshAll({ silent: true });
    } catch (err) {
      toast(err.message, 'error', 4500);
      console.error('[event submit]', err);
    } finally {
      state.busy.event = false;
      if (button) { button.disabled = false; button.textContent = '记录一条'; }
    }
  }

  async function openLid() {
    if (state.busy.open) return;
    state.busy.open = true;
    renderHome();
    let sawOpen = false;
    try {
      await postJson('/device/open', { reason: 'web' });
      toast('已发送开盖命令');
      for (let i = 0; i < 12; i += 1) {
        await sleep(450);
        try {
          const data = await api('/device/state');
          applyDevice(data.device);
          if (data.device && data.device.lid === 'open') sawOpen = true;
          if (sawOpen && data.device && data.device.lid === 'closed') break;
        } catch (_) {
          break;
        }
      }
      if (!sawOpen) {
        toast('命令已发送，但设备还没上报“已打开”；请确认药盒在线/模拟已开启', 'error', 5200);
      } else {
        toast('药盒已打开', 'success');
      }
    } catch (err) {
      toast(err.message, 'error', 4500);
      console.error('[open]', err);
    } finally {
      state.busy.open = false;
      renderHome();
      await refreshAll({ silent: true });
    }
  }

  async function triggerReminder() {
    if (state.busy.reminder) return;
    const dash = state.dashboard;
    if (!dash || !dash.next) {
      toast('还没有下一次用药，先添加药品和提醒时间', 'error', 4200);
      return;
    }
    state.busy.reminder = true;
    renderHome();
    try {
      const data = await postJson('/reminders/trigger', {});
      const audioBar = $('#audioBar');
      const player = $('#audioPlayer');
      const audioText = $('#audioText');
      if (data.audio_url && player) {
        const fullUrl = new URL(data.audio_url, window.location.origin).href;
        player.src = fullUrl;
        if (audioBar) audioBar.hidden = false;
        if (audioText) audioText.textContent = data.text || '该吃药了';
        try {
          await player.play();
          toast('提醒语音已播放', 'success');
        } catch (_) {
          toast('提醒语音已生成，请点播放按钮收听', 'success', 4200);
        }
      } else {
        toast('已生成提醒，但没有返回音频', 'error', 4200);
      }
      await refreshAll({ silent: true });
    } catch (err) {
      toast(err.message, 'error', 4800);
      console.error('[reminder]', err);
    } finally {
      state.busy.reminder = false;
      renderHome();
    }
  }

  async function markNextTaken() {
    const dash = state.dashboard;
    const next = dash && dash.next;
    if (!next) {
      toast('没有可标记的下一次用药', 'error');
      return;
    }
    try {
      await postJson('/events', { medicine_id: next.medicine_id, type: 'taken' });
      toast(`已记录：${next.name} 已服用`, 'success');
      await refreshAll({ silent: true });
    } catch (err) {
      toast(err.message, 'error', 4500);
      console.error('[taken]', err);
    }
  }

  async function deleteMedicine(id) {
    const med = state.medicines.find((item) => Number(item.id) === Number(id));
    const name = med ? med.name : `药品 #${id}`;
    if (!window.confirm(`确认删除“${name}”？删除后可在“已删除药品”回收站或撤销条恢复，历史记录保留。`)) return;
    const epoch = state.userEpoch;
    try {
      // 软删除：带上 user_id，记录保留；随后几秒内可撤销
      await api(withUser(`/medicines/${encodeURIComponent(id)}`), { method: 'DELETE' });
      if (epoch !== state.userEpoch) return; // 删除途中已切换用药人
      toast(`已删除：${name}（可撤销）`, 'success', 3200);
      showUndoBar({ id: med ? med.id : id, name });
      await refreshAll({ silent: true });
    } catch (err) {
      toast(err.message, 'error', 4500);
      console.error('[delete]', err);
    }
  }

  async function toggleMedicine(id) {
    if (state.busy.toggle) return;
    const med = state.medicines.find((item) => Number(item.id) === Number(id));
    if (!med) return;
    const nextActive = !med.active;
    const epoch = state.userEpoch;
    state.busy.toggle = true;
    renderMeds();
    try {
      const data = await api(`/medicines/${encodeURIComponent(id)}`, {
        method: 'PATCH',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ active: nextActive, user_id: state.currentUserId }),
      });
      const item = data.item || {};
      if (epoch === state.userEpoch) {
        toast(item.active ? `已启用：${item.name || med.name}` : `已停用：${item.name || med.name}（不再参与提醒）`, 'success', 4200);
      }
      await refreshAll({ silent: true });
    } catch (err) {
      toast(err.message, 'error', 4500);
      console.error('[toggle]', err);
    } finally {
      state.busy.toggle = false;
      renderMeds();
    }
  }

  async function testHealth() {
    if (state.busy.health) return;
    state.busy.health = true;
    const btn = $('#healthBtn');
    const box = $('#healthResult');
    if (btn) { btn.disabled = true; btn.textContent = '测试中…'; }
    if (box) { box.hidden = false; box.className = 'result-box'; box.textContent = '正在请求 /api/health …'; }
    try {
      const data = await api('/health');
      setConnection(true, '已连接');
      if (box) {
        box.textContent = `连接正常 · 版本 ${data.version || '未知'} · 设备模式：${data.mock_device ? '模拟设备' : '真机'}${data.tokenhub_mock ? ' · TokenHub 模拟' : ''}`;
      }
      toast('网关连接正常', 'success');
    } catch (err) {
      setConnection(false, '未连接');
      if (box) { box.className = 'result-box error'; box.textContent = err.message; }
      toast(err.message, 'error', 4500);
    } finally {
      state.busy.health = false;
      if (btn) { btn.disabled = false; btn.textContent = '测试连接'; }
    }
  }

  // ---------------------------------------------------------------------------
  // 用药人（v0.2）：选择 / 新增 / 切换后重载当前页
  // ---------------------------------------------------------------------------
  function currentUser() {
    return state.users.find((u) => Number(u.id) === Number(state.currentUserId))
      || { id: state.currentUserId, name: '默认用户', relation: '' };
  }

  function userLabel(user) {
    const u = user || {};
    const name = u.name || ('用药人 #' + (u.id == null ? '' : u.id));
    return `${name}${u.relation ? '（' + u.relation + '）' : ''}`;
  }

  function renderUserSelect() {
    const select = $('#userSelect');
    if (!state.users.length) state.users = [{ id: 1, name: '默认用户', relation: '' }];
    if (select) {
      select.innerHTML = state.users.map((u) => `<option value="${esc(u.id)}">${esc(userLabel(u))}${Number(u.id) === Number(state.defaultUserId) ? ' · 默认' : ''}</option>`).join('');
      select.value = String(state.currentUserId);
    }
    const chatUser = $('#chatUserLabel');
    if (chatUser) chatUser.textContent = userLabel(currentUser());
  }

  function renderUserList() {
    const box = $('#userList');
    if (!box) return;
    box.innerHTML = state.users.map((u) => {
      const active = Number(u.id) === Number(state.currentUserId);
      const relation = u.relation || (Number(u.id) === Number(state.defaultUserId) ? '默认用药人' : '未填写关系');
      return `<div class="user-row${active ? ' active' : ''}">
        <div class="user-main">
          <strong>${esc(u.name || ('用药人 #' + u.id))}</strong>
          <span class="muted small">${esc(relation)}${active ? ' · 当前' : ''}</span>
        </div>
        ${active
          ? '<span class="badge open">当前</span>'
          : `<button class="btn small ghost" type="button" data-switch-user="${esc(u.id)}">切换</button>`}
      </div>`;
    }).join('');
  }

  async function loadUsers() {
    let items = [];
    let defaultUserId = 1;
    try {
      const data = await api('/users', { timeout: 8000 });
      items = Array.isArray(data.items) ? data.items.slice() : [];
      defaultUserId = Number(data.default_user_id) || 1;
    } catch (_) {
      // 后端暂时不可用或旧版：退回单用户，不阻塞首页；后续刷新/新增时会再加载
      items = [];
    }
    if (!items.length) items = [{ id: 1, name: '默认用户', relation: '' }];
    items.sort((a, b) => Number(a.id) - Number(b.id));
    state.users = items;
    state.defaultUserId = items.some((u) => Number(u.id) === defaultUserId) ? defaultUserId : Number(items[0].id);
    const stored = Number(storageGet(USER_STORAGE_KEY));
    const found = items.find((u) => Number(u.id) === stored);
    state.currentUserId = found ? Number(found.id) : Number(state.defaultUserId);
    storageSet(USER_STORAGE_KEY, state.currentUserId);
    renderUserSelect();
    renderUserList();
  }

  async function setCurrentUser(id, options) {
    const quiet = !!(options && options.silent);
    const target = state.users.find((u) => Number(u.id) === Number(id));
    if (!target) return;
    const changed = Number(state.currentUserId) !== Number(target.id);
    state.currentUserId = Number(target.id);
    storageSet(USER_STORAGE_KEY, state.currentUserId);
    renderUserSelect();
    renderUserList();
    if (!changed) return;

    state.userEpoch += 1; // 让切换前还在路上的响应作废
    hideUndoBar();
    stopDueAudio();
    closeVisionModal();
    state.dashboard = null;
    state.medicines = [];
    state.events = [];
    state.deletedMedicines = [];
    state.lastError = null;
    state.dueSignature = '';
    state.duePlayingId = null;
    state.busyDue = {};
    state.busyRestore = {};
    state.chatMessages = null;
    state.chatLoading = false;
    state.chatError = null;
    state.chatSending = false;
    state.chatPendingText = '';
    state.chatSeq += 1;
    state.summary = null;
    state.summaryLoading = false;
    state.summaryError = null;
    state.summarySeq += 1;

    renderHome();
    renderMeds();
    renderDeletedMeds();
    renderEvents();
    renderEventSelect();
    renderChat();
    renderSummary();
    updateChatControls();
    updateSummaryDaysUi();
    if (!quiet) toast(`已切换用药人：${userLabel(target)}`, 'success', 2400);

    await refreshAll();
    // 切换后重载当前页（对话 / 小结是独立数据源）
    if (state.tab === 'chat') loadChat();
    else if (state.tab === 'summary') loadSummary();
  }

  async function handleUserSubmit(event) {
    event.preventDefault();
    if (state.busy.user) return;
    const nameEl = $('#userName');
    const relationEl = $('#userRelation');
    const name = (nameEl && nameEl.value || '').trim();
    const relation = (relationEl && relationEl.value || '').trim();
    if (!name) {
      toast('请填写用药人称呼', 'error');
      if (nameEl) nameEl.focus();
      return;
    }
    const button = $('#userForm button[type="submit"]');
    state.busy.user = true;
    if (button) { button.disabled = true; button.textContent = '添加中…'; }
    try {
      const data = await postJson('/users', { name, relation });
      const newId = data && data.item && data.item.id != null ? data.item.id : null;
      const form = $('#userForm');
      if (form) form.reset();
      await loadUsers();
      if (newId != null && state.users.some((u) => Number(u.id) === Number(newId))) {
        await setCurrentUser(newId, { silent: true });
        toast(`已添加并切换到：${userLabel(state.users.find((u) => Number(u.id) === Number(newId)))}`, 'success', 3200);
      } else {
        renderUserSelect();
        renderUserList();
        toast(`已添加用药人：${name}`, 'success');
      }
    } catch (err) {
      toast(err.message, 'error', 4500);
      console.error('[user add]', err);
    } finally {
      state.busy.user = false;
      if (button) { button.disabled = false; button.textContent = '添加用药人'; }
    }
  }

  // ---------------------------------------------------------------------------
  // AI 对话（v0.2）：历史加载 / 发送 / 清空
  // ---------------------------------------------------------------------------
  function chatBubbleHtml(msg, pending) {
    const role = msg.role === 'user' ? 'user' : 'assistant';
    const label = role === 'user' ? '我' : 'AI 助手';
    const when = msg.created_at ? ` · ${esc(formatClock(msg.created_at))}` : '';
    const idAttr = msg.id != null ? ` data-message-id="${esc(msg.id)}"` : '';
    return `<div class="chat-msg ${role}${pending ? ' pending' : ''}" data-role="${role}"${idAttr}>
      <div class="chat-bubble">${esc(msg.content == null ? '' : msg.content)}</div>
      <span class="chat-meta">${esc(label)}${when}${pending ? ' · 发送中…' : ''}</span>
    </div>`;
  }

  function renderChat() {
    const box = $('#chatMessages');
    if (!box) return;
    if (state.chatMessages == null) {
      box.innerHTML = state.chatError
        ? `<div class="chat-empty"><strong>对话加载失败</strong>${esc(state.chatError)}</div>`
        : '<div class="chat-empty">正在加载对话…</div>';
      updateChatControls();
      return;
    }
    const items = state.chatMessages;
    let html = '';
    if (!items.length && !state.chatSending) {
      html = '<div class="chat-empty"><strong>开始和 AI 聊聊</strong>可以问用药安排、如何记录服药或药盒怎么用。AI 不是医生，不做诊断/剂量建议。</div>';
    } else {
      html = items.map((m) => chatBubbleHtml(m, false)).join('');
    }
    if (state.chatLoading && items.length) html += '<div class="chat-loading-line">正在刷新对话…</div>';
    if (state.chatSending) {
      html += chatBubbleHtml({ role: 'user', content: state.chatPendingText, created_at: null }, true);
      html += '<div class="chat-msg assistant" data-role="assistant"><div class="chat-bubble chat-typing">正在思考…</div><span class="chat-meta">AI 助手</span></div>';
    }
    if (state.chatError && !state.chatLoading) html += `<div class="chat-error-line">${esc(state.chatError)}</div>`;
    box.innerHTML = html;
    box.scrollTop = box.scrollHeight;
    updateChatControls();
  }

  function updateChatControls() {
    const send = $('#chatSendBtn');
    const clear = $('#chatClearBtn');
    if (send) {
      send.disabled = state.chatSending;
      send.textContent = state.chatSending ? '发送中…' : '发送';
    }
    if (clear) {
      clear.disabled = state.chatSending || state.busy.chatClear || !(state.chatMessages && state.chatMessages.length);
      clear.textContent = state.busy.chatClear ? '清空中…' : '清空对话';
    }
  }

  async function loadChat(options) {
    const silent = !!(options && options.silent);
    const epoch = state.userEpoch;
    const seq = ++state.chatSeq;
    state.chatLoading = true;
    if (state.chatMessages == null) state.chatError = null;
    renderChat();
    try {
      const data = await uget('/chat/messages?limit=100');
      if (epoch !== state.userEpoch || seq !== state.chatSeq) return;
      state.chatMessages = Array.isArray(data.items) ? data.items : [];
      state.chatError = null;
    } catch (err) {
      if (epoch !== state.userEpoch || seq !== state.chatSeq) return;
      state.chatError = err.message || '对话加载失败';
      if (state.chatMessages == null) state.chatMessages = [];
      if (!silent) toast(state.chatError, 'error', 4500);
    } finally {
      if (epoch === state.userEpoch && seq === state.chatSeq) {
        state.chatLoading = false;
        renderChat();
      }
    }
  }

  async function handleChatSubmit(event) {
    event.preventDefault();
    if (state.chatSending) return;
    const input = $('#chatInput');
    const text = (input && input.value || '').trim();
    if (!text) {
      toast('先输入想说的话', 'error');
      if (input) input.focus();
      return;
    }
    const epoch = state.userEpoch;
    state.chatSending = true;
    state.chatPendingText = text;
    state.chatError = null;
    if (input) input.value = '';
    renderChat();
    try {
      const data = await postJson('/chat', { message: text });
      if (epoch !== state.userEpoch) return;
      const list = Array.isArray(state.chatMessages) ? state.chatMessages.slice() : [];
      const now = new Date().toISOString();
      list.push({
        id: data.user_message_id,
        user_id: state.currentUserId,
        role: 'user',
        content: text,
        created_at: now,
      });
      if (data.reply != null) {
        list.push({
          id: data.assistant_message_id,
          user_id: state.currentUserId,
          role: 'assistant',
          content: String(data.reply),
          created_at: now,
        });
      }
      state.chatMessages = list;
      state.chatSending = false;
      state.chatPendingText = '';
      renderChat();
      // 以服务端历史为准静默校准一次（时间、顺序、id）
      loadChat({ silent: true });
    } catch (err) {
      if (epoch !== state.userEpoch) return;
      state.chatSending = false;
      state.chatPendingText = '';
      if (input && !input.value.trim()) input.value = text; // 失败时把内容还给输入框，避免重打
      toast(err.message || '发送失败，请稍后重试', 'error', 4800);
      console.error('[chat send]', err);
      renderChat();
      loadChat({ silent: true }); // 超时等情况下消息可能已入库，拉取一次对齐
    }
  }

  async function clearChat() {
    if (state.busy.chatClear || state.chatSending) return;
    const count = state.chatMessages ? state.chatMessages.length : 0;
    if (!window.confirm(`清空当前用药人（${userLabel(currentUser())}）的全部 AI 对话记录？清空后无法恢复。`)) return;
    const epoch = state.userEpoch;
    state.busy.chatClear = true;
    updateChatControls();
    try {
      const data = await api(withUser('/chat/messages'), { method: 'DELETE' });
      if (epoch !== state.userEpoch) return;
      state.chatMessages = [];
      state.chatError = null;
      toast(`已清空 ${data.cleared != null ? data.cleared : count} 条对话`, 'success');
    } catch (err) {
      if (epoch !== state.userEpoch) return;
      toast(err.message, 'error', 4500);
      console.error('[chat clear]', err);
    } finally {
      if (epoch === state.userEpoch) {
        state.busy.chatClear = false;
        renderChat();
        loadChat({ silent: true });
      }
    }
  }

  // ---------------------------------------------------------------------------
  // 用药小结（v0.2）：7/30 天切换、统计展示
  // ---------------------------------------------------------------------------
  function updateSummaryDaysUi() {
    $$('[data-summary-days]').forEach((btn) => {
      const active = Number(btn.dataset.summaryDays) === Number(state.summaryDays);
      btn.classList.toggle('active', active);
      btn.setAttribute('aria-pressed', active ? 'true' : 'false');
    });
  }

  function summaryRateText(rate) {
    if (rate === null || rate === undefined || rate === '' || !Number.isFinite(Number(rate))) return '—';
    let value = Number(rate);
    // 兼容后端返回 0~1 的比例或 0~100 的百分数（≤1 按比例处理）
    if (value >= 0 && value <= 1) value *= 100;
    value = Math.round(value * 10) / 10;
    return (Number.isInteger(value) ? String(value) : value.toFixed(1)) + '%';
  }

  function summaryDateText(value) {
    if (!value) return '';
    const m = /^(\d{4})-(\d{2})-(\d{2})/.exec(String(value));
    if (m) return `${Number(m[2])}月${Number(m[3])}日`;
    const date = new Date(value);
    if (Number.isNaN(date.getTime())) return String(value);
    try { return date.toLocaleDateString('zh-CN', { month: 'numeric', day: 'numeric' }); } catch (_) { return String(value); }
  }

  function summaryCount(value) {
    const n = Number(value);
    return Number.isFinite(n) ? n : 0;
  }

  function summaryStat(label, value, cls) {
    return `<div class="stat-box${cls ? ' ' + cls : ''}"><strong>${esc(value)}</strong><span>${esc(label)}</span></div>`;
  }

  function renderSummary() {
    const box = $('#summaryContent');
    if (!box) return;
    updateSummaryDaysUi();
    if (state.summaryLoading && !state.summary) {
      box.innerHTML = '<div class="card summary-state"><span class="spinner" aria-hidden="true"></span><p>正在生成用药小结…</p></div>';
      return;
    }
    if (state.summaryError && !state.summary) {
      box.innerHTML = `<div class="card summary-state error"><p>${esc(state.summaryError)}</p><button class="btn outline" type="button" data-action="summary-retry">重新加载</button></div>`;
      return;
    }
    const data = state.summary;
    if (!data) {
      box.innerHTML = '<div class="card summary-state"><p>切换到本页后会加载用药小结。</p></div>';
      return;
    }
    const totals = data.totals || {};
    const user = data.user && typeof data.user === 'object' ? data.user : currentUser();
    const days = Number(data.days) || state.summaryDays;
    const taken = summaryCount(totals.taken);
    const missed = summaryCount(totals.missed);
    const recorded = data.recorded_count != null ? summaryCount(data.recorded_count) : taken + missed;
    const hasRecorded = taken + missed > 0;
    const range = (data.since || data.until)
      ? `<small>${esc(summaryDateText(data.since))} – ${esc(summaryDateText(data.until))}</small>`
      : '';
    const textBlock = data.text
      ? `<div class="card summary-text"><span class="eyebrow">小结</span><p>${esc(data.text)}</p></div>`
      : '';
    const meds = Array.isArray(data.by_medicine) ? data.by_medicine : [];
    const medHtml = meds.length
      ? meds.map((row) => `<div class="summary-med">
          <div class="summary-med-head"><strong>${esc(row.name || ('药品 #' + row.medicine_id))}</strong></div>
          <div class="summary-counts">
            <span class="count-chip taken">已服用 ${summaryCount(row.taken)}</span>
            <span class="count-chip missed">漏服 ${summaryCount(row.missed)}</span>
            <span class="count-chip reminder">提醒 ${summaryCount(row.reminder)}</span>
            <span class="count-chip opened">开盖 ${summaryCount(row.opened)}</span>
          </div>
        </div>`).join('')
      : '<div class="empty"><strong>本周期还没有按药品的统计</strong>手动记录服用/漏服后，这里会按药品汇总。</div>';
    const daily = Array.isArray(data.daily) ? data.daily : [];
    const dailyHtml = daily.length
      ? daily.map((row) => `<div class="summary-day">
          <span class="summary-day-date">${esc(summaryDateText(row.date))}</span>
          <span class="summary-day-counts" aria-label="已服用 ${summaryCount(row.taken)}，漏服 ${summaryCount(row.missed)}，提醒 ${summaryCount(row.reminder)}，开盖 ${summaryCount(row.opened)}">服 <strong>${summaryCount(row.taken)}</strong> · 漏 <strong>${summaryCount(row.missed)}</strong> · 提 <strong>${summaryCount(row.reminder)}</strong> · 开 <strong>${summaryCount(row.opened)}</strong></span>
        </div>`).join('')
      : '<div class="empty">本周期还没有每日统计。</div>';
    box.innerHTML = `
      <div class="card summary-hero">
        <div class="summary-hero-top">
          <div>
            <span class="eyebrow">用药人</span>
            <h3>${esc(userLabel(user))}</h3>
          </div>
          <span class="summary-period">近 ${esc(days)} 天${range}</span>
        </div>
        <div class="summary-rate">
          <strong>${esc(summaryRateText(data.taken_rate))}</strong>
          <span>已记录服用占比${hasRecorded ? '' : '（暂无服用/漏服记录）'}</span>
        </div>
        <div class="summary-total-grid">
          ${summaryStat('已服用', taken, 'taken')}
          ${summaryStat('漏服', missed, 'missed')}
          ${summaryStat('提醒', summaryCount(totals.reminder), 'reminder')}
          ${summaryStat('开盖', summaryCount(totals.opened), 'opened')}
        </div>
        <p class="summary-recorded">已记录的服用/漏服共 <strong>${esc(recorded)}</strong> 次；未记录的时段不计入占比。</p>
        ${state.summaryLoading ? '<p class="muted small">正在刷新…</p>' : ''}
      </div>
      ${textBlock}
      <div class="section-head"><h2>按药品统计</h2></div>
      <div class="summary-med-list">${medHtml}</div>
      <div class="section-head"><h2>每日统计</h2></div>
      <p class="hint summary-legend">服＝已服用 · 漏＝漏服 · 提＝提醒 · 开＝开盖</p>
      <div class="summary-days">${dailyHtml}</div>
      <p class="summary-disclaimer">${esc(data.disclaimer || '本小结仅用于回顾已记录的用药情况，不做诊断、不提供用药或剂量建议；有疑问请咨询医生或药师。')}</p>`;
  }

  async function loadSummary(options) {
    const silent = !!(options && options.silent);
    const epoch = state.userEpoch;
    const seq = ++state.summarySeq;
    const days = state.summaryDays;
    state.summaryLoading = true;
    state.summaryError = null;
    renderSummary();
    try {
      const data = await uget('/summary?days=' + days);
      if (epoch !== state.userEpoch || seq !== state.summarySeq) return;
      state.summary = data;
    } catch (err) {
      if (epoch !== state.userEpoch || seq !== state.summarySeq) return;
      state.summary = null;
      state.summaryError = err.message || '小结加载失败';
      if (!silent) toast(state.summaryError, 'error', 4500);
    } finally {
      if (epoch === state.userEpoch && seq === state.summarySeq) {
        state.summaryLoading = false;
        renderSummary();
      }
    }
  }

  function setSummaryDays(days) {
    const next = Number(days) === 30 ? 30 : 7;
    if (state.summaryDays === next) {
      updateSummaryDaysUi();
      loadSummary();
      return;
    }
    state.summaryDays = next;
    storageSet(SUMMARY_DAYS_KEY, next);
    state.summary = null;
    state.summaryError = null;
    updateSummaryDaysUi();
    renderSummary();
    loadSummary();
  }

  async function boot() {
    await loadUsers();
    await refreshAll();
    if (state.tab === 'chat') loadChat();
    else if (state.tab === 'summary') loadSummary();
  }

  function bindEvents() {
    $$('.nav-item').forEach((item) => item.addEventListener('click', () => openView(item.dataset.tab)));
    const homeRefresh = $('#homeRefresh');
    if (homeRefresh) homeRefresh.addEventListener('click', () => refreshAll());
    $$('[data-refresh="all"]').forEach((btn) => btn.addEventListener('click', () => refreshAll()));
    const eventsRefresh = $('#eventsRefresh');
    if (eventsRefresh) eventsRefresh.addEventListener('click', () => refreshAll({ silent: false }));

    // v0.2：用药人选择 / 新增、撤销条、记录预览、对话、小结
    const userSelect = $('#userSelect');
    if (userSelect) {
      userSelect.addEventListener('change', () => { setCurrentUser(userSelect.value); });
    }
    const userManageBtn = $('#userManageBtn');
    if (userManageBtn) {
      userManageBtn.addEventListener('click', () => {
        openView('settings');
        const nameInput = $('#userName');
        if (nameInput) setTimeout(() => nameInput.focus(), 120);
      });
    }
    const userForm = $('#userForm');
    if (userForm) userForm.addEventListener('submit', handleUserSubmit);
    const undoDeleteBtn = $('#undoDeleteBtn');
    if (undoDeleteBtn) undoDeleteBtn.addEventListener('click', undoDelete);
    const undoDismiss = $('#undoDismiss');
    if (undoDismiss) undoDismiss.addEventListener('click', hideUndoBar);
    const eventMedicine = $('#eventMedicine');
    if (eventMedicine) eventMedicine.addEventListener('change', renderEventPreview);
    const eventStatus = $('#eventStatus');
    if (eventStatus) eventStatus.addEventListener('change', renderEventPreview);
    const chatForm = $('#chatForm');
    if (chatForm) chatForm.addEventListener('submit', handleChatSubmit);
    const chatInput = $('#chatInput');
    if (chatInput) {
      chatInput.addEventListener('keydown', (event) => {
        if (event.key === 'Enter' && !event.shiftKey && !event.isComposing) {
          event.preventDefault();
          if (chatForm) chatForm.requestSubmit();
        }
      });
    }
    const chatClearBtn = $('#chatClearBtn');
    if (chatClearBtn) chatClearBtn.addEventListener('click', clearChat);
    const summaryRefresh = $('#summaryRefresh');
    if (summaryRefresh) summaryRefresh.addEventListener('click', () => loadSummary());
    $$('[data-summary-days]').forEach((btn) => {
      btn.addEventListener('click', () => setSummaryDays(btn.dataset.summaryDays));
    });

    document.addEventListener('click', (event) => {
      const actionBtn = event.target.closest('[data-action]');
      if (actionBtn) {
        const action = actionBtn.dataset.action;
        if (action === 'go-meds') {
          openView('meds');
          const details = $('#addMedDetails');
          if (details) details.open = true;
          const nameInput = $('#medName');
          if (nameInput) setTimeout(() => nameInput.focus(), 120);
        } else if (action === 'retry-load') {
          refreshAll();
        } else if (action === 'summary-retry') {
          loadSummary();
        }
        return;
      }
      const switchUserBtn = event.target.closest('[data-switch-user]');
      if (switchUserBtn) {
        setCurrentUser(switchUserBtn.dataset.switchUser);
        return;
      }
      const restoreBtn = event.target.closest('[data-restore-med]');
      if (restoreBtn) {
        restoreMedicine(restoreBtn.dataset.restoreMed, restoreBtn);
        return;
      }
      const duePlay = event.target.closest('[data-due-play]');
      if (duePlay) {
        playDueAudio(duePlay.dataset.duePlay);
        return;
      }
      const dueTaken = event.target.closest('[data-due-taken]');
      if (dueTaken) {
        handleDueAction(dueTaken.dataset.dueTaken, true, dueTaken);
        return;
      }
      const dueAck = event.target.closest('[data-due-ack]');
      if (dueAck) {
        handleDueAction(dueAck.dataset.dueAck, false, dueAck);
        return;
      }
      const servoBtn = event.target.closest('[data-servo-slot]');
      if (servoBtn) {
        handleServoAction(servoBtn.dataset.servoSlot, servoBtn.dataset.servoAction);
        return;
      }
      const deleteBtn = event.target.closest('[data-delete-med]');
      if (deleteBtn) {
        deleteMedicine(deleteBtn.dataset.deleteMed);
        return;
      }
      const toggleBtn = event.target.closest('[data-toggle-med]');
      if (toggleBtn) {
        toggleMedicine(toggleBtn.dataset.toggleMed);
      }
    });

    const openBtn = $('#openBtn');
    if (openBtn) openBtn.addEventListener('click', openLid);
    const remindBtn = $('#remindBtn');
    if (remindBtn) remindBtn.addEventListener('click', triggerReminder);
    const takenBtn = $('#takenBtn');
    if (takenBtn) takenBtn.addEventListener('click', markNextTaken);
    const dueAudio = $('#dueAudio');
    if (dueAudio) {
      dueAudio.addEventListener('ended', () => {
        if (state.duePlayingId != null) {
          toast('语音播放完毕；服用后请点“已服用”，未服用可点“关闭”', 'success', 4200);
        }
      });
    }

    const photoBtn = $('#photoBtn');
    const cameraInput = $('#cameraInput');
    if (photoBtn && cameraInput) {
      photoBtn.addEventListener('click', () => {
        cameraInput.value = '';
        cameraInput.click();
      });
      cameraInput.addEventListener('change', () => {
        const file = cameraInput.files && cameraInput.files[0];
        cameraInput.value = '';
        if (file) recognizePhoto(file).catch((err) => console.error('[photo]', err));
      });
    }

    const closeVision = $('#closeVision');
    if (closeVision) closeVision.addEventListener('click', closeVisionModal);
    const retryVision = $('#retryVision');
    if (retryVision) retryVision.addEventListener('click', retryPhoto);
    const retryError = $('#retryVisionError');
    if (retryError) retryError.addEventListener('click', retryPhoto);

    const visionModal = $('#visionModal');
    if (visionModal) {
      visionModal.addEventListener('click', (event) => {
        if (event.target === visionModal) closeVisionModal();
      });
    }
    document.addEventListener('keydown', (event) => {
      if (event.key === 'Escape' && visionModal && !visionModal.hidden) closeVisionModal();
    });

    const medForm = $('#medForm');
    if (medForm) medForm.addEventListener('submit', handleMedSubmit);
    const visionForm = $('#visionForm');
    if (visionForm) visionForm.addEventListener('submit', handleVisionSubmit);
    const eventForm = $('#eventForm');
    if (eventForm) eventForm.addEventListener('submit', handleEventSubmit);
    const healthBtn = $('#healthBtn');
    if (healthBtn) healthBtn.addEventListener('click', testHealth);

    const cameraRefreshBtn = $('#cameraRefreshBtn');
    if (cameraRefreshBtn) cameraRefreshBtn.addEventListener('click', () => refreshCamera(true));
    const cameraScanBtn = $('#cameraScanBtn');
    if (cameraScanBtn) cameraScanBtn.addEventListener('click', scanMedicineWithBoard);
    document.addEventListener('visibilitychange', () => {
      if (document.visibilityState === 'visible') resumeCamera(); else pauseCamera();
    });
  }

  function init() {
    bindEvents();
    state.summaryDays = Number(storageGet(SUMMARY_DAYS_KEY)) === 30 ? 30 : 7;
    updateSummaryDaysUi();
    const apiBase = $('#apiBase');
    if (apiBase) apiBase.textContent = window.location.origin;
    if (!/^https?:$/.test(window.location.protocol)) {
      setConnection(false, '打开方式不对');
      state.lastError = '请通过网关地址打开（http://电脑IP:8000），不要直接双击 HTML 文件';
      setCameraStatus('需通过网关打开', 'error');
      showCameraPlaceholder('请通过网关地址打开页面后再查看板子画面');
      renderHome();
      toast(state.lastError, 'error', 7000);
      return;
    }
    boot();
    refreshCamera(false);
    // 每 15 秒刷新一次首页用药/设备/待确认提醒；页面不可见、非首页、操作中或识药弹窗打开时不刷
    setInterval(() => {
      const visionModal = $('#visionModal');
      if (document.visibilityState !== 'visible' || state.tab !== 'home' || state.busy.open || state.busy.reminder || Object.keys(state.busyDue).length > 0) return;
      if (visionModal && !visionModal.hidden) return;
      const epoch = state.userEpoch;
      uget('/dashboard').then((dash) => {
        if (epoch !== state.userEpoch) return; // 切换用药人后忽略旧响应
        state.dashboard = dash;
        state.lastError = null;
        setConnection(true, '已连接');
        renderHome();
      }).catch(() => {});
    }, 15000);
  }

  if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded', init);
  else init();
})();
