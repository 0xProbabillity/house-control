// Christmas: a tree and a garland, each a lamp to the rest of the app (it is a smart plug or a
// smart string of lights); Christmas mode's decorations round the home are in christmas.js.
// The bulbs are one instanced mesh per tree or garland, so a tree of a hundred and fifty bulbs
// costs a single draw call; their colours are rewritten every frame an effect runs.
import * as THREE from 'three';
import { box, cyl, mat, at, rng } from './kit.js';
import { PALETTE_COLORS } from '../store.js';

const TAU = Math.PI * 2;

/** True when the person asked their device for less motion: the lights then stay steady. */
export const calm = () => typeof matchMedia === 'function' && matchMedia('(prefers-reduced-motion: reduce)').matches;

const seedOf = (id) => [...String(id)].reduce((h, c) => Math.imul(h ^ c.charCodeAt(0), 16777619), 2166136261);

// Needles of each colour: the inside of a branch, its tips, and how it catches the light.
const NEEDLES = {
  green: { base: '#1d5a34', tip: '#2f7f47', rough: 0.85, metal: 0 },
  blue: { base: '#2e5a63', tip: '#6f9ea2', rough: 0.8, metal: 0 },
  frosted: { base: '#25603b', tip: '#eef4f6', rough: 0.9, metal: 0 },
  white: { base: '#c9d3da', tip: '#f4f7fa', rough: 0.75, metal: 0 },
  silver: { base: '#8c97a3', tip: '#d6dde4', rough: 0.35, metal: 0.55 },
  gold: { base: '#8a6a2a', tip: '#e0bd62', rough: 0.35, metal: 0.55 },
};
const ORNAMENT_COLORS = {
  classic: ['#c8102e', '#d9a520', '#b0101f'],
  silver: ['#c6ccd4', '#3466d6', '#eef1f5'],
  candy: ['#e0202f', '#f5f5f5'],
  rainbow: ['#e53935', '#fdd835', '#43a047', '#1e88e5', '#8e24aa'],
  none: [],
};
// How the tiers of each style are laid out: how many, how far each flares out past the cone.
const SHAPES = {
  classic: { tiers: 5, flare: 1.06, droop: 0.05 },
  slim: { tiers: 7, flare: 1.02, droop: 0.035 },
  full: { tiers: 4, flare: 1.14, droop: 0.07 },
};

/* ---------- bulbs ---------- */

const bulbGeo = new THREE.SphereGeometry(1, 10, 8);
const OFF_GLASS = new THREE.Color('#3a3f4c');
const tmp = new THREE.Color();

// How bright bulb `i` of `n` is at time `t` (seconds) under an effect, 0…1. `phase` is a
// per-bulb random number, so a twinkle never repeats in step.
function effectLevel(effect, i, n, t, phase, group) {
  switch (effect) {
    case 'twinkle': {
      const w = 0.5 + 0.5 * Math.sin(t * (1.3 + phase * 2.2) + phase * 40);
      return 0.28 + 0.72 * w * w * w;
    }
    case 'chase': {
      const w = 0.5 + 0.5 * Math.cos(TAU * (i / Math.max(1, n) * 6 - t * 0.55));
      return 0.18 + 0.82 * w ** 4;
    }
    case 'fade': // the colours take turns: each group of bulbs breathes in its own beat
      return 0.18 + 0.82 * (0.5 + 0.5 * Math.sin(t * 1.25 - group * 2.1));
    default:
      return 1;
  }
}

/**
 * A tree or a garland as the panel sees it: a lamp that eases on and off like LightUnit, whose
 * bulbs take the colours of the chosen palette and play its effect. Subclasses build `model`,
 * the bulb positions and the room lights.
 */
class FestiveUnit {
  constructor(cfg) {
    this.cfg = cfg;
    this.id = cfg.id;
    this.rand = rng(seedOf(cfg.id));
    this.group = new THREE.Group();
    this.model = new THREE.Group();
    this.group.add(this.model);
    this.lights = [];
    this.glows = []; // emissive materials that light up with the bulbs (a star on top)
    this.level = 0;
    this.goal = 0;
    this.hover = 0;
    this.hoverGoal = 0;
    this.pulse = 0;
    this.delay = 0;
    this.time = this.rand() * 100;
    this.palette = cfg.festive.lights;
    this.effect = cfg.festive.effect;
    this.brightness = 1;
  }

