// FixPoint — мобильное приложение сервисного центра.
// Один код для клиента и сотрудников: что показывать, решает роль из базы (функция my_role),
// а какие строки отдавать — правила RLS в Supabase.
import { SUPABASE_URL, SUPABASE_ANON_KEY } from './config.js';

const CONFIGURED = !SUPABASE_ANON_KEY.includes('YOUR-');
const sb = CONFIGURED ? window.supabase.createClient(SUPABASE_URL, SUPABASE_ANON_KEY) : null;

const STATUSES = ['Принят', 'Диагностика', 'Ремонт', 'Готов', 'Выдан'];
const STAFF = ['Директор', 'Приёмщик', 'Мастер', 'Курьер'];
const ORDER_SELECT = '*, clients(id, full_name, phone, email, address), devices(id, type, brand, model, serial_imei),'
  + ' service:services!orders_service_id_fkey(id, name, price),'
  + ' ai_service:services!orders_ai_service_id_fkey(id, name, price), master:employees(id, full_name)';

const S = { session: null, role: null, me: null, tab: null, sub: null, booted: false, poll: null };
const $app = document.getElementById('app');
const $modal = document.getElementById('modal');
const $toast = document.getElementById('toast');

// ---------- Утилиты ----------
const esc = (v) => String(v ?? '').replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));
const money = (v) => (v == null || v === '' ? '—' : `${Number(v).toLocaleString('ru-RU', { maximumFractionDigits: 2 })} ₾`);
const date = (v) => (v ? new Date(v).toLocaleDateString('ru-RU') : '—');
const dateTime = (v) => (v ? new Date(v).toLocaleString('ru-RU', { dateStyle: 'short', timeStyle: 'short' }) : '—');
const isStaff = () => STAFF.includes(S.role);
const badge = (status) => `<span class="badge st-${esc(String(status).replace(/ /g, '_'))}">${esc(status)}</span>`;
const appUrl = () => location.origin + location.pathname;
const opt = (value, label, selected) => `<option value="${esc(value)}" ${String(value) === String(selected ?? '') ? 'selected' : ''}>${esc(label)}</option>`;
const qs = (sel, root = document) => root.querySelector(sel);
const qsa = (sel, root = document) => [...root.querySelectorAll(sel)];

function toast(msg, ms = 2800) {
  $toast.textContent = msg;
  $toast.hidden = false;
  clearTimeout(toast.t);
  toast.t = setTimeout(() => { $toast.hidden = true; }, ms);
}

function fail(e) {
  console.error(e);
  const m = e?.message || String(e);
  toast(m.includes('Failed to fetch') ? 'Нет связи с сервером' : `Ошибка: ${m}`, 4500);
}

async function q(promise) {
  const { data, error } = await promise;
  if (error) throw error;
  return data;
}

const I = {
  orders: '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M14.7 6.3a4 4 0 0 0-5.4 5.4L3 18v3h3l6.3-6.3a4 4 0 0 0 5.4-5.4l-2.6 2.6-2.4-.6-.6-2.4z"/></svg>',
  map: '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M12 21s-7-6.2-7-11a7 7 0 0 1 14 0c0 4.8-7 11-7 11z"/><circle cx="12" cy="10" r="2.5"/></svg>',
  stock: '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M21 8l-9-5-9 5 9 5 9-5z"/><path d="M3 8v8l9 5 9-5V8"/><path d="M12 13v8"/></svg>',
  stats: '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M4 20V10M10 20V4M16 20v-7M22 20H2"/></svg>',
  more: '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round"><path d="M4 6h16M4 12h16M4 18h16"/></svg>',
  book: '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><rect x="3" y="4" width="18" height="18" rx="2"/><path d="M16 2v4M8 2v4M3 10h18M12 14v4M10 16h4"/></svg>',
  device: '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><rect x="6" y="2" width="12" height="20" rx="2"/><path d="M11 18h2"/></svg>',
  price: '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M20.6 13.4l-7.2 7.2a2 2 0 0 1-2.8 0L3 13V3h10l7.6 7.6a2 2 0 0 1 0 2.8z"/><circle cx="7.5" cy="7.5" r="1.5"/></svg>',
  user: '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><circle cx="12" cy="8" r="4"/><path d="M4 21a8 8 0 0 1 16 0"/></svg>',
  plus: '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.4" stroke-linecap="round"><path d="M12 5v14M5 12h14"/></svg>',
  refresh: '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M21 12a9 9 0 1 1-3-6.7L21 8"/><path d="M21 3v5h-5"/></svg>',
  scan: '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M3 7V3h4M17 3h4v4M21 17v4h-4M7 21H3v-4"/><path d="M7 12h10"/></svg>',
  close: '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.2" stroke-linecap="round"><path d="M6 6l12 12M18 6L6 18"/></svg>',
  back: '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.2" stroke-linecap="round" stroke-linejoin="round"><path d="M15 18l-6-6 6-6"/></svg>',
  search: '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round"><circle cx="11" cy="11" r="7"/><path d="M21 21l-4.3-4.3"/></svg>',
  camera: '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M4 7h3l2-3h6l2 3h3v13H4z"/><circle cx="12" cy="13" r="4"/></svg>',
};

// ---------- Фото: сжатие, загрузка, просмотр ----------
function compressImage(file, max = 1600) {
  return new Promise((resolve, reject) => {
    const url = URL.createObjectURL(file);
    const img = new Image();
    img.onload = () => {
      const k = Math.min(1, max / Math.max(img.width, img.height));
      const c = document.createElement('canvas');
      c.width = Math.round(img.width * k);
      c.height = Math.round(img.height * k);
      c.getContext('2d').drawImage(img, 0, 0, c.width, c.height);
      URL.revokeObjectURL(url);
      c.toBlob((b) => (b ? resolve(b) : reject(new Error('Не удалось обработать фото'))), 'image/jpeg', 0.82);
    };
    img.onerror = () => { URL.revokeObjectURL(url); reject(new Error('Не удалось прочитать фото')); };
    img.src = url;
  });
}

async function uploadPhoto(file) {
  const blob = await compressImage(file);
  const path = `${S.session.user.id}/${Date.now()}.jpg`;
  await q(sb.storage.from('photos').upload(path, blob, { contentType: 'image/jpeg' }));
  return path;
}

const signed = new Map();
async function photoUrl(path) {
  if (!path) return null;
  if (signed.has(path)) return signed.get(path);
  const { data } = await sb.storage.from('photos').createSignedUrl(path, 3600);
  const url = data?.signedUrl || null;
  if (url) signed.set(path, url);
  return url;
}

function photoInput(id, label = 'Фото') {
  return `<label>${label}</label>
    <input type="file" id="${id}" accept="image/*">
    <img id="${id}-prev" class="photo-prev" hidden alt="">`;
}

function bindPhotoPreview(root, id) {
  const inp = qs(`#${id}`, root);
  inp?.addEventListener('change', () => {
    const f = inp.files[0];
    const prev = qs(`#${id}-prev`, root);
    if (f && prev) { prev.src = URL.createObjectURL(f); prev.hidden = false; }
  });
}

function qrImg(text) {
  const qr = window.qrcode(0, 'M');
  qr.addData(text);
  qr.make();
  return qr.createDataURL(6, 2);
}

// ---------- Модальное окно ----------
function openSheet(title, html, onMount) {
  $modal.innerHTML = `<div class="sheet" role="dialog" aria-modal="true">
    <div class="sheet-head"><h2>${esc(title)}</h2>
    <button class="icon-btn" data-close aria-label="Закрыть">${I.close}</button></div>
    <div class="sheet-body">${html}</div></div>`;
  $modal.hidden = false;
  document.body.style.overflow = 'hidden';
  qs('[data-close]', $modal).onclick = closeSheet;
  $modal.onclick = (e) => { if (e.target === $modal) closeSheet(); };
  onMount?.(qs('.sheet-body', $modal));
}

function closeSheet() {
  clearInterval(S.poll);
  S.stopScan?.();
  $modal.hidden = true;
  $modal.innerHTML = '';
  document.body.style.overflow = '';
}

// ---------- Вход, регистрация, восстановление пароля ----------
function renderSetup() {
  $app.innerHTML = `<div class="auth"><div class="auth-card">
    <div class="logo">Fix<span>Point</span></div>
    <p class="sub">Приложение ещё не подключено к базе.</p>
    <p class="small muted">Укажите адрес проекта Supabase и публичный ключ в файле <b>config.js</b>.</p>
  </div></div>`;
}

