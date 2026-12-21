// An air quality monitor in the panel: its tile, the sheet with every reading, and the card that
// chooses what the tile shows. The island takes its words and its order from here too.
// Readings arrive rated (AirMonitor in core/…/AirQuality.swift): nothing is judged here.
import { h, openMenu } from './dom.js';
import { icon } from './icons.js';
import { t, tn, formatNumber, locale } from '../i18n.js';
import { haptic } from '../bridge.js';

export const AIR_LEVELS = { good: t('Good'), fair: t('Fair'), poor: t('Poor') };
const LEVEL_ICON = { good: 'ok', fair: 'alert', poor: 'warning' };
const AIR_WORDS = { good: t('Good air quality'), fair: t('Fair air quality'), poor: t('Poor air quality') };
// CO₂, VOC, PM2.5 and PM1 are written the same everywhere: they keep the name they arrive with.
const SENSOR_NAME = { temp: t('Temperature'), humidity: t('Humidity'), radon: t('Radon'), pressure: t('Pressure') };

const sensorOf = (monitor, id) => monitor.sensors.find((s) => s.id === id);
const needsAttention = (level) => level === 'fair' || level === 'poor';

export const sensorName = (sensor) => SENSOR_NAME[sensor.id] || sensor.name;

/** The value as the language writes it, with the decimals it arrived with. */
export const sensorText = (sensor) => formatNumber(sensor.value, (sensor.text.split('.')[1] || '').length);

/** "766 ppm", "50%". */
export const readingOf = (sensor) => (sensor.unit === '%'
  ? t('{percent}%', { percent: sensorText(sensor) })
  : `${sensorText(sensor)} ${sensor.unit}`);

/** "Good air quality", "Not rated" or "Not reporting". */
export const airWords = (monitor) => (monitor.online ? AIR_WORDS[monitor.level] || t('Not rated') : t('Not reporting'));

/** The names of the readings behind a fair or poor rating: "VOC, Radon". */
export const airCause = (monitor) => (needsAttention(monitor.level)
  ? monitor.sensors.filter((s) => s.level === monitor.level).map(sensorName) : []);

export const batteryIsLow = (monitor) => monitor.battery <= 20;

/** "5 min ago", from seconds since 1970. */
function ago(recorded) {
  const minutes = Math.floor((Date.now() / 1000 - recorded) / 60);
  if (minutes < 1) return t('just now');
  const [n, unit] = minutes < 60 ? [minutes, 'minute'] : minutes < 1440 ? [Math.floor(minutes / 60), 'hour'] : [Math.floor(minutes / 1440), 'day'];
  return new Intl.RelativeTimeFormat(locale).format(-n, unit);
}

/* ---------- what a tile shows ---------- */

export const AIR_LAYOUTS = { readings: 3, compact: 2 }; // how many readings go beside the large one
const FIRST_CHOICE = ['co2', 'humidity', 'radon', 'voc', 'pm25', 'pm1', 'pressure', 'temp'];

/**
 * What the tile of `monitor` shows under the `choice` made for it (store.js, `airView`):
 * the large reading, the ones picked beside it, and `shown`, where one that needs attention
 * has taken the last place.
 */
export function airView(monitor, choice = {}) {
  const layout = AIR_LAYOUTS[choice.layout] ? choice.layout : 'readings';
  const max = AIR_LAYOUTS[layout];
  const attention = choice.attention !== false;
  const large = sensorOf(monitor, choice.large) || sensorOf(monitor, 'temp') || monitor.sensors[0];
  const picks = (choice.picks || FIRST_CHOICE).map((id) => sensorOf(monitor, id)).filter((s) => s && s !== large).slice(0, max);
  const shown = [...picks];
  if (attention) {
    const hidden = monitor.sensors.filter((s) => needsAttention(s.level) && s !== large && !picks.includes(s));
    const urgent = hidden.find((s) => s.level === 'poor') || hidden[0];
    // The last place goes to it, unless what is there is just as urgent.
    if (urgent && picks.length < max) shown.push(urgent);
    else if (urgent) {
      const at = shown.findLastIndex((s) => !needsAttention(s.level) || (urgent.level === 'poor' && s.level === 'fair'));
      if (at >= 0) { shown.splice(at, 1); shown.push(urgent); }
    }
  }
  return { layout, max, attention, large, picks, shown };
}

/** The large value: "18.6°", or "766" with its unit small. */
export const largeValue = (sensor) => (!sensor ? [] : sensor.id === 'temp' ? [`${sensorText(sensor)}°`] : [sensorText(sensor), h('small', sensor.unit)]);

