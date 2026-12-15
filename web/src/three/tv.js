// A TV on its cabinet or on the wall. When it is on, its screen shows the app in that app's
// colours — the home screen as a grid of tiles, a film as slow drifting light — and spills a
// little of that light into the room.
import * as THREE from 'three';
import { box, mat, at } from './kit.js';

const BLACK = '#121317';
const DARK_WOOD = '#5a4636';

// The colours each app paints its screen with: background, accent, and a third for the light.
const APP_LOOK = {
  youtube: ['#0f0f0f', '#ff0033', '#ffffff'],
  netflix: ['#000000', '#e50914', '#b20710'],
  'prime video': ['#0f171e', '#00a8e1', '#1a98ff'],
  'disney+': ['#040714', '#113ccf', '#0bc5ea'],
  'apple tv': ['#000000', '#f5f5f7', '#8a8a8f'],
  'apple music': ['#0a0a0c', '#fa233b', '#ffffff'],
  infuse: ['#121216', '#ff7b00', '#ffffff'],
  max: ['#000824', '#002be7', '#8f6bff'],
  spotify: ['#121212', '#1db954', '#1ed760'],
  'youtube music': ['#030303', '#ff0000', '#ffffff'],
  twitch: ['#0e0e10', '#9146ff', '#bf94ff'],
  plex: ['#1f2326', '#e5a00d', '#ebaf00'],
  kodi: ['#0f2537', '#17b2e7', '#ffffff'],
  kinopoisk: ['#000000', '#ff6600', '#ffb300'],
  okko: ['#0b0b1c', '#5f2eea', '#ff2d6f'],
  'vk video': ['#0b0b0b', '#0077ff', '#ffffff'],
  'live tv': ['#071224', '#2f6dff', '#ffb21f'],
};
// Without an app: a TV's home screen, a row of coloured tiles.
const HOME_TILES = ['#ff0033', '#e50914', '#00a8e1', '#1db954', '#113ccf', '#ffb21f'];

function lookOf(app) {
  if (!app) return null;
  const key = app.trim().toLowerCase();
  if (APP_LOOK[key]) return APP_LOOK[key];
  if (/hdmi|antenna|input|tv\b/.test(key)) return ['#05070c', '#3a4c6e', '#8aa4d6'];
  let h = 0;
  for (const ch of key) h = (h * 31 + ch.charCodeAt(0)) >>> 0;
  const c = new THREE.Color().setHSL((h % 360) / 360, 0.65, 0.5);
  return ['#0c0d12', `#${c.getHexString()}`, '#ffffff'];
}

/** The colour an app is known by, for the panel's tile and tooltip. */
export function tvAccent(app) {
  return lookOf(app)?.[1] || '#8aa4d6';
}

