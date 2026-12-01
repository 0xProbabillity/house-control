// A robot vacuum and its dock. The robot drives a path the panel can work out on its own:
// lanes up and down each room it cleans (nearest room first, through the doors between them)
// and back to the dock the way it came. A real vacuum does not say where it is, so the 3D
// robot shows what it is doing — cleaning these rooms, going home, charging — not its exact spot.
import * as THREE from 'three';
import { box, cyl, mat, at } from './kit.js';
import { vacuumJobLength } from '../store.js';

const RADIUS = 0.17;     // the robot, metres
const LANE = 0.38;       // how far apart its lanes are
const MARGIN = 0.24;     // how close to a wall the middle of the robot gets
const HOME_SPEED = 0.55; // m/s on its way back to the dock
const REAL_SPEED = 0.32; // m/s for a real vacuum, whose clean has no known end

const LED = {
  cleaning: '#4fa8ff', returning: '#4fa8ff', paused: '#ffb21f', idle: '#9aa3b5',
  docked: '#3ce872', charging: '#3ce872', error: '#ff3b4a', offline: '#5b6170',
};

/* ---------- paths ---------- */

// A path is a list of [x, z] points; `along` turns a distance along it into a place and a heading.
class Path {
  constructor(points) {
    this.points = points.length ? points : [[0, 0]];
    this.cum = [0];
    for (let i = 1; i < this.points.length; i++) {
      const [ax, az] = this.points[i - 1];
      const [bx, bz] = this.points[i];
      this.cum.push(this.cum[i - 1] + Math.hypot(bx - ax, bz - az));
    }
    this.length = this.cum[this.cum.length - 1];
  }

  along(d) {
    const p = this.points;
    if (p.length < 2) return { x: p[0][0], z: p[0][1], heading: 0 };
    const s = Math.min(Math.max(0, d), this.length);
    let i = 1;
    while (i < p.length - 1 && this.cum[i] < s) i++;
    const seg = this.cum[i] - this.cum[i - 1] || 1;
    const f = (s - this.cum[i - 1]) / seg;
    const [ax, az] = p[i - 1];
    const [bx, bz] = p[i];
    return { x: ax + (bx - ax) * f, z: az + (bz - az) * f, heading: Math.atan2(bx - ax, bz - az) };
  }
}

const inside = (r, [x, z]) => x > r.x - 1e-3 && x < r.x + r.w + 1e-3 && z > r.z - 1e-3 && z < r.z + r.d + 1e-3;

// The doors and open passages between rooms of a floor: for each pair of rooms, a point just
// inside each of them on either side of the gap.
function doorways(config, level) {
  const rooms = config.rooms.filter((r) => r.level === level);
  const out = [];
  for (const o of config.openings) {
    if (o.level !== level || o.type === 'window') continue;
    const mid = [(o.from[0] + o.to[0]) / 2, (o.from[1] + o.to[1]) / 2];
    const alongX = o.from[1] === o.to[1];
    const step = alongX ? [0, 0.32] : [0.32, 0];
    const a = [mid[0] - step[0], mid[1] - step[1]];
    const b = [mid[0] + step[0], mid[1] + step[1]];
    const ra = rooms.find((r) => inside(r, a));
    const rb = rooms.find((r) => inside(r, b));
    if (ra && rb && ra !== rb) out.push({ a: ra.id, b: rb.id, pa: a, pb: b });
  }
  return out;
}

// The way from room `from` to room `to` through doorways: points to pass, or [] when the
// rooms do not connect (the robot then goes straight).
function route(ways, from, to) {
  if (from === to) return [];
  const prev = new Map([[from, null]]);
  const queue = [from];
  while (queue.length) {
    const room = queue.shift();
    if (room === to) break;
    for (const w of ways) {
      for (const [x, y, px, py] of [[w.a, w.b, w.pa, w.pb], [w.b, w.a, w.pb, w.pa]]) {
        if (x === room && !prev.has(y)) { prev.set(y, { room, through: [px, py] }); queue.push(y); }
      }
    }
  }
  if (!prev.has(to)) return [];
  const steps = [];
  for (let r = to; prev.get(r); r = prev.get(r).room) steps.unshift(...prev.get(r).through);
  return steps;
}

