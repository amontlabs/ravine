// The optical chamber: a WebGL layer, loaded on demand, drawn under the 2D sculpture canvas.
// It never decides where anything is. Every point and every boundary arrives already placed by
// the closed-form maths of swarm.ts and membrane.ts; this layer only gives them depth, light and
// a recessed outside grid. Without WebGL the 2D canvas draws everything on its own.
import {
  BufferAttribute,
  BufferGeometry,
  DynamicDrawUsage,
  Mesh,
  NormalBlending,
  OrthographicCamera,
  PlaneGeometry,
  Points,
  Scene,
  ShaderMaterial,
  WebGLRenderer,
} from 'three';
import type { Flex } from './membrane';
import { FLEX_SAMPLES } from './flexSamples';
import { hash01 } from './math';
import type { RGB, SculpturePalette } from './tokens';

const MAX_DOTS = 1024;
const MAX_LENSES = 4;
const MAX_MOATS = 6;
const DUST = 180;

export interface OpticsLens {
  x: number;
  y: number;
  R: number;
  /** 0..1: how much of the lens shows (boundary alpha and how far its arc is drawn). */
  alpha: number;
  /** Outward flex in logical pixels at FLEX_SAMPLES evenly spaced angles, starting at 0 rad. */
  flex: Float32Array;
}

export interface OpticsField {
  /** Centre and pitch of the outside grid, in logical pixels. */
  cx: number;
  cy: number;
  pitch: number;
  /** Half extents of the elliptical vignette (alpha is gone at distance 0.98 of them). */
  rx: number;
  ry: number;
  /** Opacity of the grid at its centre, before the palette's own field opacity. */
  alpha: number;
  /** Size of one grid point, in logical pixels. */
  dot: number;
}

export interface OpticsFrame {
  /** A free-running clock in seconds; only the ambient dust and lens depth oscillators read it. */
  time: number;
  /** Depth of the lens: 1 at rest on the idle poster, 0 during playback so formations stay flat and sharp. */
  depth: number;
  /** Ambient micro-dust: 1 idle, 0 while a film plays. */
  dust: number;
  field: OpticsField | null;
  moats: ReadonlyArray<{ x: number; y: number; r: number; a: number }>;
  pointer: { x: number; y: number; presence: number; focus: number } | null;
  /** Tilt of the chamber in radians around the x and y axes (pointer parallax or a focused zone). */
  tiltX: number;
  tiltY: number;
  /** Optional spotlight: dims the field away from (x, y). */
  spot: { x: number; y: number; r: number; amount: number } | null;
}

export interface OpticsView {
  /** Logical size of the scene. */
  w: number;
  h: number;
  /** Backing pixels of the canvas, and where the logical scene sits inside them. */
  bw: number;
  bh: number;
  scale: number;
  offX: number;
  offY: number;
}

export interface Optics {
  setView(view: OpticsView): void;
  setPalette(pal: SculpturePalette): void;
  /** Starts collecting one frame: points and lenses pushed after this belong to it. */
  begin(): void;
  dot(index: number, x: number, y: number, r: number, color: RGB, alpha: number): void;
  lens(x: number, y: number, R: number, alpha: number, flex: Flex | null, offK: number, sweep: number): void;
  render(frame: OpticsFrame): void;
  readonly canvas: HTMLCanvasElement;
  onLost(cb: () => void): void;
  dispose(): void;
}

const VIEW_GLSL = /* glsl */ `
uniform vec4 uView;      // logical -> clip: x * uView.x + uView.z, y * uView.y + uView.w
uniform vec2 uTilt;      // tan of the chamber tilt around x and y
uniform float uPx;       // backing pixels per logical pixel
vec4 toClip(vec2 p) { return vec4(p.x * uView.x + uView.z, p.y * uView.y + uView.w, 0.0, 1.0); }
`;