function renderAuth(mode = 'login', note = '') {
  const head = `<div class="logo">Fix<span>Point</span></div><p class="sub">Сервисный центр ремонта техники</p>`;
  let body = '';
  if (mode === 'login' || mode === 'signup') {
    body = `<div class="switch">
        <button data-mode="login" class="${mode === 'login' ? 'on' : ''}">Вход</button>
        <button data-mode="signup" class="${mode === 'signup' ? 'on' : ''}">Регистрация</button></div>
      <form id="auth-form" novalidate>
        ${mode === 'signup' ? '<label>Имя и фамилия</label><input name="name" autocomplete="name" required>' : ''}
        <label>Почта</label><input name="email" type="email" autocomplete="email" inputmode="email" required>
        <label>Пароль</label><input name="password" type="password" autocomplete="${mode === 'login' ? 'current-password' : 'new-password'}" minlength="6" required>
        ${mode === 'signup' ? '<label>Повторите пароль</label><input name="password2" type="password" autocomplete="new-password" required>' : ''}
        <div class="error" id="auth-err">${esc(note)}</div>
        <button class="btn block" type="submit">${mode === 'login' ? 'Войти' : 'Создать аккаунт'}</button>
      </form>
      ${mode === 'login' ? '<p class="small" style="text-align:center;margin-top:16px"><button class="link" data-mode="reset">Забыли пароль?</button></p>' : '<p class="small muted" style="margin-top:14px">После регистрации на почту придёт письмо. Откройте его и подтвердите адрес — так мы проверяем, что вы не робот.</p>'}`;
  } else if (mode === 'sent') {
    body = `<h2 style="text-align:center">Проверьте почту 📬</h2>
      <p class="muted" style="text-align:center">${esc(note)}</p>
      <button class="btn block plain" data-mode="login">Вернуться ко входу</button>`;
  } else if (mode === 'reset') {
    body = `<h2>Восстановление пароля</h2>
      <form id="auth-form"><label>Почта</label><input name="email" type="email" required>
      <div class="error" id="auth-err"></div>
      <button class="btn block" type="submit">Прислать ссылку</button></form>
      <p class="small" style="text-align:center;margin-top:16px"><button class="link" data-mode="login">Назад ко входу</button></p>`;
  } else if (mode === 'newpass') {
    body = `<h2>Новый пароль</h2>
      <form id="auth-form"><label>Новый пароль</label><input name="password" type="password" minlength="6" required autocomplete="new-password">
      <div class="error" id="auth-err"></div>
      <button class="btn block" type="submit">Сохранить</button></form>`;
  }
  $app.innerHTML = `<div class="auth"><div class="auth-card">${head}${body}</div></div>`;
  qsa('[data-mode]').forEach((b) => { b.onclick = () => renderAuth(b.dataset.mode); });
  const form = qs('#auth-form');
  if (!form) return;
  form.onsubmit = async (e) => {
    e.preventDefault();
    const f = Object.fromEntries(new FormData(form));
    const err = qs('#auth-err');
    const btn = qs('button[type=submit]', form);
    err.textContent = '';
    btn.disabled = true;
    try {
      if (mode === 'login') {
        const { error } = await sb.auth.signInWithPassword({ email: f.email.trim(), password: f.password });
        if (error) throw new Error(/confirm/i.test(error.message) ? 'Почта ещё не подтверждена — откройте письмо со ссылкой.' : 'Неверная почта или пароль');
      } else if (mode === 'signup') {
        if (!f.name.trim()) throw new Error('Введите имя');
        if (f.password.length < 6) throw new Error('Пароль — не короче 6 символов');
        if (f.password !== f.password2) throw new Error('Пароли не совпадают');
        const { data, error } = await sb.auth.signUp({
          email: f.email.trim(), password: f.password,
          options: { data: { full_name: f.name.trim() }, emailRedirectTo: appUrl() },
        });
        if (error) throw error;
        if (!data.session) renderAuth('sent', `Мы отправили письмо на ${f.email.trim()}. Перейдите по ссылке в письме, и вход откроется.`);
      } else if (mode === 'reset') {
        const { error } = await sb.auth.resetPasswordForEmail(f.email.trim(), { redirectTo: appUrl() });
        if (error) throw error;
        renderAuth('sent', `Ссылка для смены пароля отправлена на ${f.email.trim()}.`);
      } else if (mode === 'newpass') {
        const { error } = await sb.auth.updateUser({ password: f.password });
        if (error) throw error;
        toast('Пароль изменён');
        history.replaceState(null, '', appUrl());
        start();
      }
    } catch (ex) {
      err.textContent = ex.message;
    } finally {
      btn.disabled = false;
    }
  };
}

// ---------- Регистрация клиента (профиль) ----------
function renderRegister() {
  const name = S.session.user.user_metadata?.full_name || '';
  $app.innerHTML = `<div class="auth"><div class="auth-card">
    <div class="logo">Fix<span>Point</span></div>
    <p class="sub">Последний шаг — данные для заказов</p>
    <form id="reg">
      <label>Имя и фамилия</label><input name="full_name" value="${esc(name)}" required>
      <label>Телефон</label><input name="phone" type="tel" inputmode="tel" placeholder="+995 5__ ___ ___" required>
      <label>Адрес (для курьера)</label><input name="address" placeholder="Тбилиси, улица, дом">
      <label>Тип клиента</label><select name="client_type">${opt('Частный', 'Частное лицо')}${opt('Корпоративный', 'Компания')}</select>
      <div id="company-wrap" hidden><label>Компания</label><input name="company"></div>
      <div class="error" id="reg-err"></div>
      <button class="btn block">Готово</button>
    </form>
    <p class="small" style="text-align:center;margin-top:14px"><button class="link" id="reg-out">Выйти</button></p>
  </div></div>`;
  const form = qs('#reg');
  form.client_type.onchange = () => { qs('#company-wrap').hidden = form.client_type.value !== 'Корпоративный'; };
  qs('#reg-out').onclick = () => sb.auth.signOut();
  form.onsubmit = async (e) => {
    e.preventDefault();
    const f = Object.fromEntries(new FormData(form));
    if (!f.full_name.trim() || !f.phone.trim()) { qs('#reg-err').textContent = 'Заполните имя и телефон'; return; }
    try {
      await q(sb.from('clients').insert({
        full_name: f.full_name.trim(), phone: f.phone.trim(), address: f.address.trim() || null,
        client_type: f.client_type, company: f.client_type === 'Корпоративный' ? (f.company.trim() || null) : null,
      }));
      toast('Добро пожаловать в FixPoint!');
      start();
    } catch (ex) { qs('#reg-err').textContent = ex.message; }
  };
}

// ---------- Каркас приложения ----------
const CLIENT_TABS = [
  ['orders', 'Мои заказы', I.orders], ['book', 'Записаться', I.book], ['devices', 'Устройства', I.device],
  ['price', 'Прайс', I.price], ['profile', 'Профиль', I.user],
];
const STAFF_TABS = [
  ['orders', 'Заказы', I.orders], ['map', 'Карта', I.map], ['stock', 'Склад', I.stock],
  ['stats', 'Аналитика', I.stats], ['more', 'Ещё', I.more],
];
const tabs = () => (isStaff() ? STAFF_TABS : CLIENT_TABS);

function renderShell() {
  $app.innerHTML = `<div class="shell">
    <nav class="tabs">${tabs().map(([id, label, icon]) => `<button data-tab="${id}">${icon}<span>${label}</span></button>`).join('')}</nav>
    <div class="content">
      <header class="top"><button class="icon-btn" id="back" hidden aria-label="Назад">${I.back}</button>
        <h1 id="title">FixPoint</h1><span class="role-chip">${esc(S.role)}</span>
        ${isStaff() ? `<button class="icon-btn" id="scan-btn" aria-label="Сканировать QR">${I.scan}</button>` : ''}
        <button class="icon-btn" id="reload" aria-label="Обновить">${I.refresh}</button></header>
      <main id="view"></main>
    </div></div>`;
  qsa('[data-tab]').forEach((b) => { b.onclick = () => go(b.dataset.tab); });
  qs('#reload').onclick = () => go(S.tab, S.sub);
  qs('#back').onclick = () => go(S.tab);
  qs('#scan-btn')?.addEventListener('click', openScanner);
}

async function go(tab, sub = null) {
  S.tab = tab;
  S.sub = sub;
  qsa('[data-tab]').forEach((b) => b.classList.toggle('on', b.dataset.tab === tab));
  const label = (tabs().find((t) => t[0] === tab) || [])[1] || 'FixPoint';
  qs('#title').textContent = sub ? SUB_TITLES[sub] : label;
  qs('#back').hidden = !sub;
  const view = qs('#view');
  view.innerHTML = '<div class="empty"><div class="spinner" style="margin:auto"></div></div>';
  document.querySelector('.fab')?.remove();
  try {
    if (sub) await SUBS[sub](view);
    else await VIEWS[isStaff() ? 'staff' : 'client'][tab](view);
  } catch (e) {
    fail(e);
    view.innerHTML = `<div class="empty">Не удалось загрузить данные.<br><button class="btn sm ghost" style="margin-top:12px" id="retry">Повторить</button></div>`;
    qs('#retry').onclick = () => go(tab, sub);
  }
}