  // Puts the bulbs at `points` ([x, y, z, …]), each `size` metres across.
  bulbs(points, size) {
    const n = points.length / 3;
    const mesh = new THREE.InstancedMesh(bulbGeo, new THREE.MeshBasicMaterial({ color: '#ffffff' }), n);
    const m = new THREE.Matrix4();
    for (let i = 0; i < n; i++) {
      m.makeScale(size, size, size).setPosition(points[i * 3], points[i * 3 + 1], points[i * 3 + 2]);
      mesh.setMatrixAt(i, m);
      mesh.setColorAt(i, OFF_GLASS);
    }
    mesh.frustumCulled = false;
    mesh.castShadow = mesh.receiveShadow = false;
    this.bulbMesh = mesh;
    this.phases = Float32Array.from({ length: n }, () => this.rand());
    this.model.add(mesh);
    this.paint();
  }

  // A hit box `w`×`h`×`d` centred `y` up.
  hitBox(w, h, d, y) {
    this.pivotY = y;
    this.hit = new THREE.Mesh(new THREE.BoxGeometry(w, h, d), new THREE.MeshBasicMaterial());
    this.hit.position.y = y;
    this.hit.visible = false;
    this.hit.userData = { kind: 'light', id: this.cfg.id };
    this.group.add(this.hit);
  }

  room(intensity, distance, x, y, z) {
    const light = new THREE.PointLight(0xffffff, 0, distance, 2);
    light.position.set(x, y, z);
    light.userData.max = intensity;
    light.userData.canShadow = false;
    this.lights.push(light);
    this.group.add(light);
  }

  anchor(out) {
    return out.set(0, (this.pivotY ?? 1) + 0.25, 0).applyMatrix4(this.group.matrixWorld);
  }

  apply(state, { instant = false, delay = 0 } = {}) {
    const dimmable = this.cfg.capabilities.includes('brightness');
    this.goal = state.on ? 1 : 0;
    this.brightness = dimmable ? state.brightness : 1;
    const palette = PALETTE_COLORS[state.palette] ? state.palette : this.cfg.festive.lights;
    const effect = state.effect || this.cfg.festive.effect;
    const changed = palette !== this.palette || effect !== this.effect;
    this.palette = palette;
    this.effect = effect;
    this.delay = delay;
    if (instant) { this.level = this.goal; this.write(); } else if (changed) this.paint();
  }

  bump() { this.pulse = 1; }

  /** True while its bulbs play an effect, so the stage keeps drawing them. */
  get animating() { return this.level > 0.01 && this.effect !== 'steady' && !calm(); }

  update(dt) {
    this.time += dt;
    if (this.delay > 0) { this.delay -= dt; return true; }
    const dl = this.goal - this.level;
    const dh = this.hoverGoal - this.hover;
    const moving = Math.abs(dl) > 0.002 || Math.abs(dh) > 0.004 || this.pulse > 0.004;
    if (!moving) {
      if (this.level !== this.goal || this.hover !== this.hoverGoal || this.pulse !== 0) {
        this.level = this.goal; this.hover = this.hoverGoal; this.pulse = 0;
        this.write();
        return true;
      }
      if (this.animating) this.paint();
      return false;
    }
    this.level += dl * (1 - Math.exp(-dt * (this.goal > this.level ? 6 : 4.5)));
    this.hover += dh * (1 - Math.exp(-dt * 14));
    this.pulse *= Math.exp(-dt * 7);
    this.write();
    return true;
  }

  write() {
    this.paint();
    const s = 1 + this.hover * 0.05 + Math.sin(this.pulse * Math.PI) * 0.06;
    this.model.scale.setScalar(s);
  }

