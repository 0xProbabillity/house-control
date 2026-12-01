// Christmas mode round the home: snow falling past the walls and settling on their tops, a
// snowy ground that glints, snowy fir trees and a snowman outside, lights along the tops of
// the outer walls and round the windows — and, now and then, Santa's sleigh flying over.
//
// The falling snow and the glints are worked out on the GPU from a clock (one uniform a frame),
// so a few thousand flakes cost nothing on the CPU. With "reduce motion" on, the snow still
// falls, slower and straight down, and the lights stay steady.
//
// It all runs at every frame while the mode is on, so it is kept cheap for phones. What stands
// outside is lit by the moon and the sky only, in a small shader of its own: the stock materials
// would work out every lamp in the home (and its shadows) for every pixel of snow. The trees and
// the snowman are one mesh that grows on the GPU, Santa's sleigh a handful, and the bulbs twinkle
// on the GPU too.
import * as THREE from 'three';
import { mergeGeometries } from 'three/addons/utils/BufferGeometryUtils.js';
import { cyl, mat, at, rng } from './kit.js';
import { calm, tierGeometry } from './festive.js';

const TAU = Math.PI * 2;
const smooth = (x) => { const t = Math.min(1, Math.max(0, x)); return t * t * (3 - 2 * t); };
const backOut = (x) => { const t = Math.min(1, Math.max(0, x)) - 1; return 1 + t * t * (2.6 * t + 1.6); };

let dotTexture = null;
// A soft round dot, for snowflakes, glints and the bulbs along the walls.
function dot() {
  if (dotTexture) return dotTexture;
  const c = document.createElement('canvas');
  c.width = c.height = 64;
  const g = c.getContext('2d');
  const grad = g.createRadialGradient(32, 32, 0, 32, 32, 32);
  grad.addColorStop(0, 'rgba(255,255,255,1)');
  grad.addColorStop(0.35, 'rgba(255,255,255,0.85)');
  grad.addColorStop(1, 'rgba(255,255,255,0)');
  g.fillStyle = grad;
  g.fillRect(0, 0, 64, 64);
  dotTexture = new THREE.CanvasTexture(c);
  dotTexture.colorSpace = THREE.SRGBColorSpace;
  return dotTexture;
}

// Pixels per metre at one metre from the camera, for point sizes given in metres.
const drawSize = new THREE.Vector2();
function pointScale(renderer, camera) {
  renderer.getDrawingBufferSize(drawSize);
  return drawSize.y / (2 * Math.tan(THREE.MathUtils.degToRad(camera.fov) / 2));
}

/* ---------- falling snow ---------- */

const SNOW_VERTEX = /* glsl */ `
  attribute float speed;
  attribute float size;
  attribute float phase;
  uniform float time;
  uniform float scale;
  uniform float wind;
  uniform float sway;
  uniform float roofY;
  uniform float opacity;
  uniform vec4 area;   // x0, z0, width, depth of the box the snow falls through
  uniform vec2 column; // its floor and height
  uniform vec4 roof;   // minX, minZ, maxX, maxZ of the home: snow settles on its walls there
  varying float vAlpha;
  void main() {
    vec3 p = position;
    p.y = column.x + mod(p.y - column.x - time * speed, column.y);
    p.x = area.x + mod(p.x - area.x + time * wind * (0.6 + phase * 0.8), area.z);
    float w = time * (0.45 + phase * 0.9) + phase * 40.0;
    p.x += sin(w) * 0.14 * sway;
    p.z += cos(w * 0.77) * 0.14 * sway;
    // In at the top, out at the bottom and at the ends the wind carries it round from.
    float a = smoothstep(column.x, column.x + 0.3, p.y) * (1.0 - smoothstep(column.x + column.y - 1.0, column.x + column.y, p.y));
    a *= smoothstep(0.0, 1.2, min(p.x - area.x, area.x + area.z - p.x));
    if (p.x > roof.x && p.x < roof.z && p.z > roof.y && p.z < roof.w) a *= smoothstep(roofY, roofY + 0.3, p.y);
    vec4 mv = modelViewMatrix * vec4(p, 1.0);
    gl_PointSize = max(1.5, size * scale / -mv.z);
    gl_Position = projectionMatrix * mv;
    vAlpha = a * opacity * (0.5 + 0.5 * phase);
  }
`;
const SNOW_FRAGMENT = /* glsl */ `
  uniform sampler2D map;
  varying float vAlpha;
  void main() {
    float a = texture2D(map, gl_PointCoord).a * vAlpha;
    if (a < 0.01) discard;
    gl_FragColor = vec4(0.93, 0.96, 1.0, a);
  }
`;

// Flakes falling through `box` ({ x0, x1, z0, z1, y0, y1 }), more of them the bigger it is.
function snowfall(box, rand) {
  const w = box.x1 - box.x0;
  const d = box.z1 - box.z0;
  const h = box.y1 - box.y0;
  const n = Math.round(Math.min(4200, Math.max(1500, w * d * h * 1.25)));
  const pos = new Float32Array(n * 3);
  const speed = new Float32Array(n);
  const size = new Float32Array(n);
  const phase = new Float32Array(n);
  for (let i = 0; i < n; i++) {
    pos[i * 3] = box.x0 + rand() * w;
    pos[i * 3 + 1] = box.y0 + rand() * h;
    pos[i * 3 + 2] = box.z0 + rand() * d;
    // Most flakes are small; a few big, slow, soft ones drift past closer to the eye.
    const r = rand();
    size[i] = r < 0.72 ? 0.028 + rand() * 0.018 : r < 0.95 ? 0.05 + rand() * 0.02 : 0.08 + rand() * 0.04;
    speed[i] = (0.35 + rand() * 0.35) * (size[i] > 0.07 ? 0.7 : 1);
    phase[i] = rand();
  }
  const geo = new THREE.BufferGeometry()
    .setAttribute('position', new THREE.BufferAttribute(pos, 3))
    .setAttribute('speed', new THREE.BufferAttribute(speed, 1))
    .setAttribute('size', new THREE.BufferAttribute(size, 1))
    .setAttribute('phase', new THREE.BufferAttribute(phase, 1));
  const uniforms = {
    map: { value: dot() }, time: { value: 0 }, scale: { value: 800 }, opacity: { value: 0 },
    wind: { value: 0.12 }, sway: { value: 1 }, roofY: { value: 3 },
    area: { value: new THREE.Vector4(box.x0, box.z0, w, d) },
    column: { value: new THREE.Vector2(box.y0, h) },
    roof: { value: new THREE.Vector4() },
  };
  const points = new THREE.Points(geo, new THREE.ShaderMaterial({
    uniforms, vertexShader: SNOW_VERTEX, fragmentShader: SNOW_FRAGMENT, transparent: true, depthWrite: false,
  }));
  points.frustumCulled = false;
  points.onBeforeRender = (renderer, scene, camera) => { uniforms.scale.value = pointScale(renderer, camera); };
  return { points, uniforms };
}

/* ---------- the ground ---------- */

