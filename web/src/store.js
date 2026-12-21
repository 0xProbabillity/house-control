import { post, call, isNative } from './bridge.js';

const STORAGE_KEY = 'house-control:state:v1';

export const AC_MODES = ['cool', 'heat', 'dry', 'fan', 'auto'];
export const AC_FANS = ['auto', 'low', 'medium', 'high', 'turbo'];
export const AC_SWINGS = ['swing', 'l1', 'l2', 'l3', 'l4', 'l5', 'off'];

const clamp = (v, a, b) => Math.min(b, Math.max(a, v));

// The bulbs of a tree or a garland: each palette is the colours its bulbs take in turn.
export const PALETTE_COLORS = {
  multi: ['#ff3045', '#ffb21f', '#2fd85c', '#2f7bff', '#ff4fd2'],
  warm: ['#ffb056', '#ffc078', '#ffa645'],
  cool: ['#eef3ff', '#dfe8ff'],
  blue: ['#2f6dff', '#4f86ff'],
  icy: ['#eaf4ff', '#5aa8ff'],
  red: ['#ff2b3a', '#ff4250'],
  green: ['#22df5e', '#3ce872'],
  purple: ['#9d4dff', '#b56bff'],
};
// What a smart string of lights that takes one colour (or a white) is sent for each palette.
// A multicoloured one is left as it is: one colour cannot say "every colour".
const PALETTE_DEVICE = {
  warm: { temp: 2700, color: '#ffb056' }, cool: { temp: 5600, color: '#eef3ff' }, blue: { color: '#2f6dff' },
  icy: { color: '#9fd0ff' }, red: { color: '#ff2b3a' }, green: { color: '#22df5e' }, purple: { color: '#9d4dff' },
};
const FESTIVE_FIELDS = ['palette', 'effect'];
// Equal content; the native side gives the keys of an object in no fixed order.
function same(a, b) {
  if (a === b) return true;
  if (!a || !b || typeof a !== 'object' || typeof b !== 'object') return false;
  const keys = Object.keys(a);
  return keys.length === Object.keys(b).length && keys.every((k) => same(a[k], b[k]));
}

function defaultLight(cfg) {
  const s = { on: false, brightness: 0.8, temp: 3000, color: cfg.color || null };
  if (cfg.festive) { s.palette = cfg.festive.lights; s.effect = cfg.festive.effect; }
  return s;
}

// A robot vacuum: where it is in its day (`status`, VacuumVocabulary in DeviceService.swift),
// its battery, suction (`fan`) and water (`mop`), and the clean under way or the last one:
// `area` m² and `time` minutes. `job` is the clean this panel started or watches: which rooms
// (plan room ids), how many seconds of it are done and since when it has been running, so
// every view of the home (and a demo vacuum's own clock) puts the robot in the same place.
export const VACUUM_FANS = ['quiet', 'balanced', 'turbo', 'max'];
// How long a demo vacuum takes over `rooms` (plan room ids), in seconds: a few seconds a m², a
// brisk version of a real robot's pace, so a demo clean is over in a few minutes. The 3D robot
// drives its lanes at whatever speed finishes them in this time.
export function vacuumJobLength(config, rooms) {
  const area = rooms.map((id) => config.rooms.find((r) => r.id === id)).filter(Boolean).reduce((a, r) => a + r.w * r.d, 0);
  return Math.max(20, area * 4.2);
}
export const VACUUM_MOPS = ['off', 'low', 'medium', 'high'];
function defaultVacuum() {
  return { status: 'docked', battery: 100, fan: 'balanced', mop: 'off', area: 0, time: 0, error: null, online: true, job: null };
}

// A TV: `on`, `volume` 0…100 and `muted`, what is on screen (`app` its name, `appId` the
// platform's id for it), the input in use (`source`, an id from its features), `playing`
// ("playing", "paused", "idle" or null when unknown) and `title`. A demo TV plays by itself.
export const TV_KEYS = [
  'up', 'down', 'left', 'right', 'ok', 'back', 'home', 'menu', 'info', 'guide', 'settings', 'input',
  'playpause', 'play', 'pause', 'stop', 'next', 'previous', 'rewind', 'forward',
  'volumeUp', 'volumeDown', 'mute', 'channelUp', 'channelDown', 'power',
  '0', '1', '2', '3', '4', '5', '6', '7', '8', '9',
];
const TV_BASIC_KEYS = ['up', 'down', 'left', 'right', 'ok', 'back', 'home', 'menu', 'playpause', 'volumeUp', 'volumeDown', 'mute'];
const TV_PLAYING = ['playing', 'paused', 'idle'];
// What a demo TV has on it, and what it plays in each app.
export const DEMO_TV_APPS = [
  { id: 'youtube', name: 'YouTube' }, { id: 'netflix', name: 'Netflix' }, { id: 'prime', name: 'Prime Video' },
  { id: 'disney', name: 'Disney+' }, { id: 'spotify', name: 'Spotify' }, { id: 'live', name: 'Live TV' },
];
const DEMO_TV_SOURCES = [{ id: 'hdmi1', name: 'HDMI 1' }, { id: 'hdmi2', name: 'HDMI 2' }, { id: 'antenna', name: 'Antenna' }];
const DEMO_TV_TITLES = {
  youtube: ['Northern lights over Lofoten — 4K', 'How a snowflake forms', 'Lo-fi beats to relax to'],
  netflix: ['The Crown', 'Our Planet', 'Stranger Things'],
  prime: ['The Grand Tour', 'Reacher'],
  disney: ['The Mandalorian', 'Frozen'],
  spotify: ['Winter playlist', 'Jazz for a quiet evening'],
  live: ['News at nine', 'Evening football', 'Weather'],
};
function defaultTV() {
  return { on: false, volume: 18, muted: false, app: null, appId: null, source: null, playing: null, title: null, online: true };
}

function defaultAC(cfg, outdoor) {
  return {
    on: false, target: 24, mode: 'cool', fan: 'auto', swing: 'swing',
    sleep: false, eco: false, roomTemp: Math.min(outdoor - 2, 27),
    // On but not running right now (a real thermostat says so); never sent to a device.
    idle: false,
    // When the auto-off timer switches it off (ms since 1970), or null. Kept here, never sent
    // to a device: the panel's own clock runs it (see `timers` below).
    timerEnd: null,
  };
}

