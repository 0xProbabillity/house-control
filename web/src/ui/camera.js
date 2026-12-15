// Cameras in the panel: the picture each one shows (a tile's thumbnail, the sheet's live view,
// full screen), its tile and its sheet.
//
// Where a picture comes from:
//  - a demo camera (not linked to anything) films the 3D model from where it hangs, through
//    world.renderFeed, developed like a security camera's picture: night vision when the room
//    is dark, grain, a time stamp;
//  - a camera linked by its own address (`stream.url`) is played straight from it: HLS in a
//    <video>, MJPEG or a JPEG snapshot in an <img>;
//  - a camera linked to Home Assistant or Smart Life asks the native side for a stream
//    ('camera.stream', HLS) and otherwise shows its snapshots ('camera.snapshot'), refreshed.
import { h, openMenu } from './dom.js';
import { icon } from './icons.js';
import { t, tc, locale } from '../i18n.js';
import { call, post, isNative, haptic, isPhone, hasAppleHomeCameraLiveView } from '../bridge.js';
import { streamOf, linkOf, SERVICES } from '../config.js';
import { CAMERA_NIGHT } from '../store.js';
import { appleHomePreview } from './apple-home-preview.js';

const NIGHT_LABEL = { auto: tc('night vision', 'Auto'), on: tc('night vision', 'On'), off: tc('night vision', 'Off') };
const canPlayHLS = typeof document !== 'undefined' && Boolean(document.createElement('video').canPlayType('application/vnd.apple.mpegurl'));
const RECENT = 10 * 60 * 1000; // motion this recent is worth a mention on the tile

