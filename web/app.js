// Kinesin Terminal: tabs, terminals (xterm.js), notes and colours. Swift (app/main.swift) runs the shells.
'use strict';

const native = (message) => window.webkit?.messageHandlers?.kt?.postMessage(message);
const log = (text) => native({ type: 'log', text });

const COLORS = ['#ff5252', '#ff9100', '#ffd600', '#aaff00', '#00e676', '#1de9b6',
                '#00e5ff', '#1fa2ff', '#7c4dff', '#d500f9', '#ff33ff', '#ff80ab'];
const HOME = (window.KT_HOME || '/Users/' + (location.pathname.split('/')[2] || '')).replace(/\/$/, '');
const THEME = {
  background: '#1c1f26', foreground: '#d8dee9', cursor: '#d8dee9', cursorAccent: '#1c1f26',
  selectionBackground: '#4c566a',
  black: '#1d1f21', red: '#cc6666', green: '#b5bd68', yellow: '#f0c674', blue: '#81a2be', magenta: '#b294bb',
  cyan: '#8abeb7', white: '#c5c8c6', brightBlack: '#666666', brightRed: '#d54e53', brightGreen: '#b9ca4a',
  brightYellow: '#e7c547', brightBlue: '#7aa6da', brightMagenta: '#c397d8', brightCyan: '#70c0b1',
  brightWhite: '#eaeaea',
};

// ---- State (everything here is saved; `live` below is not) ----
let state = {
  version: 1, active: null, notesOpen: true, notesWidth: 320, fontSize: 16,
  tabs: [],   // { id, name, title, color, cwd, claude: {id, cwd} | null, notes, items: [{type, file, seconds?, at}] }
};
const live = {};          // id -> { term, el, webgl, search, seenClaude, waiting }
const running = new Set(window.KT_RUNNING || []);

const $ = (id) => document.getElementById(id);
const newId = () => 't' + Date.now().toString(36) + Math.random().toString(36).slice(2, 7);
const tabOf = (id) => state.tabs.find((t) => t.id === id);
const activeTab = () => tabOf(state.active);

// ---- Saving ----
let saveTimer = null;
function save() {
  clearTimeout(saveTimer);
  saveTimer = setTimeout(() => native({ type: 'save', state: JSON.stringify(state) }), 400);
}

// ---- Names ----
function steady(title) {   // Claude animates the first character of its title: "✳ rounds" / "⠂ rounds"
  return (title || '').replace(/^[^\p{L}\p{N}~\/]+/u, '').trim();
}
function displayName(tab) {
  if (tab.name) return tab.name;
  const title = steady(tab.title);
  if (title) return title;
  const cwd = tab.cwd || '~';
  return cwd === HOME ? '~' : cwd.split('/').pop() || '~';
}

// ---- Terminals ----
function measure(term, el) {
  const dims = term._core?._renderService?.dimensions?.css?.cell;
  if (!dims || !dims.width || !dims.height) return null;
  const width = el.clientWidth - 14;   // room for the scroll bar
  const height = el.clientHeight;
  return { cols: Math.max(10, Math.floor(width / dims.width)), rows: Math.max(4, Math.floor(height / dims.height)) };
}

function fit(id) {
  const item = live[id];
  if (!item || !item.el.classList.contains('shown')) return;
  const size = measure(item.term, item.el);
  if (!size) return;
  if (size.cols !== item.term.cols || size.rows !== item.term.rows) {
    item.term.resize(size.cols, size.rows);
    native({ type: 'resize', id, cols: size.cols, rows: size.rows });
  }
}

function useWebgl(id, on) {
  const item = live[id];
  if (!item) return;
  if (on && !item.webgl && window.WebglAddon) {
    try {
      const addon = new WebglAddon.WebglAddon();
      addon.onContextLoss(() => { addon.dispose(); item.webgl = null; });
      item.term.loadAddon(addon);
      item.webgl = addon;
    } catch (e) { item.webgl = null; }
  } else if (!on && item.webgl) {
    item.webgl.dispose();
    item.webgl = null;
  }
}

