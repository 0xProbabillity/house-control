// The control panel that lives in the menu bar popover: header, scenes, rooms,
// device tiles and the detail sheets for a light or an AC.
import * as THREE from 'three';
import { h, clamp, createSlider, createColorPad, openMenu, richText } from './dom.js';
import { icon } from './icons.js';
import { lightColor } from '../three/lights.js';

// The glow of an outlet that is on: what is plugged in has no colour of its own.
const OUTLET_ON = '#62f0a2';
import { MODE_COLORS } from '../three/ac.js';
import { AC_SWINGS, AC_TIMER_STEPS, PALETTE_COLORS } from '../store.js';
import { FESTIVE_PALETTES, FESTIVE_EFFECTS } from '../config.js';
import { t, tc, tn, formatDuration, formatNumber } from '../i18n.js';
import { haptic, isPhone, isNative, post } from '../bridge.js';
import { createCameraFeeds, cameraSheet, cameraTile } from './camera.js';
import { christmasSeason } from '../config.js';
import { vacuumTile, vacuumSheet, vacuumStatus, VACUUM_COLOR } from './vacuum.js';
import { tvTile, tvSheet, tvStatus, tvColor } from './tv.js';
import { airTile, airSheet, airCustomise } from './air.js';

// t() knows the language when this module loads, so the labels are translated once, here.
const MODE_LABEL = { cool: tc('ac mode', 'Cool'), heat: tc('ac mode', 'Heat'), dry: tc('ac mode', 'Dry'), fan: tc('ac mode', 'Fan'), auto: tc('ac mode', 'Auto') };
const FAN_LABEL = { auto: tc('fan speed', 'Auto'), low: tc('fan speed', 'Low'), medium: tc('fan speed', 'Medium'), high: tc('fan speed', 'High'), turbo: tc('fan speed', 'Turbo') };
// L1–L5 are the louvre positions as an AC's remote names them: not translated.
const SWING_LABEL = { swing: tc('airflow', 'Swing'), l1: 'L1', l2: 'L2', l3: 'L3', l4: 'L4', l5: 'L5', off: tc('airflow', 'Off') };
// The bulbs' colours and what they do, as the tree and garland sheets name them.
const PALETTE_LABEL = {
  multi: tc('lights', 'Multicolour'), warm: tc('lights', 'Warm white'), cool: tc('lights', 'Cool white'), blue: tc('lights', 'Blue'),
  icy: tc('lights', 'Icy'), red: tc('lights', 'Red'), green: tc('lights', 'Green'), purple: tc('lights', 'Purple'),
};
const EFFECT_LABEL = { steady: tc('lights', 'Steady'), twinkle: tc('lights', 'Twinkle'), chase: tc('lights', 'Chase'), fade: tc('lights', 'Fade') };
const EFFECT_ICON = { steady: 'bulb', twinkle: 'sparkles', chase: 'waves', fade: 'moon' };
/** A palette as a swatch: its colours side by side. */
export const paletteCss = (palette) => {
  const c = PALETTE_COLORS[palette] || PALETTE_COLORS.warm;
  return c.length === 1 ? c[0] : `linear-gradient(90deg, ${c.map((x, i) => `${x} ${(i / c.length) * 100}% ${((i + 1) / c.length) * 100}%`).join(', ')})`;
};
const festiveIcon = (cfg) => (cfg.festive?.kind === 'tree' ? 'tree' : 'garland');
const SWATCHES = ['#ff5a4f', '#ff9a3c', '#ffd84a', '#5fe08a', '#42d6e8', '#4f8dff', '#8b5cff', '#ff5fc4'];

const TEMP_GRADIENT = 'linear-gradient(90deg, #2f7df6 0%, #58b4f5 34%, #f3e2c0 62%, #f6a54a 82%, #f0762c 100%)';
const DIM_GRADIENT = 'linear-gradient(90deg, #4a4f5e 0%, #b9a98c 45%, #ffe2b0 100%)';
const KELVIN_GRADIENT = 'linear-gradient(90deg, #ff9438 0%, #ffbd7a 30%, #ffe2c2 62%, #dfe9ff 100%)';

const NAVY = new THREE.Color('#17274f');
const tmp = new THREE.Color();
const css = (c) => `#${c.getHexString()}`;

function lightStatus(cfg, s) {
  if (!s.on) return t('Off');
  if (cfg.festive) return EFFECT_LABEL[s.effect] || t('On');
  return cfg.capabilities.includes('brightness') ? t('{percent}%', { percent: formatNumber(Math.round(s.brightness * 100)) }) : t('On');
}

function acTemperatureColor(target, cfg) {
  const f = clamp((target - cfg.min) / (cfg.max - cfg.min), 0, 1);
  return tmp.set('#1c4fc0').lerp(new THREE.Color('#8a3d12'), f).clone();
}