// Lanes up and down room `r`, starting from the corner nearest to `from`.
function lanes(r, from) {
  const x0 = r.x + MARGIN;
  const x1 = r.x + r.w - MARGIN;
  const z0 = r.z + MARGIN;
  const z1 = r.z + r.d - MARGIN;
  if (x1 <= x0 || z1 <= z0) return [[(r.x + r.x + r.w) / 2, (r.z + r.z + r.d) / 2]];
  const wide = r.w >= r.d; // the lanes run along the longer side
  const across = wide ? [z0, z1] : [x0, x1];
  const ends = wide ? [x0, x1] : [z0, z1];
  const n = Math.max(1, Math.round((across[1] - across[0]) / LANE));
  // Start from whichever corner is nearest.
  const flipA = Math.abs((wide ? from[1] : from[0]) - across[1]) < Math.abs((wide ? from[1] : from[0]) - across[0]);
  const flipE = Math.abs((wide ? from[0] : from[1]) - ends[1]) < Math.abs((wide ? from[0] : from[1]) - ends[0]);
  const pts = [];
  for (let i = 0; i <= n; i++) {
    const c = across[0] + ((across[1] - across[0]) * (flipA ? n - i : i)) / n;
    const forward = (i % 2 === 0) !== flipE;
    const [e0, e1] = forward ? [ends[0], ends[1]] : [ends[1], ends[0]];
    if (wide) pts.push([e0, c], [e1, c]); else pts.push([c, e0], [c, e1]);
  }
  return pts;
}

/* ---------- the unit ---------- */