// Agents: analytic discs, with depth of field that softens and pales far points only.
const DOT_VERT = /* glsl */ `
${VIEW_GLSL}
attribute float aRadius;
attribute vec3 aColor;
attribute float aAlpha;
uniform vec3 uPaper;
uniform float uFar;
varying vec3 vColor;
varying float vAlpha;
varying float vR;
varying float vSoft;
varying float vSize;
void main() {
  float z = position.z;
  float far = clamp(-z / uFar, 0.0, 1.0);
  float near = clamp(z / uFar, 0.0, 1.0);
  vec2 p = position.xy + vec2(uTilt.y, -uTilt.x) * z;
  gl_Position = toClip(p);
  float r = aRadius * uPx * (1.0 + 0.16 * near + 0.4 * far);
  vSoft = 0.9 + far * r * 0.9;
  vR = r;
  vSize = 2.0 * (r + vSoft + 1.0);
  gl_PointSize = vSize;
  vAlpha = aAlpha * (1.0 - 0.5 * far);
  vColor = mix(aColor, uPaper, 0.3 * far);
}
`;
const DOT_FRAG = /* glsl */ `
varying vec3 vColor;
varying float vAlpha;
varying float vR;
varying float vSoft;
varying float vSize;
void main() {
  float d = length(gl_PointCoord - 0.5) * vSize;
  float a = 1.0 - smoothstep(vR - vSoft * 0.5, vR + vSoft * 0.5, d);
  if (a <= 0.002) discard;
  gl_FragColor = vec4(vColor, vAlpha * a);
}
`;

// The recessed outside grid, with a quiet glow under the pointer.
const FIELD_VERT = /* glsl */ `
${VIEW_GLSL}
attribute float aBase;
uniform float uDepth;
uniform float uDot;
uniform vec3 uPtr;       // x, y, presence
uniform vec4 uMoats[${MAX_MOATS}];
uniform vec4 uSpot;      // x, y, r, amount
varying float vAlpha;
varying float vGlow;
varying float vR;
varying float vSize;
void main() {
  vec2 p = position.xy + vec2(uTilt.y, -uTilt.x) * -uDepth;
  gl_Position = toClip(p);
  float moat = 1.0;
  for (int i = 0; i < ${MAX_MOATS}; i++) {
    vec4 m = uMoats[i];
    if (m.w <= 0.0) continue;
    float d = distance(p, m.xy);
    moat *= 1.0 - m.w * (1.0 - smoothstep(m.z - 2.0, m.z + 14.0, d));
  }
  float glow = 0.0;
  if (uPtr.z > 0.005) {
    float dp = distance(p, uPtr.xy);
    float u = max(0.0, 1.0 - dp / 195.0);
    glow = u * u * uPtr.z;
  }
  float spot = 1.0;
  if (uSpot.w > 0.0) spot = mix(1.0, 0.45 + 0.55 * (1.0 - smoothstep(uSpot.z * 0.6, uSpot.z * 1.8, distance(p, uSpot.xy))), uSpot.w);
  vAlpha = aBase * moat * spot;
  vGlow = glow * moat;
  vR = (uDot * 0.5 + 0.6 * glow) * uPx;
  vSize = 2.0 * (vR + 1.5);
  gl_PointSize = vSize;
}
`;
const FIELD_FRAG = /* glsl */ `
uniform vec3 uInk;
uniform vec3 uGlowInk;
uniform float uField;
uniform float uGlowA;
varying float vAlpha;
varying float vGlow;
varying float vR;
varying float vSize;
void main() {
  float d = length(gl_PointCoord - 0.5) * vSize;
  float a = 1.0 - smoothstep(vR - 0.6, vR + 0.6, d);
  float alpha = (vAlpha * uField + vGlow * uGlowA) * a;
  if (alpha <= 0.002) discard;
  gl_FragColor = vec4(mix(uInk, uGlowInk, clamp(vGlow * 1.6, 0.0, 1.0)), min(alpha, 1.0));
}
`;