  // The bulbs' colours (and the room lights') for this moment.
  paint() {
    const mesh = this.bulbMesh;
    if (!mesh) return;
    const colors = PALETTE_COLORS[this.palette] || PALETTE_COLORS.warm;
    const n = mesh.count;
    const on = Math.pow(this.level, 1.3) * (0.35 + 0.65 * this.brightness);
    const effect = calm() ? 'steady' : this.effect;
    let sum = 0;
    for (let i = 0; i < n; i++) {
      const group = i % colors.length;
      tmp.set(colors[group]);
      const f = on > 0.001 ? effectLevel(effect, i, n, this.time, this.phases[i], group) : 0;
      sum += f;
      // Lit, a bulb is bright enough to bloom; dark, it is coloured glass.
      const k = on * f * 3.2;
      mesh.setColorAt(i, tmp.multiplyScalar(k + 0.16).add(OFF_GLASS.clone().multiplyScalar(0.55 * (1 - Math.min(1, k)))));
    }
    mesh.instanceColor.needsUpdate = true;
    // The room lights take the mix of the palette, flickering a little with the bulbs.
    const avg = colors.reduce((c, hex) => c.add(tmp.set(hex)), new THREE.Color(0, 0, 0)).multiplyScalar(1 / colors.length);
    const flicker = n ? 0.55 + 0.45 * (sum / n) : 1;
    for (const l of this.lights) { l.color.copy(avg); l.intensity = l.userData.max * on * flicker; }
    for (const m of this.glows) m.emissiveIntensity = 0.15 + 2.4 * on;
  }
}

/* ---------- the tree ---------- */

// One tier of branches: a cone open at both ends whose lower rim is jagged (the branch tips)
// and droops between them. Coloured darker inside, lighter at the tips (white for a frosted tree).
export function tierGeometry(rBottom, rTop, height, droop, needles, rand) {
  const segs = 18;
  const geo = new THREE.CylinderGeometry(rTop, rBottom, height, segs * 2, 2, true);
  const pos = geo.attributes.position;
  const colors = [];
  const base = new THREE.Color(needles.base);
  const tip = new THREE.Color(needles.tip);
  const c = new THREE.Color();
  for (let i = 0; i < pos.count; i++) {
    const x = pos.getX(i);
    const y = pos.getY(i);
    const z = pos.getZ(i);
    const a = Math.atan2(z, x);
    const bottom = y < -height / 2 + 1e-4;
    const middle = Math.abs(y) < 1e-4;
    let r = Math.hypot(x, z);
    let ny = y;
    if (bottom) {
      // Every other vertex of the rim is a tip; the ones between are pulled in and up.
      const k = Math.round(((a + Math.PI) / TAU) * segs * 2) % 2;
      r *= k ? 1 + rand() * 0.06 : 0.8;
      ny = y - (k ? droop * (0.7 + rand() * 0.6) : -droop * 0.4);
    } else if (middle) {
      r *= 1.04 + rand() * 0.05;
    }
    pos.setXYZ(i, Math.cos(a) * r, ny, Math.sin(a) * r);
    const f = bottom ? 1 : middle ? 0.45 : 0.1;
    c.copy(base).lerp(tip, f * (0.75 + rand() * 0.25));
    colors.push(c.r, c.g, c.b);
  }
  geo.setAttribute('color', new THREE.Float32BufferAttribute(colors, 3));
  geo.computeVertexNormals();
  return geo;
}

function starGeometry(r) {
  const shape = new THREE.Shape();
  for (let i = 0; i < 10; i++) {
    const a = Math.PI / 2 + (i * Math.PI) / 5;
    const rr = i % 2 ? r * 0.45 : r;
    if (i) shape.lineTo(Math.cos(a) * rr, Math.sin(a) * rr); else shape.moveTo(Math.cos(a) * rr, Math.sin(a) * rr);
  }
  const geo = new THREE.ExtrudeGeometry(shape, { depth: r * 0.22, bevelEnabled: true, bevelSize: r * 0.06, bevelThickness: r * 0.06, bevelSegments: 1 });
  geo.translate(0, 0, -r * 0.11);
  return geo;
}