// A camera: `on` false is privacy mode (the lens is covered / the camera is off); `night` is
// its night vision (auto, on or off); `motion`, `record`, `flip` and `led` are its switches.
// `pan` and `tiltBy` are where a demo camera has been turned to (a real one turns itself and
// does not report it). None of these are sent for a demo camera: it is drawn from the model.
export const CAMERA_NIGHT = ['auto', 'on', 'off'];
export const CAMERA_PTZ = ['up', 'down', 'left', 'right'];
const CAMERA_FIELDS = ['on', 'night', 'motion', 'record', 'flip', 'led'];
function defaultCamera() {
  return { on: true, night: 'auto', motion: true, record: true, flip: false, led: true, online: true, pan: 0, tiltBy: 0 };
}
// What a demo camera can do: everything. A real one reports its own (applyRemote).
const DEMO_CAMERA = { privacy: true, night: true, motion: true, record: true, flip: true, led: true, ptz: true, snapshot: true };
const NO_CAMERA_FEATURES = { privacy: false, night: false, motion: false, record: false, flip: false, led: false, ptz: false, snapshot: false };
const MAX_EVENTS = 30;

// The auto-off timer's choices in minutes, and how late a timer may still fire after the app
// was away (asleep, or closed): an AC switched on again by hand since is better left alone.
export const AC_TIMER_STEPS = [30, 60, 120, 180, 240, 360, 480];
export const AC_TIMER_MAX = 12 * 60;
const TIMER_GRACE = 6 * 3600 * 1000;