function fab(onClick, label = 'Добавить') {
  const b = document.createElement('button');
  b.className = 'fab';
  b.setAttribute('aria-label', label);
  b.innerHTML = I.plus;
  b.onclick = onClick;
  document.body.appendChild(b);
}

// ---------- Общие куски интерфейса ----------
function orderRow(o, staff) {
  const dev = o.devices ? `${o.devices.brand || ''} ${o.devices.model}`.trim() : '';
  const who = staff ? (o.clients?.full_name || '') : dev;
  return `<button class="item" data-order="${esc(o.id)}">
    <div class="thumb">${I.device}</div>
    <div class="grow"><div class="t">${esc(o.description)}</div>
    <div class="s">${esc(o.id)} · ${esc(who)}${staff && dev ? ` · ${esc(dev)}` : ''}</div>
    <div class="row" style="margin-top:4px">${badge(o.status)}${o.urgency === 'Срочная' ? '<span class="badge urgent">Срочно</span>' : ''}
    ${o.ai_status === 'В очереди' ? '<span class="badge" style="color:#7c3aed">🤖 ИИ думает…</span>' : ''}
    ${o.discount_status === 'На согласовании' ? '<span class="badge" style="color:var(--warn)">Скидка на согласовании</span>' : ''}</div></div>
    <div class="r">${money(o.total)}</div></button>`;
}

function groupedOrders(list, staff) {
  if (!list.length) return '<div class="empty">Заказов пока нет</div>';
  return STATUSES.map((st) => {
    const items = list.filter((o) => o.status === st);
    if (!items.length) return '';
    return `<div class="group-title">${badge(st)}<span class="n">${items.length}</span></div>
      <div class="list">${items.map((o) => orderRow(o, staff)).join('')}</div>`;
  }).join('');
}

function aiBox(o) {
  if (o.ai_status === 'В очереди') return '<div class="ai-box"><div class="h">🤖 Диагноз ИИ</div><div class="muted">Нейросеть изучает фото и описание… Обычно это занимает до минуты.</div></div>';
  if (!o.ai_diagnosis) return '';
  return `<div class="ai-box"><div class="h">🤖 Предварительный диагноз ИИ</div>
    <div>${esc(o.ai_diagnosis)}</div>
    ${o.ai_category ? `<div class="small muted" style="margin-top:6px">Категория: ${esc(o.ai_category)}</div>` : ''}
    ${o.ai_service ? `<div class="small" style="margin-top:4px">Рекомендуемая услуга: <b>${esc(o.ai_service.name)}</b> — ${money(o.ai_service.price)}</div>` : ''}
    <div class="small muted" style="margin-top:6px">Окончательную цену назовёт мастер после осмотра.</div></div>`;
}

function watchAi(o, reopen) {
  clearInterval(S.poll);
  if (o.ai_status !== 'В очереди') return;
  let n = 0;
  S.poll = setInterval(async () => {
    n += 1;
    if (n > 30) { clearInterval(S.poll); return; }
    const { data } = await sb.from('orders').select('ai_status').eq('id', o.id).single();
    if (data && data.ai_status !== 'В очереди') { clearInterval(S.poll); reopen(); }
  }, 4000);
}

// ---------- КЛИЕНТ ----------
async function loadMyOrders() {
  return q(sb.from('orders').select(ORDER_SELECT).order('received_at', { ascending: false }).order('id', { ascending: false }));
}

async function clientOrderSheet(id) {
  const o = await q(sb.from('orders').select(ORDER_SELECT).eq('id', id).single());
  const reviews = o.status === 'Выдан' ? await q(sb.from('reviews').select('*').eq('order_id', id)) : [];
  const img = await photoUrl(o.photo_path);
  const step = STATUSES.indexOf(o.status);
  openSheet(`Заказ ${o.id}`, `
    <div class="card">
      <div class="spread"><b>${esc(o.description)}</b>${badge(o.status)}</div>
      <div class="row small muted" style="margin-top:10px">${STATUSES.map((s, i) => `<span style="${i <= step ? 'color:var(--brand);font-weight:600' : ''}">${i ? '→ ' : ''}${s}</span>`).join(' ')}</div>
    </div>
    ${aiBox(o)}
    <div class="card"><dl class="kv">
      <dt>Устройство</dt><dd>${esc(`${o.devices?.brand || ''} ${o.devices?.model || ''}`)}</dd>
      <dt>Принят</dt><dd>${date(o.received_at)}</dd>
      <dt>Услуга</dt><dd>${esc(o.service?.name || 'определит мастер')}</dd>
      <dt>Стоимость</dt><dd><b>${money(o.total)}</b>${o.discount ? ` <span class="small muted">(скидка ${o.discount}%)</span>` : ''}</dd>
      <dt>Срочность</dt><dd>${esc(o.urgency)}</dd>
      ${o.ready_date ? `<dt>Готов</dt><dd>${date(o.ready_date)}</dd>` : ''}
    </dl></div>
    ${img ? `<img class="photo-prev" src="${esc(img)}" alt="Фото поломки">` : ''}
    <div class="card qr"><img src="${qrImg(o.id)}" alt="QR-код заказа"><div class="small muted">Покажите этот код при получении</div></div>
    ${o.status === 'Выдан' ? (reviews.length
      ? `<div class="card"><b>Ваш отзыв:</b> ${'★'.repeat(reviews[0].rating)}<div class="muted">${esc(reviews[0].text || '')}</div></div>`
      : `<div class="card"><b>Оцените ремонт</b>
         <div class="stars" id="stars">${[1, 2, 3, 4, 5].map((n) => `<button data-n="${n}" aria-label="${n}">★</button>`).join('')}</div>
         <textarea id="rev-text" placeholder="Что понравилось, что улучшить?"></textarea>
         <button class="btn block" id="rev-send">Отправить отзыв</button></div>`) : ''}
  `, (root) => {
    let rating = 0;
    qsa('#stars button', root).forEach((b) => {
      b.onclick = () => { rating = +b.dataset.n; qsa('#stars button', root).forEach((x) => x.classList.toggle('on', +x.dataset.n <= rating)); };
    });
    const send = qs('#rev-send', root);
    if (send) send.onclick = async () => {
      if (!rating) { toast('Поставьте оценку'); return; }
      try {
        await q(sb.from('reviews').insert({ order_id: o.id, rating, text: qs('#rev-text', root).value.trim() || null }));
        toast('Спасибо за отзыв!');
        clientOrderSheet(o.id);
      } catch (e) { fail(e); }
    };
    watchAi(o, () => clientOrderSheet(o.id));
  });
}

function deviceFields(prefix = '') {
  return `<label>Тип</label><select name="${prefix}type">${['Смартфон', 'Ноутбук', 'Планшет'].map((t) => opt(t, t)).join('')}</select>
    <label>Бренд</label><input name="${prefix}brand" placeholder="Apple, Samsung, Lenovo…">
    <label>Модель</label><input name="${prefix}model" placeholder="iPhone 13" >
    <label>Серийный номер / IMEI (необязательно)</label><input name="${prefix}serial_imei">`;
}

async function insertDevice(f, prefix, clientId) {
  const model = (f[`${prefix}model`] || '').trim();
  if (!model) throw new Error('Укажите модель устройства');
  const row = { type: f[`${prefix}type`], brand: (f[`${prefix}brand`] || '').trim() || null, model,
    serial_imei: (f[`${prefix}serial_imei`] || '').trim() || null };
  if (clientId) row.client_id = clientId;
  const d = await q(sb.from('devices').insert(row).select('id').single());
  return d.id;
}

const VIEWS = { client: {}, staff: {} };

VIEWS.client.orders = async (view) => {
  const list = await loadMyOrders();
  view.innerHTML = `<p class="muted small" style="margin:0 2px 4px">Здравствуйте, ${esc(S.me?.full_name?.split(' ')[0] || '')}! Здесь статусы ваших ремонтов.</p>${groupedOrders(list, false)}`;
  qsa('[data-order]', view).forEach((b) => { b.onclick = () => clientOrderSheet(b.dataset.order).catch(fail); });
  fab(() => go('book'), 'Записаться на ремонт');
};