// The ground round the home: white, shaded into soft drifts, fading out into the night, with a
// soft shadow under each thing in `spots` ([x, z, r] from its centre). It is lit by the moon
// and the sky only (see update), so it costs next to nothing however much of the view it fills.
const GROUND_VERTEX = /* glsl */ `
  varying vec2 vUv;
  void main() {
    vUv = uv;
    gl_Position = projectionMatrix * modelViewMatrix * vec4(position, 1.0);
  }
`;
const GROUND_FRAGMENT = /* glsl */ `
  uniform sampler2D map;
  uniform sampler2D alphaMap;
  uniform vec3 light;
  uniform vec3 glow;
  uniform float opacity;
  varying vec2 vUv;
  void main() {
    vec3 c = texture2D(map, vUv).rgb * light + glow;
    gl_FragColor = vec4(c, texture2D(alphaMap, vUv).g * opacity);
  }
`;
function snowGround(radius, spots, rand) {
  const size = 512;
  const c = document.createElement('canvas');
  c.width = c.height = size;
  const g = c.getContext('2d');
  g.fillStyle = '#ffffff';
  g.fillRect(0, 0, size, size);
  for (let i = 0; i < 70; i++) {
    const x = rand() * size;
    const y = rand() * size;
    const r = 20 + rand() * 70;
    const grad = g.createRadialGradient(x, y, 0, x, y, r);
    grad.addColorStop(0, `rgba(170,190,220,${0.1 + rand() * 0.12})`);
    grad.addColorStop(1, 'rgba(170,190,220,0)');
    g.fillStyle = grad;
    g.fillRect(x - r, y - r, r * 2, r * 2);
  }
  // The circle's uv runs along x and against z (it is laid down flat), the canvas top down.
  const px = size / (2 * radius);
  for (const [x, z, r] of spots) {
    const u = size / 2 + x * px;
    const v = size / 2 + z * px;
    const R = r * px;
    const grad = g.createRadialGradient(u, v, 0, u, v, R);
    grad.addColorStop(0, 'rgba(80,100,140,0.45)');
    grad.addColorStop(0.55, 'rgba(90,110,150,0.25)');
    grad.addColorStop(1, 'rgba(90,110,150,0)');
    g.fillStyle = grad;
    g.fillRect(u - R, v - R, R * 2, R * 2);
  }
  const map = new THREE.CanvasTexture(c);
  map.colorSpace = THREE.SRGBColorSpace;

  const a = document.createElement('canvas');
  a.width = a.height = 256;
  const ag = a.getContext('2d');
  const grad = ag.createRadialGradient(128, 128, 20, 128, 128, 128);
  grad.addColorStop(0, '#ffffff');
  grad.addColorStop(0.6, '#ffffff');
  grad.addColorStop(1, '#000000');
  ag.fillStyle = grad;
  ag.fillRect(0, 0, 256, 256);
  const alpha = new THREE.CanvasTexture(a);

  const uniforms = {
    map: { value: map }, alphaMap: { value: alpha }, opacity: { value: 0 },
    light: { value: new THREE.Vector3(1, 1, 1) },
    glow: { value: lit('#2a3a5c', 0.9) },
  };
  const material = new THREE.ShaderMaterial({
    uniforms, vertexShader: GROUND_VERTEX, fragmentShader: GROUND_FRAGMENT, transparent: true, depthWrite: false,
  });
  const mesh = new THREE.Mesh(new THREE.CircleGeometry(radius, 64), material);
  mesh.rotation.x = -Math.PI / 2;
  return { mesh, uniforms, albedo: new THREE.Color('#e3eaf5') };
}

// A colour (sRGB hex) times an intensity, in linear light, as a vector for a uniform.
function lit(hex, k = 1) {
  const c = new THREE.Color(hex).multiplyScalar(k);
  return new THREE.Vector3(c.r, c.g, c.b);
}

/* ---------- moonlit meshes ---------- */

// Things outside, all in one geometry: each vertex has its colour, its glow (emissive) and
// where its thing grows out of the snow from, with the delay before it does. Diffuse light
// from the moon and the sky only, the way MeshStandardMaterial would work it out.
const MOONLIT_VERTEX = /* glsl */ `
  attribute vec3 color;
  attribute vec3 glow;
  attribute vec4 grow; // xyz: the foot it grows from; w: its delay
  uniform float growth;
  uniform float rising;
  uniform float still;
  varying vec3 vColor;
  varying vec3 vGlow;
  varying vec3 vNormal;
  float ease(float x) { float t = clamp(x, 0.0, 1.0); return t * t * (3.0 - 2.0 * t); }
  float backOut(float x) { float t = clamp(x, 0.0, 1.0) - 1.0; return 1.0 + t * t * (2.6 * t + 1.6); }
  void main() {
    float k = (growth * 1.8 - grow.w) / 0.8;
    float e = rising > 0.5 ? (still > 0.5 ? ease(k) : backOut(k)) : ease(growth * 1.8 - grow.w * 0.3);
    vec3 p = grow.xyz + (position - grow.xyz) * max(0.001, e);
    vColor = color;
    vGlow = glow;
    vNormal = normalize(mat3(modelMatrix) * normal);
    gl_Position = projectionMatrix * modelViewMatrix * vec4(p, 1.0);
  }
`;
const MOONLIT_FRAGMENT = /* glsl */ `
  uniform vec3 moonDir;
  uniform vec3 moonColor;
  uniform vec3 sky;
  uniform vec3 earth;
  varying vec3 vColor;
  varying vec3 vGlow;
  varying vec3 vNormal;
  void main() {
    vec3 n = normalize(vNormal) * (gl_FrontFacing ? 1.0 : -1.0);
    vec3 light = moonColor * max(dot(n, moonDir), 0.0) + mix(earth, sky, 0.5 * n.y + 0.5);
    gl_FragColor = vec4(vColor * light * 0.31830989 + vGlow, 1.0);
  }
`;

function moonlitMaterial(sky) {
  return new THREE.ShaderMaterial({
    uniforms: { ...sky, growth: { value: 1 }, rising: { value: 1 }, still: { value: 1 } },
    vertexShader: MOONLIT_VERTEX, fragmentShader: MOONLIT_FRAGMENT, side: THREE.DoubleSide,
  });
}