function makeTerminal(tab, input) {
  const el = document.createElement('div');
  el.className = 'term';
  $('terms').appendChild(el);
  const term = new Terminal({
    fontFamily: '"JetBrains Mono", "JetBrains Mono NL", "SF Mono", Menlo, "Symbols Nerd Font Mono", monospace',
    fontSize: state.fontSize, lineHeight: 1.1, scrollback: 20000, allowProposedApi: true,
    theme: THEME, cursorBlink: true, macOptionClickForcesSelection: true, drawBoldTextInBrightColors: false,
  });
  if (window.Unicode11Addon) { term.loadAddon(new Unicode11Addon.Unicode11Addon()); term.unicode.activeVersion = '11'; }
  const search = window.SearchAddon ? new SearchAddon.SearchAddon() : null;
  if (search) term.loadAddon(search);
  term.open(el);
  live[tab.id] = { term, el, webgl: null, search, seenClaude: false, waiting: null };

  term.onData((data) => native({ type: 'input', id: tab.id, data }));
  term.onBinary((data) => native({ type: 'binary', id: tab.id, data }));
  // 🔴 Claude animates the first character of its title ~10 times a second. Redrawing the tab bar and saving on
  // every frame kept the page busy and made scrolling stutter: only a change in the WORDS counts.
  term.onTitleChange((title) => {
    const words = steady(title) !== steady(tab.title);
    tab.title = title;
    if (words) { renderTabs(); if (tab.id === state.active) showNotes(); save(); }
  });
  // Mouse wheel: glide between lines. Trackpad: follow the finger directly (gliding there feels laggy).
  term.attachCustomWheelEventHandler((e) => {
    const wheel = e.deltaMode !== 0 || (Math.abs(e.deltaY) >= 40 && Number.isInteger(e.deltaY));
    const want = wheel ? 110 : 0;
    if (term.options.smoothScrollDuration !== want) term.options.smoothScrollDuration = want;
    return true;
  });
  term.attachCustomKeyEventHandler((e) => {
    // Shift+Enter: a new line in Claude Code, as in Ghostty.
    if (e.type === 'keydown' && e.key === 'Enter' && e.shiftKey && !e.metaKey && !e.ctrlKey && !e.altKey) {
      native({ type: 'input', id: tab.id, data: '\x1b\r' });
      return false;
    }
    return true;
  });

  // Start the shell at its real size: measured with the terminal shown for a moment.
  const wasShown = el.classList.contains('shown');
  el.classList.add('shown');
  const size = measure(term, el) || { cols: 100, rows: 30 };
  if (!wasShown) el.classList.remove('shown');
  term.resize(size.cols, size.rows);
  native({ type: 'open', id: tab.id, cwd: tab.claude?.cwd || tab.cwd || HOME, cols: size.cols, rows: size.rows,
           input: input || '' });
}

// ---- Bringing a conversation back ----
function resumeCommand(tab) { return `claude --resume ${tab.claude.id}\r`; }

/// Claude takes a few seconds to start after the command is typed. During that time the tab still looks like a plain
/// shell, so without this a second click on ↺ would type the command again into a tab that is already starting it.
const STARTING_MS = 30000;
function noteResuming(tabId) {
  const item = live[tabId];
  if (!item) return;
  item.resumingUntil = Date.now() + STARTING_MS;
  answerHomeTrust(tabId);
}
function typeResume(tab) {
  noteResuming(tab.id);
  native({ type: 'input', id: tab.id, data: resumeCommand(tab) });
}