export class VacuumUnit {
  constructor(cfg, config, { onReturnTime } = {}) {
    this.cfg = cfg;
    this.id = cfg.id;
    this.config = config;
    this.onReturnTime = onReturnTime;
    this.ways = doorways(config, cfg.level);
    this.roomOf = (p) => config.rooms.find((r) => r.level === cfg.level && inside(r, p))?.id;

    this.group = new THREE.Group();
    // The dock, against its wall.
    const [mx, mz] = cfg.mount.pos;
    const rot = THREE.MathUtils.degToRad(cfg.mount.rot);
    const n = [Math.sin(rot), Math.cos(rot)]; // into the room
    this.dockAt = [mx + n[0] * 0.3, mz + n[1] * 0.3];
    this.dockHeading = rot; // parked backed into it, facing the room
    this.dock = new THREE.Group();
    this.dock.position.set(mx, 0, mz);
    this.dock.rotation.y = rot;
    const white = mat('#eef0f3', { rough: 0.35 });
    const dark = mat('#1a1d24', { rough: 0.5 });
    this.dock.add(at(box(0.34, 0.012, 0.34, dark, { r: 0.01 }), 0, 0, 0.17));
    this.dock.add(at(box(0.32, 0.3, 0.13, white, { r: 0.03 }), 0, 0, 0.065));
    this.dockLed = new THREE.MeshStandardMaterial({ color: '#202228', emissive: '#000000', roughness: 0.4 });
    this.dock.add(at(new THREE.Mesh(new THREE.BoxGeometry(0.09, 0.012, 0.004), this.dockLed), 0, 0.24, 0.132));
    this.group.add(this.dock);

    // The robot: a disc, its laser turret, a bumper in front, a light ring, a mop under it.
    this.robot = new THREE.Group();
    const body = cyl(RADIUS, RADIUS, 0.085, mat('#f2f3f5', { rough: 0.3 }), 40);
    body.position.y = 0.012;
    const top = cyl(RADIUS * 0.94, RADIUS * 0.94, 0.006, mat('#d9dce2', { rough: 0.25, metal: 0.1 }), 40);
    top.position.y = 0.097;
    const turret = cyl(0.045, 0.048, 0.03, mat('#e9ebef', { rough: 0.3 }), 24);
    turret.position.set(0, 0.1, 0.06);
    const bumper = new THREE.Mesh(new THREE.CylinderGeometry(RADIUS + 0.004, RADIUS + 0.004, 0.05, 32, 1, true, -Math.PI / 2.6, Math.PI / 1.3), dark);
    bumper.position.y = 0.045; // round the front (+z), where it drives
    this.ledMat = new THREE.MeshStandardMaterial({ color: '#202228', emissive: '#000000', roughness: 0.4 });
    const ring = new THREE.Mesh(new THREE.TorusGeometry(0.03, 0.004, 6, 24), this.ledMat);
    ring.rotation.x = Math.PI / 2;
    ring.position.set(0, 0.104, -0.05);
    this.mop = new THREE.Mesh(new THREE.CylinderGeometry(RADIUS * 0.8, RADIUS * 0.8, 0.008, 28), mat('#5aa8ff', { rough: 0.9 }));
    this.mop.position.set(0, 0.006, -0.06);
    this.brush = new THREE.Group();
    this.brush.position.set(0.11, 0.008, 0.1);
    for (let i = 0; i < 3; i++) {
      const bristle = at(box(0.08, 0.003, 0.006, dark, { r: 0 }), 0.04, 0, 0);
      const arm = new THREE.Group();
      arm.rotation.y = (i * Math.PI * 2) / 3;
      arm.add(bristle);
      this.brush.add(arm);
    }
    this.robot.add(body, top, turret, bumper, ring, this.mop, this.brush);
    this.robot.traverse((o) => { if (o.isMesh) { o.castShadow = true; o.receiveShadow = true; } });
    // "Where are you?": a ring that spreads out from the robot while it beeps.
    this.ping = new THREE.Mesh(new THREE.RingGeometry(0.2, 0.23, 40), new THREE.MeshBasicMaterial({ color: '#7fc4ff', transparent: true, opacity: 0, depthWrite: false }));
    this.ping.rotation.x = -Math.PI / 2;
    this.ping.position.y = 0.02;
    this.robot.add(this.ping);
    // A soft glow on the floor round it, in the colour of its light: it is small in a view of the home.
    const halo = document.createElement('canvas');
    halo.width = halo.height = 64;
    const g = halo.getContext('2d');
    const grad = g.createRadialGradient(32, 32, 8, 32, 32, 32);
    grad.addColorStop(0, 'rgba(255,255,255,0.9)');
    grad.addColorStop(1, 'rgba(255,255,255,0)');
    g.fillStyle = grad;
    g.fillRect(0, 0, 64, 64);
    this.glow = new THREE.Mesh(new THREE.PlaneGeometry(0.75, 0.75), new THREE.MeshBasicMaterial({
      map: new THREE.CanvasTexture(halo), color: '#4fa8ff', transparent: true, opacity: 0, depthWrite: false, blending: THREE.AdditiveBlending,
    }));
    this.glow.rotation.x = -Math.PI / 2;
    this.glow.position.y = 0.004;
    this.robot.add(this.glow);
    // Bigger than life, like the outlets, so it reads in a view of the whole home.
    this.robot.scale.setScalar(1.35);
    this.group.add(this.robot);

    this.hit = new THREE.Mesh(new THREE.CylinderGeometry(0.32, 0.32, 0.3, 12), new THREE.MeshBasicMaterial());
    this.hit.position.y = 0.15;
    this.hit.visible = false;
    this.hit.userData = { kind: 'vacuum', id: cfg.id };
    this.robot.add(this.hit);

    this.state = { status: 'docked', job: null, mop: 'off' };
    this.pose = { x: this.dockAt[0], z: this.dockAt[1], heading: this.dockHeading };
    this.shown = { ...this.pose };
    this.cleanPath = null;
    this.cleanKey = '';
    this.homePath = null;
    this.homeKey = '';
    this.pingT = 0;
    this.time = 0;
    this.hoverGoal = 0;
    this.place(true);
  }

  anchor(out) { return out.set(0, 0.35, 0).applyMatrix4(this.robot.matrixWorld); }

  /** Where the robot is on the plan, for framing it. */
  get where() { return [this.shown.x, this.shown.z]; }

  // The clean of `rooms`: from the dock, room by room (through the doors), lanes in each.
  planClean(rooms) {
    const key = rooms.join(',');
    if (this.cleanPath && this.cleanKey === key) return this.cleanPath;
    const pts = [this.dockAt];
    let at = this.dockAt;
    let here = this.roomOf(at) || this.cfg.room;
    for (const id of rooms) {
      const r = this.config.rooms.find((x) => x.id === id);
      if (!r) continue;
      pts.push(...route(this.ways, here, id));
      const l = lanes(r, pts[pts.length - 1]);
      pts.push(...l);
      at = l[l.length - 1];
      here = id;
    }
    this.cleanPath = new Path(pts);
    this.cleanKey = key;
    return this.cleanPath;
  }