export class TreeUnit extends FestiveUnit {
  constructor(cfg) {
    super(cfg);
    const f = cfg.festive;
    const H = f.height;
    const R = f.width / 2;
    const rand = this.rand;
    this.group.position.set(cfg.pos[0], 0, cfg.pos[1]);
    this.group.rotation.y = THREE.MathUtils.degToRad(cfg.rot || 0);

    const trunkH = f.style === 'spiral' ? 0 : Math.max(0.08, H * 0.1);
    const y0 = trunkH * 0.75;
    const top = H * (f.topper === 'none' ? 0.99 : 0.93);
    const span = top - y0;
    const points = [];
    // The outer radius of the tree at height y, along which the lights wind and the baubles hang.
    let radiusAt = (y) => R * Math.max(0, 1 - (y - y0) / span);

    if (f.style === 'spiral') {
      // A wire cone of lights: a pole, a spiral of wire and nothing else.
      const wire = mat('#1d2a22', { rough: 0.5, metal: 0.4 });
      this.model.add(at(cyl(0.012, 0.016, top, wire, 8), 0, 0, 0));
      this.model.add(at(cyl(R * 0.35, R * 0.4, 0.025, mat('#22262e', { rough: 0.5, metal: 0.5 })), 0, 0, 0));
      const turns = Math.round(H * 3.2) + 3;
      const helix = [];
      for (let i = 0; i <= 240; i++) {
        const s = i / 240;
        const a = s * turns * TAU;
        const r = R * (1 - s) + 0.01;
        helix.push(new THREE.Vector3(Math.cos(a) * r, 0.04 + s * (top - 0.04), Math.sin(a) * r));
      }
      this.model.add(new THREE.Mesh(new THREE.TubeGeometry(new THREE.CatmullRomCurve3(helix), 360, 0.006, 5), wire));
      const n = Math.round(Math.min(220, Math.max(60, H * 95)));
      for (let i = 0; i < n; i++) {
        const s = (i + 0.5) / n;
        const a = s * turns * TAU;
        const r = R * (1 - s) + 0.018;
        points.push(Math.cos(a) * r, 0.04 + s * (top - 0.04), Math.sin(a) * r);
      }
      radiusAt = () => 0;
    } else {
      const shape = SHAPES[f.style];
      const needles = NEEDLES[f.color];
      const material = new THREE.MeshStandardMaterial({
        vertexColors: true, flatShading: true, roughness: needles.rough, metalness: needles.metal, side: THREE.DoubleSide,
      });
      // The trunk and a skirt under the tree.
      this.model.add(at(cyl(0.03 + R * 0.05, 0.04 + R * 0.06, trunkH + 0.05, mat('#5a3a22', { rough: 0.9 }), 10), 0, 0, 0));
      const tiers = [];
      const tierH = (span / shape.tiers) * 1.7;
      for (let i = 0; i < shape.tiers; i++) {
        const yb = y0 + (span - tierH * 0.55) * (i / Math.max(1, shape.tiers - 1)) * (i === shape.tiers - 1 ? 1 : 0.98);
        const yt = Math.min(top, yb + tierH);
        const rb = radiusAt(yb) * shape.flare;
        const rt = Math.max(0.012, radiusAt(yt) * 0.35);
        tiers.push({ yb, yt, rb, rt });
        const mesh = new THREE.Mesh(tierGeometry(rb, rt, yt - yb, shape.droop * H * 0.35, needles, rand), material);
        mesh.position.y = (yb + yt) / 2;
        mesh.rotation.y = rand() * TAU;
        mesh.castShadow = true;
        mesh.receiveShadow = true;
        this.model.add(mesh);
      }
      radiusAt = (y) => tiers.reduce((best, t) => (y < t.yb || y > t.yt ? best
        : Math.max(best, t.rb + (t.rt - t.rb) * ((y - t.yb) / (t.yt - t.yb)))), 0);

      // The lights wind round the tree from the bottom tier to the top.
      const turns = Math.round(H * 2.6) + 3;
      const n = Math.round(Math.min(200, Math.max(45, H * 70)));
      for (let i = 0; i < n; i++) {
        const s = (i + 0.5) / n;
        const y = y0 + 0.03 + s * (span * 0.94);
        const a = s * turns * TAU + (rand() - 0.5) * 0.35;
        const r = radiusAt(y) * (0.86 + rand() * 0.12) + 0.01;
        points.push(Math.cos(a) * r, y, Math.sin(a) * r);
      }

      // Baubles hang near the tips of the tiers.
      const palette = ORNAMENT_COLORS[f.ornaments];
      if (palette.length) {
        const count = Math.round(Math.min(70, Math.max(10, H * 17)));
        const balls = new THREE.InstancedMesh(new THREE.SphereGeometry(1, 14, 10),
          new THREE.MeshStandardMaterial({ roughness: 0.22, metalness: 0.65 }), count);
        const m = new THREE.Matrix4();
        for (let i = 0; i < count; i++) {
          const tier = tiers[Math.floor(rand() * tiers.length * 0.999)];
          const y = tier.yb + (tier.yt - tier.yb) * (0.04 + rand() * 0.32);
          const a = rand() * TAU;
          const r = radiusAt(y) * 0.93;
          const size = (0.022 + rand() * 0.016) * Math.min(1.4, Math.max(0.8, H / 1.8));
          m.makeScale(size, size, size).setPosition(Math.cos(a) * r, y - size, Math.sin(a) * r);
          balls.setMatrixAt(i, m);
          balls.setColorAt(i, tmp.set(palette[i % palette.length]));
        }
        balls.castShadow = true;
        this.model.add(balls);
      }

      // A skirt round the foot of the tree, and presents on it.
      const skirt = new THREE.Mesh(new THREE.CircleGeometry(R * 0.62 + 0.1, 32), mat('#7d1820', { rough: 0.95 }));
      skirt.rotation.x = -Math.PI / 2;
      skirt.position.y = 0.006;
      const trim = new THREE.Mesh(new THREE.RingGeometry(R * 0.62 + 0.08, R * 0.62 + 0.13, 40), mat('#eef0f2', { rough: 0.95 }));
      trim.rotation.x = -Math.PI / 2;
      trim.position.y = 0.008;
      skirt.receiveShadow = trim.receiveShadow = true;
      this.model.add(skirt, trim);
    }

    if (f.gifts) this.model.add(presents(R, H, rand));

    // What is on top.
    if (f.topper !== 'none') {
      const size = 0.06 + H * 0.025;
      const gold = f.topper === 'star';
      const glow = new THREE.MeshStandardMaterial({
        color: gold ? '#e8b93c' : '#e9f3ff', roughness: 0.3, metalness: gold ? 0.6 : 0.2,
        emissive: gold ? '#ffb92e' : '#9fd0ff', emissiveIntensity: 0.15,
      });
      this.glows.push(glow);
      const topper = new THREE.Group();
      if (gold) topper.add(new THREE.Mesh(starGeometry(size), glow));
      else {
        for (let i = 0; i < 3; i++) {
          const arm = new THREE.Mesh(new THREE.BoxGeometry(size * 2, size * 0.16, size * 0.08), glow);
          arm.rotation.z = (i * Math.PI) / 3;
          topper.add(arm);
          for (const side of [-1, 1]) {
            for (const sign of [-1, 1]) {
              const twig = new THREE.Mesh(new THREE.BoxGeometry(size * 0.5, size * 0.1, size * 0.06), glow);
              const a = (i * Math.PI) / 3;
              const along = side * size * 0.62;
              twig.position.set(Math.cos(a) * along, Math.sin(a) * along, 0);
              twig.rotation.z = a + sign * Math.PI / 4;
              topper.add(twig);
            }
          }
        }
      }
      topper.position.y = top + size * 0.95;
      this.model.add(topper);
    }

    this.bulbs(points, f.style === 'spiral' ? 0.015 : 0.017 + H * 0.002);
    this.room(2.6, 3.6, 0, H * 0.5, 0.25 + R * 0.4);
    this.hitBox(Math.max(0.5, f.width), H + 0.1, Math.max(0.5, f.width), H / 2);
  }
}