// Ambient micro-dust drifting through the chamber's depth; positions are closed-form in time.
const DUST_VERT = /* glsl */ `
${VIEW_GLSL}
attribute vec4 aSeed;    // x, y in [0, 1), depth in [0, 1), phase
uniform vec2 uSize;
uniform float uTime;
varying float vA;
varying float vR;
varying float vSize;
void main() {
  float z = mix(-420.0, 120.0, aSeed.z);
  float t = uTime * (0.05 + 0.05 * aSeed.w);
  vec2 p = aSeed.xy * uSize;
  p += vec2(sin(t + aSeed.w * 6.2831) * 34.0, cos(t * 0.8 + aSeed.w * 4.1) * 22.0);
  p += vec2(uTilt.y, -uTilt.x) * z;
  gl_Position = toClip(p);
  vec2 e = (aSeed.xy - 0.5) * 2.0;
  float edge = 1.0 - smoothstep(0.55, 1.0, length(e));
  float tw = 0.65 + 0.35 * sin(uTime * (0.6 + aSeed.w) + aSeed.x * 31.0);
  vA = edge * tw * mix(0.5, 1.0, aSeed.z);
  vR = mix(0.55, 1.2, aSeed.z) * uPx;
  vSize = 2.0 * (vR + 1.2);
  gl_PointSize = vSize;
}
`;
const DUST_FRAG = /* glsl */ `
uniform vec3 uInk;
uniform float uDust;
varying float vA;
varying float vR;
varying float vSize;
void main() {
  float d = length(gl_PointCoord - 0.5) * vSize;
  float a = (1.0 - smoothstep(vR - 0.7, vR + 0.7, d)) * vA * uDust;
  if (a <= 0.002) discard;
  gl_FragColor = vec4(uInk, a);
}
`;

// The containment lens: an analytic sphere, flexed by the boundary's own Flex samples, with a
// Fresnel edge and one specular glint from the top-left. Clear at the centre, crisp at the rim.
const LENS_VERT = /* glsl */ `
${VIEW_GLSL}
uniform vec3 uLens;      // x, y, R
uniform float uPad;
varying vec2 vP;
void main() {
  vec2 p = uLens.xy + position.xy * 2.0 * (uLens.z + uPad);
  vP = p;
  gl_Position = toClip(p);
}
`;
const LENS_FRAG = /* glsl */ `
uniform vec3 uLens;
uniform float uAlpha;
uniform float uFlex[${FLEX_SAMPLES}];
uniform vec2 uTilt;
uniform float uPx;
uniform vec3 uInk;
uniform vec3 uHi;
uniform vec3 uShade;
uniform vec4 uK;         // fresnel alpha, glint alpha, shade alpha, rim alpha
varying vec2 vP;
const float TAU = 6.2831853;
float flexAt(float th) {
  float f = mod(th, TAU) / TAU * ${FLEX_SAMPLES}.0;
  int i = int(floor(f)) % ${FLEX_SAMPLES};
  int j = (i + 1) % ${FLEX_SAMPLES};
  return mix(uFlex[i], uFlex[j], fract(f));
}
void main() {
  vec2 d = vP - uLens.xy;
  float r = length(d);
  float th = atan(d.y, d.x);
  float R = max(1.0, uLens.z + flexAt(th));
  float rho = r / R;
  float aa = 1.2 / (R * uPx);
  float inside = 1.0 - smoothstep(1.0 - aa * 1.5, 1.0, rho);
  if (inside <= 0.001) discard;
  float rc = min(rho, 0.9999);
  // Normal of the sphere in a y-up frame, tilted with the chamber.
  vec3 n = vec3(d.x / R, -d.y / R, sqrt(1.0 - rc * rc));
  n.xz = mat2(cos(uTilt.y), -sin(uTilt.y), sin(uTilt.y), cos(uTilt.y)) * n.xz;
  n.yz = mat2(cos(uTilt.x), -sin(uTilt.x), sin(uTilt.x), cos(uTilt.x)) * n.yz;
  n = normalize(n);
  vec3 L = normalize(vec3(-0.52, 0.6, 0.6));
  float fres = pow(1.0 - clamp(n.z, 0.0, 1.0), 3.0);
  vec3 R2 = reflect(-L, n);
  float spec = pow(max(R2.z, 0.0), 60.0);
  vec2 n2 = normalize(vec2(n.x, n.y) + 1e-5);
  float facing = dot(n2, normalize(L.xy));
  float band = smoothstep(0.9, 0.985, rho) * (1.0 - smoothstep(0.985, 1.0, rho));
  float glint = band * smoothstep(0.35, 0.95, facing);
  float shade = band * smoothstep(0.2, 0.9, -facing);
  // A broad, faint dome lobe plus the sharp glint: glass, not a glow.
  float dome = pow(max(R2.z, 0.0), 6.0) * smoothstep(0.15, 0.75, facing) * 0.16;
  float aInk = fres * uK.x;
  float aHi = max(max(spec * 0.55, glint), dome) * uK.y;
  float aSh = shade * uK.z;
  float aRim = band * uK.w;
  vec3 col = uInk * aInk + uShade * (aSh + aRim) + uHi * aHi;
  float a = aInk + aSh + aRim + aHi;
  if (a <= 0.001) discard;
  gl_FragColor = vec4(col / a, min(1.0, a) * uAlpha * inside);
}
`;