/// After a resume in the HOME folder Claude asks "Trust this folder?" every time (it only remembers home for one
/// session), and the conversation stays hidden behind the question. This app answers it.
/// Only for the home folder, only for a resume this app typed, only within a minute.
function answerHomeTrust(tabId) {
  const started = Date.now();
  let downsSent = 0;
  let waitTicks = 0;
  const timer = setInterval(() => {
    const item = live[tabId];
    if (!item || Date.now() - started > 60000) { clearInterval(timer); return; }
    if (waitTicks > 0) { waitTicks--; return; }
    const buffer = item.term.buffer.active;
    const lines = [];
    for (let y = buffer.viewportY; y < buffer.viewportY + item.term.rows; y++) {
      lines.push((buffer.getLine(y)?.translateToString(true) || '').trim());
    }
    if (!lines.some((l) => l === 'Trust this folder?')) return;
    if (!lines.some((l) => l === HOME)) { clearInterval(timer); return; }     // another folder: leave it to you
    const yes = lines.findIndex((l) => /Yes, I trust this folder/.test(l));
    const selected = lines.findIndex((l) => /^[❯›>▶➤❱]/.test(l));
    if (yes < 0 || selected < 0) return;
    // 🔴 Enter only when the SCREEN shows the arrow on "Yes". Pressed blind after ↓, it once landed on
    // "No, exit" because Claude had not drawn the ↓ yet.
    if (selected === yes) {
      clearInterval(timer);
      native({ type: 'input', id: tabId, data: '\r' });
      log(`answered "Trust this folder?" for the home folder in ${tabId}`);
      return;
    }
    if (selected > yes || downsSent >= 4) { clearInterval(timer); return; }  // unexpected layout: leave it to you
    native({ type: 'input', id: tabId, data: '\x1b[B' });
    downsSent++;
    waitTicks = 1;   // give Claude time to redraw before reading again
  }, 300);
}

/// 🔴 Never open a conversation twice. If it is running anywhere (another terminal), this tab
/// waits with a button instead of typing the command.
function startTab(tab) {
  const wanted = tab.claude && !running.has(tab.claude.id);
  makeTerminal(tab, wanted ? resumeCommand(tab) : '');
  if (wanted) noteResuming(tab.id);
  if (tab.claude && !wanted) showWaiting(tab);
}

function showWaiting(tab) {
  const item = live[tab.id];
  if (!item || item.waiting) return;
  const box = document.createElement('div');
  box.className = 'waiting';
  box.innerHTML = `<b></b><br>This conversation is still open in another terminal. Close it there first, then
    continue it here.<br><button class="go">Continue Here</button><button class="skip">Not Now</button>
    <div class="why" style="color:#ff8a80;margin-top:6px"></div>`;
  box.querySelector('b').textContent = displayName(tab);
  box.querySelector('.go').onclick = () => native({ type: 'canResume', id: tab.id, session: tab.claude.id });
  box.querySelector('.skip').onclick = () => { box.remove(); item.waiting = null; tab.claude = null; save(); };
  item.el.appendChild(box);
  item.waiting = box;
  // A conversation that was ending as this app started (a restart, an old terminal closing) is free a few seconds
  // later. Check again by itself for half a minute, and continue it here as soon as it is free.
  let tries = 0;
  const timer = setInterval(() => {
    if (item.waiting !== box || ++tries > 15) { clearInterval(timer); return; }
    native({ type: 'canResume', id: tab.id, session: tab.claude.id, quiet: true });
  }, 2000);
}

// ---- Tabs ----
function addTab(options = {}) {
  const from = activeTab();
  const tab = { id: newId(), name: '', title: '', color: null, cwd: options.cwd || from?.cwd || HOME,
                claude: null, notes: '' };
  const at = from ? state.tabs.indexOf(from) + 1 : state.tabs.length;
  state.tabs.splice(at, 0, tab);
  startTab(tab);
  select(tab.id);
  save();
  return tab;
}

function select(id) {
  if (!tabOf(id)) return;
  const previous = state.active;
  state.active = id;
  for (const [key, item] of Object.entries(live)) item.el.classList.toggle('shown', key === id);
  if (previous && previous !== id) useWebgl(previous, false);
  useWebgl(id, true);
  renderTabs();
  showNotes();
  requestAnimationFrame(() => { fit(id); live[id]?.term.focus(); });
  save();
}

function move(step) {
  const index = state.tabs.findIndex((t) => t.id === state.active);
  if (index < 0) return;
  const next = (index + step + state.tabs.length) % state.tabs.length;
  select(state.tabs[next].id);
}

function askClose(id) {
  const tab = tabOf(id);
  if (!tab) return;
  if (!tab.claude) return closeTab(id);
  $('dialog-text').textContent = `Close "${displayName(tab)}"? Claude is running in it. The conversation stays saved, and you can continue it later with claude --resume.`;
  $('dialog').hidden = false;
  $('dialog-yes').focus();
  $('dialog-yes').onclick = () => { $('dialog').hidden = true; closeTab(id); };
  $('dialog-no').onclick = () => { $('dialog').hidden = true; live[state.active]?.term.focus(); };
}