VIEWS.client.book = async (view) => {
  const devices = await q(sb.from('devices').select('id, brand, model, type').order('id'));
  view.innerHTML = `<form id="book" class="card">
    <h2>Запись на ремонт</h2>
    <label>Устройство</label>
    <select name="device_id">${devices.map((d) => opt(d.id, `${d.brand || ''} ${d.model}`.trim())).join('')}${opt('new', '+ Новое устройство')}</select>
    <div id="new-dev" ${devices.length ? 'hidden' : ''}>${deviceFields('nd_')}</div>
    <label>Что случилось?</label><textarea name="description" placeholder="Например: разбит экран, полосы на дисплее" required></textarea>
    <label>Срочность</label><select name="urgency">${opt('Обычная', 'Обычная')}${opt('Срочная', 'Срочная (+ быстрее в очереди)')}</select>
    ${photoInput('book-photo', 'Фото поломки — ИИ сразу подскажет диагноз')}
    <div class="error" id="book-err"></div>
    <button class="btn block">Отправить заявку</button></form>`;
  const form = qs('#book', view);
  if (!devices.length) form.device_id.value = 'new';
  form.device_id.onchange = () => { qs('#new-dev', view).hidden = form.device_id.value !== 'new'; };
  bindPhotoPreview(view, 'book-photo');
  form.onsubmit = async (e) => {
    e.preventDefault();
    const btn = qs('button.btn', form);
    const f = Object.fromEntries(new FormData(form));
    try {
      if (!f.description.trim()) throw new Error('Опишите проблему');
      btn.disabled = true;
      btn.textContent = 'Отправляем…';
      const deviceId = f.device_id === 'new' ? await insertDevice(f, 'nd_') : f.device_id;
      const file = qs('#book-photo', view).files[0];
      const photo = file ? await uploadPhoto(file) : null;
      const o = await q(sb.from('orders').insert({ device_id: deviceId, description: f.description.trim(), urgency: f.urgency, photo_path: photo }).select('id, ai_status').single());
      toast(`Заявка ${o.id} принята!${o.ai_status === 'В очереди' ? ' ИИ готовит предварительный диагноз.' : ' Мастер скоро свяжется с вами.'}`, 4000);
      await go('orders');
      clientOrderSheet(o.id).catch(fail);
    } catch (ex) {
      qs('#book-err', view).textContent = ex.message;
      btn.disabled = false;
      btn.textContent = 'Отправить заявку';
    }
  };
};

VIEWS.client.devices = async (view) => {
  const list = await q(sb.from('devices').select('*').order('id'));
  view.innerHTML = list.length ? `<div class="list">${list.map((d) => `<div class="item"><div class="thumb">${I.device}</div>
      <div class="grow"><div class="t">${esc(`${d.brand || ''} ${d.model}`)}</div><div class="s">${esc(d.type)}${d.serial_imei ? ` · ${esc(d.serial_imei)}` : ''}</div></div></div>`).join('')}</div>`
    : '<div class="empty">Добавьте своё первое устройство</div>';
  fab(() => openSheet('Новое устройство', `<form id="dev">${deviceFields()}<div class="error" id="dev-err"></div><button class="btn block">Сохранить</button></form>`, (root) => {
    const form = qs('#dev', root);
    form.onsubmit = async (e) => {
      e.preventDefault();
      try { await insertDevice(Object.fromEntries(new FormData(form)), ''); closeSheet(); toast('Устройство добавлено'); go('devices'); } catch (ex) { qs('#dev-err', root).textContent = ex.message; }
    };
  }), 'Добавить устройство');
};

async function priceView(view, editable) {
  const list = await q(sb.from('services').select('*').order('id'));
  const types = [...new Set(list.map((s) => s.device_type))];
  view.innerHTML = types.map((t) => `<div class="group-title">${esc(t)}</div><div class="list">${list.filter((s) => s.device_type === t).map((s) => `
    <button class="item" data-svc="${esc(s.id)}" ${editable ? '' : 'disabled style="cursor:default"'}><div class="grow"><div class="t">${esc(s.name)}</div>
    <div class="s">≈ ${s.duration_hours} ч</div></div><div class="r">${money(s.price)}</div></button>`).join('')}</div>`).join('');
  if (!editable) return;
  qsa('[data-svc]', view).forEach((b) => {
    b.onclick = () => {
      const s = list.find((x) => x.id === b.dataset.svc);
      openSheet(s.name, `<form id="svc"><label>Цена, ₾</label><input name="price" type="number" min="1" step="1" value="${s.price}">
        <label>Срок, часов</label><input name="duration_hours" type="number" min="1" value="${s.duration_hours}">
        <button class="btn block">Сохранить</button></form>`, (root) => {
        qs('#svc', root).onsubmit = async (e) => {
          e.preventDefault();
          const f = Object.fromEntries(new FormData(e.target));
          try { await q(sb.from('services').update({ price: +f.price, duration_hours: +f.duration_hours }).eq('id', s.id)); closeSheet(); toast('Прайс обновлён'); go(S.tab, S.sub); } catch (ex) { fail(ex); }
        };
      });
    };
  });
}
VIEWS.client.price = (view) => priceView(view, false);

VIEWS.client.profile = async (view) => {
  const me = S.me;
  view.innerHTML = `<form id="prof" class="card">
    <h2>Мой профиль</h2>
    <label>Почта</label><input value="${esc(S.session.user.email)}" disabled>
    <label>Имя и фамилия</label><input name="full_name" value="${esc(me.full_name)}">
    <label>Телефон</label><input name="phone" type="tel" value="${esc(me.phone)}">
    <label>Адрес</label><input name="address" value="${esc(me.address)}">
    <button class="btn block">Сохранить</button></form>
    <button class="btn block danger" id="logout">Выйти из аккаунта</button>`;
  qs('#prof', view).onsubmit = async (e) => {
    e.preventDefault();
    const f = Object.fromEntries(new FormData(e.target));
    try {
      S.me = await q(sb.from('clients').update({ full_name: f.full_name.trim(), phone: f.phone.trim(), address: f.address.trim() || null }).eq('id', me.id).select().single());
      toast('Сохранено');
    } catch (ex) { fail(ex); }
  };
  qs('#logout', view).onclick = () => sb.auth.signOut();
};

// ---------- СОТРУДНИКИ ----------
let refs = null;
async function loadRefs(force = false) {
  if (refs && !force) return refs;
  const [services, employees, clients] = await Promise.all([
    q(sb.from('services').select('id, name, price, device_type').order('id')),
    q(sb.from('employees').select('id, full_name, position, specialization, active').order('id')),
    q(sb.from('clients').select('id, full_name, phone').order('full_name')),
  ]);
  refs = { services, employees, clients, masters: employees.filter((e) => e.position === 'Мастер' && e.active),
    couriers: employees.filter((e) => e.position === 'Курьер' && e.active) };
  return refs;
}

VIEWS.staff.orders = async (view) => {
  const list = await q(sb.from('orders').select(ORDER_SELECT).order('received_at', { ascending: false }).order('id', { ascending: false }));
  view.innerHTML = `<div class="search">${I.search}<input id="find" type="search" placeholder="Номер, клиент, устройство, проблема"></div><div id="ol"></div>`;
  const draw = (term) => {
    const t = term.trim().toLowerCase();
    const f = t ? list.filter((o) => [o.id, o.description, o.clients?.full_name, o.clients?.phone, o.devices?.model, o.devices?.brand]
      .some((v) => String(v || '').toLowerCase().includes(t))) : list;
    qs('#ol', view).innerHTML = groupedOrders(f, true);
    qsa('[data-order]', view).forEach((b) => { b.onclick = () => staffOrderSheet(b.dataset.order).catch(fail); });
  };
  qs('#find', view).oninput = (e) => draw(e.target.value);
  draw('');
  fab(() => newOrderSheet().catch(fail), 'Новый заказ');
};