// `timers`: this view runs the AC auto-off timers. Only one view of a home may (the panel; the
// Mac's island shares its state and would switch the AC off a second time).
export function createStore(config, { timers = true } = {}) {
  const listeners = new Set();
  const lightCfg = new Map(config.lights.map((l) => [l.id, l]));
  const acCfg = new Map(config.acs.map((a) => [a.id, a]));
  const cameraCfg = new Map((config.cameras || []).map((c) => [c.id, c]));
  const vacuumCfg = new Map((config.vacuums || []).map((v) => [v.id, v]));
  const tvCfg = new Map((config.tvs || []).map((v) => [v.id, v]));

  // `festive`: Christmas mode — snow round the home, its walls lit, the trees and garlands on.
  // `air`: the air quality monitors as the native side reports them, readings only.
  // `airView`: what was chosen for the tile of each (ui/air.js), by monitor.
  const state = { lights: {}, acs: {}, cameras: {}, vacuums: {}, tvs: {}, scene: null, festive: false, air: [], airView: {} };
  for (const l of config.lights) state.lights[l.id] = defaultLight(l);
  for (const a of config.acs) state.acs[a.id] = defaultAC(a, config.outdoorTemp);
  for (const c of cameraCfg.values()) state.cameras[c.id] = defaultCamera();
  for (const v of vacuumCfg.values()) state.vacuums[v.id] = defaultVacuum();
  for (const v of tvCfg.values()) state.tvs[v.id] = defaultTV();
  // What each real TV can do: its keys, apps and inputs.
  const tvFeatures = {};
  // What each real vacuum can do and which rooms it knows (its own ids and names).
  const vacuumFeatures = {};
  // What each real AC can do, as reported by the native side. A simulated AC can do everything.
  const features = {};
  // The same for cameras; a camera linked by its own stream address has none of the switches.
  const cameraFeatures = {};
  // What each camera saw lately (motion), newest first: { at, text }.
  const events = {};
  for (const c of cameraCfg.values()) events[c.id] = [];

  let restored = false;
  try {
    const saved = JSON.parse(localStorage.getItem(STORAGE_KEY) || 'null');
    // A choice about a monitor outlives a change of the home's name.
    if (saved?.airView) state.airView = saved.airView;
    if (saved && saved.home === config.name) {
      for (const [id, s] of Object.entries(saved.lights || {})) if (state.lights[id]) Object.assign(state.lights[id], s);
      for (const [id, s] of Object.entries(saved.acs || {})) if (state.acs[id]) Object.assign(state.acs[id], s);
      for (const [id, f] of Object.entries(saved.features || {})) if (state.acs[id]) features[id] = f;
      for (const [id, s] of Object.entries(saved.cameras || {})) if (state.cameras[id]) Object.assign(state.cameras[id], s);
      for (const [id, f] of Object.entries(saved.cameraFeatures || {})) if (state.cameras[id]) cameraFeatures[id] = f;
      for (const [id, s] of Object.entries(saved.vacuums || {})) if (state.vacuums[id]) Object.assign(state.vacuums[id], s);
      for (const [id, f] of Object.entries(saved.vacuumFeatures || {})) if (state.vacuums[id]) vacuumFeatures[id] = f;
      for (const [id, s] of Object.entries(saved.tvs || {})) if (state.tvs[id]) Object.assign(state.tvs[id], s);
      for (const [id, f] of Object.entries(saved.tvFeatures || {})) if (state.tvs[id]) tvFeatures[id] = f;
      state.festive = saved.festive === true;
      for (const [id, list] of Object.entries(saved.events || {})) if (events[id] && Array.isArray(list)) events[id] = list.slice(0, MAX_EVENTS);
      state.scene = saved.scene || null;
      if (Array.isArray(saved.air)) state.air = saved.air;
      restored = true;
    }
  } catch { /* storage unavailable: start from defaults */ }

  let saveTimer = 0;
  function persist() {
    clearTimeout(saveTimer);
    saveTimer = setTimeout(() => {
      try {
        localStorage.setItem(STORAGE_KEY, JSON.stringify({ home: config.name, ...state, features, cameraFeatures, vacuumFeatures, tvFeatures, events }));
      } catch { /* ignore */ }
    }, 200);
  }

  function emit(change) {
    for (const fn of listeners) fn(change);
    if (change.type !== 'tick') {
      persist();
      post('summary', summary());
      // The native shell passes this on to its other views of the same home (the panel
      // and the island each run their own store), which adopt it without re-sending.
      if (!change.adopted) post('state', { ...shared(), source: change.source ?? store.source ?? null });
      // The iPhone app schedules a reminder for each running timer: it cannot run while away.
      if (timers) {
        const list = store.timers();
        const key = list.map((x) => `${x.id}@${x.end}`).join();
        if (key !== postedTimers) { postedTimers = key; post('timers', { timers: list }); }
      }
    }
  }
  let postedTimers = '';

  // One command per device is in flight at a time. Whatever changes meanwhile is merged
  // into a single follow-up, so dragging a slider costs a couple of requests (or infrared
  // key presses) instead of dozens. A change the device refuses is rolled back.
  const COOL_DOWN = { light: 300, ac: 900, camera: 600, vacuum: 800, tv: 400 };
  // What the other views of this home are told (and adopt).
  const shared = () => ({ lights: state.lights, acs: state.acs, cameras: state.cameras, vacuums: state.vacuums, tvs: state.tvs, scene: state.scene, festive: state.festive, air: state.air, airView: state.airView });
  const outbox = new Map();

  const slotOf = (kind, id) => ({ light: state.lights, camera: state.cameras, vacuum: state.vacuums, tv: state.tvs }[kind] || state.acs)[id];

  function transmit(kind, id, patch) {
    if (!isNative) return Promise.resolve();
    const current = slotOf(kind, id);
    const sent = call('command', { kind, id, patch, state: { ...current } });
    // Never let a lost reply block the device for good.
    return Promise.race([sent, new Promise((resolve) => setTimeout(resolve, 20000))]);
  }

  function dispatch(kind, id, patch, before) {
    const slot = outbox.get(id);
    if (slot) {
      slot.pending = { ...slot.pending, ...patch };
      slot.before = { ...before, ...slot.before }; // the oldest value is the one to return to
      return;
    }
    const entry = { pending: null, before: null };
    outbox.set(id, entry);
    run(kind, id, patch, before, entry);
  }

  function run(kind, id, patch, before, entry) {
    const started = performance.now();
    transmit(kind, id, patch)
      .catch((error) => rollback(kind, id, patch, before, entry, error))
      .then(() => setTimeout(() => {
        if (!entry.pending) { outbox.delete(id); return; }
        const [next, prior] = [entry.pending, entry.before];
        entry.pending = entry.before = null;
        run(kind, id, next, prior, entry);
      }, Math.max(0, COOL_DOWN[kind] - (performance.now() - started))));
  }

  function rollback(kind, id, patch, before, entry, error) {
    const current = slotOf(kind, id);
    let any = false;
    for (const key of error.detail?.failed || Object.keys(patch)) {
      if (!(key in patch)) continue;
      // Changed again in the meantime: that follow-up now falls back to the last good value.
      if (entry.pending && key in entry.pending) { entry.before[key] = before[key]; continue; }
      if (current[key] !== patch[key]) continue; // a real device reported something newer
      current[key] = before[key];
      any = true;
    }
    if (any) emit({ type: kind, id, reverted: true });
    store.onDeviceError?.(id, error.message);
  }

  function sanitizeLight(id, patch, remote) {
    const cfg = lightCfg.get(id);
    const caps = cfg.capabilities;
    const out = {};
    if ('on' in patch) out.on = Boolean(patch.on);
    if ('brightness' in patch && caps.includes('brightness')) out.brightness = clamp(patch.brightness, 0.05, 1);
    if ('temp' in patch && caps.includes('temp')) { out.temp = clamp(patch.temp, 2200, 6500); out.color = null; }
    if ('color' in patch && caps.includes('color')) out.color = patch.color;
    if (cfg.festive) {
      if (PALETTE_COLORS[patch.palette]) out.palette = patch.palette;
      if (['steady', 'twinkle', 'chase', 'fade'].includes(patch.effect)) out.effect = patch.effect;
      // A smart string of lights shows the palette chosen here for real, where it can.
      const real = !remote && 'palette' in out && !('color' in patch) && PALETTE_DEVICE[out.palette];
      if (real && caps.includes('color')) out.color = real.color;
      else if (real && caps.includes('temp') && real.temp) { out.temp = real.temp; out.color = null; }
    }
    return out;
  }

  function writeLight(id, patch, { remote = false } = {}) {
    const cur = state.lights[id];
    if (!cur) return false;
    const clean = sanitizeLight(id, patch, remote);
    // Only what actually changed is worth sending to the device.
    const diff = Object.fromEntries(Object.entries(clean).filter(([k, v]) => cur[k] !== v));
    // Learned IR power is an estimate. Explicit room/scene commands must reach
    // the blaster even if a handheld remote changed the actual lamp meanwhile.
    if (!remote && lightCfg.get(id).tuya?.sceneSwitch && 'on' in clean) diff.on = clean.on;
    if (!Object.keys(diff).length) return false;
    const before = Object.fromEntries(Object.keys(diff).map((k) => [k, cur[k]]));
    Object.assign(cur, clean);
    // A palette and an effect are this panel's to show; the device only hears the colour they set.
    const sendable = Object.fromEntries(Object.entries(diff).filter(([k]) => !FESTIVE_FIELDS.includes(k)));
    if (!remote && Object.keys(sendable).length) dispatch('light', id, sendable, before);
    return true;
  }

  function writeAC(id, patch, { remote = false } = {}) {
    const cur = state.acs[id];
    const cfg = acCfg.get(id);
    if (!cur) return false;
    const clean = { ...patch };
    if ('target' in clean) clean.target = clamp(Math.round(clean.target), cfg.min, cfg.max);
    // Switched on here: running until the thermostat says otherwise at the next poll.
    if (!remote && clean.on === true && !cur.on) clean.idle = false;
    // Off, however it happened, ends the timer.
    if (clean.on === false || (!('on' in clean) && !cur.on && clean.timerEnd)) clean.timerEnd = null;
    if (clean.timerEnd != null) clean.timerEnd = Number(clean.timerEnd) || null;
    const diff = Object.fromEntries(Object.entries(clean).filter(([k, v]) => cur[k] !== v));
    if (!Object.keys(diff).length) return false;
    const before = Object.fromEntries(Object.keys(diff).map((k) => [k, cur[k]]));
    Object.assign(cur, clean);
    const { roomTemp, idle, timerEnd, ...sendable } = diff;
    if (!remote && Object.keys(sendable).length) dispatch('ac', id, sendable, before);
    return true;
  }

  // Only a camera linked to a platform (Home Assistant, Smart Life) is told about a change.
  const cameraCommands = (id) => Boolean(cameraCfg.get(id)?.link?.id || cameraCfg.get(id)?.tuya?.deviceId);

  function writeCamera(id, patch, { remote = false } = {}) {
    const cur = state.cameras[id];
    if (!cur) return false;
    const clean = {};
    for (const key of ['on', 'motion', 'record', 'flip', 'led', 'online']) if (key in patch) clean[key] = Boolean(patch[key]);
    if ('night' in patch && CAMERA_NIGHT.includes(patch.night)) clean.night = patch.night;
    if ('pan' in patch) clean.pan = clamp(Number(patch.pan) || 0, -60, 60);
    if ('tiltBy' in patch) clean.tiltBy = clamp(Number(patch.tiltBy) || 0, -20, 30);
    const diff = Object.fromEntries(Object.entries(clean).filter(([k, v]) => cur[k] !== v));
    if (!Object.keys(diff).length) return false;
    const before = Object.fromEntries(Object.keys(diff).map((k) => [k, cur[k]]));
    Object.assign(cur, clean);
    const sendable = Object.fromEntries(Object.entries(diff).filter(([k]) => CAMERA_FIELDS.includes(k)));
    if (!remote && cameraCommands(id) && Object.keys(sendable).length) dispatch('camera', id, sendable, before);
    return true;
  }

  // Only a vacuum linked to a platform is told what to do; a demo one runs on the panel's clock.
  const vacuumCommands = (id) => Boolean(vacuumCfg.get(id)?.link?.id || vacuumCfg.get(id)?.tuya?.deviceId);
  const VACUUM_STATUSES = ['docked', 'charging', 'cleaning', 'returning', 'paused', 'idle', 'error'];

  function writeVacuum(id, patch, { remote = false } = {}) {
    const cur = state.vacuums[id];
    if (!cur) return false;
    const clean = {};
    if (VACUUM_STATUSES.includes(patch.status)) clean.status = patch.status;
    // Kept to a tenth, so a demo vacuum's battery can run down a little every second; shown whole.
    if (Number.isFinite(patch.battery)) clean.battery = clamp(Math.round(patch.battery * 10) / 10, 0, 100);
    if (VACUUM_FANS.includes(patch.fan)) clean.fan = patch.fan;
    if (VACUUM_MOPS.includes(patch.mop)) clean.mop = patch.mop;
    if (Number.isFinite(patch.area)) clean.area = Math.max(0, Math.round(patch.area * 10) / 10);
    if (Number.isFinite(patch.time)) clean.time = Math.max(0, Math.round(patch.time));
    if ('error' in patch) clean.error = patch.error ? String(patch.error) : null;
    if ('online' in patch) clean.online = Boolean(patch.online);
    if ('job' in patch) clean.job = patch.job ? { ...patch.job } : null;
    const diff = Object.fromEntries(Object.entries(clean).filter(([k, v]) => JSON.stringify(cur[k]) !== JSON.stringify(v)));
    if (!Object.keys(diff).length) return false;
    // A real vacuum that starts or stops cleaning by itself: its robot sets off, or stays put.
    if (remote && 'status' in diff && !('job' in diff)) Object.assign(diff, followJob(id, cur, diff.status));
    Object.assign(cur, diff);
    return true;
  }

  // Only a TV linked to a platform is told; a demo TV plays on the panel's own clock.
  const tvCommands = (id) => Boolean(tvCfg.get(id)?.link?.id || tvCfg.get(id)?.tuya?.deviceId);
  const TV_SENT = ['on', 'volume', 'muted'];

  function writeTV(id, patch, { remote = false } = {}) {
    const cur = state.tvs[id];
    if (!cur) return false;
    const clean = {};
    for (const key of ['on', 'muted', 'online']) if (key in patch) clean[key] = Boolean(patch[key]);
    if (Number.isFinite(patch.volume)) clean.volume = clamp(Math.round(patch.volume), 0, 100);
    for (const key of ['app', 'appId', 'source', 'title']) if (key in patch) clean[key] = patch[key] == null || patch[key] === '' ? null : String(patch[key]);
    if ('playing' in patch) clean.playing = TV_PLAYING.includes(patch.playing) ? patch.playing : null;
    const diff = Object.fromEntries(Object.entries(clean).filter(([k, v]) => cur[k] !== v));
    if (!Object.keys(diff).length) return false;
    const before = Object.fromEntries(Object.keys(diff).map((k) => [k, cur[k]]));
    Object.assign(cur, diff);
    const sendable = Object.fromEntries(Object.entries(diff).filter(([k]) => TV_SENT.includes(k)));
    if (!remote && tvCommands(id) && Object.keys(sendable).length) dispatch('tv', id, sendable, before);
    return true;
  }

  // A demo TV: what it shows after a key, an app or an input, worked out here.
  function demoTV(id, { key = null, app = null, source = null }) {
    const v = state.tvs[id];
    const pickTitle = (appId) => { const list = DEMO_TV_TITLES[appId] || []; return list[Math.floor(Math.random() * list.length)] || null; };
    const nameOf = (appId) => DEMO_TV_APPS.find((a) => a.id === appId)?.name || appId;
    if (app) return { on: true, appId: app, app: nameOf(app), source: null, title: pickTitle(app), playing: 'playing' };
    if (source) return { on: true, source, appId: null, app: DEMO_TV_SOURCES.find((s) => s.id === source)?.name || source, title: null, playing: null };
    if (!v.on && key !== 'power') return {};
    switch (key) {
      case 'power': return v.on ? { on: false } : { on: true };
      case 'home': return { appId: null, app: null, source: null, title: null, playing: null };
      case 'back': return v.appId && v.playing !== 'playing' ? { appId: null, app: null, title: null, playing: null } : {};
      case 'playpause': return v.playing ? { playing: v.playing === 'playing' ? 'paused' : 'playing' } : {};
      case 'play': return v.playing ? { playing: 'playing' } : {};
      case 'pause': return v.playing ? { playing: 'paused' } : {};
      case 'stop': return v.playing ? { playing: 'idle' } : {};
      case 'next': case 'previous': return v.appId ? { title: pickTitle(v.appId), playing: 'playing' } : {};
      case 'volumeUp': return { volume: v.volume + 2, muted: false };
      case 'volumeDown': return { volume: v.volume - 2, muted: false };
      case 'mute': return { muted: !v.muted };
      case 'channelUp': case 'channelDown': return { appId: 'live', app: nameOf('live'), source: null, title: pickTitle('live'), playing: 'playing' };
      case 'ok': return v.appId && !v.playing ? { playing: 'playing', title: pickTitle(v.appId) } : {};
      default: return {};
    }
  }

  // The rooms of a vacuum's floor, nearest to its dock first: what "clean everywhere" means.
  function vacuumRooms(id) {
    const cfg = vacuumCfg.get(id);
    const home = config.rooms.find((r) => r.id === cfg.room);
    const mid = (r) => [r.x + r.w / 2, r.z + r.d / 2];
    const [hx, hz] = mid(home);
    return config.rooms.filter((r) => r.level === cfg.level)
      .sort((a, b) => Math.hypot(mid(a)[0] - hx, mid(a)[1] - hz) - Math.hypot(mid(b)[0] - hx, mid(b)[1] - hz))
      .map((r) => r.id);
  }

  // How a job's robot is moving now: running (`since` set) or holding where it stopped.
  function followJob(id, cur, status) {
    const now = Date.now();
    const job = cur.job || { rooms: vacuumRooms(id), done: 0, since: null };
    const done = job.since ? job.done + (now - job.since) / 1000 : job.done;
    if (status === 'cleaning') return { job: { ...job, done, since: now, phase: 'clean' } };
    if (status === 'returning') return { job: { ...job, done, since: now, phase: 'return', from: done } };
    if (status === 'paused' || status === 'idle' || status === 'error') return { job: { ...job, done, since: null } };
    return { job: null }; // docked or charging: home again
  }

  // A demo vacuum's day: it cleans for as long as its rooms take (vacuumJobLength), goes home
  // and charges.
  const jobLength = (rooms) => vacuumJobLength(config, rooms);
  function tickVacuums() {
    const now = Date.now();
    for (const [id, v] of Object.entries(state.vacuums)) {
      if (vacuumCommands(id)) continue;
      const job = v.job;
      if (v.status === 'cleaning' && job?.since) {
        const done = job.done + (now - job.since) / 1000;
        const length = jobLength(job.rooms);
        const fanCost = { quiet: 0.7, balanced: 1, turbo: 1.4, max: 1.8 }[v.fan] || 1;
        const patch = {
          battery: v.battery - 0.15 * fanCost, // about a % every 7 s at balanced
          time: Math.round(done / 60 * 10) / 10,
          area: Math.min(1, done / length) * job.rooms.reduce((a, rid) => { const r = config.rooms.find((x) => x.id === rid); return a + (r ? r.w * r.d : 0); }, 0),
        };
        if (done >= length || patch.battery <= 15) Object.assign(patch, { status: 'returning', job: { ...job, done, since: now, phase: 'return', from: done } });
        writeVacuum(id, patch);
      } else if (v.status === 'returning' && job?.since && (now - job.since) / 1000 >= returnTime(id, job)) {
        writeVacuum(id, { status: v.battery < 100 ? 'charging' : 'docked', job: null });
      } else if (v.status === 'charging') {
        writeVacuum(id, v.battery >= 99 ? { battery: 100, status: 'docked' } : { battery: v.battery + 1 });
      } else continue;
      emit({ type: 'vacuum', id, tick: true });
    }
  }
  // The 3D view knows how far the robot has to drive home; until it says, a guess.
  const returnTimes = {};
  const returnTime = (id) => returnTimes[id] ?? 12;

  // A demo camera "sees" what changes in its room: a lamp or an AC switched there is motion.
  function noticeMotion(kind, id) {
    const cfg = kind === 'light' ? lightCfg.get(id) : acCfg.get(id);
    // Only once the panel is up (main.js): not the first launch's own scene, not the island.
    if (!cfg || !store.watching) return;
    for (const cam of cameraCfg.values()) {
      const s = state.cameras[cam.id];
      if (cam.room !== cfg.room || cameraCommands(cam.id) || cam.stream?.url || !s.on || !s.motion) continue;
      store.addEvent(cam.id, { kind, device: cfg.name, on: kind === 'light' ? state.lights[id].on : state.acs[id].on });
    }
  }

  // The devices a scene switches on: named ones, or every one when "*" turns them on.
  function sceneTargets(scene, kind = 'lights') {
    const rules = scene[kind] || {};
    const all = Object.keys(kind === 'lights' ? state.lights : state.acs);
    return all.filter((id) => (rules[id]?.on ?? rules['*']?.on) === true);
  }

  function writeAir(monitors) {
    if (!Array.isArray(monitors) || same(state.air, monitors)) return false;
    state.air = monitors;
    return true;
  }

  function writeAirView(views) {
    const next = { ...state.airView, ...views };
    if (same(state.airView, next)) return false;
    state.airView = next;
    return true;
  }

  function summary() {
    const lights = Object.values(state.lights);
    const acs = Object.entries(state.acs).filter(([, a]) => a.on);
    return {
      lightsOn: lights.filter((l) => l.on).length,
      lightsTotal: lights.length,
      acOn: acs.length,
      acTarget: acs.length ? acs[0][1].target : null,
      acMode: acs.length ? acs[0][1].mode : null,
      tvsOn: Object.values(state.tvs).filter((v) => v.on).length,
    };
  }

  const store = {
    state,
    config,
    restored,
    lightCfg,
    acCfg,
    cameraCfg,
    vacuumCfg,
    summary,
    /** Set by the UI: called with (device id, message) when a real device refuses a change. */
    onDeviceError: null,
    /** Who is changing things right now when it is not the person at this screen ("ChatGPT"…). */
    source: null,
    /** Set once the panel has started: from then on a demo camera notices what changes in its room. */
    watching: false,

    /** What the panel may offer for this AC: modes, fan speeds, and the optional extras. */
    acFeatures(id) {
      return features[id] || { modes: AC_MODES, fans: AC_FANS, sleep: true, eco: true, swing: true };
    },

    /** What the panel may offer for this camera. A demo camera can do everything. */
    cameraFeatures(id) {
      const cfg = cameraCfg.get(id);
      if (!cfg) return NO_CAMERA_FEATURES;
      // Until the platform has said what it can do, a linked camera is asked for stills.
      if (cameraCommands(id)) return { ...NO_CAMERA_FEATURES, snapshot: true, ...(cameraFeatures[id] || {}) };
      if (cfg.stream?.url) return { ...NO_CAMERA_FEATURES, snapshot: true };
      return DEMO_CAMERA;
    },

    /** True for a camera that is not linked to anything: it films the 3D model. */
    isDemoCamera(id) {
      const cfg = cameraCfg.get(id);
      return Boolean(cfg) && !cameraCommands(id) && !cfg.stream?.url;
    },

    setCamera(id, patch) {
      if (writeCamera(id, patch)) emit({ type: 'camera', id });
    },

    /** Turns a camera that can pan and tilt a step in `direction` (CAMERA_PTZ). */
    ptz(id, direction) {
      if (!CAMERA_PTZ.includes(direction) || !state.cameras[id]) return;
      if (cameraCommands(id)) {
        if (isNative) call('command', { kind: 'camera', id, patch: { ptz: direction }, state: { ...state.cameras[id] } })
          .catch((error) => store.onDeviceError?.(id, error.message));
        return;
      }
      const s = state.cameras[id];
      const step = { left: [8, 0], right: [-8, 0], up: [0, -5], down: [0, 5] }[direction];
      store.setCamera(id, { pan: s.pan + step[0], tiltBy: s.tiltBy + step[1] });
    },

    /** Motion and other things a camera noticed, newest first. */
    events(id) { return events[id] || []; },
    addEvent(id, event) {
      if (!events[id]) return;
      events[id].unshift({ at: Date.now(), ...event });
      events[id].length = Math.min(events[id].length, MAX_EVENTS);
      emit({ type: 'event', id });
    },
    clearEvents(id) {
      if (!events[id]?.length) return;
      events[id] = [];
      emit({ type: 'event', id });
    },

    on(fn) { listeners.add(fn); return () => listeners.delete(fn); },

    /* ---------- Christmas ---------- */

    /** The trees and garlands of the home. */
    festiveLights() { return config.lights.filter((l) => l.festive).map((l) => l.id); },

    /** Christmas mode: `on` dresses the home and, with `devices`, switches its trees and garlands too. */
    setFestive(on, { devices = true } = {}) {
      let any = false;
      if (state.festive !== Boolean(on)) { state.festive = Boolean(on); any = true; }
      if (devices) for (const id of store.festiveLights()) any = writeLight(id, { on: Boolean(on) }) || any;
      if (any) { state.scene = null; emit({ type: 'bulk', festive: true }); }
    },

    /* ---------- TVs ---------- */

    tvCfg,

    /** What the panel may offer for this TV. A demo TV can do everything. */
    tvFeatures(id) {
      if (!tvCfg.has(id)) return { power: false, volume: 'none', mute: false, keys: [], apps: [], sources: [], text: false };
      if (!tvCommands(id)) return { power: true, volume: 'level', mute: true, keys: TV_KEYS, apps: DEMO_TV_APPS, sources: DEMO_TV_SOURCES, text: false };
      const f = tvFeatures[id] || {};
      return {
        power: f.power ?? true,
        volume: ['level', 'steps', 'none'].includes(f.volume) ? f.volume : 'steps',
        mute: f.mute ?? true,
        keys: Array.isArray(f.keys) ? f.keys.filter((k) => TV_KEYS.includes(k)) : TV_BASIC_KEYS,
        apps: Array.isArray(f.apps) ? f.apps.filter((a) => a && a.id).map((a) => ({ id: String(a.id), name: a.name || String(a.id) })) : [],
        sources: Array.isArray(f.sources) ? f.sources.filter((a) => a && a.id != null).map((a) => ({ id: String(a.id), name: a.name || String(a.id) })) : [],
        text: f.text === true,
        // An infrared remote: nothing comes back, the state shown is a guess.
        estimated: f.estimated === true,
      };
    },

    isDemoTV(id) { return tvCfg.has(id) && !tvCommands(id); },

    /** Power, volume and mute: settings, merged while one is on its way like a lamp's. */
    setTV(id, patch) {
      const v = state.tvs[id];
      if (!v) return;
      const p = { ...patch };
      // A demo TV switched on comes back to what it was showing, or to YouTube.
      if (!tvCommands(id) && p.on === true && !v.on && !v.app) Object.assign(p, demoTV(id, { app: 'youtube' }));
      if ('volume' in p && p.volume > 0 && v.muted) p.muted = false;
      if (writeTV(id, p)) { state.scene = null; emit({ type: 'tv', id }); }
    },

    /**
     * Sends a TV a `key` (TV_KEYS), opens an `app` (an id from tvFeatures().apps), switches to an
     * input (`source`) or types `text`. These are actions: each goes out as it is.
     */
    tv(id, { key = null, app = null, source = null, text = null } = {}) {
      const v = state.tvs[id];
      if (!v) return;
      if (key && !TV_KEYS.includes(key)) return;
      if (!tvCommands(id)) {
        const patch = demoTV(id, { key, app, source });
        if (writeTV(id, patch)) emit({ type: 'tv', id, key });
        else if (key) emit({ type: 'tv', id, key });
        return;
      }
      const send = {};
      if (key) send.key = key;
      if (app) send.app = app;
      if (source != null) send.source = String(source);
      if (text) send.text = String(text);
      if (!Object.keys(send).length) return;
      // What the TV will report anyway, shown at once.
      const guess = {};
      if (key === 'power') guess.on = !v.on;
      if (key === 'mute') guess.muted = !v.muted;
      if (key === 'playpause' && v.playing) guess.playing = v.playing === 'playing' ? 'paused' : 'playing';
      if (app) { const a = store.tvFeatures(id).apps.find((x) => x.id === app); Object.assign(guess, { on: true, appId: app, app: a?.name || app, title: null }); }
      if (source != null) guess.source = String(source);
      const before = Object.fromEntries(Object.keys(guess).map((k) => [k, v[k]]));
      if (writeTV(id, guess, { remote: true })) emit({ type: 'tv', id, key });
      else if (key) emit({ type: 'tv', id, key });
      if (isNative) {
        call('command', { kind: 'tv', id, patch: send, state: { ...v } }).catch((error) => {
          if (writeTV(id, before, { remote: true })) emit({ type: 'tv', id, reverted: true });
          store.onDeviceError?.(id, error.message);
        });
      }
    },

    /* ---------- robot vacuums ---------- */

    /** What the panel may offer for this vacuum. A demo one can do everything, in the plan's rooms. */
    vacuumFeatures(id) {
      const cfg = vacuumCfg.get(id);
      if (!cfg) return { fans: [], mops: [], locate: false, stop: false, rooms: [] };
      const planRooms = vacuumRooms(id).map((rid) => ({ id: rid, name: config.rooms.find((r) => r.id === rid)?.name || rid, plan: rid }));
      if (!vacuumCommands(id)) return { fans: VACUUM_FANS, mops: VACUUM_MOPS, locate: true, stop: true, rooms: planRooms };
      const f = vacuumFeatures[id] || {};
      // A real vacuum's own rooms, matched to the plan's by name where they agree, so the robot
      // in the 3D view drives to the right one.
      const byName = new Map(config.rooms.filter((r) => r.level === cfg.level).map((r) => [r.name.trim().toLowerCase(), r.id]));
      return {
        fans: f.fans ?? VACUUM_FANS,
        mops: f.mops ?? [],
        locate: f.locate ?? true,
        stop: f.stop ?? true,
        rooms: (f.rooms || []).map((r) => ({ id: String(r.id), name: r.name || String(r.id), plan: byName.get(String(r.name || '').trim().toLowerCase()) || null })),
      };
    },

    isDemoVacuum(id) { return vacuumCfg.has(id) && !vacuumCommands(id); },

    /** The 3D view measured how long the robot drives home from where it is. */
    setReturnTime(id, seconds) { if (Number.isFinite(seconds)) returnTimes[id] = Math.max(2, seconds); },

    /**
     * Tells a vacuum to `clean` (all its rooms, or `rooms`: ids from vacuumFeatures().rooms),
     * `pause`, `stop`, go home (`dock`) or beep (`locate`); `fan` / `mop` alone change its power.
     */
    vacuum(id, { action = null, rooms = null, fan = null, mop = null } = {}) {
      const v = state.vacuums[id];
      if (!v) return;
      const now = Date.now();
      const patch = {};
      const send = {};
      if (fan && VACUUM_FANS.includes(fan)) { patch.fan = fan; send.fan = fan; }
      if (mop && VACUUM_MOPS.includes(mop)) { patch.mop = mop; send.mop = mop; }
      if (action) send.action = action;
      const feature = store.vacuumFeatures(id);
      if (action === 'clean') {
        const picked = rooms?.length ? feature.rooms.filter((r) => rooms.includes(r.id)) : null;
        if (picked) send.rooms = picked.map((r) => r.id);
        const planRooms = picked ? picked.map((r) => r.plan).filter(Boolean) : vacuumRooms(id);
        // Paused in the middle of a clean: carry on with it.
        const resume = v.status === 'paused' && v.job && !rooms?.length;
        const job = resume ? { ...v.job, since: now, phase: 'clean' }
          : { rooms: planRooms.length ? planRooms : vacuumRooms(id), done: 0, since: now, phase: 'clean' };
        Object.assign(patch, { status: 'cleaning', error: null, job }, resume ? {} : { area: 0, time: 0 });
      } else if (action === 'pause' || action === 'stop') {
        const done = v.job?.since ? v.job.done + (now - v.job.since) / 1000 : v.job?.done ?? 0;
        Object.assign(patch, { status: action === 'pause' ? 'paused' : 'idle', job: v.job ? { ...v.job, done, since: null } : null });
      } else if (action === 'dock') {
        if (v.status !== 'docked' && v.status !== 'charging') {
          const done = v.job?.since ? v.job.done + (now - v.job.since) / 1000 : v.job?.done ?? 0;
          const job = v.job || { rooms: [], done: 0 };
          Object.assign(patch, { status: 'returning', job: { ...job, done, since: now, phase: 'return', from: done } });
        }
      } else if (action === 'locate') {
        emit({ type: 'vacuum', id, locate: true });
      }
      const before = Object.fromEntries(Object.keys(patch).map((k) => [k, v[k]]));
      if (writeVacuum(id, patch)) emit({ type: 'vacuum', id });
      if (vacuumCommands(id) && Object.keys(send).length) {
        // Vacuum commands are actions, not settings: each one goes out as it is.
        if (isNative) {
          call('command', { kind: 'vacuum', id, patch: send, state: { ...v } }).catch((error) => {
            if (writeVacuum(id, before, { remote: true })) emit({ type: 'vacuum', id, reverted: true });
            store.onDeviceError?.(id, error.message);
          });
        }
      }
    },

    setLight(id, patch) {
      if (writeLight(id, patch)) { state.scene = null; emit({ type: 'light', id }); noticeMotion('light', id); }
    },
    toggleLight(id) { store.setLight(id, { on: !state.lights[id].on }); },

    setAllLights(on) {
      let any = false;
      for (const id of Object.keys(state.lights)) any = writeLight(id, { on }) || any;
      if (any) { state.scene = null; emit({ type: 'bulk' }); }
    },

    setAC(id, patch) {
      const wasOn = state.acs[id]?.on;
      if (writeAC(id, patch)) { emit({ type: 'ac', id }); if (state.acs[id].on !== wasOn) noticeMotion('ac', id); }
    },

    /** Minutes until this AC's timer switches it off (rounded up), or 0 without one. */
    timerLeft(id, now = Date.now()) {
      const a = state.acs[id];
      if (!a?.on || !a.timerEnd || a.timerEnd <= now) return 0;
      return Math.ceil((a.timerEnd - now) / 60000);
    },

    /** Switches this AC off in `minutes` (it is switched on if it was off); 0 cancels the timer. */
    setTimer(id, minutes) {
      const m = clamp(Math.round(Number(minutes) || 0), 0, AC_TIMER_MAX);
      if (!m) { store.setAC(id, { timerEnd: null }); return; }
      store.setAC(id, { on: true, timerEnd: Date.now() + m * 60000 });
    },

    /** Every running timer, for the native side (an iPhone tells the person when one runs out). */
    timers() {
      return Object.entries(state.acs)
        .filter(([, a]) => a.on && a.timerEnd)
        .map(([id, a]) => ({ id, name: acCfg.get(id)?.name || id, end: a.timerEnd, state: { ...a, on: false } }));
    },

    /** True while a scene is in force: an on/off scene while any lamp it turns on is lit. */
    sceneActive(sceneId) {
      const scene = config.scenes.find((s) => s.id === sceneId);
      if (!scene?.toggle) return state.scene === sceneId;
      return sceneTargets(scene).some((id) => state.lights[id]?.on);
    },

    applyScene(sceneId) {
      const scene = config.scenes.find((s) => s.id === sceneId);
      if (!scene) return;
      // An on/off scene ("Living room") a second time turns its lamps (and ACs) off again.
      if (scene.toggle && store.sceneActive(sceneId)) {
        for (const id of sceneTargets(scene)) writeLight(id, { on: false });
        for (const id of sceneTargets(scene, 'acs')) writeAC(id, { on: false });
        if (state.scene === sceneId) state.scene = null;
        emit({ type: 'bulk' });
        return;
      }
      for (const id of Object.keys(state.lights)) {
        const patch = { ...(scene.lights['*'] || {}), ...(scene.lights[id] || {}) };
        // A scene that sets a white temperature should not be overridden by a stale colour.
        if (!('color' in patch) && 'temp' in patch) patch.color = null;
        writeLight(id, patch);
      }
      for (const id of Object.keys(state.acs)) {
        const patch = { ...(scene.acs['*'] || {}), ...(scene.acs[id] || {}) };
        if (Object.keys(patch).length) writeAC(id, patch);
      }
      // A scene may switch TVs on or off and set their volume; one that names an app opens it.
      for (const id of Object.keys(state.tvs)) {
        const { app, ...patch } = { ...(scene.tvs?.['*'] || {}), ...(scene.tvs?.[id] || {}) };
        if (!tvCommands(id) && patch.on === true && !state.tvs[id].on && !app) Object.assign(patch, demoTV(id, { app: 'youtube' }));
        if (Object.keys(patch).length) writeTV(id, patch);
        if (app && (patch.on !== false)) setTimeout(() => store.tv(id, { app }), tvCommands(id) && patch.on ? 4000 : 0);
      }
      state.scene = sceneId;
      emit({ type: 'bulk', scene: sceneId });
    },

    airMonitor: (id) => state.air.find((m) => m.id === id),
    /** Changes what the tile of monitor `id` shows: `layout`, `large`, `picks` or `attention`. */
    setAirView(id, patch) { if (writeAirView({ [id]: { ...state.airView[id], ...patch } })) emit({ type: 'air' }); },

    /** Reports the state again, for a view that has only just started. */
    share() { post('state', shared()); },

    // The state of another view of this home (see emit). Nothing goes to the devices:
    // the view where the change was made has already sent it.
    adopt(other) {
      let any = false;
      for (const [id, s] of Object.entries(other.lights || {})) any = writeLight(id, s, { remote: true }) || any;
      for (const [id, s] of Object.entries(other.acs || {})) any = writeAC(id, s, { remote: true }) || any;
      for (const [id, s] of Object.entries(other.cameras || {})) any = writeCamera(id, s, { remote: true }) || any;
      for (const [id, s] of Object.entries(other.tvs || {})) any = writeTV(id, s, { remote: true }) || any;
      // Another view's vacuums are copied as they are, job and all (writeVacuum would restart a job).
      for (const [id, s] of Object.entries(other.vacuums || {})) {
        if (state.vacuums[id] && JSON.stringify(state.vacuums[id]) !== JSON.stringify(s)) { Object.assign(state.vacuums[id], s); any = true; }
      }
      if (typeof other.festive === 'boolean' && other.festive !== state.festive) { state.festive = other.festive; any = true; }
      const scene = other.scene ?? null;
      if (scene !== state.scene) { state.scene = scene; any = true; }
      const air = [writeAir(other.air), writeAirView(other.airView)].some(Boolean);
      // New readings on their own are no change to a device: nothing to announce or redraw in 3D.
      if (any || air) emit({ type: any ? 'bulk' : 'air', remote: true, adopted: true, source: other.source || null });
    },

    // State reported by real devices (native provider). Never echoed back as a command.
    applyRemote(update) {
      let any = false;
      for (const [id, patch] of Object.entries(update.lights || {})) any = writeLight(id, patch, { remote: true }) || any;
      for (const [id, patch] of Object.entries(update.acs || {})) any = writeAC(id, patch, { remote: true }) || any;
      for (const [id, patch] of Object.entries(update.cameras || {})) any = writeCamera(id, patch, { remote: true }) || any;
      for (const [id, patch] of Object.entries(update.vacuums || {})) any = writeVacuum(id, patch, { remote: true }) || any;
      for (const [id, patch] of Object.entries(update.tvs || {})) {
        // A TV that is off or out of reach shows nothing: what it last played is history.
        const p = patch.on === false || patch.online === false ? { app: null, appId: null, title: null, playing: null, ...patch } : patch;
        any = writeTV(id, p, { remote: true }) || any;
      }
      for (const [id, f] of Object.entries(update.tvFeatures || {})) {
        if (!state.tvs[id] || JSON.stringify(tvFeatures[id]) === JSON.stringify(f)) continue;
        tvFeatures[id] = f;
        any = true;
      }
      for (const [id, f] of Object.entries(update.vacuumFeatures || {})) {
        if (!state.vacuums[id] || JSON.stringify(vacuumFeatures[id]) === JSON.stringify(f)) continue;
        vacuumFeatures[id] = f;
        any = true;
      }
      for (const [id, f] of Object.entries(update.cameraFeatures || {})) {
        if (!state.cameras[id] || JSON.stringify(cameraFeatures[id]) === JSON.stringify(f)) continue;
        cameraFeatures[id] = f;
        any = true;
      }
      for (const [id, f] of Object.entries(update.features || {})) {
        if (!state.acs[id] || JSON.stringify(features[id]) === JSON.stringify(f)) continue;
        features[id] = f;
        any = true;
      }
      const air = writeAir(update.air);
      if (any || air) emit({ type: any ? 'bulk' : 'air', remote: true });
    },
  };

  // The auto-off timers, checked every second. A timer that ran out while the app was away
  // fires as soon as it is back (up to TIMER_GRACE late). The panel shows minutes, so it is
  // only told when a minute ticks over.
  let shownMinutes = '';
  if (timers) setInterval(() => {
    const now = Date.now();
    for (const [id, a] of Object.entries(state.acs)) {
      if (!a.timerEnd || a.timerEnd > now) continue;
      if (a.on && now - a.timerEnd < TIMER_GRACE) {
        const before = store.source;
        store.source = 'Timer';
        try { store.setAC(id, { on: false }); } finally { store.source = before; }
        store.onTimerFired?.(id);
      } else {
        store.setAC(id, { timerEnd: null });
      }
    }
    const minutes = Object.keys(state.acs).map((id) => store.timerLeft(id, now)).join();
    if (minutes !== shownMinutes) {
      shownMinutes = minutes;
      for (const fn of listeners) fn({ type: 'tick' });
    }
  }, 1000);

  // A demo vacuum's battery, clock and way home, once a second (only the view that runs timers:
  // the island adopts what the panel decides).
  if (timers && vacuumCfg.size) setInterval(tickVacuums, 1000);

  // Without real sensors the room temperature is simulated: it drifts towards the
  // set-point while an AC runs and back towards the outdoor-ish ambient when it is off.
  setInterval(() => {
    let any = false;
    for (const [id, a] of Object.entries(state.acs)) {
      const cfg = acCfg.get(id);
      if (cfg.tuya?.sensorId || cfg.sensor?.id || cfg.link?.id) continue; // a real sensor or unit reports this room
      const ambient = Math.min(config.outdoorTemp - 2, 27);
      const goal = a.on && a.mode !== 'fan' ? a.target : ambient;
      const step = a.on ? 0.2 : 0.1;
      const next = Math.abs(goal - a.roomTemp) <= step ? goal : a.roomTemp + Math.sign(goal - a.roomTemp) * step;
      if (next !== a.roomTemp) { a.roomTemp = Math.round(next * 10) / 10; any = true; }
    }
    if (any) { for (const fn of listeners) fn({ type: 'tick' }); persist(); }
  }, 3000);

  return store;
}