// `obj`'s meshes as plain geometries for a moonlit mesh — in obj's parent's space, or with
// `local` in obj's own — each with its material's colour and glow, growing from `foot` after
// `delay`. `flat` gives faceted normals; meshes under `skip` are left out.
function bake(obj, { foot = obj.position, delay = 0, flat = false, local = false, skip = [] } = {}) {
  obj.updateMatrixWorld(true);
  const base = local ? obj.matrixWorld.clone().invert()
    : obj.parent ? obj.parent.matrixWorld.clone().invert() : new THREE.Matrix4();
  const f = [foot.x, foot.y, foot.z, delay];
  const fill = (n, v) => { const a = new Float32Array(n * v.length); for (let i = 0; i < a.length; i++) a[i] = v[i % v.length]; return a; };
  const out = [];
  const visit = (o) => {
    if (skip.includes(o)) return;
    if (o.isMesh) {
      const g = o.geometry.index ? o.geometry.toNonIndexed() : o.geometry.clone();
      for (const name of Object.keys(g.attributes)) if (!['position', 'normal', 'color'].includes(name)) g.deleteAttribute(name);
      g.applyMatrix4(new THREE.Matrix4().multiplyMatrices(base, o.matrixWorld));
      if (flat || !g.attributes.normal) g.computeVertexNormals();
      const n = g.attributes.position.count;
      const m = o.material;
      if (!g.attributes.color) {
        // Metal has little colour of its own in moonlight: darker, and its glow does the rest.
        g.setAttribute('color', new THREE.BufferAttribute(fill(n, m.color.clone().multiplyScalar(1 - (m.metalness || 0) * 0.55).toArray()), 3));
      }
      const e = m.emissive ? m.emissive.clone().multiplyScalar(m.emissiveIntensity ?? 1) : new THREE.Color(0);
      g.setAttribute('glow', new THREE.BufferAttribute(fill(n, e.toArray()), 3));
      g.setAttribute('grow', new THREE.BufferAttribute(fill(n, f), 4));
      out.push(g);
    }
    for (const c of o.children) visit(c);
  };
  visit(obj);
  return out;
}

// Swaps `group`'s meshes (but those under `skip`) for one moonlit mesh in their place.
function flatten(group, material, skip = []) {
  const geos = bake(group, { local: true, skip });
  const gone = [];
  const visit = (o) => { if (skip.includes(o)) return; if (o.isMesh) gone.push(o); for (const c of o.children) visit(c); };
  visit(group);
  for (const o of gone) o.parent.remove(o);
  if (geos.length) group.add(new THREE.Mesh(mergeGeometries(geos), material));
}

const GLINT_VERTEX = /* glsl */ `
  attribute float phase;
  uniform float time;
  uniform float scale;
  uniform float opacity;
  varying float vAlpha;
  void main() {
    float tw = sin(time * (0.6 + phase * 1.8) + phase * 60.0);
    vAlpha = pow(max(0.0, tw), 14.0) * opacity;
    vec4 mv = modelViewMatrix * vec4(position, 1.0);
    gl_PointSize = max(1.0, 0.06 * scale / -mv.z);
    gl_Position = projectionMatrix * mv;
  }
`;
const GLINT_FRAGMENT = /* glsl */ `
  uniform sampler2D map;
  varying float vAlpha;
  void main() {
    float a = texture2D(map, gl_PointCoord).a * vAlpha;
    if (a < 0.01) discard;
    gl_FragColor = vec4(vec3(1.7, 1.85, 2.2) * a, 1.0);
  }
`;

// Glints that catch the light here and there on the snow.
function glints(points, rand) {
  const n = points.length / 3;
  const geo = new THREE.BufferGeometry()
    .setAttribute('position', new THREE.Float32BufferAttribute(points, 3))
    .setAttribute('phase', new THREE.BufferAttribute(Float32Array.from({ length: n }, () => rand()), 1));
  const uniforms = { map: { value: dot() }, time: { value: 0 }, scale: { value: 800 }, opacity: { value: 0 } };
  const mesh = new THREE.Points(geo, new THREE.ShaderMaterial({
    uniforms, vertexShader: GLINT_VERTEX, fragmentShader: GLINT_FRAGMENT,
    transparent: true, depthWrite: false, blending: THREE.AdditiveBlending,
  }));
  mesh.frustumCulled = false;
  mesh.onBeforeRender = (renderer, scene, camera) => { uniforms.scale.value = pointScale(renderer, camera); };
  return { mesh, uniforms };
}

/* ---------- outside: fir trees and a snowman ---------- */

// Dark needles with snow lying on every tip.
const SNOWY_NEEDLES = { base: '#143524', tip: '#f2f6fb' };
// Only baked (see bake): its colours are in the geometry.
const firMaterial = new THREE.MeshStandardMaterial({ roughness: 0.95 });

function colored(geo, hex) {
  const c = new THREE.Color(hex);
  const n = geo.attributes.position.count;
  const colors = new Float32Array(n * 3);
  for (let i = 0; i < n; i++) { colors[i * 3] = c.r; colors[i * 3 + 1] = c.g; colors[i * 3 + 2] = c.b; }
  geo.setAttribute('color', new THREE.BufferAttribute(colors, 3));
  return geo;
}

// A snowy fir `h` metres tall, all one mesh: its trunk, its tiers and a mound of snow round it.
// Returns the mesh and the outer radius at a height, for the lights some of them wear.
function fir(h, material, rand) {
  const R = h * (0.27 + rand() * 0.07);
  const trunkH = h * 0.12;
  const y0 = trunkH * 0.8;
  const span = h - y0;
  const tiers = Math.min(5, 3 + Math.round(h));
  const geos = [colored(cyl(R * 0.08, R * 0.11, trunkH + 0.05, null, 7).geometry, '#3b2a1d')];
  const mound = new THREE.SphereGeometry(1, 12, 5, 0, TAU, 0, Math.PI / 2);
  mound.scale(R * 0.95, 0.09, R * 0.95);
  geos.push(colored(mound, '#eef3fa'));
  const radiusAt = (y) => R * Math.max(0, 1 - (y - y0) / span);
  const tierH = (span / tiers) * 1.7;
  const rings = [];
  for (let i = 0; i < tiers; i++) {
    const yb = y0 + (span - tierH * 0.55) * (i / Math.max(1, tiers - 1));
    const yt = Math.min(h, yb + tierH);
    const rb = radiusAt(yb) * 1.1;
    const rt = Math.max(0.01, radiusAt(yt) * 0.3);
    rings.push({ yb, yt, rb, rt });
    const g = tierGeometry(rb, rt, yt - yb, 0.06 * h * 0.35, SNOWY_NEEDLES, rand);
    g.rotateY(rand() * TAU);
    g.translate(0, (yb + yt) / 2, 0);
    geos.push(g);
  }
  const mesh = new THREE.Mesh(mergeGeometries(geos), material);
  const outer = (y) => rings.reduce((best, t) => (y < t.yb || y > t.yt ? best
    : Math.max(best, t.rb + (t.rt - t.rb) * ((y - t.yb) / (t.yt - t.yb)))), 0);
  return { mesh, outer, y0, span };
}

