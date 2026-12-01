// A TV in the panel: its tile (what is on, the volume, a power button) and its sheet — a remote
// with a touch pad, the volume, media keys, the apps and inputs, and typing.
import { h, createSlider } from './dom.js';
import { icon } from './icons.js';
import { t, formatNumber } from '../i18n.js';
import { haptic } from '../bridge.js';
import { tvAccent } from '../three/tv.js';

const VOLUME_GRADIENT = 'linear-gradient(90deg, #2a3550, #6f9cff)';

/** "YouTube · 12%", "On", "Off" or "Offline". */
export function tvStatus(v) {
  if (v.online === false) return t('Offline');
  if (!v.on) return t('Off');
  const what = v.app || t('On');
  if (v.muted) return `${what} · ${t('Muted')}`;
  return Number.isFinite(v.volume) ? `${what} · ${t('{percent}%', { percent: formatNumber(v.volume) })}` : what;
}

export const tvColor = (v) => (v.on ? tvAccent(v.app) : '#9aa3b5');

export function tvTile({ store, cfg, open, roomLabel }) {
  const sub = h('div.tile-sub');
  const power = h('button.mini-power', {
    'aria-label': t('{name} power', { name: cfg.name }),
    onclick: (e) => {
      e.stopPropagation();
      haptic('medium');
      store.setTV(cfg.id, { on: !store.state.tvs[cfg.id].on });
    },
  }, icon('power', 16, 2.2));
  const el = h('div.tile.tv', { role: 'button', tabindex: 0, 'aria-label': cfg.name, onclick: open },
    h('div.bubble', icon('tv', 19)),
    h('div.tile-text', h('div.tile-name', cfg.name), sub),
    power);
  el.addEventListener('keydown', (ev) => { if (ev.key === 'Enter') open(); });
  return {
    el, cfg, kind: 'tv',
    update() {
      const v = store.state.tvs[cfg.id];
      el.classList.toggle('on', v.on);
      el.classList.toggle('offline', v.online === false);
      el.style.setProperty('--c', tvColor(v));
      const where = roomLabel();
      sub.textContent = where ? `${tvStatus(v)} · ${where}` : tvStatus(v);
    },
  };
}