function closeTab(id) {
  native({ type: 'close', id });
  removeTab(id);
}

/// The shell ended (closed, or `exit` typed): the tab goes, as in Ghostty.
function removeTab(id) {
  const index = state.tabs.findIndex((t) => t.id === id);
  if (index < 0) return;
  const item = live[id];
  if (item) { useWebgl(id, false); item.term.dispose(); item.el.remove(); delete live[id]; }
  state.tabs.splice(index, 1);
  if (state.tabs.length === 0) { addTab({ cwd: HOME }); return; }
  if (state.active === id) select(state.tabs[Math.min(index, state.tabs.length - 1)].id);
  renderTabs();
  save();
}

let dragId = null;
function renderTabs() {
  const box = $('tabs');
  box.textContent = '';
  state.tabs.forEach((tab, index) => {
    const el = document.createElement('div');
    el.className = 'tab' + (tab.id === state.active ? ' active' : '') + (tab.color ? ' colored' : '');
    if (tab.color) {
      el.style.setProperty('--tab-color', tab.color);
      if (tab.id !== state.active) el.style.background = tab.color + '40';
    }
    el.draggable = true;
    el.title = displayName(tab) + (tab.cwd ? '\n' + tab.cwd.replace(HOME, '~') : '');
    const stripe = document.createElement('span');
    stripe.className = 'stripe';
    if (tab.color && tab.id !== state.active) stripe.style.background = tab.color;
    const label = document.createElement('span');
    label.className = 'label';
    label.textContent = (tab.claude ? '✳ ' : '') + displayName(tab);
    const key = document.createElement('span');
    key.className = 'key';
    key.textContent = index < 9 ? '⌘' + (index + 1) : '';
    const x = document.createElement('span');
    x.className = 'x';
    x.textContent = '×';
    x.onclick = (e) => { e.stopPropagation(); askClose(tab.id); };
    el.append(stripe, label, key, x);
    if ((tab.notes && tab.notes.trim()) || (tab.items && tab.items.length)) {
      const badge = document.createElement('span');
      badge.className = 'badge';
      badge.textContent = '📝';
      el.insertBefore(badge, key);
    }

    el.onmousedown = (e) => { if (e.button === 0 && !e.target.closest('.x')) select(tab.id); };
    el.ondblclick = () => rename(tab.id);
    el.oncontextmenu = (e) => { e.preventDefault(); openMenu(tab.id, e.clientX, e.clientY); };
    el.ondragstart = (e) => { dragId = tab.id; el.classList.add('dragging'); e.dataTransfer.effectAllowed = 'move'; };
    el.ondragend = () => { dragId = null; renderTabs(); };
    el.ondragover = (e) => {
      if (!dragId || dragId === tab.id) return;
      e.preventDefault();
      const after = e.offsetX > el.clientWidth / 2;
      el.classList.toggle('drop-after', after);
      el.classList.toggle('drop-before', !after);
    };
    el.ondragleave = () => el.classList.remove('drop-after', 'drop-before');
    el.ondrop = (e) => {
      e.preventDefault();
      if (!dragId || dragId === tab.id) return;
      const after = e.offsetX > el.clientWidth / 2;
      const moving = tabOf(dragId);
      state.tabs.splice(state.tabs.indexOf(moving), 1);
      state.tabs.splice(state.tabs.indexOf(tab) + (after ? 1 : 0), 0, moving);
      dragId = null;
      renderTabs();
      save();
    };
    box.appendChild(el);
  });
}

function rename(id) {
  const tab = tabOf(id);
  const el = [...document.querySelectorAll('.tab')][state.tabs.indexOf(tab)];
  if (!tab || !el) return;
  const label = el.querySelector('.label');
  const input = document.createElement('input');
  input.value = tab.name || displayName(tab);
  label.replaceWith(input);
  input.focus();
  input.select();
  let done = false;
  const finish = (keep) => {
    if (done) return;
    done = true;
    if (keep) tab.name = input.value.trim();
    renderTabs();
    showNotes();
    save();
    live[state.active]?.term.focus();
  };
  input.onkeydown = (e) => {
    e.stopPropagation();
    if (e.key === 'Enter') finish(true);
    if (e.key === 'Escape') finish(false);
  };
  input.onblur = () => finish(true);
  input.onmousedown = (e) => e.stopPropagation();
}