async function staffOrderSheet(id) {
  const [o, r] = await Promise.all([q(sb.from('orders').select(ORDER_SELECT).eq('id', id).single()), loadRefs()]);
  const img = await photoUrl(o.photo_path);
  const next = { 'Принят': ['Диагностика', 'Начать диагностику'], 'Диагностика': ['Ремонт', 'Взять в ремонт'], 'Ремонт': ['Готов', 'Готово'], 'Готов': ['Выдан', 'Выдать клиенту'] }[o.status];
  const phone = o.clients?.phone?.replace(/[^\d+]/g, '');
  openSheet(`Заказ ${o.id}`, `
    <div class="card">
      <div class="spread"><b>${esc(o.description)}</b>${badge(o.status)}</div>
      <div class="small muted" style="margin-top:6px">Принят ${date(o.received_at)}${o.ready_date ? ` · готов ${date(o.ready_date)}` : ''}</div>
      ${next ? `<button class="btn block ok" id="next">${next[1]} →</button>` : ''}
    </div>
    ${o.discount_status === 'На согласовании' ? '<div class="card" style="color:var(--warn)"><b>Скидка ждёт согласования директора</b> — запрос отправлен в Telegram.</div>' : ''}
    ${o.discount_status === 'Отклонено' ? '<div class="card" style="color:var(--bad)"><b>Директор отклонил скидку</b></div>' : ''}
    ${aiBox(o)}
    <div class="card"><dl class="kv">
      <dt>Клиент</dt><dd>${esc(o.clients?.full_name)}<div class="row small" style="margin-top:2px">
        ${phone ? `<a href="tel:${esc(phone)}">Позвонить</a><a href="sms:${esc(phone)}">SMS</a>` : ''}
        ${o.clients?.email ? `<a href="mailto:${esc(o.clients.email)}">Почта</a>` : ''}</div></dd>
      <dt>Устройство</dt><dd>${esc(`${o.devices?.brand || ''} ${o.devices?.model || ''}`)}${o.devices?.serial_imei ? `<div class="small muted">${esc(o.devices.serial_imei)}</div>` : ''}</dd>
      <dt>Итого</dt><dd><b>${money(o.total)}</b></dd>
    </dl></div>
    <form id="ord" class="card">
      <h3>Работа по заказу</h3>
      <label>Статус</label><select name="status">${STATUSES.map((s) => opt(s, s, o.status)).join('')}</select>
      <label>Услуга (цена подставится из прайса)</label><select name="service_id">${opt('', '— не выбрана —', o.service_id)}${r.services.map((s) => opt(s.id, `${s.name} — ${money(s.price)}`, o.service_id)).join('')}</select>
      <label>Мастер</label><select name="master_id">${opt('', '— не назначен —', o.master_id)}${r.masters.map((m) => opt(m.id, `${m.full_name} (${m.specialization})`, o.master_id)).join('')}</select>
      <div class="row"><div style="flex:1"><label>Скидка, %</label><input name="discount" type="number" min="0" max="100" value="${o.discount}"></div>
      <div style="flex:1"><label>Срочность</label><select name="urgency">${opt('Обычная', 'Обычная', o.urgency)}${opt('Срочная', 'Срочная', o.urgency)}</select></div></div>
      <p class="small muted">Скидка больше 10% уходит директору на согласование.</p>
      ${photoInput('ord-photo', o.photo_path ? 'Заменить фото поломки' : 'Фото поломки')}
      <button class="btn block">Сохранить</button>
    </form>
    ${img ? `<img class="photo-prev" src="${esc(img)}" alt="Фото поломки">` : ''}
    <div class="card"><h3>Автоматизации</h3><div class="row" style="margin-top:10px">
      <button class="btn sm ghost" id="ai-run" ${o.photo_path ? '' : 'disabled'}>🤖 Диагноз ИИ</button>
      <button class="btn sm ghost" id="courier">🚚 Вызвать курьера</button></div>
      ${o.photo_path ? '' : '<p class="small muted">Для диагноза ИИ добавьте фото поломки.</p>'}</div>
    <div class="card qr"><img src="${qrImg(o.id)}" alt="QR-код заказа"><div class="small muted">Наклейка на устройство: ${esc(o.id)}</div></div>
    ${S.role === 'Директор' ? '<button class="btn block danger" id="del">Удалить заказ</button>' : ''}
  `, (root) => {
    const reopen = () => { staffOrderSheet(o.id).catch(fail); go('orders'); };
    bindPhotoPreview(root, 'ord-photo');
    qs('#next', root)?.addEventListener('click', async () => {
      try { await q(sb.from('orders').update({ status: next[0] }).eq('id', o.id)); toast(`Статус: ${next[0]}`); reopen(); } catch (e) { fail(e); }
    });
    qs('#ord', root).onsubmit = async (e) => {
      e.preventDefault();
      const f = Object.fromEntries(new FormData(e.target));
      const upd = { status: f.status, service_id: f.service_id || null, master_id: f.master_id || null,
        discount: Math.max(0, Math.min(100, +f.discount || 0)), urgency: f.urgency };
      try {
        const file = qs('#ord-photo', root).files[0];
        if (file) { upd.photo_path = await uploadPhoto(file); upd.ai_diagnosis = null; upd.ai_category = null; upd.ai_service_id = null; }
        await q(sb.from('orders').update(upd).eq('id', o.id));
        toast('Сохранено');
        reopen();
      } catch (ex) { fail(ex); }
    };
    qs('#ai-run', root).onclick = async () => {
      try {
        await q(sb.from('orders').update({ ai_status: 'В очереди' }).eq('id', o.id));
        await q(sb.rpc('run_flow', { p_flow: 'F02', p_record_id: o.id }));
        toast('Запрос отправлен ИИ');
        reopen();
      } catch (e) { fail(e); }
    };
    qs('#courier', root).onclick = async () => {
      try { await q(sb.rpc('run_flow', { p_flow: 'F09', p_record_id: o.id })); toast('Курьер получит задание в Telegram'); } catch (e) { fail(e); }
    };
    qs('#del', root)?.addEventListener('click', async () => {
      if (!confirm(`Удалить заказ ${o.id}?`)) return;
      try { await q(sb.from('orders').delete().eq('id', o.id)); closeSheet(); toast('Заказ удалён'); go('orders'); } catch (e) { fail(e); }
    });
    watchAi(o, () => staffOrderSheet(o.id).catch(fail));
  });
}

async function newOrderSheet() {
  const r = await loadRefs(true);
  openSheet('Новый заказ', `<form id="no">
    <label>Клиент</label><select name="client_id" required>${opt('', '— выберите —')}${r.clients.map((c) => opt(c.id, `${c.full_name} · ${c.phone || ''}`)).join('')}</select>
    <label>Устройство</label><select name="device_id" disabled><option>Сначала выберите клиента</option></select>
    <div id="no-dev" hidden>${deviceFields('nd_')}</div>
    <label>Проблема</label><textarea name="description" required></textarea>
    <label>Услуга</label><select name="service_id">${opt('', '— после диагностики —')}${r.services.map((s) => opt(s.id, `${s.name} — ${money(s.price)}`)).join('')}</select>
    <label>Мастер</label><select name="master_id">${opt('', '— назначит система —')}${r.masters.map((m) => opt(m.id, `${m.full_name} (${m.specialization})`)).join('')}</select>
    <label>Срочность</label><select name="urgency">${opt('Обычная', 'Обычная')}${opt('Срочная', 'Срочная')}</select>
    ${photoInput('no-photo', 'Фото поломки')}
    <div class="error" id="no-err"></div>
    <button class="btn block">Создать заказ</button></form>`, (root) => {
    const form = qs('#no', root);
    bindPhotoPreview(root, 'no-photo');
    form.client_id.onchange = async () => {
      const devs = form.client_id.value ? await q(sb.from('devices').select('id, brand, model').eq('client_id', form.client_id.value)) : [];
      form.device_id.disabled = !form.client_id.value;
      form.device_id.innerHTML = devs.map((d) => opt(d.id, `${d.brand || ''} ${d.model}`.trim())).join('') + opt('new', '+ Новое устройство');
      qs('#no-dev', root).hidden = devs.length > 0;
      if (!devs.length) form.device_id.value = 'new';
    };
    form.device_id.onchange = () => { qs('#no-dev', root).hidden = form.device_id.value !== 'new'; };
    form.onsubmit = async (e) => {
      e.preventDefault();
      const f = Object.fromEntries(new FormData(form));
      const btn = qs('button.btn', form);
      try {
        if (!f.client_id) throw new Error('Выберите клиента');
        if (!f.description.trim()) throw new Error('Опишите проблему');
        btn.disabled = true;
        const deviceId = f.device_id === 'new' ? await insertDevice(f, 'nd_', f.client_id) : f.device_id;
        const file = qs('#no-photo', root).files[0];
        const photo = file ? await uploadPhoto(file) : null;
        const o = await q(sb.from('orders').insert({ client_id: f.client_id, device_id: deviceId, description: f.description.trim(),
          service_id: f.service_id || null, master_id: f.master_id || null, urgency: f.urgency, photo_path: photo }).select('id').single());
        toast(`Заказ ${o.id} создан`);
        await go('orders');
        staffOrderSheet(o.id).catch(fail);
      } catch (ex) { qs('#no-err', root).textContent = ex.message; btn.disabled = false; }
    };
  });
}