/** The sheet of TV `id`. `head` builds the sheet's header (panel.js). */
export function tvSheet({ store, id, head, toast }) {
  const cfg = store.tvCfg.get(id);
  const s = () => store.state.tvs[id];
  const f = () => store.tvFeatures(id);
  const has = (key) => f().keys.includes(key);
  const press = (key, feel = 'light') => { haptic(feel); store.tv(id, { key }); };

  const sub = h('div.sheet-sub');
  const powerBtn = h('button.round.power', { 'aria-label': t('Power'), onclick: () => { haptic('medium'); store.setTV(id, { on: !s().on }); } }, icon('power', 21, 2.2));

  // What is on: the app's badge, its name and what plays.
  const badge = h('span.tv-badge');
  const nowApp = h('div.tv-now-app');
  const nowTitle = h('div.tv-now-title');
  const now = h('div.tv-now', badge, h('div.tv-now-text', nowApp, nowTitle));

  // The touch pad: tap its edges for the arrows and its middle for OK, or swipe across it.
  // Holding an arrow repeats it, as on a real remote.
  const arrow = (dir, glyph) => h(`span.tv-arrow.${dir}`, { 'aria-hidden': 'true' }, icon(glyph, 20, 2.4));
  const ok = h('span.tv-ok', t('OK'));
  const pad = h('div.tv-pad', { role: 'group', 'aria-label': t('Remote') },
    arrow('up', 'up'), arrow('down', 'down'), arrow('left', 'back'), arrow('right', 'next'), ok);
  const padButtons = ['up', 'down', 'left', 'right', 'ok'].map((key) =>
    h('button.tv-sr', { 'aria-label': { up: t('Up'), down: t('Down'), left: t('Left'), right: t('Right'), ok: t('OK') }[key], onclick: () => press(key) }));
  pad.append(...padButtons);
  let gesture = null;
  let repeat = 0;
  const stopRepeat = () => { clearTimeout(repeat); clearInterval(repeat); repeat = 0; };
  const zone = (ev) => {
    const r = pad.getBoundingClientRect();
    const x = ev.clientX - (r.left + r.width / 2);
    const y = ev.clientY - (r.top + r.height / 2);
    if (Math.hypot(x, y) < r.width * 0.2) return 'ok';
    return Math.abs(x) > Math.abs(y) ? (x > 0 ? 'right' : 'left') : (y > 0 ? 'down' : 'up');
  };
  const light = (key) => {
    pad.dataset.press = key;
    setTimeout(() => { if (pad.dataset.press === key) delete pad.dataset.press; }, 160);
  };
  pad.addEventListener('pointerdown', (ev) => {
    if (ev.button !== 0) return;
    pad.setPointerCapture(ev.pointerId);
    gesture = { x: ev.clientX, y: ev.clientY, key: zone(ev), swiped: false, repeated: false };
    if (gesture.key !== 'ok') {
      repeat = setTimeout(() => {
        repeat = setInterval(() => { if (gesture && !gesture.swiped) { gesture.repeated = true; light(gesture.key); press(gesture.key, 'tick'); } }, 140);
      }, 420);
    }
  });
  pad.addEventListener('pointermove', (ev) => {
    if (!gesture) return;
    const dx = ev.clientX - gesture.x;
    const dy = ev.clientY - gesture.y;
    // A swipe of a finger's width is a step; a long swipe gives several.
    const step = 34;
    if (Math.hypot(dx, dy) >= step) {
      stopRepeat();
      const key = Math.abs(dx) > Math.abs(dy) ? (dx > 0 ? 'right' : 'left') : (dy > 0 ? 'down' : 'up');
      gesture.swiped = true;
      gesture.x = ev.clientX;
      gesture.y = ev.clientY;
      light(key);
      press(key, 'tick');
    }
  });
  const end = () => {
    stopRepeat();
    if (gesture && !gesture.swiped && !gesture.repeated) { light(gesture.key); press(gesture.key); }
    gesture = null;
  };
  pad.addEventListener('pointerup', end);
  pad.addEventListener('pointercancel', () => { stopRepeat(); gesture = null; });

  const roundKey = (key, glyph, label) => h('button.round.tv-key', { 'aria-label': label, title: label, 'data-key': key, onclick: () => press(key) }, icon(glyph, 19, 2));
  const navRow = h('div.tv-row',
    roundKey('back', 'arrowBack', t('Back')),
    roundKey('home', 'home', t('Home screen')),
    roundKey('menu', 'menu', t('Menu')),
    roundKey('playpause', 'play', t('Play or pause')));
  const mediaRow = h('div.tv-row.media',
    roundKey('rewind', 'rewind', t('Rewind')),
    roundKey('previous', 'previous', t('Previous')),
    roundKey('next', 'skip', t('Next')),
    roundKey('forward', 'forward', t('Fast forward')));
  const playKey = navRow.lastChild;

  // Volume: a slider for a TV that takes a level, buttons for one that only steps.
  const mute = h('button.tv-mute', { 'aria-label': t('Mute'), onclick: () => {
    haptic('light');
    if (f().mute && f().volume === 'level') store.setTV(id, { muted: !s().muted });
    else press('mute');
  } }, icon('volume', 18));
  const slider = createSlider({
    min: 0, max: 100, value: s().volume ?? 0, gradient: VOLUME_GRADIENT, detent: 5,
    onInput: (v) => store.setTV(id, { volume: v }),
  });
  const volumeValue = h('span');
  const levelRow = h('div.slider-row.tv-volume',
    h('button.round', { 'aria-label': t('Quieter'), onclick: () => press('volumeDown', 'tick') }, icon('minus', 18)),
    slider.el,
    h('button.round', { 'aria-label': t('Louder'), onclick: () => press('volumeUp', 'tick') }, icon('plus', 18)));
  const stepRow = h('div.tv-row.steps',
    h('button.round', { 'aria-label': t('Quieter'), onclick: () => press('volumeDown', 'tick') }, icon('minus', 18)),
    h('button.round', { 'aria-label': t('Mute'), onclick: () => press('mute') }, icon('mute', 18)),
    h('button.round', { 'aria-label': t('Louder'), onclick: () => press('volumeUp', 'tick') }, icon('plus', 18)));
  // A channel number: digits typed on a pad (an IR remote sends them as one number).
  const keypad = h('div.tv-keypad', { hidden: true },
    ...['1', '2', '3', '4', '5', '6', '7', '8', '9', '0'].map((d) => h('button.tv-digit', { 'aria-label': d, onclick: () => press(d, 'tick') }, d)));
  const keypadBtn = h('button.round.tv-key', {
    'aria-label': t('Channel number'), title: t('Channel number'),
    onclick: () => { haptic('light'); keypad.hidden = !keypad.hidden; keypadBtn.classList.toggle('on', !keypad.hidden); },
  }, h('span.tv-123', '123'));
  const channelRow = h('div.tv-row.tv-channels',
    h('span.tv-channel-label', t('Channel')),
    h('button.round', { 'aria-label': t('Channel down'), onclick: () => press('channelDown') }, icon('down', 18, 2.2)),
    h('button.round', { 'aria-label': t('Channel up'), onclick: () => press('channelUp') }, icon('up', 18, 2.2)));
  // Keys an infrared remote has that a network TV shows as its inputs and menus.
  const extraRow = h('div.tv-row.tv-extra',
    roundKey('input', 'input', t('Input')),
    roundKey('info', 'info', t('Info')),
    roundKey('guide', 'list', t('TV guide')),
    roundKey('settings', 'settings', t('Settings')),
    keypadBtn);
  const estimated = h('p.note.tv-estimated', icon('info', 13), ' ', t('Infrared goes one way: on, off and the volume are the app’s guess, not what the TV reports.'));
  const muteStep = stepRow.children[1];
  const volumeLabel = h('div.field-label.tv-volume-label', h('span', t('Volume')), h('span.tv-volume-side', volumeValue, mute));

  // Apps and inputs: a tap opens one.
  const appsLabel = h('div.field-label', h('span', t('Apps')));
  const appsBox = h('div.tv-apps');
  const inputsLabel = h('div.field-label', h('span', t('Inputs')));
  const inputsBox = h('div.tv-apps');
  let appsKey = '';
  let inputsKey = '';
  const appButton = (a, onclick) => h('button.tv-app', { 'data-id': a.id, onclick, vars: { '--a': tvAccent(a.name) } },
    h('span.tv-app-dot', a.name.slice(0, 1)), h('span.tv-app-name', a.name));

  // Typing: what is typed goes into the search field on the TV.
  const text = h('input.tv-text', { type: 'text', placeholder: t('Type to search on the TV'), enterkeyhint: 'send', autocomplete: 'off', autocapitalize: 'off', spellcheck: 'false' });
  const send = () => {
    const value = text.value.trim();
    if (!value) return;
    haptic('light');
    store.tv(id, { text: value });
    text.value = '';
    toast?.(t('Sent to {name}', { name: cfg.name }));
  };
  text.addEventListener('keydown', (ev) => { if (ev.key === 'Enter') { ev.preventDefault(); send(); } });
  const textRow = h('div.tv-type', icon('keyboard', 18), text, h('button.pill.tv-send', { onclick: send }, t('Send')));

  const nodes = [
    head(cfg.name, sub, powerBtn),
    now,
    h('div.tv-remote', pad, h('div.tv-side', navRow, mediaRow, channelRow, extraRow)),
    keypad,
    volumeLabel, levelRow, stepRow,
    appsLabel, appsBox,
    inputsLabel, inputsBox,
    textRow,
    estimated,
  ];

  return {
    nodes,
    dispose: stopRepeat,
    update() {
      const v = s();
      const feats = f();
      powerBtn.classList.toggle('on', v.on);
      powerBtn.disabled = !v.on && !feats.power;
      sub.replaceChildren(icon('tv', 14), ` ${v.online === false ? t('Offline') : v.on ? t('On') : t('Off')}`);
      const accent = tvColor(v);
      now.style.setProperty('--a', accent);
      now.classList.toggle('off', !v.on);
      badge.textContent = v.on ? (v.app || '').slice(0, 1) : '';
      badge.replaceChildren(v.on && v.app ? v.app.slice(0, 1) : icon(v.on ? 'apps' : 'tv', 18, 2));
      nowApp.textContent = v.online === false ? t('Offline') : !v.on ? t('Off') : v.app || t('Home screen');
      nowTitle.textContent = v.on && v.title ? v.title : v.on && v.playing === 'paused' ? t('Paused') : '';
      nowTitle.hidden = !nowTitle.textContent;
      playKey.replaceChildren(icon(v.playing === 'playing' ? 'pause' : 'play', 19, 2));
      for (const b of [...navRow.children, ...mediaRow.children]) b.hidden = !has(b.dataset.key);
      mediaRow.hidden = ![...mediaRow.children].some((b) => !b.hidden);
      pad.classList.toggle('dim', !v.on);
      // Volume.
      const level = feats.volume === 'level';
      levelRow.hidden = !level;
      stepRow.hidden = level || feats.volume === 'none' || (!has('volumeUp') && !has('volumeDown'));
      if (level) slider.set(v.volume ?? 0);
      mute.replaceChildren(icon(v.muted ? 'mute' : (v.volume ?? 50) < 35 ? 'volumeLow' : 'volume', 15, 2));
      mute.hidden = !level || !feats.mute;
      mute.classList.toggle('on', Boolean(v.muted));
      volumeValue.textContent = v.muted ? t('Muted') : Number.isFinite(v.volume) && level ? t('{percent}%', { percent: formatNumber(v.volume) }) : '';
      volumeLabel.hidden = levelRow.hidden && stepRow.hidden;
      // Digits and the extra keys only for an IR remote: a network TV has its inputs as chips.
      const ir = feats.estimated === true;
      const digits = ir && has('0');
      channelRow.hidden = !has('channelUp');
      for (const b of extraRow.children) b.hidden = !ir || !has(b.dataset.key);
      keypadBtn.hidden = !digits;
      if (!digits) { keypad.hidden = true; keypadBtn.classList.remove('on'); }
      extraRow.hidden = ![...extraRow.children].some((b) => !b.hidden);
      muteStep.hidden = !has('mute');
      estimated.hidden = !ir;
      // Apps and inputs.
      const apps = feats.apps;
      const ak = apps.map((a) => a.id).join();
      if (ak !== appsKey) {
        appsKey = ak;
        appsBox.replaceChildren(...apps.map((a) => appButton(a, () => { haptic('light'); store.tv(id, { app: a.id }); })));
      }
      for (const b of appsBox.children) b.classList.toggle('active', v.on && (b.dataset.id === v.appId || (!v.appId && b.textContent.slice(1) === v.app)));
      appsLabel.hidden = appsBox.hidden = !apps.length;
      const inputs = feats.sources;
      const ik = inputs.map((a) => a.id).join();
      if (ik !== inputsKey) {
        inputsKey = ik;
        inputsBox.replaceChildren(...inputs.map((a) => h('button.pill.tv-input', { 'data-id': a.id, onclick: () => { haptic('light'); store.tv(id, { source: a.id }); } }, icon('input', 14), a.name)));
      }
      for (const b of inputsBox.children) b.classList.toggle('active', v.on && b.dataset.id === v.source);
      inputsLabel.hidden = inputsBox.hidden = !inputs.length;
      textRow.hidden = !feats.text;
    },
  };
}
