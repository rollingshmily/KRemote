// SPDX-License-Identifier: AGPL-3.0-only
'use strict';
const el = id => document.getElementById(id);
const qr = /^#(?:(\d{6})\.)?([\w-]{43})$/.exec(location.hash);
if (location.hash) history.replaceState(null, '', '/');
// Some scanners reopen the existing tab. A new fragment on the same path
// would otherwise leave the previous form and session key in place.
window.addEventListener('hashchange', () => {
  if (/^#(?:\d{6}\.)?[\w-]{43}$/.test(location.hash)) location.reload();
});

let sender, receiver, pin, field, mode, busy = false, direct = false, single = false;
function resize() {
  const height = Math.round(window.visualViewport?.height || window.innerHeight);
  document.documentElement.style.setProperty('--view',height+'px');
  document.body.classList.toggle('compact',height < 570);
}
window.addEventListener('resize',resize);
window.visualViewport?.addEventListener('resize',resize);
resize();
function problem(text = '') {
  el('error').textContent = text;
  el('error').hidden = !text;
}
function state(text, ready = false) {
  el('status').textContent = text;
  el('status').classList.toggle('ready', ready);
}
function choose(next) {
  mode = next;
  for (const id of ['insert','replace']) el(id).setAttribute('aria-pressed', id === mode);
}
function count() {
  const size = Array.from(field.value).length;
  el('count').textContent = size + ' / 4096';
  const invalid = single && /[\n\r\t]/.test(field.value);
  el('send').disabled = busy || size === 0 || size > 4096 || invalid;
  problem(invalid ? '当前字段只接收单行文字，请删除换行和制表符。' :
    size > 4096 ? '每次最多发送 4096 个字符，请分段发送。' : '');
}
async function request(path, options) {
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), 9000);
  try {
    const res = await fetch(path, { ...options, signal:controller.signal, cache:'no-store', credentials:'omit', redirect:'error' });
    if (res.ok) return res;
    const reasons = {
      401:'配对码不正确，请对照阅读器重新输入。',
      409:'已有其他页面连接，请在阅读器上重新开启。',
      422:'请检查内容长度、换行或特殊字符。',
      429:'错误次数过多，请在阅读器上重新打开远程输入。'
    };
    throw new Error(reasons[res.status] || '连接已失效，请重新打开远程输入。');
  } catch (e) {
    if (e instanceof TypeError || e.name === 'AbortError') throw new Error('连接中断。请查看阅读器，核对 Wi-Fi 和地址后重试。');
    throw e;
  } finally { clearTimeout(timer); }
}
async function post(path, payload) {
  const nonce = nacl.randomBytes(24);
  const bytes = new TextEncoder().encode(JSON.stringify({pin,...payload}));
  const encrypted = nacl.box(bytes,nonce,receiver,sender.secretKey);
  const packet = new Uint8Array(56 + encrypted.length);
  packet.set(sender.publicKey); packet.set(nonce,32); packet.set(encrypted,56);
  return request(path,{method:'POST',headers:{'Content-Type':'application/octet-stream'},body:packet});
}
async function pair() {
  if (busy || !receiver || (!direct && !/^\d{6}$/.test(el('pin').value))) return;
  busy = true;
  el('connect').disabled = true;
  pin = direct ? '' : el('pin').value;
  problem();
  try {
    const opts = await (await post('/pair',{})).json();
    el('pin').value = '';
    el('pair').hidden = true;
    el('compose').hidden = false;
    state('已连接',true);
    if (opts.confirm) {
      el('instruction').textContent = '发送后，在阅读器上确认写入当前输入框。';
      el('result').textContent = '已发送，请在阅读器上确认';
    }
    const replace = opts.secret || opts.numeric;
    single = replace || opts.single;
    document.body.classList.add('editing');
    field = el(opts.secret ? 'value' : 'body');
    el('body').hidden = opts.secret;
    el('value').hidden = !opts.secret;
    field.inputMode = opts.numeric ? 'decimal' : 'text';
    el('label').htmlFor = field.id;
    el('heading').textContent = opts.secret ? '填写私密内容' : '远程输入';
    el('label').textContent = replace ? '替换当前字段' : '输入内容';
    el('reveal').hidden = !opts.secret;
    el('modes').hidden = replace;
    choose(replace ? 'replace':'insert');
    count();
    field.focus();
  } catch(e) {problem(e.message); state('未连接'); if (!direct) el('pin').select();}
  finally {busy = false; el('connect').disabled = false;}
}
async function start() {
  if (!window.nacl || !window.crypto || !window.crypto.getRandomValues) {
    problem('此浏览器缺少加密支持，请使用新版浏览器。'); return;
  }
  try {
    sender = nacl.box.keyPair();
    const response = await request('/key');
    direct = response.headers.get('X-KRemote-Pairing') === 'direct';
    const key = await response.text();
    if (!/^[\w-]{43}$/.test(key) || (qr && qr[2] !== key)) throw new Error('本次二维码已失效，请重新扫码。');
    receiver = Uint8Array.from(atob(key.replace(/-/g,'+').replace(/_/g,'/')+'='), c => c.charCodeAt(0));
    el('connect').disabled = false;
    if (direct) { await pair(); return; }
    el('pair').hidden = false;
    state('等待配对');
    if (qr && qr[1]) { el('pin').value = qr[1]; await pair(); }
    else el('pin').focus();
  } catch(e) {state('未连接'); problem(e.message);}
}
function erase() {
  el('value').value = el('body').value = el('pin').value = '';
  if (sender) sender.secretKey.fill(0);
  pin = sender = receiver = null;
}
el('pair').onsubmit = e => {e.preventDefault(); pair();};
el('compose').onsubmit = async e => {
  e.preventDefault();
  if (busy || el('send').disabled) return;
  busy = true;
  problem();
  el('send').disabled = true;
  el('send').textContent = '正在发送…';
  field.readOnly = true;
  el('clear').disabled = true;
  try {
    await post('/send',{mode,text:field.value});
    erase();
    el('compose').hidden = true;
    document.body.classList.remove('editing');
    el('sent').hidden = false;
    state('本次连接已结束');
  } catch(e) {problem(e.message);el('send').disabled = false;}
  finally {busy = false; field.readOnly = false; el('clear').disabled = false; el('send').textContent = '发送到阅读器';}
};
el('insert').onclick = () => choose('insert');
el('replace').onclick = () => choose('replace');
el('clear').onclick = () => {field.value = '';count();field.focus();};
el('reveal').onclick = () => {
  if (busy) return;
  const masked = field === el('value');
  const next = el(masked ? 'body' : 'value');
  const begin = field.selectionStart, end = field.selectionEnd;
  if (!masked && /[\r\n]/.test(field.value)) {
    problem('请先删除换行，以免隐藏时改变内容。');
    return;
  }
  next.value = field.value;
  field.value = '';
  field.hidden = true;
  next.hidden = false;
  field = next;
  el('label').htmlFor = field.id;
  el('reveal').textContent = masked ? '隐藏':'显示';
  field.focus();
  field.setSelectionRange(begin,end);
  count();
};
el('compose').oninput = count;
el('compose').onkeydown = e => {
  if (e.isComposing || e.key !== 'Enter') return;
  if (e.metaKey || e.ctrlKey) {
    e.preventDefault(); el('send').click();
  } else if (single && e.target === field) e.preventDefault();
};
el('again').onclick = () => location.reload();
window.addEventListener('pagehide', erase);
window.addEventListener('pageshow', e => {if(e.persisted) location.reload();});
start();