// Three to five presents round the foot of a tree, wrapped and tied.
function presents(R, H, rand) {
  const group = new THREE.Group();
  const wraps = [['#b3202c', '#e8c05a'], ['#1f6b45', '#d32f3a'], ['#2e4fa8', '#e6e9ee'], ['#e8e1d0', '#b3202c'], ['#6c2a8a', '#e8c05a']];
  const n = 3 + Math.floor(rand() * 3);
  for (let i = 0; i < n; i++) {
    const [paper, ribbon] = wraps[(i + Math.floor(rand() * 5)) % wraps.length];
    const w = 0.14 + rand() * 0.14;
    const h = 0.1 + rand() * 0.12;
    const d = 0.14 + rand() * 0.12;
    const gift = new THREE.Group();
    const p = mat(paper, { rough: 0.6 });
    const r = mat(ribbon, { rough: 0.35, metal: 0.2 });
    gift.add(box(w, h, d, p, { r: 0.008 }));
    gift.add(box(w + 0.004, h + 0.004, 0.025, r, { r: 0 }), box(0.025, h + 0.004, d + 0.004, r, { r: 0 }));
    const bow = new THREE.Mesh(new THREE.TorusGeometry(0.022, 0.008, 6, 12), r);
    bow.position.y = h + 0.01;
    bow.rotation.y = rand() * Math.PI;
    gift.add(bow);
    // Mostly in front of the tree, where they are seen.
    const a = Math.PI / 2 + (i - (n - 1) / 2) * 0.85 + (rand() - 0.5) * 0.3;
    const dist = R * 0.75 + 0.08 + rand() * 0.08;
    gift.position.set(Math.cos(a) * dist, 0.008, Math.sin(a) * dist);
    gift.rotation.y = rand() * Math.PI;
    gift.traverse((o) => { if (o.isMesh) { o.castShadow = true; o.receiveShadow = true; } });
    group.add(gift);
  }
  if (H < 0.9) group.scale.setScalar(0.7);
  return group;
}