/** How a camera's own address is played: 'hls', 'mjpeg' or 'jpeg' (refreshed). */
export function streamKind(cfg) {
  const url = streamOf(cfg) || '';
  if (['hls', 'mjpeg', 'jpeg'].includes(cfg?.stream?.kind)) return cfg.stream.kind;
  if (/\.m3u8(\?|#|$)/i.test(url)) return 'hls';
  if (/mjpe?g|video|stream|faststream/i.test(url)) return 'mjpeg';
  return 'jpeg';
}

/* ---------- developing a demo camera's frame ---------- */

const vignettes = new Map();
function vignette(w, h) {
  const key = `${w}x${h}`;
  if (vignettes.has(key)) return vignettes.get(key);
  const v = new Float32Array(w * h);
  for (let y = 0; y < h; y++) {
    for (let x = 0; x < w; x++) {
      const dx = (x / w - 0.5) * 1.6;
      const dy = (y / h - 0.5) * 1.6 * (h / w) * 1.4;
      v[y * w + x] = Math.max(0.35, 1 - (dx * dx + dy * dy) * 0.55);
    }
  }
  vignettes.set(key, v);
  return v;
}

// Night vision, grain and the lens's vignette, in place. Returns whether it shows the infrared picture.
function develop(px, w, h, { night, flip }) {
  let sum = 0;
  let n = 0;
  for (let i = 0; i < px.length; i += 4 * 13) { sum += px[i] * 0.3 + px[i + 1] * 0.59 + px[i + 2] * 0.11; n++; }
  const avg = sum / Math.max(1, n);
  const ir = night === 'on' || (night === 'auto' && avg < 24);
  const gain = ir ? Math.min(7, Math.max(1.6, 105 / Math.max(6, avg))) : 1;
  const vig = vignette(w, h);
  const count = w * h;
  for (let p = 0; p < count; p++) {
    const i = p * 4;
    const grain = (Math.random() - 0.5) * (ir ? 26 : 10);
    const k = vig[p];
    if (ir) {
      const l = (px[i] * 0.3 + px[i + 1] * 0.59 + px[i + 2] * 0.11) * gain + 14;
      px[i] = (l * 0.88 + grain) * k;
      px[i + 1] = (l + grain) * k;
      px[i + 2] = (l * 0.92 + grain) * k;
    } else {
      px[i] = (px[i] + grain) * k;
      px[i + 1] = (px[i + 1] + grain) * k;
      px[i + 2] = (px[i + 2] + grain) * k;
    }
  }
  // A camera hung upside down shows its picture turned round, unless told to flip it back.
  if (flip) {
    const u32 = new Uint32Array(px.buffer, px.byteOffset, count);
    u32.reverse();
  }
  return ir;
}

const stampFormat = (() => {
  try {
    return new Intl.DateTimeFormat(locale, { year: 'numeric', month: '2-digit', day: '2-digit', hour: '2-digit', minute: '2-digit', second: '2-digit', hour12: false });
  } catch { return null; }
})();
const stamp = (date) => (stampFormat ? stampFormat.format(date) : date.toISOString().replace('T', ' ').slice(0, 19));

// The camera's name, REC and the time, burnt into the foot of the picture as a camera does
// (the top is left to the page's own badges and buttons).
function overlay(ctx, w, h, { name, recording }) {
  const s = w / 480;
  ctx.save();
  ctx.font = `600 ${Math.round(12.5 * s)}px ui-monospace, Menlo, monospace`;
  ctx.textBaseline = 'alphabetic';
  ctx.shadowColor = 'rgba(0,0,0,0.85)';
  ctx.shadowBlur = 3 * s;
  let x = 12 * s;
  const y = h - 12 * s;
  if (recording) {
    if (Math.floor(Date.now() / 700) % 2 === 0) {
      ctx.fillStyle = '#ff4157';
      ctx.beginPath();
      ctx.arc(x + 4 * s, y - 4 * s, 4 * s, 0, Math.PI * 2);
      ctx.fill();
    }
    x += 14 * s;
  }
  ctx.fillStyle = 'rgba(255,255,255,0.92)';
  ctx.fillText(`${name.toUpperCase()}   ${stamp(new Date())}`, x, y);
  ctx.restore();
}

/* ---------- feeds ---------- */

// A native call that may never be answered (a shell that does not know cameras yet) gives up.
const ask = (type, payload, ms = 12000) => Promise.race([call(type, payload),
  new Promise((_, reject) => setTimeout(() => reject(new Error(t('The camera sent no picture. It may be switched off or out of reach.'))), ms))]);

export function createCameraFeeds(store, getWorld) {
  const homePreview = hasAppleHomeCameraLiveView ? appleHomePreview() : null;
  // Demo pictures are rendered by one ticker for every view that shows one.
  const demo = new Set();
  let ticker = 0;

  function tick() {
    const now = performance.now();
    const world = getWorld();
    if (world && !document.hidden) {
      for (const view of demo) {
        if (now - view.last < view.every || !view.visible()) continue;
        view.last = now;
        view.draw(world);
      }
    }
    ticker = demo.size ? setTimeout(tick, 60) : 0;
  }
  function addDemo(view) { demo.add(view); if (!ticker) ticker = setTimeout(tick, 0); }
  function removeDemo(view) { demo.delete(view); }

  // What the native side said about a linked camera's stream, for a little while.
  const streams = new Map();
  async function nativeStream(id, fresh) {
    const known = streams.get(id);
    if (!fresh && known && Date.now() - known.at < 60_000) return known.value;
    let value = null;
    try { value = await ask('camera.stream', { id }); } catch (e) { value = { error: e.message }; }
    streams.set(id, { at: Date.now(), value });
    return value;
  }

  /**
   * A view of camera `id`'s picture. `live`: a few frames a second (the sheet), else a fresh
   * still now and then (a tile). Starts stopped: `start()` once it is on screen.
   */
  function view(id, { live = false } = {}) {
    const cfg = store.cameraCfg.get(id);
    const w = live ? 640 : 320;
    const hgt = live ? 360 : 180;
    const box = h('div.cam-picture');
    const badge = h('div.cam-badges');
    const cover = h('div.cam-cover', { hidden: true });
    const el = h('div.cam-view', box, badge, cover);
    let running = false;
    let source = null; // 'demo' | 'hls' | 'mjpeg' | 'jpeg' | 'snapshot' | null
    let media = null;
    let refresh = 0;
    let ir = false;
    let lastFrame = 0;
    let generation = 0;

    const state = () => store.state.cameras[id];

    function setCover(kind, text, action) {
      cover.hidden = !kind;
      el.classList.toggle('covered', Boolean(kind));
      if (!kind) return;
      const glyph = { privacy: 'eyeOff', offline: 'wifiOff', error: 'alert', loading: 'spinner', none: 'camera' }[kind];
      const children = [h(`div.cam-cover-icon.${kind}`, icon(glyph, live ? 26 : 18, 1.8)), h('div.cam-cover-text', text)];
      if (action) children.push(h('button.cam-cover-btn', { onclick: (e) => { e.stopPropagation(); action.run(); } }, action.label));
      cover.replaceChildren(...children);
    }

    function badges() {
      const s = state();
      const parts = [];
      if (s.on && s.online !== false && source) {
        parts.push(h('span.cam-badge.on-air', h('i'), tc('camera', 'Live')));
        if (ir) parts.push(h('span.cam-badge', 'IR'));
      }
      badge.replaceChildren(...parts);
    }

    // The demo camera: a canvas the ticker draws on.
    function startDemo() {
      const canvas = h('canvas', { width: w, height: hgt });
      const ctx = canvas.getContext('2d');
      const image = ctx.createImageData(w, hgt);
      box.replaceChildren(canvas);
      media = canvas;
      const entry = {
        last: 0,
        every: live ? 110 : 1500,
        visible: () => running && el.isConnected && !el.closest('.hidden'),
        draw(world) {
          const s = state();
          if (!s.on) return;
          if (!world.renderFeed(id, image.data, w, hgt)) return;
          const wasIR = ir;
          ir = develop(image.data, w, hgt, { night: s.night, flip: s.flip });
          ctx.putImageData(image, 0, 0);
          overlay(ctx, w, hgt, { name: cfg.name, recording: s.record });
          lastFrame = Date.now();
          if (wasIR !== ir) badges();
        },
      };
      addDemo(entry);
      return () => removeDemo(entry);
    }

    function videoFor(url) {
      const video = h('video', { muted: true, playsinline: true, autoplay: true, 'webkit-playsinline': true, disablepictureinpicture: true });
      video.muted = true;
      video.addEventListener('playing', () => { lastFrame = Date.now(); setCover(null); badges(); });
      video.addEventListener('error', () => failed());
      video.src = url;
      video.play?.().catch(() => {});
      return video;
    }

    function imageFor(url, { refreshEvery = 0 } = {}) {
      const img = h('img', { alt: '', draggable: false });
      img.addEventListener('load', () => { lastFrame = Date.now(); setCover(null); badges(); });
      img.addEventListener('error', () => failed());
      const load = () => { img.src = refreshEvery ? `${url}${url.includes('?') ? '&' : '?'}_=${Date.now()}` : url; };
      load();
      if (refreshEvery) refresh = setInterval(() => { if (!document.hidden) load(); }, refreshEvery);
      return img;
    }

    // Snapshots from the native side, refreshed: the fallback for a linked camera without a stream.
    function snapshots(every) {
      const img = h('img', { alt: '', draggable: false });
      box.replaceChildren(img);
      media = img;
      let busy = false;
      const mine = generation;
      const next = async () => {
        if (busy || document.hidden || mine !== generation) return;
        busy = true;
        try {
          const r = await ask('camera.snapshot', { id });
          if (mine !== generation) return;
          if (r?.image) { img.src = r.image; lastFrame = Date.now(); setCover(null); badges(); }
        } catch (e) {
          // The platform's own words are English and technical: say what it most likely means.
          if (mine === generation && !lastFrame) failed(t('The camera sent no picture. It may be switched off or out of reach.'));
        } finally { busy = false; }
      };
      next();
      refresh = setInterval(next, every);
    }

    function failed(message) {
      if (!running) return;
      setCover('error', message || t('The video could not be loaded'), { label: t('Try again'), run: () => restart(true) });
    }

    let stopDemo = null;
    async function begin(fresh = false) {
      const mine = ++generation;
      const s = state();
      source = null;
      badges();
      if (linkOf(cfg)?.service === 'homekit') {
        if (s.online === false) { setCover('offline', t('Camera offline')); return; }
        setCover('none', !homePreview ? t('Watch this Apple Home camera on iPhone or iPad')
          : live ? t('Apple Home live view') : t('Open to watch'));
        if (homePreview) stopDemo = homePreview.watch(el, id, live);
        return;
      }
      if (!s.on) { setCover('privacy', t('Privacy mode'), live && store.cameraFeatures(id).privacy ? { label: t('Turn the camera on'), run: () => { haptic('medium'); store.setCamera(id, { on: true }); } } : null); return; }
      if (s.online === false) { setCover('offline', t('Camera offline')); return; }
      if (store.isDemoCamera(id)) {
        setCover(null);
        source = 'demo';
        stopDemo = startDemo();
        badges();
        return;
      }
      const own = streamOf(cfg);
      if (own) {
        const kind = streamKind(cfg);
        if (kind === 'hls' && !canPlayHLS) { setCover('error', t('This view cannot play the stream')); return; }
        if (!lastFrame) setCover('loading', t('Connecting…'));
        source = kind;
        media = kind === 'hls' ? videoFor(own) : imageFor(own, { refreshEvery: kind === 'jpeg' ? (live ? 1000 : 10000) : 0 });
        box.replaceChildren(media);
        return;
      }
      if (!isNative) { setCover('none', t('Open the app to see this camera')); return; }
      if (!lastFrame) setCover('loading', t('Connecting…'));
      // A tile shows stills; the sheet asks for the stream first.
      if (live) {
        const stream = await nativeStream(id, fresh);
        if (mine !== generation) return;
        if (stream?.url && (stream.kind !== 'hls' || canPlayHLS)) {
          source = stream.kind || 'hls';
          media = source === 'hls' ? videoFor(stream.url) : imageFor(stream.url, { refreshEvery: source === 'jpeg' ? 1000 : 0 });
          box.replaceChildren(media);
          return;
        }
      }
      if (store.cameraFeatures(id).snapshot) {
        source = 'snapshot';
        snapshots(live ? 1000 : 15000);
        return;
      }
      setCover('none', live ? t('This camera has no picture to show here') : t('Open to watch'));
    }

    function end() {
      generation++;
      stopDemo?.();
      stopDemo = null;
      clearInterval(refresh);
      refresh = 0;
      if (media?.tagName === 'VIDEO') { media.pause(); media.removeAttribute('src'); media.load?.(); }
      if (media?.tagName === 'IMG' && source === 'mjpeg') media.removeAttribute('src');
      media = null;
      source = null;
    }

    function restart(fresh = false) {
      if (!running) return;
      end();
      begin(fresh);
    }

    // Privacy, back online, flipped…: what decides the source changed.
    let shownKey = '';
    const key = () => { const s = state(); const f = store.cameraFeatures(id); return `${s.on}|${s.online}|${f.snapshot}|${f.stream}`; };
    const unsubscribe = store.on((change) => {
      if (change.type === 'tick' || !running) return;
      const k = key();
      if (k !== shownKey) { shownKey = k; restart(); }
      else badges();
    });

    return {
      el,
      start() {
        if (running) return;
        running = true;
        shownKey = key();
        begin();
      },
      stop() { running = false; end(); },
      dispose() { running = false; end(); unsubscribe(); },
      retry: () => restart(true),
      get flipped() { return Boolean(state().flip) && source !== 'demo'; },
      /** A still of what it shows right now, as a JPEG data URL; null when there is none. */
      async capture() {
        if (source === 'demo' && media) return media.toDataURL('image/jpeg', 0.92);
        if (media && (source === 'hls' || source === 'mjpeg' || source === 'jpeg' || source === 'snapshot')) {
          try {
            const vw = media.videoWidth || media.naturalWidth;
            const vh = media.videoHeight || media.naturalHeight;
            if (vw && vh) {
              const c = h('canvas', { width: vw, height: vh });
              c.getContext('2d').drawImage(media, 0, 0, vw, vh);
              return c.toDataURL('image/jpeg', 0.92); // throws for a picture from another origin
            }
          } catch { /* another origin: ask the native side */ }
        }
        if (isNative && !store.isDemoCamera(id) && !streamOf(cfg)) {
          try { return (await ask('camera.snapshot', { id }))?.image || null; } catch { return null; }
        }
        return null;
      },
    };
  }

  return { view, refreshPreviews: () => homePreview?.refresh() };
}

/** Saves a still: Photos (through the share sheet) on an iPhone, Pictures on a Mac, a download in a browser. */
export function saveStill(image, name) {
  const d = new Date();
  const two = (n) => String(n).padStart(2, '0');
  const file = `${name} ${d.getFullYear()}-${two(d.getMonth() + 1)}-${two(d.getDate())} ${two(d.getHours())}.${two(d.getMinutes())}.${two(d.getSeconds())}.jpg`;
  if (isNative) { post('saveImage', { image, name: file }); return; }
  const a = h('a', { href: image, download: file });
  document.body.append(a);
  a.click();
  a.remove();
}

/* ---------- words ---------- */

const relative = (() => {
  try { return new Intl.RelativeTimeFormat(locale, { numeric: 'auto', style: 'short' }); } catch { return null; }
})();
export function ago(at, now = Date.now()) {
  const s = Math.round((at - now) / 1000);
  if (!relative) return new Date(at).toLocaleTimeString();
  if (Math.abs(s) < 45) return t('just now');
  if (Math.abs(s) < 3600) return relative.format(Math.round(s / 60), 'minute');
  if (Math.abs(s) < 86400) return relative.format(Math.round(s / 3600), 'hour');
  return relative.format(Math.round(s / 86400), 'day');
}

export function eventText(e) {
  if (e.kind === 'light') return e.on ? t('{device} switched on', { device: e.device }) : t('{device} switched off', { device: e.device });
  if (e.kind === 'ac') return e.on ? t('{device} switched on', { device: e.device }) : t('{device} switched off', { device: e.device });
  return t('Motion');
}

/** The camera's state in a few words, for its tile and its sheet. */
export function cameraStatus(store, id) {
  if (linkOf(store.cameraCfg.get(id))?.service === 'homekit') {
    return store.state.cameras[id]?.online === false ? t('Offline') : SERVICES.homekit.name;
  }
  const s = store.state.cameras[id];
  if (s.online === false) return t('Offline');
  if (!s.on) return t('Privacy mode');
  const last = store.events(id)[0];
  if (last && Date.now() - last.at < RECENT) return t('Motion · {time}', { time: ago(last.at) });
  return s.record && store.cameraFeatures(id).record ? t('Recording') : tc('camera', 'Live');
}

/* ---------- the sheet ---------- */

/**
 * The camera's sheet: its live picture (with full screen, a still and, for a camera that
 * turns, arrows), its switches and what it saw lately. `head(name, sub, powerButton)` is the
 * panel's sheet header; `clip` is where menus and the full-screen view go.
 */
export function cameraSheet({ store, feeds, id, head, clip, roomName, toast }) {
  const cfg = store.cameraCfg.get(id);
  const s = () => store.state.cameras[id];
  const features = () => store.cameraFeatures(id);
  const set = (patch) => store.setCamera(id, patch);
  const sub = h('div.sheet-sub');
  const powerBtn = h('button.round.power', {
    'aria-label': t('Camera on or off'),
    title: t('Camera on or off (privacy mode)'),
    onclick: () => { haptic('medium'); set({ on: !s().on }); },
  }, icon('power', 21, 2.2));

  const live = feeds.view(id, { live: true });
  const stage = h('div.cam-stage', live.el);
  let full = false;
  const fullBtn = h('button.cam-tool', { 'aria-label': t('Full screen'), title: t('Full screen'), onclick: (e) => { e.stopPropagation(); toggleFull(); } }, icon('expand', 16, 2));
  const shotBtn = h('button.cam-tool', { 'aria-label': t('Take a snapshot'), title: t('Take a snapshot'), onclick: (e) => { e.stopPropagation(); snapshot(); } }, icon('aperture', 16, 2));
  const pad = h('div.cam-ptz', ['up', 'left', 'right', 'down'].map((dir) => h(`button.ptz-${dir}`, {
    'aria-label': { up: t('Tilt up'), down: t('Tilt down'), left: t('Turn left'), right: t('Turn right') }[dir],
    onclick: (e) => { e.stopPropagation(); haptic('tick'); store.ptz(id, dir); },
  }, icon({ up: 'up', down: 'down', left: 'back', right: 'next' }[dir], 16, 2.4))));
  const appleHome = linkOf(cfg)?.service === 'homekit';
  let disposed = false;
  const openAppleHome = async () => {
    if (!watchButton || watchButton.disabled) return;
    watchButton.disabled = true;
    try { await ask('camera.appleHome.open', { id }, 12000); }
    catch { if (!disposed) toast(t('The Apple Home camera is unavailable.')); }
    finally { watchButton.disabled = false; }
  };
  const watchButton = appleHome && hasAppleHomeCameraLiveView ? h('button.btn.wide.cam-homekit-open', {
    onclick: openAppleHome,
  }, t('Watch live')) : null;
  const tools = h('div.cam-tools', ...(appleHome ? [] : [shotBtn, fullBtn]));
  const closeFull = h('button.cam-tool.cam-close', { 'aria-label': t('Close full screen'), onclick: (e) => { e.stopPropagation(); toggleFull(false); } }, icon('close', 16, 2.4));
  live.el.append(pad, tools, closeFull);
  if (appleHome) {
    if (hasAppleHomeCameraLiveView) live.el.addEventListener('click', openAppleHome);
    else live.el.style.cursor = 'default';
  } else {
    live.el.addEventListener('dblclick', () => toggleFull());
  }
  const flash = h('div.cam-flash');
  live.el.append(flash);

  function toggleFull(on = !full) {
    if (on === full) return;
    full = on;
    haptic('light');
    // The view moves into a layer over the whole card, and back.
    if (full) { const layer = h('div.cam-full', live.el); clip.append(layer); requestAnimationFrame(() => layer.classList.add('in')); }
    else { stage.append(live.el); clip.querySelector('.cam-full')?.remove(); }
    live.el.classList.toggle('full', full);
  }

  async function snapshot() {
    haptic('medium');
    flash.classList.remove('go');
    void flash.offsetWidth;
    flash.classList.add('go');
    const image = await live.capture();
    if (!image) { toast(t('Could not take a snapshot')); return; }
    saveStill(image, cfg.name);
    toast(isPhone ? t('Snapshot taken') : isNative ? t('Snapshot saved to Pictures') : t('Snapshot saved'));
  }

  // The switches a camera has, two to a row; night vision picks one of three.
  const toggle = (key, glyph, label) => {
    const el = h('button.toggle-chip.cam-switch', { onclick: () => { haptic('light'); set({ [key]: !s()[key] }); } },
      icon(glyph, 17), h('span.cam-switch-label', label), h('span.switch'));
    return { key, el, update() { el.classList.toggle('on', Boolean(s()[key])); el.setAttribute('aria-pressed', String(Boolean(s()[key]))); } };
  };
  const nightValue = h('span.cam-switch-value');
  const night = h('button.toggle-chip.cam-switch.cam-night', {
    'aria-haspopup': 'menu',
    onclick: () => {
      haptic('light');
      night.classList.add('open');
      openMenu(clip, night, CAMERA_NIGHT.map((v) => ({
        label: NIGHT_LABEL[v], selected: s().night === v, icon: s().night === v ? icon('check', 16, 2.4) : null,
        action: () => { haptic('light'); set({ night: v }); },
      })), { title: t('Night vision'), onClose: () => night.classList.remove('open') });
    },
  }, icon('moon', 17), h('span.cam-switch-label', t('Night vision')), nightValue, icon('down', 14, 2.2));
  const switches = [
    toggle('motion', 'motion', t('Motion')),
    toggle('record', 'record', t('Recording')),
    toggle('flip', 'flip', t('Flip image')),
    toggle('led', 'bulb', t('Status light')),
  ];
  const options = h('div.cam-switches', night, ...switches.map((x) => x.el));

  const eventsList = h('div.cam-events-list');
  const clear = h('button.pill', { onclick: () => { haptic('light'); store.clearEvents(id); } }, t('Clear'));
  const events = h('div.cam-events', h('div.field-label', h('span', t('Activity')), clear), eventsList);
  // Where the picture comes from.
  const link = linkOf(cfg);
  const own = streamOf(cfg);
  let host = '';
  try { host = own ? new URL(own).host : ''; } catch { /* not a URL: say nothing */ }
  const note = store.isDemoCamera(id)
    ? h('div.sheet-note', icon('camera', 20), t('A demo camera: it films the 3D model from where it hangs. Link a real camera to it in the editor.'))
    : link ? h('div.sheet-note', icon('link', 20), link.service === 'smartlife' || appleHome ? SERVICES[link.service].name : `${SERVICES[link.service]?.name || link.service} · ${link.id}`)
      : host ? h('div.sheet-note', icon('globe', 20), t('Streamed straight from {host}', { host })) : null;

  let shownEvents = null;
  const tickTimer = setInterval(() => { shownEvents = null; update(); }, 30_000);

  function update() {
    const a = s();
    const f = features();
    powerBtn.classList.toggle('on', a.on);
    powerBtn.hidden = !f.privacy;
    sub.replaceChildren(roomName, ' · ', h('b', cameraStatus(store, id)),
      ...(appleHome ? [] : [h('span.live', { style: a.on && a.online !== false ? { background: a.record && f.record ? '#ff4157' : '#4fa8ff', boxShadow: `0 0 8px ${a.record && f.record ? '#ff4157' : '#4fa8ff'}` } : { background: 'rgba(255,255,255,.25)', boxShadow: 'none' } })]));
    nightValue.textContent = NIGHT_LABEL[a.night];
    night.hidden = !f.night;
    for (const sw of switches) { sw.el.hidden = !f[sw.key]; sw.update(); }
    options.hidden = ![night, ...switches.map((x) => x.el)].some((el) => !el.hidden);
    pad.hidden = !f.ptz || !a.on;
    shotBtn.hidden = !a.on;
    const list = store.events(id);
    const key = list.map((e) => e.at).join();
    events.hidden = !list.length && !store.isDemoCamera(id);
    clear.hidden = !list.length;
    if (key !== shownEvents) {
      shownEvents = key;
      eventsList.replaceChildren(...(list.length ? list.slice(0, 6).map((e) => h('div.cam-event',
        h('span.cam-event-dot', icon(e.kind === 'light' ? 'bulb' : e.kind === 'ac' ? 'ac' : 'motion', 13, 2)),
        h('span.cam-event-text', eventText(e)), h('span.cam-event-time', ago(e.at))))
        : [h('div.cam-event.empty', t('Nothing yet. Switch a lamp in this room and the camera sees it.'))]));
    }
    for (const v of options.querySelectorAll('.cam-switch-label')) {
      v.classList.remove('tight');
      if (v.scrollWidth > v.clientWidth + 1) v.classList.add('tight');
    }
  }

  return {
    nodes: [head(cfg.name, sub, powerBtn), stage, watchButton, options, events, note].filter(Boolean),
    update,
    start() { live.start(); },
    dispose() { disposed = true; clearInterval(tickTimer); toggleFull(false); live.dispose(); },
    /** Esc closes full screen first. */
    back() { if (!full) return false; toggleFull(false); return true; },
  };
}

/* ---------- the tile ---------- */

export function cameraTile({ store, feeds, cfg, open, roomLabel }) {
  const thumb = feeds.view(cfg.id);
  const sub = h('div.tile-sub');
  const el = h('div.tile.camera', { role: 'button', tabindex: 0, 'aria-label': cfg.name, onclick: () => { haptic('light'); open(); } },
    h('div.cam-thumb', thumb.el),
    h('div.tile-text', h('div.tile-name', cfg.name), sub),
    h('div.cam-dot'));
  el.addEventListener('keydown', (ev) => { if (ev.key === 'Enter' || ev.key === ' ') { ev.preventDefault(); open(); } });
  // Only a tile on screen spends anything on its picture.
  const seen = new IntersectionObserver(([entry]) => { if (entry.isIntersecting) thumb.start(); else thumb.stop(); });
  seen.observe(el);
  return {
    el, cfg, kind: 'camera',
    update() {
      const s = store.state.cameras[cfg.id];
      const f = store.cameraFeatures(cfg.id);
      const appleHome = linkOf(cfg)?.service === 'homekit';
      el.classList.toggle('on', !appleHome && s.on && s.online !== false);
      el.classList.toggle('rec', !appleHome && s.on && s.record && f.record);
      el.style.setProperty('--c', s.on ? (s.record && f.record ? '#ff4157' : '#4fa8ff') : '#8a93a6');
      const status = cameraStatus(store, cfg.id);
      sub.textContent = roomLabel() ? `${status} · ${roomLabel()}` : status;
    },
  };
}