  // The way home from `from`.
  planHome(from) {
    const key = `${from[0].toFixed(2)},${from[1].toFixed(2)}`;
    if (this.homePath && this.homeKey === key) return this.homePath;
    const start = this.roomOf(from) || this.cfg.room;
    const home = this.roomOf(this.dockAt) || this.cfg.room;
    this.homePath = new Path([from, ...route(this.ways, start, home), this.dockAt]);
    this.homeKey = key;
    this.onReturnTime?.(this.homePath.length / HOME_SPEED);
    return this.homePath;
  }

  apply(state, { instant = false } = {}) {
    this.state = state;
    this.demo = state.demo;
    this.mop.visible = state.mop && state.mop !== 'off';
    const led = state.online === false ? 'offline' : state.status;
    const c = new THREE.Color(LED[led] || LED.idle);
    this.ledMat.emissive.copy(c);
    this.ledMat.emissiveIntensity = led === 'offline' ? 0 : 1.6;
    this.glow.material.color.copy(c);
    this.glow.material.opacity = led === 'offline' ? 0 : ['cleaning', 'returning', 'error'].includes(led) ? 0.55 : 0.25;
    this.dockLed.emissive.set(state.status === 'charging' ? LED.charging : state.status === 'docked' ? '#3a8f5a' : '#000000');
    this.dockLed.emissiveIntensity = state.status === 'charging' ? 2 : 1;
    this.place(instant);
  }

  locate() { this.pingT = 2.4; }

  // Where the robot is now, from its job and the clock.
  target() {
    const { status, job } = this.state;
    if (!job || status === 'docked' || status === 'charging') return { x: this.dockAt[0], z: this.dockAt[1], heading: this.dockHeading };
    const rooms = job.rooms?.length ? job.rooms : [this.cfg.room];
    const path = this.planClean(rooms);
    const speed = this.state.real ? REAL_SPEED : path.length / vacuumJobLength(this.config, rooms);
    const running = job.since ? (Date.now() - job.since) / 1000 : 0;
    if (job.phase === 'return' && status === 'returning') {
      const cleaned = this.state.real ? (job.from * speed) % Math.max(1, path.length) : job.from * speed;
      const p = path.along(cleaned);
      return this.planHome([p.x, p.z]).along(running * HOME_SPEED);
    }
    const done = (job.done || 0) + (status === 'cleaning' ? running : 0);
    const d = done * speed;
    // A real vacuum's clean has no end we know of: it goes round its rooms again.
    return path.along(this.state.real ? d % Math.max(1, path.length) : d);
  }

  place(instant) {
    this.pose = this.target();
    if (instant) this.shown = { ...this.pose };
    this.write();
  }

  /** True while the robot moves (or its dock's light breathes): the stage keeps drawing. */
  get moving() { return this.state.status === 'cleaning' || this.state.status === 'returning'; }
  get animating() { return this.state.status === 'charging' || this.pingT > 0; }

  update(dt) {
    this.time += dt;
    let active = false;
    if (this.moving) { this.pose = this.target(); active = true; }
    const dx = this.pose.x - this.shown.x;
    const dz = this.pose.z - this.shown.z;
    if (Math.abs(dx) + Math.abs(dz) > 0.001) {
      // Glides, so a jump (a resumed clean, another view's state) is a short drive, not a teleport.
      const k = 1 - Math.exp(-dt * 6);
      this.shown.x += dx * k;
      this.shown.z += dz * k;
      active = true;
    }
    let dh = this.pose.heading - this.shown.heading;
    dh = Math.atan2(Math.sin(dh), Math.cos(dh));
    if (Math.abs(dh) > 0.002) { this.shown.heading += dh * (1 - Math.exp(-dt * 8)); active = true; }
    if (this.pingT > 0) { this.pingT = Math.max(0, this.pingT - dt); active = true; }
    this.write();
    return active;
  }

  write() {
    this.robot.position.set(this.shown.x, 0, this.shown.z);
    this.robot.rotation.y = this.shown.heading;
    this.brush.rotation.y = this.moving ? this.time * 14 : this.brush.rotation.y;
    if (this.state.status === 'charging') this.dockLed.emissiveIntensity = 1 + Math.sin(this.time * 2.4) * 0.9;
    const k = this.pingT > 0 ? (this.pingT % 0.8) / 0.8 : 0;
    this.ping.material.opacity = this.pingT > 0 ? (1 - (1 - k)) * 0.8 : 0;
    this.ping.scale.setScalar(1 + (1 - k) * 2.2);
  }
}