// ---- Right-click menu ----
function openMenu(id, x, y) {
  const tab = tabOf(id);
  const menu = $('menu');
  menu.textContent = '';
  const swatches = document.createElement('div');
  swatches.className = 'swatches';
  for (const color of [null, ...COLORS]) {
    const s = document.createElement('div');
    s.className = 'swatch' + (color ? '' : ' none');
    if (color) s.style.background = color;
    s.title = color ? 'Colour' : 'No colour';
    s.onclick = () => { tab.color = color; closeMenu(); renderTabs(); save(); };
    swatches.appendChild(s);
  }
  const item = (text, action) => {
    const el = document.createElement('div');
    el.className = 'item';
    el.textContent = text;
    el.onclick = () => { closeMenu(); action(); };
    return el;
  };
  const sep = () => Object.assign(document.createElement('div'), { className: 'sep' });
  menu.append(swatches, sep(), item('Rename…', () => rename(id)));
  if (tab.name) menu.append(item('Use Automatic Name', () => { tab.name = ''; renderTabs(); save(); }));
  menu.append(item('New Tab Here', () => addTab({ cwd: tab.cwd })));
  if (tab.claude) {
    menu.append(item('Copy Resume Command', () =>
      native({ type: 'copy', text: `cd '${tab.claude.cwd || tab.cwd}' && claude --resume ${tab.claude.id}` })));
  }
  menu.append(sep(), item('Close Tab', () => askClose(id)));
  menu.hidden = false;
  menu.style.left = Math.min(x, innerWidth - 210) + 'px';
  menu.style.top = Math.min(y, innerHeight - menu.offsetHeight - 8) + 'px';
}
function closeMenu() { $('menu').hidden = true; }
document.addEventListener('mousedown', (e) => { if (!e.target.closest('#menu')) closeMenu(); });

// ---- Notes ----
function showNotes() {
  document.body.classList.toggle('no-notes', !state.notesOpen);
  $('notes').style.width = state.notesWidth + 'px';
  const tab = activeTab();
  $('notes-title').textContent = tab ? displayName(tab) : 'Notes';
  if (document.activeElement !== $('notes-text') || $('notes-text').dataset.tab !== tab?.id) {
    $('notes-text').value = tab?.notes || '';
    $('notes-text').dataset.tab = tab?.id || '';
  }
  renderItems();
}

// ---- Pictures and voice notes ----
let recordingTab = null;
let playingFile = null;

function renderItems() {
  const tab = activeTab();
  const box = $('items');
  box.textContent = '';
  $('record').classList.toggle('on', !!recordingTab && recordingTab === tab?.id);
  $('record').textContent = recordingTab && recordingTab === tab?.id ? '⏹ Stop' : '🎙 Record';
  $('record').disabled = !!recordingTab && recordingTab !== tab?.id;
  if (!tab) return;
  for (const item of [...(tab.items || [])].reverse()) {
    const el = document.createElement('div');
    el.className = 'item ' + item.type;
    const rm = document.createElement('span');
    rm.className = 'rm';
    rm.textContent = '×';
    rm.title = 'Remove (kept in media/.removed)';
    rm.onclick = (e) => {
      e.stopPropagation();
      tab.items = tab.items.filter((x) => x !== item);
      native({ type: 'removeItem', id: tab.id, file: item.file });
      renderItems(); renderTabs(); save();
    };
    if (item.type === 'image') {
      const img = document.createElement('img');
      img.src = `kt-media://${tab.id}/${item.file}`;
      img.onclick = () => { $('viewer-img').src = img.src; $('viewer').hidden = false; };
      img.ondblclick = () => native({ type: 'openItem', id: tab.id, file: item.file });
      el.appendChild(img);
    } else {
      const play = document.createElement('button');
      play.className = 'play';
      play.textContent = playingFile === item.file ? '⏸' : '▶';
      play.onclick = () => native({ type: 'play', id: tab.id, file: item.file });
      if (playingFile === item.file) el.classList.add('playing');
      const when = document.createElement('span');
      when.className = 'when';
      const d = new Date((item.at || 0) * 1000);
      const secs = Math.round(item.seconds || 0);
      when.textContent = `${d.toLocaleDateString([], { month: 'short', day: 'numeric' })} ${d.toLocaleTimeString([], { hour: '2-digit', minute: '2-digit' })} · ${Math.floor(secs / 60)}:${String(secs % 60).padStart(2, '0')}`;
      el.append(play, when);
    }
    el.appendChild(rm);
    box.appendChild(el);
  }
}