// ---------- QR-сканер ----------
function openScanner() {
  openSheet('Сканировать QR-код', `<video class="scan-video" playsinline muted></video>
    <p class="small muted">Наведите камеру на наклейку заказа.</p>
    <form id="manual" class="row"><input name="id" placeholder="или введите номер: R004" style="flex:1"><button class="btn">Найти</button></form>`, async (root) => {
    const findOrder = async (raw) => {
      const id = raw.trim().toUpperCase();
      const { data } = await sb.from('orders').select('id').eq('id', id).maybeSingle();
      if (!data) { toast(`Заказ ${id} не найден`); return false; }
      closeSheet();
      staffOrderSheet(data.id).catch(fail);
      return true;
    };
    qs('#manual', root).onsubmit = (e) => { e.preventDefault(); findOrder(e.target.id.value); };
    const video = qs('video', root);
    let stream;
    let stop = false;
    S.stopScan = () => { stop = true; stream?.getTracks().forEach((t) => t.stop()); S.stopScan = null; };
    try {
      stream = await navigator.mediaDevices.getUserMedia({ video: { facingMode: 'environment' }, audio: false });
      video.srcObject = stream;
      await video.play();
    } catch {
      video.replaceWith(Object.assign(document.createElement('p'), { className: 'error', textContent: 'Нет доступа к камере. Разрешите камеру в настройках браузера или введите номер вручную.' }));
      return;
    }
    const canvas = document.createElement('canvas');
    const ctx = canvas.getContext('2d', { willReadFrequently: true });
    const tick = async () => {
      if (stop) return;
      if (video.readyState === video.HAVE_ENOUGH_DATA) {
        canvas.width = video.videoWidth;
        canvas.height = video.videoHeight;
        ctx.drawImage(video, 0, 0);
        const code = window.jsQR(ctx.getImageData(0, 0, canvas.width, canvas.height).data, canvas.width, canvas.height);
        if (code?.data) {
          if (navigator.vibrate) navigator.vibrate(60);
          if (await findOrder(code.data)) return;
        }
      }
      requestAnimationFrame(tick);
    };
    tick();
  });
}

// ---------- Карта выездов ----------
VIEWS.staff.map = async (view) => {
  const visits = await q(sb.from('visits').select('*, orders(id, description, clients(full_name, phone)), courier:employees(full_name)')
    .order('visit_date', { ascending: false }));
  view.innerHTML = `<div id="map"></div>
    <div class="group-title">Выезды курьера <span class="n">${visits.length}</span></div>
    <div class="list">${visits.map((v) => `<button class="item" data-visit="${esc(v.id)}"><div class="grow">
      <div class="t">${esc(v.kind)} · ${esc(v.address)}</div><div class="s">${esc(v.id)} · заказ ${esc(v.order_id)} · ${date(v.visit_date)}</div></div>${badge(v.status)}</button>`).join('')}</div>`;
  const map = window.L.map('map').setView([41.7151, 44.7871], 12);
  window.L.tileLayer('https://{s}.tile.openstreetmap.org/{z}/{x}/{y}.png', { maxZoom: 19, attribution: '© OpenStreetMap' }).addTo(map);
  const colors = { 'Запланирован': '#f59e0b', 'В пути': '#2563eb', 'Выполнен': '#16a34a' };
  const markers = {};
  visits.filter((v) => v.lat && v.lng).forEach((v) => {
    markers[v.id] = window.L.circleMarker([v.lat, v.lng], { radius: 11, color: '#fff', weight: 2, fillColor: colors[v.status], fillOpacity: 0.95 })
      .addTo(map).bindPopup(`<b>${esc(v.kind)}</b> — ${esc(v.address)}<br>${esc(v.orders?.clients?.full_name || '')}<br>
        <button class="btn sm" data-open-visit="${esc(v.id)}" style="margin-top:8px">Открыть</button>`);
  });
  map.on('popupopen', (e) => {
    const b = e.popup.getElement().querySelector('[data-open-visit]');
    if (b) b.onclick = () => visitSheet(visits.find((x) => x.id === b.dataset.openVisit));
  });
  map.locate({ setView: false });
  map.on('locationfound', (e) => window.L.circleMarker(e.latlng, { radius: 8, color: '#fff', weight: 3, fillColor: '#3b82f6', fillOpacity: 1 }).addTo(map).bindPopup('Вы здесь'));
  setTimeout(() => map.invalidateSize(), 200);
  qsa('[data-visit]', view).forEach((b) => {
    b.onclick = () => {
      const v = visits.find((x) => x.id === b.dataset.visit);
      if (markers[v.id]) { map.setView([v.lat, v.lng], 15); markers[v.id].openPopup(); window.scrollTo({ top: 0, behavior: 'smooth' }); } else visitSheet(v);
    };
  });
};

function visitSheet(v) {
  const phone = v.orders?.clients?.phone?.replace(/[^\d+]/g, '');
  openSheet(`Выезд ${v.id}`, `<div class="card"><dl class="kv">
    <dt>Задача</dt><dd>${esc(v.kind)}</dd><dt>Адрес</dt><dd>${esc(v.address)}</dd>
    <dt>Клиент</dt><dd>${esc(v.orders?.clients?.full_name || '')}${phone ? ` · <a href="tel:${esc(phone)}">позвонить</a>` : ''}</dd>
    <dt>Заказ</dt><dd>${esc(v.order_id)} — ${esc(v.orders?.description || '')}</dd>
    <dt>Дата</dt><dd>${date(v.visit_date)}</dd><dt>Статус</dt><dd>${badge(v.status)}</dd>
    ${v.gps_lat ? `<dt>Отметка GPS</dt><dd>${v.gps_lat}, ${v.gps_lng}<div class="small muted">${dateTime(v.done_at)}</div></dd>` : ''}
    </dl></div>
    ${v.lat ? `<a class="btn block plain" target="_blank" rel="noopener" href="https://maps.apple.com/?daddr=${v.lat},${v.lng}">Маршрут в Картах</a>` : ''}
    ${v.status === 'Запланирован' ? '<button class="btn block ghost" id="go-way">Выехал (в пути)</button>' : ''}
    ${v.status !== 'Выполнен' ? '<button class="btn block ok" id="here">📍 Я на месте</button>' : ''}`, (root) => {
    qs('#go-way', root)?.addEventListener('click', async () => {
      try { await q(sb.from('visits').update({ status: 'В пути' }).eq('id', v.id)); closeSheet(); toast('Статус: в пути'); go('map'); } catch (e) { fail(e); }
    });
    qs('#here', root)?.addEventListener('click', (ev) => {
      ev.target.disabled = true;
      ev.target.textContent = 'Определяем местоположение…';
      navigator.geolocation.getCurrentPosition(async (pos) => {
        try {
          await q(sb.from('visits').update({ status: 'Выполнен', gps_lat: +pos.coords.latitude.toFixed(6), gps_lng: +pos.coords.longitude.toFixed(6), done_at: new Date().toISOString() }).eq('id', v.id));
          closeSheet();
          toast('Отмечено: выезд выполнен');
          go('map');
        } catch (e) { fail(e); }
      }, () => { toast('Разрешите доступ к геопозиции'); ev.target.disabled = false; ev.target.textContent = '📍 Я на месте'; }, { enableHighAccuracy: true, timeout: 15000 });
    });
  });
}

// ---------- Склад ----------
VIEWS.staff.stock = async (view) => {
  const parts = await q(sb.from('parts').select('*').order('id'));
  const low = parts.filter((p) => p.need_order);
  view.innerHTML = `${low.length ? `<div class="card" style="color:var(--warn)"><b>Нужно заказать: ${low.length}</b> — ${low.map((p) => esc(p.name)).join(', ')}</div>` : ''}
    <div class="list">${parts.map((p) => `<div class="item" style="cursor:default"><div class="grow">
      <div class="t">${esc(p.name)}</div><div class="s">${esc(p.id)} · ${esc(p.for_model || '')} · мин. ${p.min_qty} · ${money(p.purchase_price)}</div></div>
      <div class="row"><button class="btn sm plain" data-dec="${esc(p.id)}" aria-label="Меньше">−</button>
      <b style="min-width:28px;text-align:center;${p.need_order ? 'color:var(--bad)' : ''}">${p.qty}</b>
      <button class="btn sm plain" data-inc="${esc(p.id)}" aria-label="Больше">+</button></div></div>`).join('')}</div>
    <button class="btn block ghost" id="invoice">🤖 Распознать накладную по фото</button>`;
  const change = async (id, d) => {
    const p = parts.find((x) => x.id === id);
    const qty = Math.max(0, p.qty + d);
    try { await q(sb.from('parts').update({ qty }).eq('id', id)); go('stock'); } catch (e) { fail(e); }
  };
  qsa('[data-dec]', view).forEach((b) => { b.onclick = () => change(b.dataset.dec, -1); });
  qsa('[data-inc]', view).forEach((b) => { b.onclick = () => change(b.dataset.inc, 1); });
  qs('#invoice', view).onclick = () => openSheet('Накладная поставщика', `<p class="muted">Сфотографируйте накладную — ИИ распознает запчасти и количество и добавит их на склад.</p>
    ${photoInput('inv-photo', 'Фото накладной')}<button class="btn block" id="inv-send">Отправить ИИ</button>`, (root) => {
    bindPhotoPreview(root, 'inv-photo');
    qs('#inv-send', root).onclick = async () => {
      const file = qs('#inv-photo', root).files[0];
      if (!file) { toast('Добавьте фото'); return; }
      try { const path = await uploadPhoto(file); await q(sb.rpc('run_flow', { p_flow: 'F11', p_record_id: path })); closeSheet(); toast('Накладная отправлена ИИ — склад обновится через минуту', 4000); } catch (e) { fail(e); }
    };
  });
  fab(() => openSheet('Новая запчасть', `<form id="np"><label>Название</label><input name="name" required>
    <label>Для модели</label><input name="for_model"><div class="row"><div style="flex:1"><label>Количество</label><input name="qty" type="number" min="0" value="0"></div>
    <div style="flex:1"><label>Мин. остаток</label><input name="min_qty" type="number" min="0" value="1"></div></div>
    <label>Цена закупки, ₾</label><input name="purchase_price" type="number" min="0" step="0.01"><button class="btn block">Добавить</button></form>`, (root) => {
    qs('#np', root).onsubmit = async (e) => {
      e.preventDefault();
      const f = Object.fromEntries(new FormData(e.target));
      if (!f.name.trim()) return;
      try { await q(sb.from('parts').insert({ name: f.name.trim(), for_model: f.for_model.trim() || null, qty: +f.qty, min_qty: +f.min_qty, purchase_price: f.purchase_price ? +f.purchase_price : null })); closeSheet(); toast('Запчасть добавлена'); go('stock'); } catch (ex) { fail(ex); }
    };
  }), 'Добавить запчасть');
};