// A snowman of three balls, with coal eyes and buttons, a carrot nose, twig arms, a hat and a
// scarf. He looks along +z.
function snowman() {
  const g = new THREE.Group();
  const snow = new THREE.MeshStandardMaterial({ color: '#f4f7fc', roughness: 0.9, emissive: '#22304c', emissiveIntensity: 0.35 });
  const coal = mat('#15161a', { rough: 0.6 });
  const balls = [[0.3, 0.26], [0.22, 0.68], [0.155, 0.99]];
  for (const [r, y] of balls) {
    const ball = new THREE.Mesh(new THREE.SphereGeometry(r, 20, 14), snow);
    ball.position.y = y;
    ball.scale.y = 0.94;
    g.add(ball);
  }
  for (const x of [-0.05, 0.05]) g.add(at(new THREE.Mesh(new THREE.SphereGeometry(0.018, 8, 6), coal), x, 1.03, 0.14));
  for (const y of [0.6, 0.7, 0.8]) g.add(at(new THREE.Mesh(new THREE.SphereGeometry(0.02, 8, 6), coal), 0, y, 0.215 - Math.abs(y - 0.68) * 0.25));
  const nose = new THREE.Mesh(new THREE.ConeGeometry(0.025, 0.14, 10), mat('#ec7a1c', { rough: 0.5 }));
  nose.rotation.x = Math.PI / 2;
  nose.position.set(0, 0.99, 0.2);
  g.add(nose);
  const twig = mat('#4a3322', { rough: 0.9 });
  for (const side of [-1, 1]) {
    const arm = new THREE.Mesh(new THREE.CylinderGeometry(0.012, 0.016, 0.42, 6), twig);
    arm.position.set(side * 0.34, 0.78, 0);
    arm.rotation.z = side * -1.05;
    g.add(arm);
    const finger = new THREE.Mesh(new THREE.CylinderGeometry(0.008, 0.01, 0.12, 5), twig);
    finger.position.set(side * 0.5, 0.92, 0);
    finger.rotation.z = side * -0.3;
    g.add(finger);
  }
  const felt = mat('#1b1d24', { rough: 0.7 });
  g.add(at(cyl(0.13, 0.13, 0.015, felt, 20), 0, 1.11, 0));
  g.add(at(cyl(0.085, 0.09, 0.16, felt, 20), 0, 1.12, 0));
  g.add(at(cyl(0.091, 0.091, 0.03, mat('#b3202c', { rough: 0.6 }), 20), 0, 1.13, 0));
  const wool = mat('#c8102e', { rough: 0.95 });
  const scarf = new THREE.Mesh(new THREE.TorusGeometry(0.15, 0.035, 8, 20), wool);
  scarf.rotation.x = Math.PI / 2;
  scarf.position.y = 0.86;
  g.add(scarf);
  const tail = new THREE.Mesh(new THREE.BoxGeometry(0.07, 0.24, 0.025), wool);
  tail.position.set(0.09, 0.74, 0.17);
  tail.rotation.z = 0.25;
  g.add(tail);
  return g;
}

/* ---------- Santa ---------- */

// A reindeer looking along +z, its legs on pivots so it can gallop through the air.
function reindeer(nose) {
  const g = new THREE.Group();
  const fur = mat('#7a5534', { rough: 0.9 });
  const pale = mat('#c9a77d', { rough: 0.9 });
  const dark = mat('#2b1d14', { rough: 0.8 });
  const body = new THREE.Mesh(new THREE.CapsuleGeometry(0.13, 0.36, 4, 10), fur);
  body.rotation.x = Math.PI / 2;
  body.position.y = 0.5;
  g.add(body);
  const neck = new THREE.Mesh(new THREE.CylinderGeometry(0.06, 0.08, 0.3, 8), fur);
  neck.position.set(0, 0.68, 0.27);
  neck.rotation.x = 0.6;
  g.add(neck);
  const head = new THREE.Mesh(new THREE.CapsuleGeometry(0.065, 0.12, 4, 8), fur);
  head.rotation.x = Math.PI / 2 - 0.25;
  head.position.set(0, 0.82, 0.38);
  g.add(head);
  const muzzle = new THREE.Mesh(new THREE.SphereGeometry(0.05, 8, 6), pale);
  muzzle.position.set(0, 0.79, 0.47);
  g.add(muzzle);
  const noseMat = nose
    ? new THREE.MeshStandardMaterial({ color: '#ff2a2a', emissive: '#ff1a1a', emissiveIntensity: 3.2, roughness: 0.3 })
    : dark;
  g.add(at(new THREE.Mesh(new THREE.SphereGeometry(nose ? 0.034 : 0.022, 10, 8), noseMat), 0, 0.8, 0.52));
  const antler = mat('#d8c19a', { rough: 0.7 });
  for (const side of [-1, 1]) {
    const main = new THREE.Mesh(new THREE.CylinderGeometry(0.008, 0.012, 0.2, 5), antler);
    main.position.set(side * 0.06, 0.95, 0.33);
    main.rotation.z = side * -0.5;
    main.rotation.x = -0.3;
    g.add(main);
    const tine = new THREE.Mesh(new THREE.CylinderGeometry(0.006, 0.009, 0.09, 5), antler);
    tine.position.set(side * 0.1, 0.99, 0.37);
    tine.rotation.z = side * 0.2;
    tine.rotation.x = 0.5;
    g.add(tine);
    const ear = new THREE.Mesh(new THREE.ConeGeometry(0.025, 0.07, 6), fur);
    ear.position.set(side * 0.07, 0.88, 0.32);
    ear.rotation.z = side * -1.2;
    g.add(ear);
  }
  g.add(at(new THREE.Mesh(new THREE.SphereGeometry(0.04, 8, 6), pale), 0, 0.55, -0.31));
  // A red harness with a gold bell.
  const strap = new THREE.Mesh(new THREE.TorusGeometry(0.135, 0.018, 6, 16), mat('#b3202c', { rough: 0.5 }));
  strap.position.set(0, 0.5, 0.12);
  g.add(strap);
  g.add(at(new THREE.Mesh(new THREE.SphereGeometry(0.03, 8, 6), mat('#e0b64a', { rough: 0.3, metal: 0.8 })), 0, 0.36, 0.14));
  const legs = [];
  for (const [x, z, front] of [[-0.07, 0.2, 1], [0.07, 0.2, 1], [-0.07, -0.2, 0], [0.07, -0.2, 0]]) {
    const hip = new THREE.Group();
    hip.position.set(x, 0.45, z);
    const leg = new THREE.Mesh(new THREE.CylinderGeometry(0.022, 0.018, 0.36, 6), fur);
    leg.position.y = -0.18;
    const hoof = new THREE.Mesh(new THREE.CylinderGeometry(0.022, 0.024, 0.04, 6), dark);
    hoof.position.y = -0.37;
    hip.add(leg, hoof);
    hip.userData.front = front;
    legs.push(hip);
    g.add(hip);
  }
  g.userData.legs = legs;
  return g;
}