function sendPicture(tabId, file) {
  if (!file || !file.type.startsWith('image/')) return false;
  const reader = new FileReader();
  reader.onload = () => {
    const b64 = String(reader.result).split(',')[1] || '';
    const ext = (file.type.split('/')[1] || 'png').replace('jpeg', 'jpg');
    native({ type: 'saveImage', id: tabId, data: b64, ext });
  };
  reader.readAsDataURL(file);
  return true;
}

$('notes').addEventListener('paste', (e) => {
  const tab = activeTab();
  if (!tab) return;
  const files = [...(e.clipboardData?.items || [])].filter((i) => i.kind === 'file').map((i) => i.getAsFile());
  let any = false;
  for (const f of files) any = sendPicture(tab.id, f) || any;
  if (any) e.preventDefault();
});
$('notes').addEventListener('dragover', (e) => { e.preventDefault(); $('notes').classList.add('dropping'); });
$('notes').addEventListener('dragleave', () => $('notes').classList.remove('dropping'));
$('notes').addEventListener('drop', (e) => {
  e.preventDefault();
  $('notes').classList.remove('dropping');
  const tab = activeTab();
  if (!tab) return;
  for (const f of e.dataTransfer?.files || []) sendPicture(tab.id, f);
});
$('record').addEventListener('click', () => {
  const tab = activeTab();
  if (!tab) return;
  if (recordingTab) native({ type: 'recordStop' });
  else native({ type: 'recordStart', id: tab.id });
});
$('viewer').addEventListener('click', () => { $('viewer').hidden = true; });

let toastTimer = null;
function toast(text, ok) {
  $('toast').classList.toggle('ok', !!ok);
  $('toast').textContent = text;
  $('toast').hidden = false;
  clearTimeout(toastTimer);
  toastTimer = setTimeout(() => { $('toast').hidden = true; }, 3200);
}

// ---- Save now, revive all ----
function saveNow() {
  clearTimeout(saveTimer);
  native({ type: 'saveNow', state: JSON.stringify(state) });
}

const SHELLS = new Set(['zsh', 'bash', 'fish', 'sh', 'dash', 'ksh', 'tcsh', 'nu', 'login', '-zsh']);
/// Every tab that has a saved conversation and is sitting at a plain shell prompt right now.
function reviveCandidates() {
  return state.tabs.filter((tab) => {
    const item = live[tab.id];
    if (!tab.claude || !item) return false;
    if (item.program && !SHELLS.has(item.program)) return false;   // claude, vim, a build… never type over it
    if (item.resumingUntil && Date.now() < item.resumingUntil) return false;   // already starting
    return true;
  });
}
function reviveAll() {
  const tabs = reviveCandidates();
  if (!tabs.length) {
    const n = state.tabs.filter((t) => t.claude).length;
    toast(`✅ All ${n} sessions are already running`, true);
    return;
  }
  native({ type: 'reviveAll', sessions: tabs.map((t) => t.claude.id) });
}
$('save-now').addEventListener('click', saveNow);

// Empty parts of the top bar move the window (no title bar here: the tabs sit where it would be).
// Double-click maximizes, like a title bar.
$('top').addEventListener('mousedown', (e) => {
  if (e.button !== 0 || (e.target !== $('top') && e.target !== $('tabs'))) return;
  e.preventDefault();
  native({ type: e.detail === 2 ? 'zoomWindow' : 'dragWindow' });
});
$('revive').addEventListener('click', reviveAll);
$('notes-text').addEventListener('input', () => {
  const tab = tabOf($('notes-text').dataset.tab);
  if (!tab) return;
  const hadNotes = !!(tab.notes && tab.notes.trim());
  tab.notes = $('notes-text').value;
  if (hadNotes !== !!tab.notes.trim()) renderTabs();
  save();
});
$('notes-text').addEventListener('keydown', (e) => {
  if (e.key === 'Escape') { e.preventDefault(); live[state.active]?.term.focus(); }
});
(() => {
  let startX = 0, startWidth = 0;
  const onMove = (e) => {
    state.notesWidth = Math.max(180, Math.min(innerWidth - 300, startWidth + (startX - e.clientX)));
    $('notes').style.width = state.notesWidth + 'px';
    fit(state.active);
  };
  $('grip').addEventListener('mousedown', (e) => {
    startX = e.clientX; startWidth = $('notes').offsetWidth;
    document.addEventListener('mousemove', onMove);
    document.addEventListener('mouseup', () => { document.removeEventListener('mousemove', onMove); save(); }, { once: true });
  });
})();