// ---------- Аналитика ----------
const charts = [];
VIEWS.staff.stats = async (view) => {
  const [byStatus, byMaster, reviews, insight] = await Promise.all([
    q(sb.from('v_orders_by_status').select('*')),
    q(sb.from('v_orders_by_master').select('*')),
    q(sb.from('reviews').select('rating')),
    q(sb.from('flow_log').select('details, created_at').eq('flow', 'F14').eq('status', 'Успех').order('created_at', { ascending: false }).limit(1)),
  ]);
  const total = byStatus.reduce((a, r) => a + r.orders, 0);
  const revenue = byStatus.find((r) => r.status === 'Выдан')?.revenue || 0;
  const active = byStatus.filter((r) => r.status !== 'Выдан').reduce((a, r) => a + r.orders, 0);
  const avg = reviews.length ? (reviews.reduce((a, r) => a + r.rating, 0) / reviews.length).toFixed(1) : '—';
  view.innerHTML = `<div class="kpis">
      <div class="kpi"><div class="v">${money(revenue)}</div><div class="l">Выручка (выдано)</div></div>
      <div class="kpi"><div class="v">${total}</div><div class="l">Всего заказов</div></div>
      <div class="kpi"><div class="v">${active}</div><div class="l">В работе</div></div>
      <div class="kpi"><div class="v">${avg} ★</div><div class="l">Средняя оценка</div></div></div>
    ${insight[0] ? `<div class="ai-box"><div class="h">🤖 Выводы ИИ за неделю</div><div style="white-space:pre-line">${esc(insight[0].details)}</div><div class="small muted" style="margin-top:6px">${dateTime(insight[0].created_at)}</div></div>` : ''}
    <div class="card"><h3>Статусы заказов</h3><div class="chart-box"><canvas id="c1"></canvas></div></div>
    <div class="card"><h3>Заказы по мастерам</h3><div class="chart-box"><canvas id="c2"></canvas></div></div>`;
  charts.splice(0).forEach((c) => c.destroy());
  const css = getComputedStyle(document.documentElement);
  const text = css.getPropertyValue('--muted').trim();
  const stColor = { 'Принят': '#ef4444', 'Диагностика': '#8b5cf6', 'Ремонт': '#2563eb', 'Готов': '#f59e0b', 'Выдан': '#16a34a' };
  const ordered = STATUSES.map((s) => byStatus.find((r) => r.status === s)).filter(Boolean);
  charts.push(new window.Chart(qs('#c1', view), {
    type: 'doughnut',
    data: { labels: ordered.map((r) => r.status), datasets: [{ data: ordered.map((r) => r.orders), backgroundColor: ordered.map((r) => stColor[r.status]), borderWidth: 2 }] },
    options: { maintainAspectRatio: false, plugins: { legend: { position: 'right', labels: { color: text } } } },
  }));
  charts.push(new window.Chart(qs('#c2', view), {
    type: 'bar',
    data: { labels: byMaster.map((r) => (r.master === 'Не назначен' ? 'Не назначен' : r.master.split(' ')[0])), datasets: [{ label: 'Заказов', data: byMaster.map((r) => r.orders), backgroundColor: '#2563eb', borderRadius: 6 }] },
    options: { maintainAspectRatio: false, plugins: { legend: { display: false } }, scales: { y: { ticks: { precision: 0, color: text } }, x: { ticks: { color: text } } } },
  }));
};

// ---------- «Ещё» и вложенные разделы ----------
const SUB_TITLES = { clients: 'Клиенты', devices: 'Устройства', reviews: 'Отзывы', employees: 'Сотрудники', price: 'Прайс', log: 'Журнал автоматизаций', hooks: 'Подключение flow', me: 'Профиль' };
const SUBS = {};

VIEWS.staff.more = async (view) => {
  const items = [['clients', '👥', 'Клиенты'], ['devices', '📱', 'Устройства'], ['reviews', '⭐', 'Отзывы'], ['employees', '🧑‍🔧', 'Сотрудники'],
    ['price', '🏷️', 'Прайс'], ['log', '⚙️', 'Журнал автоматизаций']];
  if (S.role === 'Директор') items.push(['hooks', '🔗', 'Подключение flow (Make)']);
  items.push(['me', '👤', 'Профиль и выход']);
  view.innerHTML = `<div class="list">${items.map(([id, ic, t]) => `<button class="item" data-sub="${id}"><div class="thumb" style="font-size:22px">${ic}</div><div class="grow"><div class="t">${t}</div></div></button>`).join('')}</div>`;
  qsa('[data-sub]', view).forEach((b) => { b.onclick = () => go('more', b.dataset.sub); });
};

SUBS.clients = async (view) => {
  const list = await q(sb.from('clients').select('*, devices(id), orders(id)').order('full_name'));
  view.innerHTML = `<div class="search">${I.search}<input id="find" type="search" placeholder="Имя, телефон, почта"></div><div class="list" id="cl"></div>`;
  const draw = (t) => {
    const f = list.filter((c) => !t || [c.full_name, c.phone, c.email, c.company].some((v) => String(v || '').toLowerCase().includes(t.toLowerCase())));
    qs('#cl', view).innerHTML = f.map((c) => `<button class="item" data-c="${esc(c.id)}"><div class="thumb">${I.user}</div><div class="grow">
      <div class="t">${esc(c.full_name)}${c.company ? ` · ${esc(c.company)}` : ''}</div><div class="s">${esc(c.phone || '')} · ${esc(c.email || '')}</div></div>
      <div class="small muted">${c.orders.length} зак.</div></button>`).join('') || '<div class="empty">Никого не нашли</div>';
    qsa('[data-c]', view).forEach((b) => {
      b.onclick = () => {
        const c = list.find((x) => x.id === b.dataset.c);
        const ph = c.phone?.replace(/[^\d+]/g, '');
        openSheet(c.full_name, `<div class="card"><dl class="kv"><dt>ID</dt><dd>${esc(c.id)}</dd><dt>Телефон</dt><dd>${esc(c.phone || '—')}</dd>
          <dt>Почта</dt><dd>${esc(c.email || '—')}</dd><dt>Адрес</dt><dd>${esc(c.address || '—')}</dd><dt>Тип</dt><dd>${esc(c.client_type)}${c.company ? `, ${esc(c.company)}` : ''}</dd>
          <dt>С нами с</dt><dd>${date(c.registered_at)}</dd><dt>Аккаунт</dt><dd>${c.user_id ? 'зарегистрирован в приложении' : 'нет (заведён сотрудником)'}</dd></dl></div>
          <div class="row">${ph ? `<a class="btn sm ghost" href="tel:${esc(ph)}">Позвонить</a><a class="btn sm ghost" href="sms:${esc(ph)}">SMS</a>` : ''}
          ${c.email ? `<a class="btn sm ghost" href="mailto:${esc(c.email)}">Написать</a>` : ''}</div>`);
      };
    });
  };
  qs('#find', view).oninput = (e) => draw(e.target.value);
  draw('');
  fab(() => openSheet('Новый клиент', `<form id="nc"><label>Имя и фамилия</label><input name="full_name" required><label>Телефон</label><input name="phone" type="tel">
    <label>Почта</label><input name="email" type="email"><label>Адрес</label><input name="address">
    <label>Тип</label><select name="client_type">${opt('Частный', 'Частный')}${opt('Корпоративный', 'Корпоративный')}</select><label>Компания</label><input name="company">
    <button class="btn block">Добавить</button></form>`, (root) => {
    qs('#nc', root).onsubmit = async (e) => {
      e.preventDefault();
      const f = Object.fromEntries(new FormData(e.target));
      if (!f.full_name.trim()) return;
      try {
        await q(sb.from('clients').insert({ full_name: f.full_name.trim(), phone: f.phone.trim() || null, email: f.email.trim() || null,
          address: f.address.trim() || null, client_type: f.client_type, company: f.company.trim() || null }));
        refs = null; closeSheet(); toast('Клиент добавлен'); go('more', 'clients');
      } catch (ex) { fail(ex); }
    };
  }), 'Новый клиент');
};