const rgb = (c: RGB) => [c[0] / 255, c[1] / 255, c[2] / 255] as [number, number, number];

export function createOptics(canvas: HTMLCanvasElement, initial: OpticsView): Optics | null {
  let renderer: WebGLRenderer;
  try {
    renderer = new WebGLRenderer({ canvas, alpha: true, antialias: true, premultipliedAlpha: true, powerPreference: 'low-power' });
  } catch {
    return null;
  }
  renderer.setClearColor(0x000000, 0);
  renderer.autoClear = true;

  const scene = new Scene();
  const camera = new OrthographicCamera(-1, 1, 1, -1, 0, 1);
  let view = initial;
  let pal: SculpturePalette | null = null;
  const lost: Array<() => void> = [];
  let disposed = false;

  const shared = {
    uView: { value: [0, 0, 0, 0] as number[] },
    uTilt: { value: [0, 0] as number[] },
    uPx: { value: 1 },
  };

  // ---- agents ----
  const dotPos = new Float32Array(MAX_DOTS * 3);
  const dotR = new Float32Array(MAX_DOTS);
  const dotCol = new Float32Array(MAX_DOTS * 3);
  const dotA = new Float32Array(MAX_DOTS);
  const dotIdx = new Float32Array(MAX_DOTS);
  const dotGeo = new BufferGeometry();
  const aPos = new BufferAttribute(dotPos, 3);
  const aR = new BufferAttribute(dotR, 1);
  const aCol = new BufferAttribute(dotCol, 3);
  const aA = new BufferAttribute(dotA, 1);
  for (const a of [aPos, aR, aCol, aA]) a.setUsage(DynamicDrawUsage);
  dotGeo.setAttribute('position', aPos);
  dotGeo.setAttribute('aRadius', aR);
  dotGeo.setAttribute('aColor', aCol);
  dotGeo.setAttribute('aAlpha', aA);
  const dotMat = new ShaderMaterial({
    vertexShader: DOT_VERT,
    fragmentShader: DOT_FRAG,
    uniforms: { ...shared, uPaper: { value: [1, 1, 1] }, uFar: { value: 150 } },
    transparent: true,
    depthTest: false,
    depthWrite: false,
    blending: NormalBlending,
  });
  const dots = new Points(dotGeo, dotMat);
  dots.frustumCulled = false;
  dots.renderOrder = 3;

  // ---- recessed field ----
  const fieldMat = new ShaderMaterial({
    vertexShader: FIELD_VERT,
    fragmentShader: FIELD_FRAG,
    uniforms: {
      ...shared,
      uDepth: { value: 150 },
      uDot: { value: 1.5 },
      uPtr: { value: [0, 0, 0] },
      uMoats: { value: new Float32Array(MAX_MOATS * 4) },
      uSpot: { value: [0, 0, 0, 0] },
      uInk: { value: [0, 0, 0] },
      uGlowInk: { value: [0, 0, 0] },
      uField: { value: 0.5 },
      uGlowA: { value: 0.5 },
    },
    transparent: true,
    depthTest: false,
    depthWrite: false,
    blending: NormalBlending,
  });
  let fieldPoints: Points | null = null;
  let fieldKey = '';
  const buildFieldPoints = (f: OpticsField) => {
    const key = `${view.w}x${view.h}:${f.cx},${f.cy},${f.pitch},${f.rx},${f.ry}`;
    if (key === fieldKey && fieldPoints) return;
    fieldKey = key;
    if (fieldPoints) {
      scene.remove(fieldPoints);
      fieldPoints.geometry.dispose();
    }
    const pos: number[] = [];
    const base: number[] = [];
    const margin = f.pitch * 2;
    for (let y = f.cy - Math.ceil((f.cy + margin) / f.pitch) * f.pitch; y < view.h + margin; y += f.pitch) {
      for (let x = f.cx - Math.ceil((f.cx + margin) / f.pitch) * f.pitch; x < view.w + margin; x += f.pitch) {
        const dx = (x - f.cx) / f.rx;
        const dy = (y - f.cy) / f.ry;
        const d = Math.sqrt(dx * dx + dy * dy);
        const a = 1 - Math.min(1, Math.max(0, (d - 0.36) / (1.02 - 0.36)));
        if (a <= 0.01) continue;
        pos.push(x, y, 0);
        base.push(a * a);
      }
    }
    const g = new BufferGeometry();
    g.setAttribute('position', new BufferAttribute(new Float32Array(pos), 3));
    g.setAttribute('aBase', new BufferAttribute(new Float32Array(base), 1));
    fieldPoints = new Points(g, fieldMat);
    fieldPoints.frustumCulled = false;
    fieldPoints.renderOrder = 0;
    scene.add(fieldPoints);
  };

  // ---- dust ----
  const dustSeed = new Float32Array(DUST * 4);
  for (let i = 0; i < DUST; i++) {
    dustSeed[i * 4] = hash01(i * 4 + 11);
    dustSeed[i * 4 + 1] = hash01(i * 4 + 12);
    dustSeed[i * 4 + 2] = hash01(i * 4 + 13);
    dustSeed[i * 4 + 3] = hash01(i * 4 + 14);
  }
  const dustGeo = new BufferGeometry();
  dustGeo.setAttribute('position', new BufferAttribute(new Float32Array(DUST * 3), 3));
  dustGeo.setAttribute('aSeed', new BufferAttribute(dustSeed, 4));
  const dustMat = new ShaderMaterial({
    vertexShader: DUST_VERT,
    fragmentShader: DUST_FRAG,
    uniforms: { ...shared, uSize: { value: [1, 1] }, uTime: { value: 0 }, uInk: { value: [0, 0, 0] }, uDust: { value: 0 } },
    transparent: true,
    depthTest: false,
    depthWrite: false,
    blending: NormalBlending,
  });
  const dust = new Points(dustGeo, dustMat);
  dust.frustumCulled = false;
  dust.renderOrder = 1;

  // ---- lenses ----
  const quad = new PlaneGeometry(1, 1);
  const lensMeshes: Mesh[] = [];
  const lensMats: ShaderMaterial[] = [];
  for (let i = 0; i < MAX_LENSES; i++) {
    const mat = new ShaderMaterial({
      vertexShader: LENS_VERT,
      fragmentShader: LENS_FRAG,
      uniforms: {
        ...shared,
        uLens: { value: [0, 0, 1] },
        uPad: { value: 24 },
        uAlpha: { value: 0 },
        uFlex: { value: new Float32Array(FLEX_SAMPLES) },
        uInk: { value: [0, 0, 0] },
        uHi: { value: [1, 1, 1] },
        uShade: { value: [0, 0, 0] },
        uK: { value: [0, 0, 0, 0] },
      },
      transparent: true,
      depthTest: false,
      depthWrite: false,
      blending: NormalBlending,
    });
    const mesh = new Mesh(quad, mat);
    mesh.frustumCulled = false;
    mesh.renderOrder = 2;
    mesh.visible = false;
    lensMats.push(mat);
    lensMeshes.push(mesh);
    scene.add(mesh);
  }
  scene.add(dust);
  scene.add(dots);

  // ---- per-frame collection ----
  let nDots = 0;
  const lensBuf: OpticsLens[] = [];
  const lensPool: OpticsLens[] = Array.from({ length: 12 }, () => ({ x: 0, y: 0, R: 0, alpha: 0, flex: new Float32Array(FLEX_SAMPLES) }));

  const applyView = () => {
    const { bw, bh, scale, offX, offY } = view;
    renderer.setPixelRatio(1);
    if (canvas.width !== bw || canvas.height !== bh) renderer.setSize(bw, bh, false);
    shared.uView.value = [(2 * scale) / bw, (-2 * scale) / bh, (2 * offX) / bw - 1, 1 - (2 * offY) / bh];
    shared.uPx.value = scale;
    dustMat.uniforms.uSize.value = [view.w, view.h];
  };
  applyView();

  const onLostEvent = (event: Event) => {
    event.preventDefault();
    for (const cb of lost) cb();
  };
  canvas.addEventListener('webglcontextlost', onLostEvent);

  const api: Optics = {
    canvas,
    setView(next) {
      view = next;
      applyView();
    },
    setPalette(next) {
      pal = next;
      const dark = next.mode === 'dark';
      dotMat.uniforms.uPaper.value = rgb(next.paper);
      fieldMat.uniforms.uInk.value = rgb(next.ink);
      fieldMat.uniforms.uGlowInk.value = rgb(next.accentInk);
      fieldMat.uniforms.uField.value = next.field;
      fieldMat.uniforms.uGlowA.value = dark ? 0.55 : 0.48;
      dustMat.uniforms.uInk.value = rgb(next.ink);
      for (const mat of lensMats) {
        mat.uniforms.uInk.value = rgb(next.ink);
        mat.uniforms.uHi.value = [1, 1, 1];
        mat.uniforms.uShade.value = rgb(next.ink);
        // Fresnel edge, glint, shaded crescent, rim: crisp optical sheen in both themes.
        mat.uniforms.uK.value = dark ? [0.22, 0.72, 0.08, 0.08] : [0.14, 0.95, 0.12, 0.07];
      }
    },
    begin() {
      nDots = 0;
      lensBuf.length = 0;
    },
    dot(index, x, y, r, color, alpha) {
      if (nDots >= MAX_DOTS || alpha <= 0.003 || r < 0.15) return;
      const j = nDots++;
      dotPos[j * 3] = x;
      dotPos[j * 3 + 1] = y;
      dotPos[j * 3 + 2] = 0;
      dotR[j] = r;
      dotCol[j * 3] = color[0] / 255;
      dotCol[j * 3 + 1] = color[1] / 255;
      dotCol[j * 3 + 2] = color[2] / 255;
      dotA[j] = alpha;
      dotIdx[j] = index;
    },
    lens(x, y, R, alpha, flex, offK, sweep) {
      if (R < 30 || alpha <= 0.01 || lensBuf.length >= lensPool.length) return;
      const show = Math.min(1, sweep / (Math.PI * 2));
      if (show < 0.5) return;
      // A boundary drawn twice in one frame (a highlight arc over the full ring) is one lens.
      for (const l of lensBuf) if (Math.abs(l.x - x) < 1 && Math.abs(l.y - y) < 1 && Math.abs(l.R - R) < 1) return;
      const l = lensPool[lensBuf.length];
      l.x = x;
      l.y = y;
      l.R = R;
      l.alpha = alpha * (show * show);
      for (let k = 0; k < FLEX_SAMPLES; k++) l.flex[k] = flex && offK > 0 ? flex.at((k / FLEX_SAMPLES) * Math.PI * 2) * offK : 0;
      lensBuf.push(l);
    },
    render(frame) {
      if (disposed || !pal) return;
      shared.uTilt.value = [Math.tan(frame.tiltX), Math.tan(frame.tiltY)];

      // Lenses: the largest boundaries of the frame.
      lensBuf.sort((a, b) => b.R - a.R);
      for (let i = 0; i < MAX_LENSES; i++) {
        const mesh = lensMeshes[i];
        const l = lensBuf[i];
        if (!l) {
          mesh.visible = false;
          continue;
        }
        const u = lensMats[i].uniforms;
        u.uLens.value = [l.x, l.y, l.R];
        let maxFlex = 0;
        for (let k = 0; k < FLEX_SAMPLES; k++) maxFlex = Math.max(maxFlex, Math.abs(l.flex[k]));
        u.uPad.value = maxFlex + 4;
        (u.uFlex.value as Float32Array).set(l.flex);
        u.uAlpha.value = Math.min(1, l.alpha);
        mesh.visible = true;
      }

      // Depth of each agent inside its lens: a sphere, so points at the wall stay in the plane and
      // never cross it. The oscillator only reads the agent's index and the clock.
      const depth = Math.max(0, Math.min(1, frame.depth));
      for (let j = 0; j < nDots; j++) {
        let z = 0;
        if (depth > 0.001) {
          const x = dotPos[j * 3];
          const y = dotPos[j * 3 + 1];
          for (let i = 0; i < Math.min(MAX_LENSES, lensBuf.length); i++) {
            const l = lensBuf[i];
            const dx = x - l.x;
            const dy = y - l.y;
            const rho2 = (dx * dx + dy * dy) / (l.R * l.R);
            if (rho2 >= 1) continue;
            const idx = dotIdx[j];
            const h = hash01(idx * 7 + 3);
            const osc = Math.sin(frame.time * (0.22 + 0.3 * h) + h * 6.2832);
            z = depth * l.R * 0.5 * Math.sqrt(1 - rho2) * osc;
            break;
          }
        }
        dotPos[j * 3 + 2] = z;
      }
      dotGeo.setDrawRange(0, nDots);
      aPos.needsUpdate = true;
      aR.needsUpdate = true;
      aCol.needsUpdate = true;
      aA.needsUpdate = true;
      aPos.clearUpdateRanges();
      aPos.addUpdateRange(0, nDots * 3);
      aR.clearUpdateRanges();
      aR.addUpdateRange(0, nDots);
      aCol.clearUpdateRanges();
      aCol.addUpdateRange(0, nDots * 3);
      aA.clearUpdateRanges();
      aA.addUpdateRange(0, nDots);
      const big = lensBuf[0];
      dotMat.uniforms.uFar.value = big ? big.R * 0.5 : 150;

      // Field
      if (frame.field && frame.field.alpha > 0.003) {
        buildFieldPoints(frame.field);
        if (fieldPoints) fieldPoints.visible = true;
        const fu = fieldMat.uniforms;
        fu.uField.value = pal.field * frame.field.alpha;
        fu.uDot.value = frame.field.dot;
        const moats = fu.uMoats.value as Float32Array;
        moats.fill(0);
        frame.moats.slice(0, MAX_MOATS).forEach((m, i) => moats.set([m.x, m.y, m.r, Math.max(0, Math.min(1, m.a))], i * 4));
        fu.uPtr.value = frame.pointer ? [frame.pointer.x, frame.pointer.y, frame.pointer.presence * frame.field.alpha] : [0, 0, 0];
        fu.uGlowInk.value = rgb(mixRgb(pal.ink, pal.accentInk, Math.min(1, (frame.pointer?.focus ?? 0) * 0.85)));
        fu.uSpot.value = frame.spot ? [frame.spot.x, frame.spot.y, frame.spot.r, frame.spot.amount] : [0, 0, 0, 0];
      } else if (fieldPoints) {
        fieldPoints.visible = false;
      }

      dustMat.uniforms.uTime.value = frame.time;
      dustMat.uniforms.uDust.value = Math.max(0, Math.min(1, frame.dust)) * (pal.mode === 'dark' ? 0.22 : 0.18);
      dust.visible = frame.dust > 0.004;

      renderer.render(scene, camera);
    },
    onLost(cb) {
      lost.push(cb);
    },
    dispose() {
      if (disposed) return;
      disposed = true;
      canvas.removeEventListener('webglcontextlost', onLostEvent);
      dotGeo.dispose();
      dotMat.dispose();
      fieldPoints?.geometry.dispose();
      fieldMat.dispose();
      dustGeo.dispose();
      dustMat.dispose();
      quad.dispose();
      for (const m of lensMats) m.dispose();
      renderer.dispose();
      renderer.forceContextLoss();
    },
  };
  return api;
}

function mixRgb(a: RGB, b: RGB, u: number): RGB {
  return [a[0] + (b[0] - a[0]) * u, a[1] + (b[1] - a[1]) * u, a[2] + (b[2] - a[2]) * u];
}
