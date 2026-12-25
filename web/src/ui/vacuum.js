// A robot vacuum in the panel: its tile (where it is in its day, its battery, a button to start
// or pause it) and its sheet (clean, go home, find it, one room or a few, suction and water).
import { h, openMenu } from './dom.js';
import { icon } from './icons.js';
import { t, tc, formatNumber, formatDuration } from '../i18n.js';
import { haptic } from '../bridge.js';

// t() knows the language when this module loads, so the labels are translated once, here.
export const VACUUM_STATUS = {
  docked: tc('vacuum', 'Docked'), charging: tc('vacuum', 'Charging'), cleaning: tc('vacuum', 'Cleaning'),
  returning: tc('vacuum', 'Going home'), paused: tc('vacuum', 'Paused'), idle: tc('vacuum', 'Stopped'), error: tc('vacuum', 'Needs help'),
};
const FAN_LABEL = { quiet: tc('suction', 'Quiet'), balanced: tc('suction', 'Balanced'), turbo: tc('suction', 'Turbo'), max: tc('suction', 'Max') };
const MOP_LABEL = { off: tc('water', 'Off'), low: tc('water', 'Low'), medium: tc('water', 'Medium'), high: tc('water', 'High') };
// The colour of the robot's light in each state, for the tile and the tooltip.
export const VACUUM_COLOR = {
  cleaning: '#4fa8ff', returning: '#4fa8ff', paused: '#ffb21f', idle: '#9aa3b5', docked: '#3ce872', charging: '#3ce872', error: '#ff3b4a',
};
const BUSY = ['cleaning', 'returning'];

const batteryIcon = (v) => (v.status === 'charging' ? 'batteryCharging' : v.battery >= 85 ? 'batteryFull' : v.battery >= 40 ? 'batteryMedium' : v.battery >= 15 ? 'batteryLow' : 'batteryWarning');

/** "Cleaning · 64%", "Docked · 100%", "Offline", or the error. */
export function vacuumStatus(v) {
  if (v.online === false) return t('Offline');
  if (v.status === 'error' && v.error) return v.error;
  return `${VACUUM_STATUS[v.status] || v.status} · ${t('{percent}%', { percent: formatNumber(Math.round(v.battery)) })}`;
}

export function vacuumTile({ store, cfg, open, roomLabel }) {
  const sub = h('div.tile-sub');
  const play = h('button.mini-power.vac-play', {
    'aria-label': t('Start or pause {name}', { name: cfg.name }),
    onclick: (e) => {
      e.stopPropagation();
      haptic('medium');
      const v = store.state.vacuums[cfg.id];
      store.vacuum(cfg.id, { action: v.status === 'cleaning' ? 'pause' : 'clean' });
    },
  });
  const el = h('div.tile.vacuum', { role: 'button', tabindex: 0, 'aria-label': cfg.name, onclick: open },
    h('div.bubble', icon('vacuum', 19)),
    h('div.tile-text', h('div.tile-name', cfg.name), sub),
    play);
  el.addEventListener('keydown', (ev) => { if (ev.key === 'Enter') open(); });
  let shown = null;
  return {
    el, cfg, kind: 'vacuum',
    update() {
      const v = store.state.vacuums[cfg.id];
      el.classList.toggle('on', BUSY.includes(v.status) || v.status === 'paused');
      el.classList.toggle('alert', v.status === 'error');
      el.classList.toggle('offline', v.online === false);
      el.style.setProperty('--c', VACUUM_COLOR[v.status] || VACUUM_COLOR.idle);
      const where = roomLabel();
      sub.textContent = where ? `${vacuumStatus(v)} · ${where}` : vacuumStatus(v);
      const next = v.status === 'cleaning' ? 'pause' : 'play';
      if (shown !== next) { play.replaceChildren(icon(next, 15, 2.2)); shown = next; }
    },
  };
}