/* ---------- the garland ---------- */

export class GarlandUnit extends FestiveUnit {
  constructor(cfg, H) {
    super(cfg);
    const f = cfg.festive;
    const L = f.length;
    const [x, z] = cfg.mount?.pos ?? cfg.pos;
    this.group.position.set(x, 0, z);
    this.group.rotation.y = THREE.MathUtils.degToRad(cfg.mount?.rot ?? cfg.rot ?? 0);
    const top = cfg.y ?? H - 0.12;
    const out = 0.03; // off the wall
    const points = [];
    const wire = [];
    if (f.style === 'curtain') {
      // A curtain of lights: strands hanging from a line under the ceiling, a bulb every 10 cm.
      const strands = Math.max(3, Math.round(L / 0.14));
      for (let i = 0; i < strands; i++) {
        const sx = -L / 2 + (L * (i + 0.5)) / strands;
        const drop = f.drop * (0.72 + 0.28 * ((i * 7) % 5) / 4);
        wire.push(sx, top, out, sx, top - drop, out);
        for (let y = top - 0.06; y > top - drop; y -= 0.1) points.push(sx + (this.rand() - 0.5) * 0.01, y, out + 0.005);
      }
      wire.push(-L / 2, top, out, L / 2, top, out);
      this.hitBox(L + 0.2, f.drop + 0.15, 0.3, top - f.drop / 2);
    } else {
      // Swags dip between hooks about 70 cm apart; a straight string only sways a little.
      const swags = Math.max(1, Math.round(L / 0.7));
      const sag = f.style === 'swag' ? Math.min(0.22, (L / swags) * 0.28) : 0.015;
      const yAt = (u) => {
        const v = (u * swags) % 1;
        return top - sag * 4 * v * (1 - v);
      };
      const step = f.style === 'swag' ? 0.075 : 0.085;
      const n = Math.max(6, Math.round((L * (f.style === 'swag' ? 1.15 : 1)) / step));
      for (let i = 0; i <= 80; i++) {
        const u = i / 80;
        wire.push(-L / 2 + L * u, yAt(u), out);
        if (i && i < 80) wire.push(-L / 2 + L * u, yAt(u), out);
      }
      for (let i = 0; i < n; i++) {
        const u = (i + 0.5) / n;
        points.push(-L / 2 + L * u, yAt(u) - 0.02, out + 0.008);
      }
      this.hitBox(L + 0.2, 0.45, 0.3, top - 0.15);
    }
    const lines = new THREE.LineSegments(new THREE.BufferGeometry().setAttribute('position', new THREE.Float32BufferAttribute(wire, 3)),
      new THREE.LineBasicMaterial({ color: '#1e3324' }));
    this.model.add(lines);
    this.bulbs(points, 0.016);
    const glowY = f.style === 'curtain' ? top - f.drop / 2 : top - 0.25;
    const count = Math.max(1, Math.round(L / 2.4));
    for (let i = 0; i < count; i++) this.room(1.4 / Math.sqrt(count), 2.4, -L / 2 + (L * (i + 0.5)) / count, glowY, 0.3);
  }
}

export function festiveUnit(cfg, H) {
  return cfg.festive.kind === 'tree' ? new TreeUnit(cfg) : new GarlandUnit(cfg, H);
}