// Santa on his sleigh with a sack of presents behind him and four reindeer in front, all
// looking along +z. Returns the group, the reindeer and where the runners trail sparks from.
function sleighTeam(material) {
  const team = new THREE.Group();
  const sleigh = new THREE.Group();
  team.add(sleigh);
  const red = new THREE.MeshStandardMaterial({ color: '#b5121b', roughness: 0.4, metalness: 0.15 });
  const gold = new THREE.MeshStandardMaterial({ color: '#e2b552', roughness: 0.25, metalness: 0.85, emissive: '#5a3a00', emissiveIntensity: 0.4 });

  // The body: a side profile with a curled front, extruded across the sleigh's width.
  const W = 0.62;
  const shape = new THREE.Shape();
  shape.moveTo(-0.6, 0);
  shape.lineTo(-0.62, 0.6);
  shape.quadraticCurveTo(-0.6, 0.66, -0.5, 0.62);
  shape.lineTo(-0.34, 0.34);
  shape.lineTo(0.3, 0.32);
  shape.quadraticCurveTo(0.6, 0.36, 0.62, 0.52);
  shape.quadraticCurveTo(0.7, 0.36, 0.5, 0.12);
  shape.quadraticCurveTo(0.42, 0, 0.3, 0);
  shape.lineTo(-0.6, 0);
  const bodyGeo = new THREE.ExtrudeGeometry(shape, { depth: W, bevelEnabled: true, bevelSize: 0.02, bevelThickness: 0.02, bevelSegments: 2, curveSegments: 10 });
  bodyGeo.rotateY(-Math.PI / 2);
  bodyGeo.translate(W / 2, 0.12, 0);
  sleigh.add(new THREE.Mesh(bodyGeo, red));
  // A gold trim along each side.
  for (const side of [-1, 1]) {
    const trim = new THREE.Mesh(new THREE.BoxGeometry(0.02, 0.035, 0.86), gold);
    trim.position.set(side * (W / 2 + 0.02), 0.3, 0);
    sleigh.add(trim);
  }
  // Runners curling up at the front, on struts.
  for (const side of [-1, 1]) {
    const x = side * (W / 2 - 0.04);
    const curve = new THREE.CatmullRomCurve3([
      new THREE.Vector3(x, 0.02, -0.72), new THREE.Vector3(x, -0.04, -0.5), new THREE.Vector3(x, -0.04, 0.45),
      new THREE.Vector3(x, 0.02, 0.72), new THREE.Vector3(x, 0.18, 0.82), new THREE.Vector3(x, 0.26, 0.72),
    ]);
    sleigh.add(new THREE.Mesh(new THREE.TubeGeometry(curve, 40, 0.018, 6), gold));
    for (const z of [-0.4, 0.3]) sleigh.add(at(new THREE.Mesh(new THREE.CylinderGeometry(0.012, 0.012, 0.16, 6), gold), x, 0.04, z));
  }

  // Santa, sitting at the back.
  const santa = new THREE.Group();
  santa.position.set(0, 0.34, -0.3);
  const coat = mat('#c8141e', { rough: 0.7 });
  const fur = mat('#f3f1ec', { rough: 0.95 });
  const skin = mat('#f0bfa0', { rough: 0.8 });
  const torso = new THREE.Mesh(new THREE.SphereGeometry(0.2, 16, 12), coat);
  torso.scale.set(1, 1.15, 0.95);
  torso.position.y = 0.2;
  santa.add(torso);
  santa.add(at(cyl(0.2, 0.2, 0.05, mat('#17181c', { rough: 0.5 }), 16), 0, 0.14, 0));
  santa.add(at(new THREE.Mesh(new THREE.BoxGeometry(0.06, 0.045, 0.02), gold), 0, 0.165, 0.2));
  santa.add(at(new THREE.Mesh(new THREE.SphereGeometry(0.1, 14, 10), skin), 0, 0.5, 0.02));
  const beard = new THREE.Mesh(new THREE.ConeGeometry(0.1, 0.2, 12), fur);
  beard.rotation.x = Math.PI;
  beard.position.set(0, 0.4, 0.07);
  santa.add(beard);
  santa.add(at(new THREE.Mesh(new THREE.SphereGeometry(0.022, 8, 6), mat('#e7928a', { rough: 0.6 })), 0, 0.5, 0.115));
  const brim = new THREE.Mesh(new THREE.TorusGeometry(0.095, 0.03, 8, 18), fur);
  brim.rotation.x = Math.PI / 2;
  brim.position.y = 0.58;
  santa.add(brim);
  const hat = new THREE.Mesh(new THREE.ConeGeometry(0.095, 0.24, 14), coat);
  hat.position.set(0, 0.68, -0.03);
  hat.rotation.x = -0.45;
  santa.add(hat);
  santa.add(at(new THREE.Mesh(new THREE.SphereGeometry(0.035, 10, 8), fur), 0, 0.76, -0.12));
  for (const side of [-1, 1]) {
    const arm = new THREE.Mesh(new THREE.CapsuleGeometry(0.05, 0.2, 4, 8), coat);
    arm.position.set(side * 0.17, 0.26, 0.12);
    arm.rotation.x = 1.1;
    santa.add(arm);
    santa.add(at(new THREE.Mesh(new THREE.SphereGeometry(0.045, 8, 6), mat('#202227', { rough: 0.7 })), side * 0.15, 0.2, 0.25));
  }
  sleigh.add(santa);
  // His sack, bulging with presents.
  const sack = new THREE.Mesh(new THREE.SphereGeometry(0.22, 14, 10), mat('#7a4f2c', { rough: 0.95 }));
  sack.scale.set(1, 1.1, 0.9);
  sack.position.set(0, 0.52, -0.52);
  sleigh.add(sack);
  for (const [x, c] of [[-0.1, '#2e7d4f'], [0.1, '#2e4fa8']]) {
    const gift = new THREE.Mesh(new THREE.BoxGeometry(0.12, 0.12, 0.12), mat(c, { rough: 0.6 }));
    gift.position.set(x, 0.74, -0.5);
    gift.rotation.y = x * 4;
    sleigh.add(gift);
  }

  // The team: two pairs, Rudolph in the lead on the left.
  const deer = [];
  for (let row = 0; row < 2; row++) {
    for (const side of [-1, 1]) {
      const r = reindeer(row === 1 && side === -1);
      r.position.set(side * 0.24, -0.08, 1.35 + row * 0.95);
      r.userData.phase = row * 1.3 + (side > 0 ? 0.5 : 0);
      deer.push(r);
      team.add(r);
    }
  }
  // Reins from Santa's hands to the leaders' harness.
  const reins = [];
  for (const side of [-1, 1]) {
    reins.push(side * 0.15, 0.55, -0.05, side * 0.24, 0.43, 1.45);
    reins.push(side * 0.24, 0.43, 1.45, side * 0.24, 0.43, 2.4);
  }
  team.add(new THREE.LineSegments(new THREE.BufferGeometry().setAttribute('position', new THREE.Float32BufferAttribute(reins, 3)),
    new THREE.LineBasicMaterial({ color: '#d8b04a' })));
  // A few dozen draws rather than a couple of hundred: the sleigh with Santa is one, each
  // reindeer one and a leg apiece.
  flatten(sleigh, material);
  for (const r of deer) {
    for (const leg of r.userData.legs) flatten(leg, material);
    flatten(r, material, r.userData.legs);
  }
  return { team, deer };
}

/* ---------- the lights along the walls and on the trees ---------- */

// Old-fashioned big multicoloured bulbs, and warm white ones.
const MULTI = ['#ff3b3b', '#ffb21f', '#2fd85c', '#3b82ff', '#ff4fd2', '#fff1c9'];
const WARM = ['#ffd47a', '#ffe7b3', '#ffc35a'];