SUBS.devices = async (view) => {
  const list = await q(sb.from('devices').select('*, clients(full_name)').order('id'));
  view.innerHTML = `<div class="list">${list.map((d) => `<div class="item" style="cursor:default"><div class="thumb">${I.device}</div><div class="grow">
    <div class="t">${esc(`${d.brand || ''} ${d.model}`)}</div><div class="s">${esc(d.id)} · ${esc(d.type)} · ${esc(d.clients?.full_name || '')}${d.serial_imei ? ` · ${esc(d.serial_imei)}` : ''}</div></div></div>`).join('')}</div>`;
};

SUBS.reviews = async (view) => {
  const list = await q(sb.from('reviews').select('*, orders(id, clients(full_name))').order('created_at', { ascending: false }));
  const mood = { 'Позитивный': '😊', 'Нейтральный': '😐', 'Негативный': '😡' };
  view.innerHTML = list.length ? `<div class="list">${list.map((r) => `<div class="card" style="margin:0"><div class="spread"><b>${'★'.repeat(r.rating)}<span class="muted">${'★'.repeat(5 - r.rating)}</span></b>
    <span class="small muted">${date(r.created_at)}</span></div><div style="margin:6px 0">${esc(r.text || '')}</div>
    <div class="small muted">${esc(r.orders?.clients?.full_name || '')} · заказ ${esc(r.order_id)}${r.ai_sentiment ? ` · ИИ: ${mood[r.ai_sentiment] || ''} ${esc(r.ai_sentiment)}` : ''}</div></div>`).join('')}</div>`
    : '<div class="empty">Отзывов пока нет</div>';
};

SUBS.employees = async (view) => {
  const list = await q(sb.from('employees').select('*').order('id'));
  const director = S.role === 'Директор';
  view.innerHTML = STAFF.map((p) => {
    const items = list.filter((e) => e.position === p);
    return items.length ? `<div class="group-title">${p} <span class="n">${items.length}</span></div><div class="list">${items.map((e) => `
      <button class="item" data-e="${esc(e.id)}" ${director ? '' : 'style="cursor:default"'}><div class="thumb">${I.user}</div><div class="grow">
      <div class="t">${esc(e.full_name)}${e.active ? '' : ' <span class="muted">(не работает)</span>'}</div>
      <div class="s">${esc(e.id)}${e.specialization && e.specialization !== '—' ? ` · ${esc(e.specialization)}` : ''} · ${esc(e.email || '')}</div></div>
      <div class="small muted">${money(e.hourly_rate)}/ч</div></button>`).join('')}</div>` : '';
  }).join('');
  if (!director) return;
  qsa('[data-e]', view).forEach((b) => {
    b.onclick = () => {
      const e = list.find((x) => x.id === b.dataset.e);
      openSheet(e.full_name, `<form id="emp"><label>Почта для входа в приложение</label><input name="email" type="email" value="${esc(e.email || '')}">
        <p class="small muted">Сотрудник регистрируется в приложении на эту почту и сразу получает рабочую версию.</p>
        <label>Ставка в час, ₾</label><input name="hourly_rate" type="number" min="0" value="${e.hourly_rate ?? ''}">
        <label>Статус</label><select name="active">${opt('true', 'Работает', String(e.active))}${opt('false', 'Не работает (доступ закрыт)', String(e.active))}</select>
        <button class="btn block">Сохранить</button></form>`, (root) => {
        qs('#emp', root).onsubmit = async (ev) => {
          ev.preventDefault();
          const f = Object.fromEntries(new FormData(ev.target));
          try { await q(sb.from('employees').update({ email: f.email.trim().toLowerCase() || null, hourly_rate: f.hourly_rate ? +f.hourly_rate : null, active: f.active === 'true' }).eq('id', e.id)); closeSheet(); toast('Сохранено'); go('more', 'employees'); } catch (ex) { fail(ex); }
        };
      });
    };
  });
};

SUBS.price = (view) => priceView(view, true);

SUBS.log = async (view) => {
  const [log, hooks] = await Promise.all([
    q(sb.from('flow_log').select('*').order('created_at', { ascending: false }).limit(100)),
    q(sb.from('flow_hooks').select('flow, title').order('flow')).catch(() => []),
  ]);
  const title = Object.fromEntries(hooks.map((h) => [h.flow, h.title]));
  const cls = { 'Успех': 'log-ok', 'Ошибка': 'log-bad', 'Запущен': 'log-run' };
  view.innerHTML = log.length ? `<div class="list">${log.map((l) => `<div class="card" style="margin:0"><div class="spread">
    <b>${esc(l.flow)}${title[l.flow] ? ` · ${esc(title[l.flow])}` : ''}</b><span class="small ${cls[l.status]}">${esc(l.status)}</span></div>
    <div class="small muted">${dateTime(l.created_at)}${l.record_id ? ` · ${esc(l.record_id)}` : ''}</div>
    ${l.details ? `<div class="small" style="margin-top:4px;white-space:pre-line">${esc(l.details)}</div>` : ''}</div>`).join('')}</div>`
    : '<div class="empty">Автоматизации ещё не запускались</div>';
};

SUBS.hooks = async (view) => {
  const hooks = await q(sb.from('flow_hooks').select('*').order('flow'));
  view.innerHTML = `<p class="small muted" style="margin:0 2px 10px">Вставьте адрес webhook из сценария Make. Пустой адрес — flow выключен. Адреса видит только директор.</p>
    <div class="list">${hooks.map((h) => `<form class="card" style="margin:0" data-h="${esc(h.flow)}">
      <div class="spread"><b>${esc(h.flow)} · ${esc(h.title)}</b><label style="margin:0" class="row small"><input type="checkbox" name="enabled" ${h.enabled ? 'checked' : ''} style="width:auto"> вкл</label></div>
      <div class="row" style="margin-top:8px"><input name="url" placeholder="https://hook.eu2.make.com/…" value="${esc(h.url || '')}" style="flex:1"><button class="btn sm">OK</button></div></form>`).join('')}</div>`;
  qsa('[data-h]', view).forEach((form) => {
    form.onsubmit = async (e) => {
      e.preventDefault();
      try { await q(sb.from('flow_hooks').update({ url: form.url.value.trim() || null, enabled: form.enabled.checked }).eq('flow', form.dataset.h)); toast(`${form.dataset.h} сохранён`); } catch (ex) { fail(ex); }
    };
  });
};

SUBS.me = async (view) => {
  view.innerHTML = `<div class="card"><dl class="kv"><dt>Почта</dt><dd>${esc(S.session.user.email)}</dd><dt>Роль</dt><dd>${esc(S.role)}</dd></dl></div>
    <button class="btn block danger" id="logout">Выйти из аккаунта</button>`;
  qs('#logout', view).onclick = () => sb.auth.signOut();
};

// ---------- Запуск ----------
async function start() {
  const { data: { session } } = await sb.auth.getSession();
  S.session = session;
  closeSheet();
  document.querySelector('.fab')?.remove();
  if (!session) { renderAuth('login'); return; }
  try {
    S.role = await q(sb.rpc('my_role'));
    if (S.role === 'Новый') { renderRegister(); return; }
    S.me = S.role === 'Клиент' ? await q(sb.from('clients').select('*').eq('user_id', session.user.id).single()) : null;
    refs = null;
    renderShell();
    go(S.role === 'Курьер' ? 'map' : 'orders');
  } catch (e) {
    fail(e);
    $app.innerHTML = `<div class="auth"><div class="auth-card"><div class="logo">Fix<span>Point</span></div>
      <p class="sub">Не удалось подключиться к серверу.</p><button class="btn block" id="again">Повторить</button>
      <button class="btn block plain" id="out">Выйти</button></div></div>`;
    qs('#again').onclick = start;
    qs('#out').onclick = () => sb.auth.signOut();
  }
}

if (!CONFIGURED) {
  renderSetup();
} else {
  sb.auth.onAuthStateChange((event) => {
    // Вызовы Supabase внутри обработчика откладываем, чтобы не блокировать клиент авторизации.
    if (event === 'PASSWORD_RECOVERY') setTimeout(() => renderAuth('newpass'), 0);
    else if (event === 'SIGNED_IN' && S.booted && S.session) return;
    else if (['INITIAL_SESSION', 'SIGNED_IN', 'SIGNED_OUT'].includes(event)) {
      S.booted = true;
      setTimeout(start, 0);
    }
  });
}