export class TVUnit {
  constructor(cfg) {
    this.cfg = cfg;
    this.id = cfg.id;
    const sw = cfg.width;
    const sh = sw * 0.5625;
    this.group = new THREE.Group();
    this.group.position.set(cfg.pos[0], 0, cfg.pos[1]);
    this.group.rotation.y = THREE.MathUtils.degToRad(cfg.rot || 0);

    const set = new THREE.Group();
    let screenY;
    if (cfg.wall) {
      // On the wall: the screen's centre at a seated eye height, close to the wall.
      screenY = 1.25;
      set.add(at(box(sw + 0.03, sh + 0.03, 0.04, mat(BLACK, { rough: 0.4 }), { r: 0.008 }), 0, screenY - sh / 2 - 0.015, -0.16));
    } else {
      const cab = sw / 0.84;
      screenY = 0.72 + sh / 2;
      set.add(
        at(box(cab, 0.36, 0.4, mat(DARK_WOOD, { rough: 0.6 }), { r: 0.015 }), 0, 0.1, 0),
        at(box(cab - 0.06, 0.012, 0.01, mat(BLACK), { r: 0 }), 0, 0.28, 0.2),
        at(box(sw + 0.03, sh + 0.03, 0.035, mat(BLACK, { rough: 0.4 }), { r: 0.008 }), 0, 0.72 - 0.015, -0.15),
        at(box(0.5, 0.07, 0.09, mat('#2a2c33', { rough: 0.7 }), { r: 0.02 }), 0, 0.46, 0.05),
        at(box(0.06, 0.26, 0.05, mat(BLACK), { r: 0.01 }), 0, 0.46, -0.15),
      );
    }
    set.traverse((o) => { if (o.isMesh) { o.castShadow = true; o.receiveShadow = true; } });
    this.group.add(set);

    // The picture: a small canvas, redrawn a few times a second while something plays.
    this.canvas = document.createElement('canvas');
    this.canvas.width = 320;
    this.canvas.height = 180;
    this.ctx = this.canvas.getContext('2d');
    this.texture = new THREE.CanvasTexture(this.canvas);
    this.texture.colorSpace = THREE.SRGBColorSpace;
    this.screen = new THREE.MeshStandardMaterial({
      color: '#05070c', roughness: 0.18, metalness: 0.1, emissive: '#ffffff', emissiveMap: this.texture, emissiveIntensity: 0,
    });
    const z = cfg.wall ? -0.138 : -0.13;
    this.panel = new THREE.Mesh(new THREE.PlaneGeometry(sw - 0.02, sh - 0.02), this.screen);
    this.panel.position.set(0, screenY, z);
    this.group.add(this.panel);

    // The light the picture throws into the room.
    this.glow = new THREE.PointLight(0xffffff, 0, 3.2, 2);
    this.glow.position.set(0, screenY, z + 0.55);
    this.group.add(this.glow);

    this.hit = new THREE.Mesh(new THREE.BoxGeometry(sw + 0.1, sh + 0.1, 0.4), new THREE.MeshBasicMaterial());
    this.hit.position.set(0, screenY, z + 0.1);
    this.hit.visible = false;
    this.hit.userData = { kind: 'tv', id: cfg.id };
    this.group.add(this.hit);
    this.screenY = screenY;
    this.screenZ = z;

    this.power = 0;
    this.goal = 0;
    this.look = null;
    this.state = {};
    this.clock = 0;
    this.drawn = -1;
    this.flash = 0;
    this.glowColor = new THREE.Color('#8aa4d6');
    this.hover = 0;
    this.hoverGoal = 0;
  }

  /** Where the tooltip points: the top of the screen. */
  anchor(out) {
    return out.set(0, this.screenY + this.cfg.width * 0.3, this.screenZ).applyMatrix4(this.group.matrixWorld);
  }

  /** The point to look at when the TV is opened, and which way it faces. */
  focusPoint(out) {
    return out.set(0, this.screenY, this.screenZ).applyMatrix4(this.group.matrixWorld);
  }

  get animating() { return this.goal > 0 && this.state.playing === 'playing'; }

  apply(state, { instant = false } = {}) {
    this.state = { ...state };
    this.goal = state.on && state.online !== false ? 1 : 0;
    this.look = lookOf(state.app);
    this.glowColor.set(this.look ? this.look[1] : '#8aa4d6');
    this.drawn = -1;
    if (instant) this.power = this.goal;
  }

  /** A key was pressed: the screen answers with a blink. */
  pulse() { if (this.goal) this.flash = 1; }