// Bulbs twinkle on the GPU: each has its colour and a phase, the string a clock and a level.
const BULB_VERTEX = /* glsl */ `
  attribute vec3 color;
  attribute float phase;
  uniform float time;
  uniform float level;
  uniform float still;
  uniform float size;
  uniform float scale;
  varying vec3 vColor;
  void main() {
    float tw = still > 0.5 ? 1.0 : 0.55 + 0.45 * sin(time * (0.8 + phase) + phase * 30.0);
    vColor = color * level * tw;
    vec4 mv = modelViewMatrix * vec4(position, 1.0);
    gl_PointSize = size * scale / -mv.z;
    gl_Position = projectionMatrix * mv;
  }
`;
const BULB_FRAGMENT = /* glsl */ `
  uniform sampler2D map;
  varying vec3 vColor;
  void main() {
    float a = texture2D(map, gl_PointCoord).a;
    if (a < 0.01) discard;
    gl_FragColor = vec4(vColor, a);
  }
`;
// One uniform set for every string: they all twinkle to the same clock.
const bulbUniforms = () => ({
  map: { value: dot() }, time: { value: 0 }, level: { value: 0 }, still: { value: 0 }, scale: { value: 400 },
});

function bulbString(points, palette, size, uniforms, rand) {
  const n = points.length / 3;
  const colors = new Float32Array(n * 3);
  const c = new THREE.Color();
  for (let i = 0; i < n; i++) c.set(palette[i % palette.length]).toArray(colors, i * 3);
  const geo = new THREE.BufferGeometry()
    .setAttribute('position', new THREE.Float32BufferAttribute(points, 3))
    .setAttribute('color', new THREE.BufferAttribute(colors, 3))
    .setAttribute('phase', new THREE.BufferAttribute(Float32Array.from({ length: n }, () => rand()), 1));
  const pts = new THREE.Points(geo, new THREE.ShaderMaterial({
    uniforms: { ...uniforms, size: { value: size } }, vertexShader: BULB_VERTEX, fragmentShader: BULB_FRAGMENT,
    transparent: true, depthWrite: false, blending: THREE.AdditiveBlending,
  }));
  pts.visible = false;
  pts.frustumCulled = false;
  // Points sized like PointsMaterial's: `size` metres at half the drawing buffer's height.
  pts.onBeforeRender = (renderer) => { renderer.getDrawingBufferSize(drawSize); uniforms.scale.value = drawSize.y / 2; };
  return { pts };
}

// Snow lying along the tops of the outer walls: lumps of it, one instanced mesh per side, on
// `stretches` ({ axis, c, a, b, y }). The mesh stands at the wall top, so scaling it in y
// lets the snow settle on and melt off.
const lumpGeo = new THREE.SphereGeometry(1, 9, 6);
function wallSnow(stretches, material, rand) {
  const lumps = [];
  for (const s of stretches) {
    for (let u = s.a + 0.03; u < s.b - 0.02; u += 0.075) {
      const along = 0.075 + rand() * 0.03;
      const across = 0.12 + rand() * 0.025;
      const up = 0.028 + rand() * 0.022;
      const off = (rand() - 0.5) * 0.02;
      lumps.push(s.axis === 'x' ? [u, s.c + off, along, up, across, s.y] : [s.c + off, u, across, up, along, s.y]);
    }
  }
  if (!lumps.length) return null;
  const mesh = new THREE.InstancedMesh(lumpGeo, material, lumps.length);
  const m = new THREE.Matrix4();
  lumps.forEach(([x, z, sx, sy, sz], i) => mesh.setMatrixAt(i, m.makeScale(sx, sy, sz).setPosition(x, 0, z)));
  mesh.position.y = lumps[0][5] + 0.005;
  mesh.castShadow = false;
  mesh.receiveShadow = true;
  mesh.visible = false;
  return mesh;
}

/**
 * Christmas mode round the home. `houses` are the floors' `buildHouse` results (their `decor`
 * says where the lights and the snow on the walls go) with the group each floor is in;
 * `azimuth()` is where the camera looks from, in degrees, which Santa flies across.
 */