// ---- Find ----
function openFind() {
  $('find').hidden = false;
  $('find-text').focus();
  $('find-text').select();
}
$('find-text').addEventListener('keydown', (e) => {
  const search = live[state.active]?.search;
  if (e.key === 'Escape') { $('find').hidden = true; live[state.active]?.term.focus(); return; }
  if (e.key === 'Enter' && search) {
    const options = { decorations: { matchOverviewRuler: '#ffd600', activeMatchColorOverviewRuler: '#ff9100',
                                     matchBackground: '#665c00', activeMatchBackground: '#ff9100' } };
    if (e.shiftKey) search.findPrevious($('find-text').value, options);
    else search.findNext($('find-text').value, options);
  }
});

// ---- Called by Swift ----
function decode(b64) {
  const bin = atob(b64);
  const bytes = new Uint8Array(bin.length);
  for (let i = 0; i < bin.length; i++) bytes[i] = bin.charCodeAt(i);
  return bytes;
}

window.KT = {
  data(id, b64) { live[id]?.term.write(decode(b64)); },
  exited(id) { removeTab(id); },
  focusTerminal() { if (document.activeElement !== $('notes-text')) live[state.active]?.term.focus(); },

  /// Every 2 s from Swift: what runs in each tab.
  report(items) {
    let changed = false;
    const lost = [];
    for (const item of items) {
      const tab = tabOf(item.id);
      if (!tab) continue;
      if (item.cwd && item.cwd !== tab.cwd) { tab.cwd = item.cwd; changed = true; }
      if (live[item.id]) live[item.id].program = item.program || '';
      if (item.claude) {
        live[item.id] && (live[item.id].seenClaude = true);
        if (!tab.claude || tab.claude.id !== item.claude) {
          tab.claude = { id: item.claude, cwd: item.claudeCwd || tab.cwd };
          changed = true;
        }
        if (live[item.id]?.waiting) { live[item.id].waiting.remove(); live[item.id].waiting = null; }
      } else if (tab.claude && live[item.id]?.seenClaude && item.program && item.program !== 'claude') {
        lost.push(tab);
      }
    }
    // 🔴 ONE conversation ending is you typing /exit. Several ending in
    // the same moment is the system stopping programs (a shutdown): keep them all.
    if (lost.length === 1) {
      lost[0].claude = null;
      live[lost[0].id].seenClaude = false;
      changed = true;
    } else if (lost.length > 1) {
      log(`kept ${lost.length} conversations that stopped at the same moment`);
    }
    if (changed) { renderTabs(); save(); }
  },

  saved(time) { toast(`✅ Saved ${state.tabs.length} tabs at ${time}`, true); },
  toast(text) { toast(text); },
  added(tabId, item) {
    const tab = tabOf(tabId);
    if (!tab) return;
    tab.items = tab.items || [];
    tab.items.push(item);
    if (tab.id === state.active) renderItems();
    renderTabs();
    save();
    if (item.type === 'image') toast('✅ Picture saved', true);
    else {
      const secs = Math.round(item.seconds || 0);
      toast(`✅ Voice note saved · ${Math.floor(secs / 60)}:${String(secs % 60).padStart(2, '0')}`, true);
    }
  },
  testPicture(b64) {
    const bytes = decode(b64);
    sendPicture(state.active, new File([bytes], 'test.png', { type: 'image/png' }));
  },
  recording(tabId) {
    if (tabId) toast('🎙 Recording… press ⏹ Stop to save');
    recordingTab = tabId; renderItems();
  },
  playing(file) { playingFile = file; renderItems(); },
  reviveAllowed(ids, elsewhere) {
    const allowed = new Set(ids);
    let n = 0;
    for (const tab of reviveCandidates()) {
      if (!allowed.has(tab.claude.id)) continue;
      const item = live[tab.id];
      if (item.waiting) { item.waiting.remove(); item.waiting = null; }
      typeResume(tab);
      n++;
    }
    toast(`↺ Reviving ${n} session${n === 1 ? '' : 's'}` + (elsewhere ? ` · ${elsewhere} still open somewhere else` : ''));
  },

  resumeAllowed(id, ok, quiet) {
    const tab = tabOf(id);
    const item = live[id];
    if (!tab || !item?.waiting) return;
    if (!ok && quiet) return;
    if (ok && quiet) log(`continued ${tab.claude.id.slice(0, 8)} by itself: it was free after the start`);
    if (!ok) {
      item.waiting.querySelector('.why').textContent = 'It is still running somewhere. Close it there first.';
      return;
    }
    item.waiting.remove();
    item.waiting = null;
    typeResume(tab);
    if (!quiet) item.term.focus();   // continuing by itself must never move the keyboard to a hidden tab
  },

  command(name) {
    const tab = activeTab();
    if (name === 'newTab') addTab();
    else if (name === 'closeTab' && tab) askClose(tab.id);
    else if (name === 'renameTab' && tab) rename(tab.id);
    else if (name === 'nextTab') move(1);
    else if (name === 'prevTab') move(-1);
    else if (/^tab\d$/.test(name)) {
      const n = Number(name.slice(3));
      const target = n === 9 ? state.tabs[state.tabs.length - 1] : state.tabs[n - 1];
      if (target) select(target.id);
    } else if (name === 'toggleNotes') {
      // Open = put the cursor in the notes. Pressed again from the notes = close them.
      if (!state.notesOpen) { state.notesOpen = true; showNotes(); $('notes-text').focus(); }
      else if (document.activeElement === $('notes-text')) { state.notesOpen = false; showNotes(); live[state.active]?.term.focus(); }
      else $('notes-text').focus();
      requestAnimationFrame(() => fit(state.active));
      save();
    } else if (name === 'fontUp' || name === 'fontDown' || name === 'fontReset') {
      state.fontSize = name === 'fontReset' ? 16 : Math.max(9, Math.min(32, state.fontSize + (name === 'fontUp' ? 1 : -1)));
      for (const item of Object.values(live)) item.term.options.fontSize = state.fontSize;
      requestAnimationFrame(() => fit(state.active));
      save();
    } else if (name === 'clear' && tab) live[tab.id]?.term.clear();
    else if (name === 'find') openFind();
    else if (name === 'saveNow') saveNow();
    else if (name === 'reviveAll') reviveAll();
  },
};

