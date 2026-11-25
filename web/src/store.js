import { post, call, isNative } from './bridge.js';

const STORAGE_KEY = 'house-control:state:v1';

export const AC_MODES = ['cool', 'heat', 'dry', 'fan', 'auto'];
export const AC_FANS = ['auto', 'low', 'medium', 'high', 'turbo'];
export const AC_SWINGS = ['swing', 'l1', 'l2', 'l3', 'l4', 'l5', 'off'];

const clamp = (v, a, b) => Math.min(b, Math.max(a, v));

function defaultLight(cfg) {
  return { on: false, brightness: 0.8, temp: 3000, color: cfg.color || null };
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

  const state = { lights: {}, acs: {}, cameras: {}, scene: null };
  for (const l of config.lights) state.lights[l.id] = defaultLight(l);
  for (const a of config.acs) state.acs[a.id] = defaultAC(a, config.outdoorTemp);
  for (const c of cameraCfg.values()) state.cameras[c.id] = defaultCamera();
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
    if (saved && saved.home === config.name) {
      for (const [id, s] of Object.entries(saved.lights || {})) if (state.lights[id]) Object.assign(state.lights[id], s);
      for (const [id, s] of Object.entries(saved.acs || {})) if (state.acs[id]) Object.assign(state.acs[id], s);
      for (const [id, f] of Object.entries(saved.features || {})) if (state.acs[id]) features[id] = f;
      for (const [id, s] of Object.entries(saved.cameras || {})) if (state.cameras[id]) Object.assign(state.cameras[id], s);
      for (const [id, f] of Object.entries(saved.cameraFeatures || {})) if (state.cameras[id]) cameraFeatures[id] = f;
      for (const [id, list] of Object.entries(saved.events || {})) if (events[id] && Array.isArray(list)) events[id] = list.slice(0, MAX_EVENTS);
      state.scene = saved.scene || null;
      restored = true;
    }
  } catch { /* storage unavailable: start from defaults */ }

  let saveTimer = 0;
  function persist() {
    clearTimeout(saveTimer);
    saveTimer = setTimeout(() => {
      try {
        localStorage.setItem(STORAGE_KEY, JSON.stringify({ home: config.name, ...state, features, cameraFeatures, events }));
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
      if (!change.adopted) post('state', { lights: state.lights, acs: state.acs, cameras: state.cameras, scene: state.scene, source: change.source ?? store.source ?? null });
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
  const COOL_DOWN = { light: 300, ac: 900, camera: 600 };
  const outbox = new Map();

  function transmit(kind, id, patch) {
    if (!isNative) return Promise.resolve();
    const current = kind === 'light' ? state.lights[id] : kind === 'camera' ? state.cameras[id] : state.acs[id];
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
    const current = kind === 'light' ? state.lights[id] : kind === 'camera' ? state.cameras[id] : state.acs[id];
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

  function sanitizeLight(id, patch) {
    const caps = lightCfg.get(id).capabilities;
    const out = {};
    if ('on' in patch) out.on = Boolean(patch.on);
    if ('brightness' in patch && caps.includes('brightness')) out.brightness = clamp(patch.brightness, 0.05, 1);
    if ('temp' in patch && caps.includes('temp')) { out.temp = clamp(patch.temp, 2200, 6500); out.color = null; }
    if ('color' in patch && caps.includes('color')) out.color = patch.color;
    return out;
  }

  function writeLight(id, patch, { remote = false } = {}) {
    const cur = state.lights[id];
    if (!cur) return false;
    const clean = sanitizeLight(id, patch);
    // Only what actually changed is worth sending to the device.
    const diff = Object.fromEntries(Object.entries(clean).filter(([k, v]) => cur[k] !== v));
    // Learned IR power is an estimate. Explicit room/scene commands must reach
    // the blaster even if a handheld remote changed the actual lamp meanwhile.
    if (!remote && lightCfg.get(id).tuya?.sceneSwitch && 'on' in clean) diff.on = clean.on;
    if (!Object.keys(diff).length) return false;
    const before = Object.fromEntries(Object.keys(diff).map((k) => [k, cur[k]]));
    Object.assign(cur, clean);
    if (!remote) dispatch('light', id, diff, before);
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

  function summary() {
    const lights = Object.values(state.lights);
    const acs = Object.entries(state.acs).filter(([, a]) => a.on);
    return {
      lightsOn: lights.filter((l) => l.on).length,
      lightsTotal: lights.length,
      acOn: acs.length,
      acTarget: acs.length ? acs[0][1].target : null,
      acMode: acs.length ? acs[0][1].mode : null,
    };
  }

  const store = {
    state,
    config,
    restored,
    lightCfg,
    acCfg,
    cameraCfg,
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
      state.scene = sceneId;
      emit({ type: 'bulk', scene: sceneId });
    },

    /** Reports the state again, for a view that has only just started. */
    share() { post('state', { lights: state.lights, acs: state.acs, cameras: state.cameras, scene: state.scene }); },

    // The state of another view of this home (see emit). Nothing goes to the devices:
    // the view where the change was made has already sent it.
    adopt(other) {
      let any = false;
      for (const [id, s] of Object.entries(other.lights || {})) any = writeLight(id, s, { remote: true }) || any;
      for (const [id, s] of Object.entries(other.acs || {})) any = writeAC(id, s, { remote: true }) || any;
      for (const [id, s] of Object.entries(other.cameras || {})) any = writeCamera(id, s, { remote: true }) || any;
      const scene = other.scene ?? null;
      if (scene !== state.scene) { state.scene = scene; any = true; }
      if (any) emit({ type: 'bulk', remote: true, adopted: true, source: other.source || null });
    },

    // State reported by real devices (native provider). Never echoed back as a command.
    applyRemote(update) {
      let any = false;
      for (const [id, patch] of Object.entries(update.lights || {})) any = writeLight(id, patch, { remote: true }) || any;
      for (const [id, patch] of Object.entries(update.acs || {})) any = writeAC(id, patch, { remote: true }) || any;
      for (const [id, patch] of Object.entries(update.cameras || {})) any = writeCamera(id, patch, { remote: true }) || any;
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
      if (any) emit({ type: 'bulk', remote: true });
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