/** The sheet of vacuum `id`. `head` builds the sheet's header (panel.js), `clip` hosts menus. */
export function vacuumSheet({ store, id, head, clip, toast }) {
  const cfg = store.vacuumCfg.get(id);
  const s = () => store.state.vacuums[id];
  const f = () => store.vacuumFeatures(id);
  const act = (action, extra = {}) => { haptic('medium'); store.vacuum(id, { action, ...extra }); };

  const sub = h('div.sheet-sub');
  const locate = h('button.round', { 'aria-label': t('Find the vacuum'), title: t('Find the vacuum'),
    onclick: () => { act('locate'); toast(t('{name} is beeping', { name: cfg.name })); } }, icon('locate', 19, 2));
  const battery = h('span.num');
  const batteryIco = h('span.vac-battery-icon');
  const statusText = h('div.vac-status', { tabindex: -1 });
  const stats = h('div.vac-stats');

  // The three big buttons: clean (or pause, or carry on), go home, stop.
  const bigButton = (iconName, label, onclick) => {
    const ico = h('span.vac-ico', icon(iconName, 24, 1.6));
    const text = h('div.option-label', label);
    const el = h('button.option.vac-action', { onclick }, ico, text);
    return { el, set(iconNext, labelNext) { ico.replaceChildren(icon(iconNext, 24, 1.6)); text.textContent = labelNext; } };
  };
  const main = bigButton('play', t('Clean'), () => {
    const v = s();
    if (v.status === 'cleaning') act('pause');
    else act('clean', picked.size ? { rooms: [...picked] } : {});
    picked.clear();
  });
  const home = bigButton('dock', t('Go home'), () => act('dock'));
  const stop = bigButton('stop', t('Stop'), () => act('stop'));
  const actions = h('div.options.vac-actions', main.el, home.el, stop.el);

  // Rooms: pick one or a few, then Clean cleans only those.
  const picked = new Set();
  const roomsBox = h('div.vac-rooms');
  const roomsLabel = h('div.field-label', h('span', t('Rooms')), h('span.vac-rooms-hint'));
  let roomsKey = '';
  const drawRooms = () => {
    const rooms = f().rooms;
    const key = rooms.map((r) => r.id).join();
    if (key !== roomsKey) {
      roomsKey = key;
      roomsBox.replaceChildren(...rooms.map((r) => h('button.pill.vac-room', {
        'data-id': r.id,
        onclick: () => { haptic('light'); if (picked.has(r.id)) picked.delete(r.id); else picked.add(r.id); view.update(); },
      }, r.name)));
    }
    for (const b of roomsBox.children) b.classList.toggle('active', picked.has(b.dataset.id));
    roomsLabel.lastChild.textContent = picked.size ? t('Clean starts with these rooms only') : t('Pick rooms, or clean them all');
    roomsLabel.hidden = roomsBox.hidden = !rooms.length;
  };

  // Suction and water, each a tile with a menu.
  const option = (iconName, label, labels, values, key) => {
    const value = h('div.option-value');
    const el = h('button.option', { onclick: () => {
      el.classList.add('open');
      openMenu(clip, el, values().map((v) => ({
        label: labels[v], selected: s()[key] === v, icon: s()[key] === v ? icon('check', 16, 2.4) : null,
        action: () => { haptic('light'); store.vacuum(id, { [key]: v }); },
      })), { onClose: () => el.classList.remove('open') });
    } }, icon(iconName, 24, 1.6), h('span.corner', icon('down', 15, 2.2)), h('div.option-label', label), value);
    return { el, update() { value.textContent = labels[s()[key]] || '—'; } };
  };
  const fan = option('fan', t('Suction'), FAN_LABEL, () => f().fans, 'fan');
  const mop = option('droplet', t('Mopping'), MOP_LABEL, () => f().mops, 'mop');
  const settings = h('div.options.vac-settings', fan.el, mop.el);

  const nodes = [
    head(cfg.name, sub, locate),
    h('div.readout.vac-readout', h('div.big', batteryIco, battery, h('small', '%')), h('div.vac-side', statusText, stats)),
    actions,
    roomsLabel, roomsBox,
    settings,
  ];

  const view = {
    nodes,
    update() {
      const v = s();
      const feats = f();
      sub.replaceChildren(icon('vacuum', 14), ` ${VACUUM_STATUS[v.status] || ''}`,
        h('span.live', { style: { background: VACUUM_COLOR[v.status] || VACUUM_COLOR.idle, boxShadow: BUSY.includes(v.status) ? `0 0 8px ${VACUUM_COLOR[v.status]}` : 'none' } }));
      battery.textContent = formatNumber(Math.round(v.battery));
      batteryIco.replaceChildren(icon(batteryIcon(v), 22, 1.8));
      statusText.textContent = v.online === false ? t('Offline') : v.status === 'error' && v.error ? v.error : VACUUM_STATUS[v.status] || '';
      statusText.classList.toggle('alert', v.status === 'error');
      stats.textContent = v.area || v.time
        ? t('{area} m² · {time}', { area: formatNumber(v.area, v.area < 10 ? 1 : 0), time: formatDuration(Math.max(1, Math.round(v.time))) }) : '';
      const cleaning = v.status === 'cleaning';
      main.set(cleaning ? 'pause' : 'play', cleaning ? t('Pause') : v.status === 'paused' ? t('Carry on') : picked.size ? t('Clean rooms') : t('Clean'));
      main.el.classList.toggle('active', cleaning);
      home.el.classList.toggle('active', v.status === 'returning');
      const homeDisabled = v.status === 'docked' || v.status === 'charging' || v.status === 'returning';
      const stopDisabled = !BUSY.includes(v.status) && v.status !== 'paused';
      // Keep focus in the sheet without letting a held Enter activate another command.
      if ((document.activeElement === home.el && homeDisabled) ||
          (document.activeElement === stop.el && (!feats.stop || stopDisabled))) statusText.focus();
      home.el.disabled = homeDisabled;
      stop.el.hidden = !feats.stop;
      stop.el.disabled = stopDisabled;
      actions.style.gridTemplateColumns = `repeat(${feats.stop ? 3 : 2}, minmax(0, 1fr))`;
      locate.hidden = !feats.locate;
      fan.el.hidden = !feats.fans.length;
      mop.el.hidden = !feats.mops.length;
      settings.hidden = fan.el.hidden && mop.el.hidden;
      settings.style.gridTemplateColumns = `repeat(${(!fan.el.hidden) + (!mop.el.hidden) || 1}, minmax(0, 1fr))`;
      fan.update(); mop.update();
      drawRooms();
    },
  };
  return view;
}