/* ---------- the tile ---------- */

/** The tile of monitor `id`. Without `open` it is a picture of the tile, for the card that customises it. */
export function airTile({ store, id, open }) {
  const name = h('div.tile-name');
  const sub = h('div.tile-sub');
  const value = h('div.value');
  const boxes = h('div.air-boxes');
  const el = h('div.tile.air', open ? { role: 'button', tabindex: 0, onclick: open } : { 'aria-hidden': 'true' },
    h('div.air-top', h('div.bubble', icon('wind', 19)), h('div.tile-text', name, sub), value), boxes);
  if (open) {
    el.addEventListener('keydown', (ev) => {
      if (ev.key === ' ' || ev.key === 'Enter') { ev.preventDefault(); open(); }
    });
  }
  const box = (s) => h('div.air-box', { 'data-level': s.level },
    h('div.air-box-name', h('i.dot'), h('span', sensorName(s))),
    h('div.air-box-value', sensorText(s), h('small', s.unit)));
  const inline = (s) => h('span', { 'data-level': s.level }, `${sensorName(s)} ${readingOf(s)}`);
  return {
    el,
    update() {
      const m = store.airMonitor(id);
      if (!m) return;
      const { layout, large, shown } = airView(m, store.state.airView[id]);
      // Old readings are not the air of now: a silent monitor shows its name alone.
      const live = m.online ? shown : [];
      const cause = airCause(m);
      const why = m.online && cause.length
        ? m.level === 'poor'
          ? tn(cause.length, '{readings} is poor', '{readings} are poor', { readings: cause.join(', ') })
          : tn(cause.length, '{readings} is fair', '{readings} are fair', { readings: cause.join(', ') })
        : airWords(m);
      const compact = layout === 'compact' && live.length > 0;
      el.dataset.level = m.online ? m.level : 'none';
      el.classList.toggle('offline', !m.online);
      name.textContent = m.name;
      value.dataset.level = large?.level || 'none';
      value.replaceChildren(...(m.online ? largeValue(large) : []));
      sub.replaceChildren(...(compact ? live.flatMap((s, i) => (i ? [' · ', inline(s)] : [inline(s)])) : [why]));
      boxes.hidden = compact || !live.length;
      boxes.replaceChildren(...(boxes.hidden ? [] : live.map(box)));
      if (open) {
        el.setAttribute('aria-label', [m.name, why, ...(m.online && large ? [large, ...live] : []).map((s) => `${sensorName(s)} ${readingOf(s)}`)].join(', '));
      }
    },
  };
}

/* ---------- the sheet ---------- */

/** Every reading of monitor `id`. `head` builds the sheet's header (panel.js). */
export function airSheet({ store, id, head, customise }) {
  const sub = h('div.sheet-sub');
  const header = head(store.airMonitor(id)?.name, sub,
    h('button.round', { title: t('Customise'), 'aria-label': t('Customise'), onclick: () => { haptic('light'); customise(); } }, icon('sliders', 18, 2)));
  const readings = h('div.readings');
  const measured = h('span.measured');
  const battery = h('span.battery');
  let drawn = null;
  const update = () => {
    const m = store.airMonitor(id);
    if (!m) return;
    const when = m.recorded ? ago(m.recorded) : '';
    measured.textContent = !when ? t('Time of measurement not known') : m.online ? t('Measured {when}', { when }) : t('Last measured {when}', { when });
    if (m === drawn) return;
    drawn = m;
    header.querySelector('.sheet-name').textContent = m.name;
    sub.dataset.level = m.online ? m.level : 'none';
    sub.replaceChildren(h('span.live'), h('b', airWords(m)));
    readings.classList.toggle('offline', !m.online);
    readings.replaceChildren(...m.sensors.map((s) => h('div.reading', { 'data-level': s.level },
      h('div.reading-name', h('span', sensorName(s)),
        AIR_LEVELS[s.level] ? h('span.level', icon(LEVEL_ICON[s.level], 13, 2.2), AIR_LEVELS[s.level]) : null),
      h('div.reading-value', sensorText(s), h('small', s.unit)))));
    battery.hidden = m.battery == null;
    if (battery.hidden) return;
    const percent = formatNumber(Math.round(m.battery));
    battery.classList.toggle('low', batteryIsLow(m));
    battery.replaceChildren(icon(batteryIsLow(m) ? 'batteryLow' : 'batteryFull', 17),
      batteryIsLow(m) ? t('Battery low, {percent}%', { percent }) : t('Battery {percent}%', { percent }));
  };
  // "5 min ago" moves on by itself while the sheet is open.
  let clock = 0;
  return {
    nodes: [header, readings, h('div.sheet-note', icon('clock', 16), measured, battery)],
    start() { clock = setInterval(update, 20000); },
    dispose() { clearInterval(clock); },
    update,
  };
}