export function createChristmas(scene, config, houses, { azimuth = () => config.camera.azimuth } = {}) {
  const root = new THREE.Group();
  root.visible = false;
  scene.add(root);
  const rand = rng(1225);
  const { minX, minZ, maxX, maxZ } = config.bounds;
  const cx = (minX + maxX) / 2;
  const cz = (minZ + maxZ) / 2;
  const span = Math.max(maxX - minX, maxZ - minZ);
  const groundR = span * 0.75 + 3.5;
  const ground0 = -0.3; // the ground is level with the foot of the plinth

  // The moon and the sky light everything outside (see moonlit); their uniforms are shared.
  let moon = null;
  let hemi = null;
  scene.traverse((o) => { if (o.isDirectionalLight && !moon) moon = o; if (o.isHemisphereLight && !hemi) hemi = o; });
  const sky = {
    moonDir: { value: new THREE.Vector3(0, 1, 0) }, moonColor: { value: new THREE.Vector3() },
    sky: { value: new THREE.Vector3() }, earth: { value: new THREE.Vector3() },
  };
  const outsideMat = moonlitMaterial(sky);
  const santaMat = moonlitMaterial(sky);

  // Where the home ends in a direction: the distance from its centre to the plinth's edge.
  const hw = (maxX - minX) / 2 + 0.35;
  const hd = (maxZ - minZ) / 2 + 0.35;
  const edge = (a) => Math.min(hw / Math.max(1e-3, Math.abs(Math.cos(a))), hd / Math.max(1e-3, Math.abs(Math.sin(a))));
  // The camera looks from this direction (x, z) by default; things in front of the home stay low.
  const az0 = THREE.MathUtils.degToRad(config.camera.azimuth);
  const front = (a) => Math.cos(a) * Math.sin(az0) + Math.sin(a) * Math.cos(az0);

  // What stands outside, baked into one mesh that grows out of the snow on the GPU: each thing
  // pops up in turn. The lights on the trees grow with them (growers).
  const parts = [];
  const growers = [];
  const spots = []; // [x, z, r] from the centre: soft shadows on the snow

  // The snowman, at the side of the home's front corner, turned to the camera.
  const man = snowman();
  {
    const a = Math.atan2(Math.cos(az0), Math.sin(az0)) + 0.62;
    const d = edge(a) + 0.9;
    man.position.set(cx + Math.cos(a) * d, ground0, cz + Math.sin(a) * d);
    man.rotation.y = az0 - 0.35;
    parts.push(...bake(man, { delay: 0.25 }));
    spots.push([man.position.x - cx, man.position.z - cz, 0.55]);
  }

  // Fir trees in a loose ring round the home: tall behind and at the sides, small in front.
  const strings = [];
  const bulbs = bulbUniforms();
  const firs = [];
  const count = Math.round(Math.min(22, Math.max(12, span * 1.5)));
  for (let i = 0; i < count; i++) {
    const a = (i / count) * TAU + (rand() - 0.5) * (TAU / count) * 0.8;
    const facing = front(a);
    let h = 1.1 + rand() * 1.3;
    let gap = 0.7 + rand() * 1.9;
    if (facing > 0.55) { h *= 0.55; gap += 1.2; }
    const d = edge(a) + gap + h * 0.25;
    const x = cx + Math.cos(a) * d;
    const z = cz + Math.sin(a) * d;
    if (d > groundR * 0.86) continue;
    if (Math.hypot(x - man.position.x, z - man.position.z) < 0.9) continue;
    if (firs.some((f) => Math.hypot(f.x - x, f.z - z) < 0.75)) continue;
    const tree = fir(h, firMaterial, rand);
    const delay = 0.1 + rand() * 0.8;
    tree.mesh.position.set(x, ground0, z);
    parts.push(...bake(tree.mesh, { delay, flat: true }));
    spots.push([x - cx, z - cz, h * 0.42]);
    firs.push({ x, z, tree, h, facing, delay });
  }
  const outside = new THREE.Group();
  root.add(outside);
  const ground = snowGround(groundR, spots, rand);
  ground.mesh.position.set(cx, ground0, cz);
  outside.add(ground.mesh);
  outside.add(new THREE.Mesh(mergeGeometries(parts), outsideMat));
  for (const g of parts) g.dispose();

  // A few of the tall ones at the sides and behind wear lights, warm white and coloured in turn.
  const tall = firs.filter((f) => f.h > 1.4 && f.facing < 0.3);
  const pick = Math.min(4, tall.length);
  for (let k = 0; k < pick; k++) {
    const { x, z, tree, h, delay } = tall[Math.floor((k + 0.5) * tall.length / pick)];
    const pts = [];
    const turns = 3 + Math.round(h * 1.5);
    const n = Math.round(30 + h * 22);
    for (let i = 0; i < n; i++) {
      const s = (i + 0.5) / n;
      const y = tree.y0 + 0.05 + s * tree.span * 0.9;
      const a = s * turns * TAU;
      const r = tree.outer(y) * 1.02 + 0.03;
      pts.push(Math.cos(a) * r, y, Math.sin(a) * r);
    }
    const string = bulbString(pts, k % 2 ? MULTI : WARM, 0.17, bulbs, rand);
    const g = new THREE.Group();
    g.position.set(x, ground0, z);
    g.add(string.pts);
    outside.add(g);
    growers.push({ obj: g, delay });
    strings.push(string);
  }

  // Glints on the snow round the home.
  const glintPts = [];
  for (let i = 0; i < 520; i++) {
    const a = rand() * TAU;
    const d = edge(a) + 0.15 + Math.sqrt(rand()) * (groundR * 0.78 - edge(a));
    glintPts.push(cx + Math.cos(a) * d, ground0 + 0.02, cz + Math.sin(a) * d);
  }
  const glint = glints(glintPts, rand);
  outside.add(glint.mesh);

  // Snow: falling through a box a little bigger than the home and its garden.
  const pad = 3.5;
  const fall = snowfall({ x0: minX - pad, x1: maxX + pad, z0: minZ - pad, z1: maxZ + pad, y0: ground0, y1: 7 }, rand);
  root.add(fall.points);

  // Lights along the walls, parented to the walls so they sink with a wall that is cut away,
  // and the snow lying on their tops.
  const capMat = new THREE.MeshStandardMaterial({ color: '#f2f6fc', roughness: 0.92, emissive: '#26344f', emissiveIntensity: 0.45 });
  const caps = [];
  for (const { house } of houses) {
    for (const { parent, points, snow } of house.decor || []) {
      const cap = wallSnow(snow || [], capMat, rand);
      if (cap) { parent.add(cap); caps.push(cap); }
      if (!points.length) continue;
      const s = bulbString(points, MULTI, 0.2, bulbs, rand);
      parent.add(s.pts);
      strings.push(s);
    }
  }

  // Santa: now and then his sleigh flies over the home, trailing sparks.
  const air = new THREE.Group();
  root.add(air);
  const { team, deer } = sleighTeam(santaMat);
  team.visible = false;
  team.scale.setScalar(1.1);
  air.add(team);
  const SPARKS = 220;
  const sparkPos = new Float32Array(SPARKS * 3);
  const sparkCol = new Float32Array(SPARKS * 3);
  const sparkVel = new Float32Array(SPARKS * 3);
  const sparkLife = new Float32Array(SPARKS);
  const sparkGeo = new THREE.BufferGeometry()
    .setAttribute('position', new THREE.BufferAttribute(sparkPos, 3))
    .setAttribute('color', new THREE.BufferAttribute(sparkCol, 3));
  const sparks = new THREE.Points(sparkGeo, new THREE.PointsMaterial({
    size: 0.18, map: dot(), vertexColors: true, transparent: true, depthWrite: false, blending: THREE.AdditiveBlending,
  }));
  sparks.frustumCulled = false;
  sparks.visible = false;
  air.add(sparks);
  const SPARK_COLORS = ['#ffd66b', '#fff2c4', '#ffb84a', '#d9ecff'].map((h) => new THREE.Color(h));
  let nextSpark = 0;
  let sparksAlive = false;
  let flight = null;   // { from, to, height, t, duration }
  let untilSanta = 6;  // seconds till the next flight
  const v = new THREE.Vector3();
  const ahead = new THREE.Vector3();

  function startFlight() {
    const a = THREE.MathUtils.degToRad(azimuth());
    // Across the view, from one side to the other, a little behind the home.
    const right = new THREE.Vector3(Math.cos(a), 0, -Math.sin(a));
    const away = new THREE.Vector3(-Math.sin(a), 0, -Math.cos(a));
    const dir = rand() < 0.5 ? 1 : -1;
    const L = span * 0.7 + 5;
    const mid = new THREE.Vector3(cx, 0, cz).addScaledVector(away, 0.6 + rand() * 1.2);
    flight = {
      from: mid.clone().addScaledVector(right, -L * dir),
      to: mid.clone().addScaledVector(right, L * dir),
      height: level.wallHeight + 1.2 + rand() * 0.6,
      t: 0,
      duration: (calm() ? 13 : 9) + span * 0.25,
    };
    team.visible = true;
    sparks.visible = true;
  }

  // Where the sleigh is at `s` (0…1) of its flight: a gentle swoop down over the home.
  function flightAt(s, out) {
    out.lerpVectors(flight.from, flight.to, s);
    out.y = flight.height + 1.1 * (1 - Math.sin(Math.PI * s)) + 0.12 * Math.sin(s * TAU * 3);
    return out;
  }

  function updateSanta(dt) {
    if (!flight) {
      if (on) untilSanta -= dt;
      if (untilSanta <= 0 && on) startFlight();
    }
    if (flight) {
      flight.t += dt;
      const s = flight.t / flight.duration;
      if (s >= 1) {
        flight = null;
        team.visible = false;
        untilSanta = 50 + rand() * 70;
      } else {
        flightAt(s, team.position);
        flightAt(Math.min(1, s + 0.01), ahead);
        team.lookAt(ahead.add(air.position));
        for (const r of deer) {
          const w = flight.t * 9 + r.userData.phase;
          r.position.y = -0.08 + Math.sin(w) * 0.04;
          for (const leg of r.userData.legs) leg.rotation.x = (leg.userData.front ? 1 : -1) * (0.25 + 0.55 * Math.sin(w));
        }
        // Sparks from the runners, falling and fading behind.
        nextSpark -= dt;
        while (nextSpark <= 0) {
          nextSpark += 1 / 45;
          let i = -1;
          for (let k = 0; k < SPARKS; k++) if (sparkLife[k] <= 0) { i = k; break; }
          if (i < 0) break;
          team.updateMatrix();
          v.set((rand() - 0.5) * 0.5, -0.02, -0.5 - rand() * 0.2).applyMatrix4(team.matrix);
          sparkPos[i * 3] = v.x; sparkPos[i * 3 + 1] = v.y; sparkPos[i * 3 + 2] = v.z;
          sparkVel[i * 3] = (rand() - 0.5) * 0.25;
          sparkVel[i * 3 + 1] = -0.15 - rand() * 0.25;
          sparkVel[i * 3 + 2] = (rand() - 0.5) * 0.25;
          sparkLife[i] = 1;
          sparksAlive = true;
        }
      }
    }
    // Between flights there is nothing to move or send to the GPU.
    if (!sparksAlive) return;
    let alive = false;
    for (let i = 0; i < SPARKS; i++) {
      if (sparkLife[i] <= 0) { sparkCol[i * 3] = sparkCol[i * 3 + 1] = sparkCol[i * 3 + 2] = 0; continue; }
      alive = true;
      sparkLife[i] -= dt / 1.8;
      for (let k = 0; k < 3; k++) sparkPos[i * 3 + k] += sparkVel[i * 3 + k] * dt;
      const c = SPARK_COLORS[i % SPARK_COLORS.length];
      const f = Math.max(0, sparkLife[i]) ** 1.5 * (0.7 + 0.6 * Math.sin(time * 20 + i)) * 1.8;
      sparkCol[i * 3] = c.r * f; sparkCol[i * 3 + 1] = c.g * f; sparkCol[i * 3 + 2] = c.b * f;
    }
    sparksAlive = alive;
    sparks.visible = alive || Boolean(flight);
    sparkGeo.attributes.position.needsUpdate = true;
    sparkGeo.attributes.color.needsUpdate = true;
  }

  let on = false;
  let fade = 0;  // the snow, the lights and the ground fading in and out
  let grow = 0;  // the trees and the snowman coming up out of the snow
  let time = 0;
  let level = config.levels[0];

  // The moon goes round with the camera: what is outside is lit from where it is now.
  const tint = new THREE.Color();
  function moonlight() {
    if (moon) {
      sky.moonDir.value.subVectors(moon.position, moon.target.position).normalize();
      tint.copy(moon.color).multiplyScalar(moon.intensity);
      sky.moonColor.value.set(tint.r, tint.g, tint.b);
    }
    if (hemi) {
      tint.copy(hemi.color).multiplyScalar(hemi.intensity);
      sky.sky.value.set(tint.r, tint.g, tint.b);
      tint.copy(hemi.groundColor).multiplyScalar(hemi.intensity);
      sky.earth.value.set(tint.r, tint.g, tint.b);
    }
    // The ground lies flat: one light for all of it.
    const up = Math.max(0, sky.moonDir.value.y);
    const m = sky.moonColor.value;
    const k = sky.sky.value;
    const { r, g, b } = ground.albedo;
    ground.uniforms.light.value.set(r * (m.x * up + k.x) / Math.PI, g * (m.y * up + k.y) / Math.PI, b * (m.z * up + k.z) / Math.PI);
  }

  // The floors under the one on show stay drawn, so the garden does too: the snow falls from
  // above the floor on show all the way to the ground and settles on that floor's walls.
  function placeLevel() {
    if (!flight) air.position.y = level.elevation; // mid-flight the sleigh climbs there (update)
    fall.uniforms.column.value.set(ground0, level.elevation + 7 - ground0);
    const b = config.bounds;
    fall.uniforms.roof.value.set(b.minX - 0.1, b.minZ - 0.1, b.maxX + 0.1, b.maxZ + 0.1);
    fall.uniforms.roofY.value = level.elevation + level.wallHeight;
  }

  return {
    get on() { return on; },
    /** True while anything of it moves (snow falls, bulbs twinkle, it fades in or out). */
    get animating() { return on || fade > 0.001 || grow > 0.001 || Boolean(flight); },
    set(next) {
      on = Boolean(next);
      if (on) { root.visible = true; untilSanta = Math.min(untilSanta, 6); }
    },
    setLevel(l) { level = l; placeLevel(); },
    /** Sends Santa over now (if he is not already on his way). */
    santa() { if (on && !flight) startFlight(); },
    /** Moves everything on by `dt` seconds. */
    update(dt) {
      const goal = on ? 1 : 0;
      if (fade === goal && grow === goal && !on && !flight) return;
      fade += (goal - fade) * (1 - Math.exp(-dt * 3));
      if (Math.abs(goal - fade) < 0.002) fade = goal;
      grow = on ? Math.min(1, grow + dt / 2.2) : Math.max(0, grow - dt / 1.2);
      time += dt;
      root.visible = fade > 0.001 || grow > 0.001;
      const still = calm();
      moonlight();

      ground.uniforms.opacity.value = fade;
      fall.uniforms.time.value = time;
      fall.uniforms.opacity.value = 0.9 * fade;
      fall.uniforms.wind.value = still ? 0 : 0.12;
      fall.uniforms.sway.value = still ? 0 : 1;
      // With less motion the snow falls slower: its clock runs at 60%.
      if (still) fall.uniforms.time.value = time * 0.6;
      glint.uniforms.time.value = still ? time * 0.3 : time;
      glint.uniforms.opacity.value = fade;

      const u = outsideMat.uniforms;
      u.growth.value = grow;
      u.rising.value = on ? 1 : 0;
      u.still.value = still ? 1 : 0;
      for (const { obj, delay } of growers) {
        const k = (grow * 1.8 - delay) / 0.8;
        const e = on ? (still ? smooth(k) : backOut(k)) : smooth(grow * 1.8 - delay * 0.3);
        obj.visible = e > 0.001;
        obj.scale.setScalar(Math.max(0.001, e));
      }
      for (const cap of caps) {
        cap.visible = grow > 0.001;
        cap.scale.y = Math.max(0.001, smooth(grow * 1.5));
      }
      bulbs.time.value = time;
      bulbs.level.value = 3 * fade;
      bulbs.still.value = still ? 1 : 0;
      for (const s of strings) s.pts.visible = fade > 0.01;

      air.position.y += (level.elevation - air.position.y) * (1 - Math.exp(-dt * 2.5));
      updateSanta(dt);
      if (!on && fade === 0 && flight) { flight = null; team.visible = false; }
    },
    dispose() {
      scene.remove(root);
      for (const s of strings) s.pts.parent?.remove(s.pts);
      for (const cap of caps) cap.parent?.remove(cap);
    },
  };
}