export function createPanel(root, config, store, { onFocus, onMenu }) {
  const { state } = store;
  const ui = { room: 'all', sheet: null, level: config.levels[0].id };
  let world = null;
  const roomName = new Map(config.rooms.map((r) => [r.id, r.name]));
  const roomLevel = new Map(config.rooms.map((r) => [r.id, r.level]));
  const multiLevel = config.levels.length > 1;

  /* ---------- skeleton ---------- */

  const canvas = h('canvas', { tabindex: -1 });
  const tooltip = h('div.tooltip');
  const homeSub = h('div.home-sub');
  const power = h('button.round.power', { title: t('Everything on / off'), 'aria-label': t('Toggle everything'), onclick: toggleEverything }, icon('power', 21, 2.2));
  const gear = h('button.round', { title: t('Settings and floor plans'), 'aria-label': t('Settings and floor plans'), onclick: () => onMenu(gear) }, icon('settings', 17));
  // Shown while an AI assistant has a link to this home (AI Access on the Mac).
  const aiBadge = h('button.ai-badge', { hidden: true, title: t('An AI assistant has access — click to manage'), 'aria-label': t('AI access'),
    onclick: () => onMenu(aiBadge, 'agent') }, icon('sparkles', 13, 2.2), h('span', t('AI')));

  const scenes = h('div.scenes');
  const rooms = h('div.rooms');
  const listTitle = h('span.title');
  const grid = h('div.grid');
  const panel = h('section.panel',
    scenes, rooms,
    h('div.list-head', listTitle,
      h('button.pill', { onclick: () => bulk(true) }, t('All on')),
      h('button.pill', { onclick: () => bulk(false) }, t('All off'))),
    h('div.devices', grid));
  const sheet = h('section.sheet.hidden');
  sheet.inert = true;
  const toastEl = h('div.panel-toast');

  // A home on several floors: one button per floor under the 3D model, lowest first.
  const floorButtons = new Map();
  const floors = h('div.floors', { role: 'group', 'aria-label': t('Floors'), hidden: !multiLevel },
    config.levels.map((l) => {
      const count = h('span.count.zero', '0');
      const b = h('button.floor', { 'aria-label': l.name, onclick: () => { haptic('tick'); showLevel(l.id); } }, h('span', l.name), count);
      floorButtons.set(l.id, { b, count });
      return b;
    }));

  // Back from wherever the camera was moved to; only there while it is somewhere else.
  const viewReset = h('button.view-reset', {
    title: t('Reset view'),
    'aria-label': t('Reset view'),
    onclick: () => { haptic('tick'); world?.resetView(); },
  }, icon('fit', 15, 2));

  const clip = h('div.card-clip',
    h('div.stage', canvas, floors, viewReset),
    h('div.tint'),
    h('header.top',
      h('div.home', h('div.home-badge', icon('home', 17)),
        h('div', h('div.home-name', config.name), homeSub)),
      aiBadge, gear, power),
    tooltip, panel, sheet, toastEl);
  const card = h('div.card.booting', h('div.notch'), clip);
  root.replaceChildren(card);

  /* ---------- scenes ---------- */

  const sceneButtons = new Map();
  for (const s of config.scenes) {
    const b = h('button.scene', { onclick: () => { haptic('medium'); store.applyScene(s.id); } }, icon(s.icon, 19), s.name);
    sceneButtons.set(s.id, b);
    scenes.append(b);
  }
  // Christmas: a button of its own after the scenes, while the home has a tree or a garland or
  // it is the season. It dresses the home (snow, lights on the walls) and lights its trees.
  const festiveIds = store.festiveLights();
  const christmas = festiveIds.length || christmasSeason()
    ? h('button.scene.festive', {
      'aria-label': t('Christmas mode'),
      onclick: () => { haptic('medium'); store.setFestive(!state.festive); },
    }, icon('tree', 19), t('Christmas'))
    : null;
  if (christmas) scenes.append(christmas);
  if (!config.scenes.length && !christmas) scenes.style.display = 'none';

  /* ---------- rooms ---------- */

  const roomButtons = new Map();
  for (const r of [{ id: 'all', name: t('All') }, ...config.rooms]) {
    const count = h('span.count.zero', '0');
    const b = h('button.room', { onclick: () => { haptic('tick'); selectRoom(r.id); } }, r.name, count);
    roomButtons.set(r.id, { b, count });
    rooms.append(b);
  }

  function selectRoom(id) {
    if (ui.room === id) id = 'all';
    ui.room = id;
    layoutTiles();
    update();
    roomButtons.get(id).b.scrollIntoView({ behavior: 'smooth', inline: 'center', block: 'nearest' });
    onFocus(id === 'all' ? null : { kind: 'room', id });
  }

  // The model shows another floor; a room on a different one is let go.
  function showLevel(id) {
    if (ui.room !== 'all' && roomLevel.get(ui.room) !== id) { ui.room = 'all'; layoutTiles(); }
    world?.setLevel(id);
    levelShown(id);
  }

  function levelShown(id) {
    if (ui.level === id) return;
    ui.level = id;
    if (multiLevel && ui.room === 'all') layoutTiles();
    update();
  }

  function inScope(cfg) {
    return ui.room === 'all' || cfg.room === ui.room;
  }

  function bulk(on) {
    haptic('medium');
    if (ui.room === 'all') { store.setAllLights(on); return; }
    for (const l of config.lights) if (l.room === ui.room) store.setLight(l.id, { on });
  }

  function toggleEverything() {
    haptic('heavy');
    const anyOn = Object.values(state.lights).some((l) => l.on) || Object.values(state.acs).some((a) => a.on);
    if (anyOn) {
      store.setAllLights(false);
      for (const id of Object.keys(state.acs)) store.setAC(id, { on: false });
    } else {
      store.setAllLights(true);
    }
  }

  /* ---------- tiles ---------- */

  const tiles = new Map();

  function lightTile(cfg) {
    const dimmable = cfg.capabilities.includes('brightness');
    const hasSheet = cfg.capabilities.length > 0 || Boolean(cfg.festive);
    const sub = h('div.tile-sub');
    // A phone has no room for the button: touching and holding the tile opens the sheet there.
    const more = hasSheet && !isPhone
      ? h('button.tile-more', { 'aria-label': t('{name} settings', { name: cfg.name }), onclick: (e) => { e.stopPropagation(); openSheet({ kind: 'light', id: cfg.id }); } }, icon('sliders', 15))
      : null;
    const el = h(`div.tile${dimmable ? '.dimmable' : ''}${cfg.festive ? '.festive' : ''}`, { role: 'button', tabindex: 0, 'aria-label': cfg.name },
      h('div.bubble', icon(cfg.outlet ? 'plug' : cfg.festive ? festiveIcon(cfg) : cfg.type, 19)),
      h('div.tile-text', h('div.tile-name', cfg.name), sub),
      more,
      h('div.tile-level'));

    // Tap toggles; dragging sideways dims (HomeKit-style).
    let gesture = null;
    el.addEventListener('pointerdown', (ev) => {
      if (ev.target.closest('.tile-more') || ev.button !== 0) return;
      el.setPointerCapture(ev.pointerId);
      const s = state.lights[cfg.id];
      gesture = { x: ev.clientX, y: ev.clientY, start: s.on ? s.brightness : 0, moved: false, step: null };
      el.classList.add('pressed');
      if (isPhone && hasSheet) {
        gesture.hold = setTimeout(() => {
          if (!gesture || gesture.moved) return;
          gesture = null;
          el.classList.remove('pressed');
          haptic('medium');
          openSheet({ kind: 'light', id: cfg.id });
        }, 420);
      }
    });
    el.addEventListener('pointermove', (ev) => {
      if (!gesture) return;
      const dx = ev.clientX - gesture.x;
      if (Math.hypot(dx, ev.clientY - gesture.y) > 8) clearTimeout(gesture.hold);
      // A mostly vertical move is the list being scrolled, not a dim.
      if (!gesture.moved && dimmable && Math.abs(dx) > 6 && Math.abs(dx) > Math.abs(ev.clientY - gesture.y)) {
        gesture.moved = true;
        el.classList.add('dragging');
      }
      if (gesture.moved) {
        const b = clamp(gesture.start + dx / el.clientWidth, 0, 1);
        const step = Math.round(b * 20);
        if (step !== gesture.step) { if (gesture.step !== null) haptic('tick'); gesture.step = step; }
        store.setLight(cfg.id, b < 0.04 ? { on: false } : { on: true, brightness: b });
      }
    });
    const finish = (ev) => {
      if (!gesture) return;
      const tapped = !gesture.moved && ev.type === 'pointerup';
      clearTimeout(gesture.hold);
      gesture = null;
      el.classList.remove('pressed', 'dragging');
      if (tapped) toggleLight(cfg.id);
    };
    el.addEventListener('pointerup', finish);
    el.addEventListener('pointercancel', finish);
    el.addEventListener('keydown', (ev) => {
      if (ev.key === ' ' || ev.key === 'Enter') { ev.preventDefault(); toggleLight(cfg.id); }
    });

    return {
      el, cfg, kind: 'light',
      update() {
        const s = state.lights[cfg.id];
        el.classList.toggle('on', s.on);
        el.style.setProperty('--c', cfg.outlet ? OUTLET_ON : cfg.festive ? (PALETTE_COLORS[s.palette] || PALETTE_COLORS.warm)[0] : css(lightColor(s, tmp)));
        if (cfg.festive) el.style.setProperty('--festive', paletteCss(s.palette));
        el.style.setProperty('--level', s.on ? String(s.brightness) : '0');
        // On a phone the group heading above the tile already names the room.
        sub.textContent = ui.room === 'all' && !isPhone ? `${lightStatus(cfg, s)} · ${roomName.get(cfg.room)}` : lightStatus(cfg, s);
      },
    };
  }

  function acTile(cfg) {
    const sub = h('div.tile-sub');
    const value = h('div.value');
    const bubble = h('div.bubble');
    const step = (d) => (e) => {
      e.stopPropagation();
      haptic('tick');
      const s = state.acs[cfg.id];
      store.setAC(cfg.id, { on: true, target: s.target + d });
    };
    const el = h('div.tile.ac', { role: 'button', tabindex: 0, 'aria-label': cfg.name, onclick: () => openSheet({ kind: 'ac', id: cfg.id }) },
      bubble,
      h('div.tile-text', h('div.tile-name', cfg.name), sub),
      h('div.stepper',
        h('button', { 'aria-label': t('Cooler'), onclick: step(-1) }, icon('minus', 15, 2.2)),
        value,
        h('button', { 'aria-label': t('Warmer'), onclick: step(1) }, icon('plus', 15, 2.2))),
      h('button.mini-power', { 'aria-label': t('{name} power', { name: cfg.name }), onclick: (e) => { e.stopPropagation(); haptic('medium'); store.setAC(cfg.id, { on: !state.acs[cfg.id].on }); } }, icon('power', 16, 2.2)));
    el.addEventListener('keydown', (ev) => { if (ev.key === 'Enter') openSheet({ kind: 'ac', id: cfg.id }); });
    let shownMode = null;
    return {
      el, cfg, kind: 'ac',
      update() {
        const s = state.acs[cfg.id];
        el.classList.toggle('on', s.on);
        el.classList.toggle('idle', s.on && s.idle);
        el.style.setProperty('--c', MODE_COLORS[s.mode]);
        if (shownMode !== s.mode) { bubble.replaceChildren(icon(s.mode, 19)); shownMode = s.mode; }
        value.textContent = `${s.target}°`;
        const left = store.timerLeft(cfg.id);
        const status = !s.on ? t('Off') : s.idle ? t('Idle') : MODE_LABEL[s.mode];
        // A running timer takes the room temperature's place: it is what matters until then.
        if (left) sub.replaceChildren(`${status} · `, icon('timer', 11, 2.4), formatDuration(left));
        else sub.textContent = `${status} · ${t('Room {temp}°', { temp: formatNumber(s.roomTemp, isPhone ? 0 : 1) })}`;
        el.classList.toggle('timed', Boolean(left));
      },
    };
  }

  const feeds = createCameraFeeds(store, () => world);

  /* ---------- air quality monitors ---------- */

  // Not part of the floor plan: they come and go with what the native side reports.
  const airTiles = new Map();
  const airLabel = h('div.group-label', t('Air'));
  const emptyLabel = h('div.group-label', t('No devices in this room yet'));

  function syncAir() {
    let changed = false;
    for (const [id, tile] of airTiles) if (!store.airMonitor(id)) { tile.el.remove(); airTiles.delete(id); changed = true; }
    for (const { id } of state.air) {
      if (airTiles.has(id)) continue;
      airTiles.set(id, airTile({ store, id, open: () => openSheet({ kind: 'air', id }) }));
      changed = true;
    }
    if (changed) placeAir();
    for (const tile of airTiles.values()) tile.update();
  }

  // Adds what is missing without touching the other tiles, so the list neither jumps nor replays.
  function placeAir() {
    const shown = ui.room === 'all' && airTiles.size > 0;
    emptyLabel.hidden = shown;
    if (!shown) { airLabel.remove(); return; }
    const hint = grid.querySelector('.grid-hint');
    for (const el of [airLabel, ...[...airTiles.values()].map((tile) => tile.el)]) if (el.parentNode !== grid) grid.insertBefore(el, hint);
  }

  for (const cfg of config.acs) tiles.set(cfg.id, acTile(cfg));
  for (const cfg of config.cameras) {
    tiles.set(cfg.id, cameraTile({
      store, feeds, cfg,
      open: () => openSheet({ kind: 'camera', id: cfg.id }),
      // On a phone the group heading above the tile already names the room.
      roomLabel: () => (ui.room === 'all' && !isPhone ? roomName.get(cfg.room) : ''),
    }));
  }
  for (const cfg of config.vacuums || []) {
    tiles.set(cfg.id, vacuumTile({
      store, cfg,
      open: () => openSheet({ kind: 'vacuum', id: cfg.id }),
      roomLabel: () => (ui.room === 'all' && !isPhone ? roomName.get(cfg.room) : ''),
    }));
  }
  for (const cfg of config.tvs || []) {
    tiles.set(cfg.id, tvTile({
      store, cfg,
      open: () => openSheet({ kind: 'tv', id: cfg.id }),
      roomLabel: () => (ui.room === 'all' && !isPhone ? roomName.get(cfg.room) : ''),
    }));
  }
  for (const cfg of config.lights) tiles.set(cfg.id, lightTile(cfg));

  function toggleLight(id) {
    haptic('light');
    world?.lights.get(id)?.bump();
    store.toggleLight(id);
  }

  function layoutTiles() {
    const nodes = [];
    let i = 0;
    const add = (tile) => { tile.el.style.setProperty('--i', i++); nodes.push(tile.el); };
    // On several floors the one on show comes first, each under its own heading.
    const levels = [...config.levels].sort((a, b) => (b.id === ui.level) - (a.id === ui.level));
    for (const level of levels) {
      const before = nodes.length;
      for (const room of config.rooms) {
        if (room.level !== level.id || (ui.room !== 'all' && room.id !== ui.room)) continue;
        const devices = [...tiles.values()].filter((t) => t.cfg.room === room.id);
        if (!devices.length) continue;
        if (ui.room === 'all') nodes.push(h('div.group-label', room.name));
        devices.filter((t) => t.kind === 'ac').forEach(add);
        devices.filter((t) => t.kind === 'camera').forEach(add);
        devices.filter((t) => t.kind === 'tv').forEach(add);
        devices.filter((t) => t.kind === 'vacuum').forEach(add);
        devices.filter((t) => t.kind === 'light').forEach(add);
      }
      if (multiLevel && ui.room === 'all' && nodes.length > before) nodes.splice(before, 0, h('div.level-label', level.name));
    }
    if (!nodes.length) nodes.push(emptyLabel);
    else if (isPhone && config.lights.some((l) => l.capabilities.length && inScope(l))) {
      nodes.push(h('div.grid-hint', t('Touch and hold a light for brightness and colour')));
    }
    grid.replaceChildren(...nodes);
    for (const tile of airTiles.values()) tile.el.style.setProperty('--i', i++);
    placeAir();
    grid.parentElement.scrollTop = 0;
  }

  /* ---------- sheets ---------- */

  let sheetView = null;

  function openSheet(target) {
    sheetView?.dispose?.();
    ui.sheet = target;
    sheetView = target.kind === 'air' ? (target.customise
      ? airCustomise({ store, id: target.id, head: sheetHead, clip, back: () => openSheet({ kind: 'air', id: target.id }) })
      : airSheet({ store, id: target.id, head: sheetHead, customise: () => openSheet({ ...target, customise: true }) }))
      : target.kind === 'ac' ? acSheet(target.id)
      : target.kind === 'tv' ? tvSheet({ store, id: target.id, head: sheetHead, toast: (text) => api.toast(text) })
      : target.kind === 'vacuum' ? vacuumSheet({ store, id: target.id, head: sheetHead, clip, toast: (text) => api.toast(text) })
      : target.kind === 'camera' ? cameraSheet({ store, feeds, id: target.id, head: sheetHead, clip, roomName: roomName.get(store.cameraCfg.get(target.id).room), toast: (text) => api.toast(text) })
        : store.lightCfg.get(target.id)?.festive ? festiveSheet(target.id) : lightSheet(target.id);
    sheet.classList.toggle('camera', target.kind === 'camera');
    sheet.classList.toggle('tv', target.kind === 'tv');
    sheet.replaceChildren(...sheetView.nodes);
    sheetView.start?.();
    sheet.scrollTop = 0;
    panel.classList.add('hidden');
    sheet.classList.remove('hidden');
    panel.inert = true;
    sheet.inert = false;
    card.classList.add('detail');
    hideTooltip();
    update();
    fitSheet();
    // A monitor has no place in the model: the whole home stays in view.
    if (target.kind === 'air') onFocus(null);
    else onFocus(target.kind === 'ac' || target.kind === 'camera' || target.kind === 'vacuum' || target.kind === 'tv' || store.lightCfg.get(target.id)?.festive ? target : { kind: 'room', id: store.lightCfg.get(target.id).room });
  }

  function closeSheet() {
    if (!ui.sheet) return false;
    ui.sheet = null;
    sheetView?.dispose?.();
    sheetView = null;
    sheet.classList.add('hidden');
    panel.classList.remove('hidden');
    panel.inert = false;
    sheet.inert = true;
    card.classList.remove('detail');
    fitSheet();
    onFocus(ui.room === 'all' ? null : { kind: 'room', id: ui.room });
    update();
    return true;
  }

  // On a phone the sheet sits under the 3D model, and a colour light's (or an AC's with every
  // function) is taller than the room the model leaves it on most iPhones: the model gives up
  // what the sheet needs, down to a floor, and whatever still does not fit scrolls. A layout that
  // fixes where the controls start (beside the model, or a Duo's crease or fold) only scrolls.
  const STAGE_FLOOR = 0.3;
  const STAGE_FLOOR_PX = 210;
  let fitted = null;
  function fitSheet() {
    fitStage();
    markMore();
  }
  function fitStage() {
    const html = document.documentElement;
    const own = isPhone && ui.sheet && !html.classList.contains('split') && !html.classList.contains('table')
      && !html.style.getPropertyValue('--split-start');
    card.style.removeProperty('--stage-h');
    if (!own) { fitted = null; return; }
    const stage = clip.querySelector('.stage');
    const full = stage.offsetHeight;
    const top = sheet.offsetTop;
    // The sheet's own height, as tall as its content: pinned to the bottom it would only fill the gap.
    const { bottom, height } = sheet.style;
    sheet.style.bottom = 'auto';
    sheet.style.height = 'auto';
    const natural = sheet.offsetHeight;
    sheet.style.bottom = bottom;
    sheet.style.height = height;
    const room = card.clientHeight - top;
    if (natural <= room) { fitted = null; return; }
    const floor = Math.max(STAGE_FLOOR_PX, Math.round(card.clientHeight * STAGE_FLOOR));
    fitted = Math.max(floor, Math.round(full - (natural - room)));
    if (fitted < full) card.style.setProperty('--stage-h', `${fitted}px`);
  }
  // `scrolls`: a swipe up or down on its sliders and colour pad scrolls it (style.css, dom.js).
  const markMore = () => {
    sheet.classList.toggle('more', sheet.scrollHeight - sheet.scrollTop - sheet.clientHeight > 2);
    sheet.classList.toggle('scrolls', isPhone && sheet.scrollHeight > sheet.clientHeight + 2);
  };
  sheet.addEventListener('scroll', markMore, { passive: true });
  new ResizeObserver(markMore).observe(sheet);
  window.addEventListener('resize', () => { if (ui.sheet) fitSheet(); });

  function sheetHead(name, sub, powerBtn, back = closeSheet) {
    return h('div.sheet-head',
      h('button.round', { 'aria-label': t('Back'), onclick: back }, icon('back', 19, 2.2)),
      h('div.sheet-title', h('div.sheet-name', name), sub),
      powerBtn);
  }

  function bigNumber(unit) {
    const num = h('span.num');
    const el = h('div.big', num, h('small', unit));
    let shown = null;
    return {
      el,
      set(value, off) {
        el.classList.toggle('off', off);
        if (value === shown) return;
        if (shown !== null) {
          num.classList.remove('tick-up', 'tick-down');
          void num.offsetWidth;
          num.classList.add(value > shown ? 'tick-up' : 'tick-down');
        }
        num.textContent = value;
        shown = value;
      },
    };
  }

  function acSheet(id) {
    const cfg = store.acCfg.get(id);
    const s = () => state.acs[id];
    const set = (patch) => store.setAC(id, patch);
    const sub = h('div.sheet-sub');
    const powerBtn = h('button.round.power', { 'aria-label': t('Power'), onclick: () => { haptic('medium'); set({ on: !s().on }); } }, icon('power', 21, 2.2));
    const big = bigNumber('°C');
    const eco = h('button.toggle-chip', { onclick: () => { haptic('light'); set({ eco: !s().eco }); } }, icon('leaf', 17), t('Eco Mode'), h('span.switch'));
    // The auto-off timer: a choice of how long, or the time left and a way to cancel it.
    const timerValue = h('span.timer-value');
    const timer = h('button.toggle-chip.timer-chip', {
      'aria-haspopup': 'menu',
      onclick: () => {
        haptic('light');
        const left = store.timerLeft(id);
        const items = AC_TIMER_STEPS.map((m) => ({ label: formatDuration(m), action: () => { haptic('light'); store.setTimer(id, m); } }));
        if (left) items.push('-', { label: t('Cancel timer'), action: () => { haptic('light'); store.setTimer(id, 0); } });
        timer.classList.add('open');
        openMenu(clip, timer, items, { title: t('Switch off in'), onClose: () => timer.classList.remove('open') });
      },
    }, icon('timer', 17), timerValue);
    const chips = h('div.chips', eco, timer);
    const slider = createSlider({
      min: cfg.min, max: cfg.max, value: s().target, gradient: TEMP_GRADIENT,
      labels: [`${cfg.min}°`, `${cfg.max}°`],
      onInput: (v) => set({ on: true, target: v }),
    });

    const features = () => store.acFeatures(id);
    const option = (key, label, labels, values, iconName) => {
      const value = h('div.option-value');
      let holder = h('span');
      const el = h('button.option', { onclick: () => {
        el.classList.add('open');
        openMenu(clip, el, values().map((v) => ({
          label: labels[v], selected: s()[key] === v, icon: s()[key] === v ? icon('check', 16, 2.4) : null,
          action: () => { haptic('light'); set(key === 'mode' ? { on: true, mode: v } : { [key]: v }); },
        })), { onClose: () => el.classList.remove('open') });
      } }, holder, h('span.corner', icon('down', 15, 2.2)), h('div.option-label', label), value);
      let shown = null;
      return {
        el,
        update() {
          value.textContent = labels[s()[key]];
          const ic = iconName || s().mode;
          if (shown !== ic) {
            const next = icon(ic, 24, 1.6);
            holder.replaceWith(next);
            holder = next;
            shown = ic;
          }
        },
      };
    };

    const mode = option('mode', t('Mode'), MODE_LABEL, () => features().modes, null);
    const fan = option('fan', isPhone ? tc('fan speed', 'Fan') : t('Fan speed'), FAN_LABEL, () => features().fans, 'fan');
    const swing = option('swing', t('Airflow'), SWING_LABEL, () => AC_SWINGS, 'wind');
    const sleepValue = h('div.option-value');
    const sleep = h('button.option', { onclick: () => { haptic('light'); set({ sleep: !s().sleep }); } },
      icon('moon', 24, 1.6), h('span.corner.dot'), h('div.option-label', t('Sleep')), sleepValue);
    const options = h('div.options', mode.el, fan.el, sleep, swing.el);

    return {
      nodes: [
        sheetHead(cfg.name, sub, powerBtn),
        h('div.readout', big.el, chips),
        h('div.slider-row',
          h('button.round', { 'aria-label': t('Cooler'), onclick: () => { haptic('tick'); set({ on: true, target: s().target - 1 }); } }, icon('minus', 18, 2.2)),
          slider.el,
          h('button.round', { 'aria-label': t('Warmer'), onclick: () => { haptic('tick'); set({ on: true, target: s().target + 1 }); } }, icon('plus', 18, 2.2))),
        options,
      ],
      update() {
        const a = s();
        // A real AC only shows the controls it has a function for.
        const f = features();
        const shown = [[mode.el, f.modes.length > 0], [fan.el, f.fans.length > 0], [sleep, f.sleep], [swing.el, f.swing]];
        for (const [el, on] of shown) el.hidden = !on;
        eco.hidden = !f.eco;
        const left = store.timerLeft(id);
        timer.classList.toggle('on', Boolean(left));
        timerValue.textContent = left ? t('Off in {time}', { time: formatDuration(left) }) : t('Timer');
        timer.setAttribute('aria-label', left ? t('Timer: off in {time}', { time: formatDuration(left) }) : t('Auto-off timer'));
        options.style.gridTemplateColumns = `repeat(${shown.filter(([, on]) => on).length || 1}, minmax(0, 1fr))`;
        powerBtn.classList.toggle('on', a.on);
        sub.replaceChildren(icon('thermo', 14), ...richText(t('Room **{temp}°C**', { temp: formatNumber(a.roomTemp, 1) })),
          h('span.live', { style: { background: a.on ? MODE_COLORS[a.mode] : 'rgba(255,255,255,.25)', boxShadow: a.on && !a.idle ? `0 0 8px ${MODE_COLORS[a.mode]}` : 'none' } }));
        big.set(a.target, !a.on);
        slider.set(a.target);
        eco.classList.toggle('on', a.eco);
        mode.update(); fan.update(); swing.update();
        sleep.classList.toggle('active', a.sleep);
        sleepValue.textContent = a.sleep ? t('On') : t('Off');
        // A value too long for its tile (some languages' mode names) steps down a size.
        for (const v of options.querySelectorAll('.option-value, .option-label')) {
          v.classList.remove('tight');
          if (v.scrollWidth > v.clientWidth + 1) v.classList.add('tight');
        }
      },
    };
  }

  function lightSheet(id) {
    const cfg = store.lightCfg.get(id);
    const s = () => state.lights[id];
    const set = (patch) => store.setLight(id, patch);
    const caps = cfg.capabilities;
    const sub = h('div.sheet-sub');
    const powerBtn = h('button.round.power', { 'aria-label': t('Power'), onclick: () => toggleLight(id) }, icon('power', 21, 2.2));
    const big = bigNumber('%');
    const nodes = [sheetHead(cfg.name, sub, powerBtn), h('div.readout', big.el)];
    const sliders = {};

    if (caps.includes('brightness')) {
      sliders.brightness = createSlider({
        min: 5, max: 100, value: Math.round(s().brightness * 100), gradient: DIM_GRADIENT, detent: 5,
        onInput: (v) => set({ on: true, brightness: v / 100 }),
      });
      nodes.push(h('div.slider-row',
        h('button.round', { 'aria-label': t('Dimmer'), onclick: () => { haptic('tick'); set({ on: true, brightness: s().brightness - 0.1 }); } }, icon('dim', 18)),
        sliders.brightness.el,
        h('button.round', { 'aria-label': t('Brighter'), onclick: () => { haptic('tick'); set({ on: true, brightness: s().brightness + 0.1 }); } }, icon('bright', 18))));
    }
    let kelvinLabel = null;
    if (caps.includes('temp')) {
      kelvinLabel = h('span');
      sliders.temp = createSlider({
        min: 2200, max: 6500, step: 100, value: s().temp, gradient: KELVIN_GRADIENT, compact: true, detent: 500,
        onInput: (v) => set({ on: true, temp: v }),
      });
      nodes.push(h('div.field-label', h('span', t('Colour temperature')), kelvinLabel), h('div.slider-row', sliders.temp.el));
    }
    let swatches = [];
    let pad = null;
    let colorLabel = null;
    if (caps.includes('color')) {
      colorLabel = h('span');
      pad = createColorPad({ value: s().color, onInput: (c) => set({ on: true, color: c }) });
      swatches = SWATCHES.map((c) => h('button.swatch', { 'aria-label': t('Colour {hex}', { hex: c }), vars: { '--sw': c }, onclick: () => { haptic('light'); set({ on: true, color: c }); } }));
      nodes.push(h('div.field-label', h('span', t('Colour')), colorLabel), pad.el, h('div.swatches', swatches));
    } else {
      nodes.push(h('div.sheet-note', icon(cfg.type, 20),
        isPhone
          ? t('{room} · drag across a light tile to dim it, or tap the lamp in the 3D view to toggle.', { room: roomName.get(cfg.room) })
          : t('{room} · drag across a light tile to dim it, or click the lamp in the 3D view to toggle.', { room: roomName.get(cfg.room) })));
    }

    return {
      nodes,
      update() {
        const l = s();
        powerBtn.classList.toggle('on', l.on);
        sub.replaceChildren(roomName.get(cfg.room), ' · ', h('b', l.on ? t('On') : t('Off')));
        big.set(caps.includes('brightness') ? Math.round(l.brightness * 100) : l.on ? 100 : 0, !l.on);
        sliders.brightness?.set(Math.round(l.brightness * 100));
        sliders.temp?.set(l.temp);
        if (kelvinLabel) kelvinLabel.textContent = l.color ? '—' : `${l.temp} K`;
        swatches.forEach((el, i) => el.classList.toggle('selected', l.color?.toLowerCase() === SWATCHES[i]));
        pad?.set(l.color);
        if (colorLabel) colorLabel.textContent = l.color ? l.color.toUpperCase() : t('White');
      },
    };
  }

  // A Christmas tree or a garland: the colour of its bulbs and what they do, its brightness when
  // it dims, and a way to the editor for the rest of its look (style, height, decorations).
  function festiveSheet(id) {
    const cfg = store.lightCfg.get(id);
    const s = () => state.lights[id];
    const set = (patch) => store.setLight(id, patch);
    const tree = cfg.festive.kind === 'tree';
    const sub = h('div.sheet-sub');
    const powerBtn = h('button.round.power', { 'aria-label': t('Power'), onclick: () => toggleLight(id) }, icon('power', 21, 2.2));
    const paletteLabel = h('span');
    const palettes = FESTIVE_PALETTES.map((p) => h('button.swatch.bulbs', {
      'aria-label': PALETTE_LABEL[p], title: PALETTE_LABEL[p], vars: { '--sw': paletteCss(p), '--glow': PALETTE_COLORS[p][0] },
      onclick: () => { haptic('light'); set({ on: true, palette: p }); },
    }));
    const effects = FESTIVE_EFFECTS.map((e) => h('button.option.effect', {
      'aria-label': EFFECT_LABEL[e],
      onclick: () => { haptic('light'); set({ on: true, effect: e }); },
    }, icon(EFFECT_ICON[e], 24, 1.6), h('span.corner.dot'), h('div.option-label', EFFECT_LABEL[e])));
    const nodes = [sheetHead(cfg.name, sub, powerBtn),
      h('div.field-label', h('span', t('Lights')), paletteLabel), h('div.swatches.palettes', palettes),
      h('div.field-label', h('span', t('Effect'))), h('div.options.effects', effects)];
    let slider = null;
    if (cfg.capabilities.includes('brightness')) {
      slider = createSlider({
        min: 5, max: 100, value: Math.round(s().brightness * 100), gradient: DIM_GRADIENT, detent: 5,
        onInput: (v) => set({ on: true, brightness: v / 100 }),
      });
      nodes.push(h('div.field-label', h('span', t('Brightness'))), h('div.slider-row', slider.el));
    }
    const look = tree ? t('Style, height, colour, baubles and topper are set in the editor.') : t('Style and length are set in the editor.');
    nodes.push(h('div.sheet-note.festive-note', icon(festiveIcon(cfg), 20), h('span', look),
      isNative ? h('button.pill', { onclick: () => post('openEditor', { section: `light:${id}` }) }, icon('edit', 13, 2.2), t('Change the look')) : null));
    return {
      nodes,
      update() {
        const l = s();
        powerBtn.classList.toggle('on', l.on);
        sub.replaceChildren(roomName.get(cfg.room), ' · ', h('b', l.on ? EFFECT_LABEL[l.effect] : t('Off')));
        paletteLabel.textContent = PALETTE_LABEL[l.palette] || '';
        palettes.forEach((el, i) => el.classList.toggle('selected', FESTIVE_PALETTES[i] === l.palette));
        effects.forEach((el, i) => el.classList.toggle('active', FESTIVE_EFFECTS[i] === l.effect));
        slider?.set(Math.round(l.brightness * 100));
      },
    };
  }

  /* ---------- tooltip ---------- */

  function hideTooltip() { tooltip.classList.remove('show'); }

  function showTooltip(hit) {
    if (!hit) { hideTooltip(); return; }
    let name;
    let status;
    let on;
    let color;
    if (hit.kind === 'tv') {
      const s = state.tvs[hit.id];
      name = store.tvCfg.get(hit.id).name; status = tvStatus(s); on = s.on; color = tvColor(s);
    } else if (hit.kind === 'vacuum') {
      const cfg = store.vacuumCfg.get(hit.id);
      const s = state.vacuums[hit.id];
      name = cfg.name; status = vacuumStatus(s); on = ['cleaning', 'returning'].includes(s.status); color = VACUUM_COLOR[s.status] || VACUUM_COLOR.idle;
    } else if (hit.kind === 'camera') {
      const cfg = store.cameraCfg.get(hit.id);
      const s = state.cameras[hit.id];
      name = cfg.name; status = s.on ? (s.record ? t('Recording') : tc('camera', 'Live')) : t('Privacy mode'); on = s.on; color = s.record ? '#ff4157' : '#4fa8ff';
    } else if (hit.kind === 'light') {
      const cfg = store.lightCfg.get(hit.id);
      const s = state.lights[hit.id];
      name = cfg.name; status = lightStatus(cfg, s); on = s.on;
      color = cfg.outlet ? OUTLET_ON : cfg.festive ? (PALETTE_COLORS[s.palette] || PALETTE_COLORS.warm)[0] : css(lightColor(s, tmp));
    } else {
      const cfg = store.acCfg.get(hit.id);
      const s = state.acs[hit.id];
      name = cfg.name; status = s.on ? t('{mode} {temp}°', { mode: s.idle ? t('Idle') : MODE_LABEL[s.mode], temp: s.target }) : t('Off'); on = s.on && !s.idle; color = MODE_COLORS[s.mode];
    }
    tooltip.replaceChildren(h('i.dot'), name, h('span', status));
    tooltip.classList.toggle('on', on);
    tooltip.style.setProperty('--dot', color);
    tooltip.style.left = `${clamp(hit.x, 70, card.clientWidth - 70)}px`;
    tooltip.style.top = `${Math.max(64, hit.y)}px`;
    tooltip.classList.add('show');
  }

  /* ---------- derived state ---------- */

  function mood() {
    if (ui.sheet?.kind === 'camera' || ui.sheet?.kind === 'vacuum' || ui.sheet?.kind === 'tv') return NAVY.clone().multiplyScalar(0.7);
    if (ui.sheet?.kind === 'ac') {
      const a = state.acs[ui.sheet.id];
      if (!a.on) return NAVY.clone().multiplyScalar(0.8);
      if (a.mode === 'cool' || a.mode === 'heat' || a.mode === 'auto') return acTemperatureColor(a.target, store.acCfg.get(ui.sheet.id));
      return new THREE.Color(MODE_COLORS[a.mode]).multiplyScalar(0.38);
    }
    const sum = new THREE.Color(0, 0, 0);
    let weight = 0;
    for (const cfg of config.lights) {
      const s = state.lights[cfg.id];
      if (!s.on || cfg.outlet) continue; // an outlet does not light the room
      const w = (cfg.capabilities.includes('brightness') ? s.brightness : 1) * (cfg.festive ? 0.6 : 1);
      if (cfg.festive) tmp.set((PALETTE_COLORS[s.palette] || PALETTE_COLORS.warm)[0]); else lightColor(s, tmp);
      sum.r += tmp.r * w; sum.g += tmp.g * w; sum.b += tmp.b * w;
      weight += w;
    }
    if (!weight) return NAVY.clone();
    sum.multiplyScalar(0.42 / weight);
    return NAVY.clone().lerp(sum, clamp(weight / 3.5, 0.25, 0.8));
  }

  function update() {
    // Its monitor is gone: closing the sheet updates everything else.
    if (ui.sheet?.kind === 'air' && !store.airMonitor(ui.sheet.id)) { closeSheet(); return; }
    const lights = Object.values(state.lights);
    const onCount = lights.filter((l) => l.on).length;
    const acsOn = Object.values(state.acs).filter((a) => a.on);
    const anyOn = onCount > 0 || acsOn.length > 0;

    homeSub.replaceChildren(
      h('span.live', { style: anyOn ? {} : { background: 'rgba(255,255,255,.25)', boxShadow: 'none' } }),
      ...richText(onCount ? tn(onCount, '**{n} of {total}** lights on', '**{n} of {total}** lights on', { total: lights.length }) : t('**No** lights on')),
      acsOn.length ? ` · ${t('AC {temp}°', { temp: acsOn[0].target })}` : '');
    power.classList.toggle('on', anyOn);

    for (const [id, b] of sceneButtons) b.classList.toggle('active', store.sceneActive(id));
    if (christmas) { christmas.classList.toggle('active', state.festive); christmas.setAttribute('aria-pressed', String(state.festive)); }
    card.classList.toggle('festive', state.festive);

    for (const [id, { b, count }] of roomButtons) {
      b.classList.toggle('active', ui.room === id);
      const n = config.lights.filter((l) => (id === 'all' || l.room === id) && state.lights[l.id].on).length;
      count.textContent = n;
      count.classList.toggle('zero', n === 0 || id === 'all');
    }
    for (const [id, { b, count }] of floorButtons) {
      b.classList.toggle('active', ui.level === id);
      b.setAttribute('aria-pressed', String(ui.level === id));
      const n = config.lights.filter((l) => l.level === id && state.lights[l.id].on).length;
      count.textContent = n;
      count.classList.toggle('zero', n === 0);
    }

    const scoped = config.lights.filter(inScope);
    const scopedOn = scoped.filter((l) => state.lights[l.id].on).length;
    listTitle.replaceChildren(h('b', ui.room === 'all' ? t('Whole home') : roomName.get(ui.room)),
      ` · ${tn(scopedOn, '{n} of {total} on', '{n} of {total} on', { total: scoped.length })}`);

    for (const tile of tiles.values()) tile.update();
    syncAir();
    sheetView?.update();
    const m = css(mood());
    card.style.setProperty('--mood', m);
  }

  store.on(() => update());
  window.addEventListener('keydown', (ev) => {
    if (ev.key !== 'Escape') return;
    if (sheetView?.back?.()) return;
    if (!closeSheet()) onMenu(null, 'escape');
  });

  syncAir();
  layoutTiles();
  update();

  const api = {
    canvas,
    card,
    attach(w) { world = w; card.classList.remove('booting'); levelShown(w.level); },
    /** The model went to another floor by itself (a room or a device on it was picked). */
    levelShown,
    viewMoved(moved) { viewReset.classList.toggle('show', moved); },
    showTooltip,
    openSheet,
    closeSheet,
    selectRoom,
    toggleLight,
    get room() { return ui.room; },
    setNotch(x) { card.style.setProperty('--notch-x', `${x}px`); },
    setAgentLive(live) { aiBadge.hidden = !live; },
    /** Where the controls start changed: an open sheet takes the room it needs again. */
    refit() { if (ui.sheet) fitSheet(); },
    /** The stage and the controls moved (a Duo folded or opened): the controls settle in place. */
    relayout() {
      fitSheet();
      card.classList.remove('relayout');
      void card.offsetWidth; // restarts the animation
      card.classList.add('relayout');
      clearTimeout(card.relayoutTimer);
      card.relayoutTimer = setTimeout(() => card.classList.remove('relayout'), 600);
    },
    /** `ai`: something an AI assistant did (who, what), instead of an error. */
    toast(text, ai = null) {
      toastEl.replaceChildren(...(ai ? [h('span.toast-ai', icon('sparkles', 13, 2.2), ai), h('span', text)] : [text]));
      toastEl.classList.toggle('ai', Boolean(ai));
      toastEl.classList.add('show');
      clearTimeout(toastEl.timer);
      toastEl.timer = setTimeout(() => toastEl.classList.remove('show'), 3200);
    },
    anchorMenu: clip,
  };
  return api;
}