  draw() {
    const { ctx, canvas } = this;
    const W = canvas.width;
    const H = canvas.height;
    const t = this.clock;
    const look = this.look;
    if (!look) {
      // Home screen: a dark backdrop, a row of app tiles, a highlighted one.
      const g = ctx.createLinearGradient(0, 0, W, H);
      g.addColorStop(0, '#16233f');
      g.addColorStop(1, '#0a0f1c');
      ctx.fillStyle = g;
      ctx.fillRect(0, 0, W, H);
      ctx.fillStyle = 'rgba(255,255,255,0.12)';
      ctx.fillRect(20, 26, 150, 34);
      HOME_TILES.forEach((c, i) => {
        ctx.fillStyle = c;
        ctx.globalAlpha = i === 1 ? 1 : 0.85;
        ctx.fillRect(20 + i * 48, 92, 42, 30);
      });
      ctx.globalAlpha = 1;
      ctx.strokeStyle = '#ffffff';
      ctx.lineWidth = 2;
      ctx.strokeRect(67, 91, 44, 32);
      return;
    }
    const [bg, accent, third] = look;
    ctx.fillStyle = bg;
    ctx.fillRect(0, 0, W, H);
    if (this.state.playing && this.state.playing !== 'idle') {
      // A film: soft pools of light drifting about, in the app's colours.
      const blobs = [[accent, 0.31, 0.7], [third, 0.53, 0.5], ['#ffffff', 0.17, 0.35], [accent, 0.71, 0.45]];
      for (const [i, [color, speed, size]] of blobs.entries()) {
        const x = W * (0.5 + 0.38 * Math.sin(t * speed + i * 1.9));
        const y = H * (0.5 + 0.32 * Math.cos(t * speed * 1.3 + i));
        const r = H * size;
        const g = ctx.createRadialGradient(x, y, 0, x, y, r);
        g.addColorStop(0, color);
        g.addColorStop(1, 'rgba(0,0,0,0)');
        ctx.globalAlpha = i === 2 ? 0.35 : 0.55;
        ctx.fillStyle = g;
        ctx.fillRect(0, 0, W, H);
      }
      ctx.globalAlpha = 1;
      if (this.state.playing === 'paused') {
        ctx.fillStyle = 'rgba(0,0,0,0.45)';
        ctx.fillRect(0, 0, W, H);
        ctx.fillStyle = '#ffffff';
        ctx.fillRect(W / 2 - 14, H / 2 - 18, 10, 36);
        ctx.fillRect(W / 2 + 4, H / 2 - 18, 10, 36);
      }
      // The progress bar along the bottom.
      ctx.fillStyle = 'rgba(255,255,255,0.25)';
      ctx.fillRect(16, H - 12, W - 32, 3);
      ctx.fillStyle = accent;
      ctx.fillRect(16, H - 12, (W - 32) * ((t * 0.01) % 1), 3);
    } else {
      // The app's own home: its name, and rows of thumbnails.
      ctx.fillStyle = accent;
      ctx.font = 'bold 26px -apple-system, "Segoe UI", Roboto, sans-serif';
      ctx.fillText(this.state.app || '', 18, 42);
      for (let row = 0; row < 2; row++) {
        for (let i = 0; i < 4; i++) {
          ctx.fillStyle = i === 0 && row === 0 ? accent : third;
          ctx.globalAlpha = i === 0 && row === 0 ? 0.9 : 0.22;
          ctx.fillRect(18 + i * 74, 62 + row * 56, 66, 44);
        }
      }
      ctx.globalAlpha = 1;
    }
  }

  update(dt) {
    this.power += (this.goal - this.power) * (1 - Math.exp(-dt * 6));
    if (Math.abs(this.goal - this.power) < 0.003) this.power = this.goal;
    this.flash = Math.max(0, this.flash - dt * 4);
    this.hover += (this.hoverGoal - this.hover) * (1 - Math.exp(-dt * 14));
    let moving = this.power !== this.goal || this.flash > 0;
    if (this.power > 0.01) {
      this.clock += dt;
      // Ten frames a second is plenty for drifting light, and cheap.
      const frame = this.animating ? Math.floor(this.clock * 10) : 0;
      if (frame !== this.drawn) { this.draw(); this.texture.needsUpdate = true; this.drawn = frame; }
      moving = moving || this.animating;
    }
    const flicker = this.animating ? 0.85 + 0.15 * Math.sin(this.clock * 2.3) * Math.sin(this.clock * 0.7) : 1;
    this.screen.emissiveIntensity = this.power * (1.15 + this.flash * 0.6);
    this.glow.color.copy(this.glowColor);
    this.glow.intensity = this.power * 1.1 * flicker * (this.state.playing === 'paused' ? 0.6 : 1);
    return moving;
  }
}