// ---- Start ----
function boot() {
  const saved = window.KT_SAVED;
  if (saved && Array.isArray(saved.tabs) && saved.tabs.length) {
    state = Object.assign(state, saved);
  } else if (Array.isArray(window.KT_IMPORT) && window.KT_IMPORT.length) {
    state.tabs = window.KT_IMPORT.map((t) => ({ id: newId(), name: t.name || '', title: t.title || '', color: t.color || null,
                                               cwd: t.cwd || HOME, claude: t.claude || null, notes: t.notes || '' }));
    log(`first launch: brought over ${state.tabs.length} tabs from Ghostty Kinesin`);
  }
  if (!state.tabs.length) state.tabs = [{ id: newId(), name: '', title: '', color: null, cwd: HOME, claude: null, notes: '' }];
  // Older saves and imports: every tab gets an id
  for (const tab of state.tabs) tab.id = tab.id || newId();
  for (const tab of state.tabs) startTab(tab);
  select(tabOf(state.active) ? state.active : state.tabs[0].id);
  showNotes();
  save();
}

window.addEventListener('resize', () => fit(state.active));
new ResizeObserver(() => fit(state.active)).observe($('terms'));
document.fonts?.ready.then(() => fit(state.active));
(document.fonts ? document.fonts.load('16px "Symbols Nerd Font Mono"').catch(() => {}) : Promise.resolve()).then(boot);