/** The card that chooses what the tile of monitor `id` shows, with the tile itself on top. */
export function airCustomise({ store, id, head, clip, back }) {
  const sub = h('div.sheet-sub', t('What its tile shows'));
  const header = head(store.airMonitor(id)?.name, sub, null, back);
  const preview = airTile({ store, id });
  const view = () => airView(store.airMonitor(id), store.state.airView[id]);
  const set = (patch) => { haptic('light'); store.setAirView(id, patch); };
  const ids = (sensors) => sensors.map((s) => s.id);

  const layoutButton = (layout, label) => h('button', { 'data-layout': layout, onclick: () => set({ layout }) }, label);
  const layouts = h('div.segments', { role: 'group', 'aria-label': t('Layout') },
    layoutButton('readings', t('Readings')), layoutButton('compact', t('Compact')));

  // Picking one more than fits lets go of the one picked first.
  function toggle(sensorId) {
    const { picks, max } = view();
    const now = ids(picks);
    set({ picks: now.includes(sensorId) ? now.filter((x) => x !== sensorId) : [...now, sensorId].slice(-max) });
  }
  // A reading that becomes the large one swaps places with it if it was beside it.
  function enlarge(sensorId) {
    const { picks, large } = view();
    set({ large: sensorId, picks: ids(picks).map((x) => (x === sensorId ? large.id : x)) });
  }

  const count = h('span.count');
  const grid = h('div.air-picks');
  const largeName = h('span.air-choice');
  const largeButton = h('button.toggle-chip.air-row', { 'aria-haspopup': 'menu', onclick: () => {
    const m = store.airMonitor(id);
    const { large } = view();
    openMenu(clip, largeButton, m.sensors.map((s) => ({
      label: sensorName(s), selected: s === large, icon: s === large ? icon('check', 16, 2.4) : null,
      action: () => { if (s !== large) enlarge(s.id); },
    })));
  } }, h('span', t('Large value')), largeName, icon('down', 15, 2.2));
  const attention = h('button.toggle-chip.air-row', { role: 'switch', onclick: () => set({ attention: !view().attention }) },
    h('span', t('Always show what needs attention')), h('span.switch'));

  // Says why a reading that was picked is not on the tile just now.
  const standIn = h('div.air-stand-in');

  const buttons = new Map();
  return {
    nodes: [header, h('div.air-custom',
      preview.el, layouts,
      h('div.field-label', t('Readings on the tile'), count), grid,
      largeButton, attention, standIn)],
    // Escape goes back to the readings, not all the way out.
    back() { back(); return true; },
    update() {
      const m = store.airMonitor(id);
      if (!m) return;
      const { layout, max, large, picks, shown, attention: on } = view();
      preview.update();
      header.querySelector('.sheet-name').textContent = m.name;
      for (const b of layouts.children) {
        b.classList.toggle('active', b.dataset.layout === layout);
        b.setAttribute('aria-pressed', String(b.dataset.layout === layout));
      }
      count.textContent = t('{n} of {total}', { n: picks.length, total: max });
      // Kept from one update to the next, so the one just pressed keeps the keyboard's place.
      const choices = m.sensors.filter((s) => s !== large);
      for (const s of choices) {
        if (!buttons.has(s.id)) buttons.set(s.id, h('button.air-pick', { onclick: () => toggle(s.id) }, h('i.dot'), h('span', sensorName(s)), icon('check', 14, 2.6)));
        const b = buttons.get(s.id);
        b.dataset.level = s.level;
        b.classList.toggle('active', picks.includes(s));
        b.setAttribute('aria-pressed', String(picks.includes(s)));
      }
      const wanted = choices.map((s) => buttons.get(s.id));
      if (wanted.length !== grid.children.length || wanted.some((b, i) => grid.children[i] !== b)) grid.replaceChildren(...wanted);
      largeName.textContent = large ? sensorName(large) : '';
      attention.classList.toggle('on', on);
      attention.setAttribute('aria-checked', String(on));
      const urgent = shown.find((s) => !picks.includes(s));
      const hidden = picks.find((s) => !shown.includes(s));
      standIn.hidden = !m.online || !urgent || !hidden;
      if (!standIn.hidden) standIn.textContent = t('{urgent} takes the place of {hidden} until it is good again', { urgent: sensorName(urgent), hidden: sensorName(hidden) });
    },
  };
}
