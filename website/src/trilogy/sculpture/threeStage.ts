// The optical chamber: a raw WebGL2 layer, loaded on demand, drawn under the 2D sculpture canvas.
// It never decides where anything is. Every point and every boundary arrives already placed by
// the closed-form maths of swarm.ts and membrane.ts; this layer only gives them depth, light and
// a recessed outside grid. Without WebGL2 the 2D canvas draws everything on its own.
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

const HEAD = '#version 300 es\nprecision highp float;\n';
const VIEW_GLSL =
  'uniform vec4 uView;uniform vec2 uTilt;uniform float uPx;' +
  'vec4 toClip(vec2 p){return vec4(p.x*uView.x+uView.z,p.y*uView.y+uView.w,0.0,1.0);}\n';

// Agents: analytic discs, with depth of field that softens and pales far points only.
const DOT_VERT = `${HEAD}${VIEW_GLSL}` +
  'layout(location=0)in vec3 aPos;layout(location=1)in float aRadius;layout(location=2)in vec3 aColor;layout(location=3)in float aAlpha;' +
  'uniform vec3 uPaper;uniform float uFar;' +
  'out vec3 vColor;out float vAlpha;out float vR;out float vSoft;out float vSize;' +
  'void main(){' +
  'float z=aPos.z,far=clamp(-z/uFar,0.0,1.0),near=clamp(z/uFar,0.0,1.0);' +
  'gl_Position=toClip(aPos.xy+vec2(uTilt.y,-uTilt.x)*z);' +
  'float r=aRadius*uPx*(1.0+0.16*near+0.4*far);' +
  'vSoft=0.9+far*r*0.9;vR=r;vSize=2.0*(r+vSoft+1.0);gl_PointSize=vSize;' +
  'vAlpha=aAlpha*(1.0-0.5*far);vColor=mix(aColor,uPaper,0.3*far);}';

const DOT_FRAG = `${HEAD}` +
  'in vec3 vColor;in float vAlpha;in float vR;in float vSoft;in float vSize;out vec4 fragColor;' +
  'void main(){float d=length(gl_PointCoord-0.5)*vSize;' +
  'float a=1.0-smoothstep(vR-vSoft*0.5,vR+vSoft*0.5,d);if(a<=0.002)discard;fragColor=vec4(vColor,vAlpha*a);}';

// The recessed outside grid, with a quiet glow under the pointer.
const FIELD_VERT = `${HEAD}${VIEW_GLSL}` +
  `layout(location=0)in vec2 aPos;layout(location=1)in float aBase;` +
  `uniform float uDepth;uniform float uDot;uniform vec3 uPtr;uniform vec4 uMoats[${MAX_MOATS}];uniform vec4 uSpot;` +
  'out float vAlpha;out float vGlow;out float vR;out float vSize;' +
  'void main(){' +
  'vec2 p=aPos+vec2(uTilt.y,-uTilt.x)*-uDepth;gl_Position=toClip(p);' +
  `float moat=1.0;for(int i=0;i<${MAX_MOATS};i++){vec4 m=uMoats[i];if(m.w<=0.0)continue;` +
  'moat*=1.0-m.w*(1.0-smoothstep(m.z-2.0,m.z+14.0,distance(p,m.xy)));}' +
  'float glow=0.0;if(uPtr.z>0.005){float u=max(0.0,1.0-distance(p,uPtr.xy)/195.0);glow=u*u*uPtr.z;}' +
  'float spot=1.0;if(uSpot.w>0.0)spot=mix(1.0,0.45+0.55*(1.0-smoothstep(uSpot.z*0.6,uSpot.z*1.8,distance(p,uSpot.xy))),uSpot.w);' +
  'vAlpha=aBase*moat*spot;vGlow=glow*moat;vR=(uDot*0.5+0.6*glow)*uPx;vSize=2.0*(vR+1.5);gl_PointSize=vSize;}';

const FIELD_FRAG = `${HEAD}` +
  'uniform vec3 uInk;uniform vec3 uGlowInk;uniform float uField;uniform float uGlowA;' +
  'in float vAlpha;in float vGlow;in float vR;in float vSize;out vec4 fragColor;' +
  'void main(){float d=length(gl_PointCoord-0.5)*vSize;' +
  'float a=1.0-smoothstep(vR-0.6,vR+0.6,d);float alpha=(vAlpha*uField+vGlow*uGlowA)*a;' +
  'if(alpha<=0.002)discard;fragColor=vec4(mix(uInk,uGlowInk,clamp(vGlow*1.6,0.0,1.0)),min(alpha,1.0));}';

// Ambient micro-dust drifting through the chamber's depth; positions are closed-form in time.
const DUST_VERT = `${HEAD}${VIEW_GLSL}` +
  'layout(location=0)in vec4 aSeed;uniform vec2 uSize;uniform float uTime;' +
  'out float vA;out float vR;out float vSize;' +
  'void main(){float z=mix(-420.0,120.0,aSeed.z),t=uTime*(0.05+0.05*aSeed.w);' +
  'vec2 p=aSeed.xy*uSize+vec2(sin(t+aSeed.w*6.2831)*34.0,cos(t*0.8+aSeed.w*4.1)*22.0)+vec2(uTilt.y,-uTilt.x)*z;' +
  'gl_Position=toClip(p);' +
  'float edge=1.0-smoothstep(0.55,1.0,length((aSeed.xy-0.5)*2.0));' +
  'float tw=0.65+0.35*sin(uTime*(0.6+aSeed.w)+aSeed.x*31.0);' +
  'vA=edge*tw*mix(0.5,1.0,aSeed.z);vR=mix(0.55,1.2,aSeed.z)*uPx;vSize=2.0*(vR+1.2);gl_PointSize=vSize;}';

const DUST_FRAG = `${HEAD}` +
  'uniform vec3 uInk;uniform float uDust;in float vA;in float vR;in float vSize;out vec4 fragColor;' +
  'void main(){float d=length(gl_PointCoord-0.5)*vSize;' +
  'float a=(1.0-smoothstep(vR-0.7,vR+0.7,d))*vA*uDust;if(a<=0.002)discard;fragColor=vec4(uInk,a);}';

// The containment lens: an analytic sphere flexed by Flex samples, with Fresnel rim and specular glint.
const LENS_VERT = `${HEAD}${VIEW_GLSL}` +
  'layout(location=0)in vec2 aPos;uniform vec3 uLens;uniform float uPad;out vec2 vP;' +
  'void main(){vec2 p=uLens.xy+aPos*2.0*(uLens.z+uPad);vP=p;gl_Position=toClip(p);}';

const LENS_FRAG = `${HEAD}` +
  `uniform vec3 uLens;uniform float uAlpha;uniform float uFlex[${FLEX_SAMPLES}];uniform vec2 uTilt;uniform float uPx;` +
  'uniform vec3 uInk;uniform vec3 uHi;uniform vec3 uShade;uniform vec4 uK;in vec2 vP;out vec4 fragColor;' +
  `const float TAU=6.2831853;float flexAt(float th){float f=mod(th,TAU)/TAU*${FLEX_SAMPLES}.0;` +
  `int i=int(floor(f))%${FLEX_SAMPLES};return mix(uFlex[i],uFlex[(i+1)%${FLEX_SAMPLES}],fract(f));}` +
  'void main(){vec2 d=vP-uLens.xy;float r=length(d),th=atan(d.y,d.x),R=max(1.0,uLens.z+flexAt(th)),rho=r/R;' +
  'float aa=1.2/(R*uPx),inside=1.0-smoothstep(1.0-aa*1.5,1.0,rho);if(inside<=0.001)discard;' +
  'float rc=min(rho,0.9999);vec3 n=vec3(d.x/R,-d.y/R,sqrt(1.0-rc*rc));' +
  'n.xz=mat2(cos(uTilt.y),-sin(uTilt.y),sin(uTilt.y),cos(uTilt.y))*n.xz;' +
  'n.yz=mat2(cos(uTilt.x),-sin(uTilt.x),sin(uTilt.x),cos(uTilt.x))*n.yz;n=normalize(n);' +
  'vec3 L=normalize(vec3(-0.52,0.6,0.6));float fres=pow(1.0-clamp(n.z,0.0,1.0),3.0);' +
  'vec3 R2=reflect(-L,n);float spec=pow(max(R2.z,0.0),60.0);' +
  'float facing=dot(normalize(vec2(n.x,n.y)+1e-5),normalize(L.xy));' +
  'float band=smoothstep(0.9,0.985,rho)*(1.0-smoothstep(0.985,1.0,rho));' +
  'float glint=band*smoothstep(0.35,0.95,facing),shade=band*smoothstep(0.2,0.9,-facing);' +
  'float dome=pow(max(R2.z,0.0),6.0)*smoothstep(0.15,0.75,facing)*0.16;' +
  'float aInk=fres*uK.x,aHi=max(max(spec*0.55,glint),dome)*uK.y,aSh=shade*uK.z,aRim=band*uK.w;' +
  'vec3 col=uInk*aInk+uShade*(aSh+aRim)+uHi*aHi;float a=aInk+aSh+aRim+aHi;' +
  'if(a<=0.001)discard;fragColor=vec4(col/a,min(1.0,a)*uAlpha*inside);}';

function compileShader(gl: WebGL2RenderingContext, type: number, src: string): WebGLShader | null {
  const s = gl.createShader(type);
  if (!s) return null;
  gl.shaderSource(s, src);
  gl.compileShader(s);
  if (!gl.getShaderParameter(s, gl.COMPILE_STATUS)) {
    gl.deleteShader(s);
    return null;
  }
  return s;
}

function createProgram(gl: WebGL2RenderingContext, vertSrc: string, fragSrc: string): WebGLProgram | null {
  const vs = compileShader(gl, gl.VERTEX_SHADER, vertSrc);
  const fs = compileShader(gl, gl.FRAGMENT_SHADER, fragSrc);
  if (!vs || !fs) {
    if (vs) gl.deleteShader(vs);
    if (fs) gl.deleteShader(fs);
    return null;
  }
  const prog = gl.createProgram();
  if (!prog) {
    gl.deleteShader(vs);
    gl.deleteShader(fs);
    return null;
  }
  gl.attachShader(prog, vs);
  gl.attachShader(prog, fs);
  gl.linkProgram(prog);
  gl.detachShader(prog, vs);
  gl.detachShader(prog, fs);
  gl.deleteShader(vs);
  gl.deleteShader(fs);
  if (!gl.getProgramParameter(prog, gl.LINK_STATUS)) {
    gl.deleteProgram(prog);
    return null;
  }
  return prog;
}

function writeRgb(dst: Float32Array, c: RGB): void {
  dst[0] = c[0] / 255;
  dst[1] = c[1] / 255;
  dst[2] = c[2] / 255;
}

export function createOptics(canvas: HTMLCanvasElement, initial: OpticsView): Optics | null {
  let gl: WebGL2RenderingContext | null;
  try {
    gl = canvas.getContext('webgl2', {
      alpha: true,
      antialias: true,
      premultipliedAlpha: true,
      powerPreference: 'low-power',
    });
  } catch {
    return null;
  }
  if (!gl) return null;

  const dotProg = createProgram(gl, DOT_VERT, DOT_FRAG);
  const fieldProg = createProgram(gl, FIELD_VERT, FIELD_FRAG);
  const dustProg = createProgram(gl, DUST_VERT, DUST_FRAG);
  const lensProg = createProgram(gl, LENS_VERT, LENS_FRAG);
  if (!dotProg || !fieldProg || !dustProg || !lensProg) {
    if (dotProg) gl.deleteProgram(dotProg);
    if (fieldProg) gl.deleteProgram(fieldProg);
    if (dustProg) gl.deleteProgram(dustProg);
    if (lensProg) gl.deleteProgram(lensProg);
    return null;
  }

  gl.disable(gl.DEPTH_TEST);
  gl.depthMask(false);
  gl.enable(gl.BLEND);
  gl.blendEquationSeparate(gl.FUNC_ADD, gl.FUNC_ADD);
  gl.blendFuncSeparate(gl.SRC_ALPHA, gl.ONE_MINUS_SRC_ALPHA, gl.ONE, gl.ONE_MINUS_SRC_ALPHA);
  gl.clearColor(0, 0, 0, 0);

  let view = { ...initial };
  let pal: SculpturePalette | null = null;
  const lost: Array<() => void> = [];
  let disposed = false;

  // Pre-allocated uniform scratch buffers (zero per-frame heap allocations).
  const uView = new Float32Array(4);
  const uTilt = new Float32Array(2);
  const uSize = new Float32Array(2);
  const uPaper = new Float32Array(3);
  const uInk = new Float32Array(3);
  const uAccentInk = new Float32Array(3);
  const uGlowInk = new Float32Array(3);
  const uK = new Float32Array(4);
  const uMoats = new Float32Array(MAX_MOATS * 4);
  const uPtr = new Float32Array(3);
  const uSpot = new Float32Array(4);
  let uPx = 1;
  let uGlowA = 0.5;
  let viewDirty = true;
  let palDirty = true;

  const loc = (p: WebGLProgram, name: string) => gl!.getUniformLocation(p, name);
  const dotLoc = {
    view: loc(dotProg, 'uView'),
    tilt: loc(dotProg, 'uTilt'),
    px: loc(dotProg, 'uPx'),
    paper: loc(dotProg, 'uPaper'),
    far: loc(dotProg, 'uFar'),
  };
  const fieldLoc = {
    view: loc(fieldProg, 'uView'),
    tilt: loc(fieldProg, 'uTilt'),
    px: loc(fieldProg, 'uPx'),
    depth: loc(fieldProg, 'uDepth'),
    dot: loc(fieldProg, 'uDot'),
    ptr: loc(fieldProg, 'uPtr'),
    moats: loc(fieldProg, 'uMoats[0]') ?? loc(fieldProg, 'uMoats'),
    spot: loc(fieldProg, 'uSpot'),
    ink: loc(fieldProg, 'uInk'),
    glowInk: loc(fieldProg, 'uGlowInk'),
    field: loc(fieldProg, 'uField'),
    glowA: loc(fieldProg, 'uGlowA'),
  };
  const dustLoc = {
    view: loc(dustProg, 'uView'),
    tilt: loc(dustProg, 'uTilt'),
    px: loc(dustProg, 'uPx'),
    size: loc(dustProg, 'uSize'),
    time: loc(dustProg, 'uTime'),
    ink: loc(dustProg, 'uInk'),
    dust: loc(dustProg, 'uDust'),
  };
  const lensLoc = {
    view: loc(lensProg, 'uView'),
    tilt: loc(lensProg, 'uTilt'),
    px: loc(lensProg, 'uPx'),
    lens: loc(lensProg, 'uLens'),
    pad: loc(lensProg, 'uPad'),
    alpha: loc(lensProg, 'uAlpha'),
    flex: loc(lensProg, 'uFlex[0]') ?? loc(lensProg, 'uFlex'),
    ink: loc(lensProg, 'uInk'),
    hi: loc(lensProg, 'uHi'),
    shade: loc(lensProg, 'uShade'),
    k: loc(lensProg, 'uK'),
  };

  // Static constant uniforms.
  gl.useProgram(fieldProg);
  gl.uniform1f(fieldLoc.depth, 150);
  gl.useProgram(lensProg);
  gl.uniform3f(lensLoc.hi, 1, 1, 1);

  const makeBuf = (data: BufferSource | number, usage: number) => {
    const b = gl!.createBuffer()!;
    gl!.bindBuffer(gl!.ARRAY_BUFFER, b);
    if (typeof data === 'number') gl!.bufferData(gl!.ARRAY_BUFFER, data, usage);
    else gl!.bufferData(gl!.ARRAY_BUFFER, data, usage);
    return b;
  };

  // ---- agents VAO ----
  const dotPos = new Float32Array(MAX_DOTS * 3);
  const dotR = new Float32Array(MAX_DOTS);
  const dotCol = new Float32Array(MAX_DOTS * 3);
  const dotA = new Float32Array(MAX_DOTS);
  const dotIdx = new Float32Array(MAX_DOTS);
  const dotVao = gl.createVertexArray()!;
  gl.bindVertexArray(dotVao);
  const dotPosBuf = makeBuf(dotPos.byteLength, gl.DYNAMIC_DRAW);
  gl.enableVertexAttribArray(0);
  gl.vertexAttribPointer(0, 3, gl.FLOAT, false, 0, 0);
  const dotRBuf = makeBuf(dotR.byteLength, gl.DYNAMIC_DRAW);
  gl.enableVertexAttribArray(1);
  gl.vertexAttribPointer(1, 1, gl.FLOAT, false, 0, 0);
  const dotColBuf = makeBuf(dotCol.byteLength, gl.DYNAMIC_DRAW);
  gl.enableVertexAttribArray(2);
  gl.vertexAttribPointer(2, 3, gl.FLOAT, false, 0, 0);
  const dotABuf = makeBuf(dotA.byteLength, gl.DYNAMIC_DRAW);
  gl.enableVertexAttribArray(3);
  gl.vertexAttribPointer(3, 1, gl.FLOAT, false, 0, 0);

  // ---- recessed field VAO ----
  const fieldVao = gl.createVertexArray()!;
  gl.bindVertexArray(fieldVao);
  const fieldPosBuf = gl.createBuffer()!;
  gl.bindBuffer(gl.ARRAY_BUFFER, fieldPosBuf);
  gl.enableVertexAttribArray(0);
  gl.vertexAttribPointer(0, 2, gl.FLOAT, false, 0, 0);
  const fieldBaseBuf = gl.createBuffer()!;
  gl.bindBuffer(gl.ARRAY_BUFFER, fieldBaseBuf);
  gl.enableVertexAttribArray(1);
  gl.vertexAttribPointer(1, 1, gl.FLOAT, false, 0, 0);
  let fieldKey = '';
  let fieldCount = 0;

  const buildFieldPoints = (f: OpticsField) => {
    const key = `${view.w}x${view.h}:${f.cx},${f.cy},${f.pitch},${f.rx},${f.ry}`;
    if (key === fieldKey && fieldCount > 0) return;
    fieldKey = key;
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
        pos.push(x, y);
        base.push(a * a);
      }
    }
    fieldCount = base.length;
    gl!.bindVertexArray(null);
    gl!.bindBuffer(gl!.ARRAY_BUFFER, fieldPosBuf);
    gl!.bufferData(gl!.ARRAY_BUFFER, new Float32Array(pos), gl!.STATIC_DRAW);
    gl!.bindBuffer(gl!.ARRAY_BUFFER, fieldBaseBuf);
    gl!.bufferData(gl!.ARRAY_BUFFER, new Float32Array(base), gl!.STATIC_DRAW);
  };

  // ---- dust VAO ----
  const dustSeed = new Float32Array(DUST * 4);
  for (let i = 0; i < DUST; i++) {
    dustSeed[i * 4] = hash01(i * 4 + 11);
    dustSeed[i * 4 + 1] = hash01(i * 4 + 12);
    dustSeed[i * 4 + 2] = hash01(i * 4 + 13);
    dustSeed[i * 4 + 3] = hash01(i * 4 + 14);
  }
  const dustVao = gl.createVertexArray()!;
  gl.bindVertexArray(dustVao);
  const dustSeedBuf = makeBuf(dustSeed, gl.STATIC_DRAW);
  gl.enableVertexAttribArray(0);
  gl.vertexAttribPointer(0, 4, gl.FLOAT, false, 0, 0);

  // ---- lens quad VAO (PlaneGeometry(1, 1) -> [-0.5, 0.5]^2) ----
  const lensVao = gl.createVertexArray()!;
  gl.bindVertexArray(lensVao);
  const lensQuadBuf = makeBuf(new Float32Array([-0.5, -0.5, 0.5, -0.5, -0.5, 0.5, 0.5, 0.5]), gl.STATIC_DRAW);
  gl.enableVertexAttribArray(0);
  gl.vertexAttribPointer(0, 2, gl.FLOAT, false, 0, 0);
  gl.bindVertexArray(null);

  // ---- per-frame collection ----
  let nDots = 0;
  const lensBuf: OpticsLens[] = [];
  const lensPool: OpticsLens[] = Array.from({ length: 12 }, () => ({ x: 0, y: 0, R: 0, alpha: 0, flex: new Float32Array(FLEX_SAMPLES) }));

  const applyView = () => {
    const { bw, bh, scale, offX, offY, w, h } = view;
    if (canvas.width !== bw || canvas.height !== bh) {
      canvas.width = bw;
      canvas.height = bh;
    }
    gl!.viewport(0, 0, bw, bh);
    uView[0] = (2 * scale) / bw;
    uView[1] = (-2 * scale) / bh;
    uView[2] = (2 * offX) / bw - 1;
    uView[3] = 1 - (2 * offY) / bh;
    uPx = scale;
    uSize[0] = w;
    uSize[1] = h;
    viewDirty = true;
  };
  applyView();

  const syncSharedUniforms = () => {
    if (viewDirty) {
      gl!.useProgram(fieldProg);
      gl!.uniform4fv(fieldLoc.view, uView);
      gl!.uniform1f(fieldLoc.px, uPx);
      gl!.useProgram(dustProg);
      gl!.uniform4fv(dustLoc.view, uView);
      gl!.uniform1f(dustLoc.px, uPx);
      gl!.uniform2fv(dustLoc.size, uSize);
      gl!.useProgram(lensProg);
      gl!.uniform4fv(lensLoc.view, uView);
      gl!.uniform1f(lensLoc.px, uPx);
      gl!.useProgram(dotProg);
      gl!.uniform4fv(dotLoc.view, uView);
      gl!.uniform1f(dotLoc.px, uPx);
      viewDirty = false;
    }
    if (palDirty) {
      gl!.useProgram(dotProg);
      gl!.uniform3fv(dotLoc.paper, uPaper);
      gl!.useProgram(fieldProg);
      gl!.uniform3fv(fieldLoc.ink, uInk);
      gl!.uniform1f(fieldLoc.glowA, uGlowA);
      gl!.useProgram(dustProg);
      gl!.uniform3fv(dustLoc.ink, uInk);
      gl!.useProgram(lensProg);
      gl!.uniform3fv(lensLoc.ink, uInk);
      gl!.uniform3fv(lensLoc.shade, uInk);
      gl!.uniform4fv(lensLoc.k, uK);
      palDirty = false;
    }
  };

  const onLostEvent = (event: Event) => {
    event.preventDefault();
    for (const cb of lost) cb();
  };
  canvas.addEventListener('webglcontextlost', onLostEvent);

  const api: Optics = {
    canvas,
    setView(next) {
      if (
        next.w === view.w &&
        next.h === view.h &&
        next.bw === view.bw &&
        next.bh === view.bh &&
        next.scale === view.scale &&
        next.offX === view.offX &&
        next.offY === view.offY
      ) {
        return;
      }
      view.w = next.w;
      view.h = next.h;
      view.bw = next.bw;
      view.bh = next.bh;
      view.scale = next.scale;
      view.offX = next.offX;
      view.offY = next.offY;
      applyView();
    },
    setPalette(next) {
      pal = next;
      const dark = next.mode === 'dark';
      writeRgb(uPaper, next.paper);
      writeRgb(uInk, next.ink);
      writeRgb(uAccentInk, next.accentInk);
      uGlowA = dark ? 0.55 : 0.48;
      // Fresnel edge, glint, shaded crescent, rim: crisp optical sheen in both themes.
      if (dark) {
        uK[0] = 0.22;
        uK[1] = 0.72;
        uK[2] = 0.08;
        uK[3] = 0.08;
      } else {
        uK[0] = 0.14;
        uK[1] = 0.95;
        uK[2] = 0.12;
        uK[3] = 0.07;
      }
      palDirty = true;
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
      for (let i = 0; i < lensBuf.length; i++) {
        const l = lensBuf[i];
        if (Math.abs(l.x - x) < 1 && Math.abs(l.y - y) < 1 && Math.abs(l.R - R) < 1) return;
      }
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
      syncSharedUniforms();
      gl!.clear(gl!.COLOR_BUFFER_BIT);

      uTilt[0] = Math.tan(frame.tiltX);
      uTilt[1] = Math.tan(frame.tiltY);

      // Sort lenses descending by radius (in-place insertion sort: <= 12 items, zero allocations).
      for (let i = 1; i < lensBuf.length; i++) {
        const cur = lensBuf[i];
        let j = i - 1;
        while (j >= 0 && lensBuf[j].R < cur.R) {
          lensBuf[j + 1] = lensBuf[j];
          j--;
        }
        lensBuf[j + 1] = cur;
      }
      const nLenses = Math.min(MAX_LENSES, lensBuf.length);

      // 0. Recessed field
      if (frame.field && frame.field.alpha > 0.003) {
        buildFieldPoints(frame.field);
        if (fieldCount > 0) {
          uMoats.fill(0);
          const nMoats = Math.min(MAX_MOATS, frame.moats.length);
          for (let i = 0; i < nMoats; i++) {
            const m = frame.moats[i];
            const o = i * 4;
            uMoats[o] = m.x;
            uMoats[o + 1] = m.y;
            uMoats[o + 2] = m.r;
            uMoats[o + 3] = Math.max(0, Math.min(1, m.a));
          }
          if (frame.pointer) {
            uPtr[0] = frame.pointer.x;
            uPtr[1] = frame.pointer.y;
            uPtr[2] = frame.pointer.presence * frame.field.alpha;
          } else {
            uPtr[0] = 0;
            uPtr[1] = 0;
            uPtr[2] = 0;
          }
          const focusU = Math.min(1, (frame.pointer?.focus ?? 0) * 0.85);
          uGlowInk[0] = uInk[0] + (uAccentInk[0] - uInk[0]) * focusU;
          uGlowInk[1] = uInk[1] + (uAccentInk[1] - uInk[1]) * focusU;
          uGlowInk[2] = uInk[2] + (uAccentInk[2] - uInk[2]) * focusU;
          if (frame.spot) {
            uSpot[0] = frame.spot.x;
            uSpot[1] = frame.spot.y;
            uSpot[2] = frame.spot.r;
            uSpot[3] = frame.spot.amount;
          } else {
            uSpot[0] = 0;
            uSpot[1] = 0;
            uSpot[2] = 0;
            uSpot[3] = 0;
          }
          gl!.useProgram(fieldProg);
          gl!.uniform2fv(fieldLoc.tilt, uTilt);
          gl!.uniform1f(fieldLoc.field, pal.field * frame.field.alpha);
          gl!.uniform1f(fieldLoc.dot, frame.field.dot);
          gl!.uniform4fv(fieldLoc.moats, uMoats);
          gl!.uniform3fv(fieldLoc.ptr, uPtr);
          gl!.uniform3fv(fieldLoc.glowInk, uGlowInk);
          gl!.uniform4fv(fieldLoc.spot, uSpot);
          gl!.bindVertexArray(fieldVao);
          gl!.drawArrays(gl!.POINTS, 0, fieldCount);
        }
      }

      // 1. Ambient micro-dust
      if (frame.dust > 0.004) {
        gl!.useProgram(dustProg);
        gl!.uniform2fv(dustLoc.tilt, uTilt);
        gl!.uniform1f(dustLoc.time, frame.time);
        gl!.uniform1f(dustLoc.dust, Math.max(0, Math.min(1, frame.dust)) * (pal.mode === 'dark' ? 0.22 : 0.18));
        gl!.bindVertexArray(dustVao);
        gl!.drawArrays(gl!.POINTS, 0, DUST);
      }

      // 2. Containment lenses
      if (nLenses > 0) {
        gl!.useProgram(lensProg);
        gl!.uniform2fv(lensLoc.tilt, uTilt);
        gl!.bindVertexArray(lensVao);
        for (let i = 0; i < nLenses; i++) {
          const l = lensBuf[i];
          let maxFlex = 0;
          for (let k = 0; k < FLEX_SAMPLES; k++) {
            const v = Math.abs(l.flex[k]);
            if (v > maxFlex) maxFlex = v;
          }
          gl!.uniform3f(lensLoc.lens, l.x, l.y, l.R);
          gl!.uniform1f(lensLoc.pad, maxFlex + 4);
          gl!.uniform1f(lensLoc.alpha, Math.min(1, l.alpha));
          gl!.uniform1fv(lensLoc.flex, l.flex);
          gl!.drawArrays(gl!.TRIANGLE_STRIP, 0, 4);
        }
      }

      // 3. Agents (depth of field inside their lens; zero work if none)
      if (nDots > 0) {
        const depth = Math.max(0, Math.min(1, frame.depth));
        for (let j = 0; j < nDots; j++) {
          let z = 0;
          if (depth > 0.001) {
            const x = dotPos[j * 3];
            const y = dotPos[j * 3 + 1];
            for (let i = 0; i < nLenses; i++) {
              const l = lensBuf[i];
              const dx = x - l.x;
              const dy = y - l.y;
              const rho2 = (dx * dx + dy * dy) / (l.R * l.R);
              if (rho2 >= 1) continue;
              const h = hash01(dotIdx[j] * 7 + 3);
              const osc = Math.sin(frame.time * (0.22 + 0.3 * h) + h * 6.2832);
              z = depth * l.R * 0.5 * Math.sqrt(1 - rho2) * osc;
              break;
            }
          }
          dotPos[j * 3 + 2] = z;
        }
        gl!.bindVertexArray(null);
        gl!.bindBuffer(gl!.ARRAY_BUFFER, dotPosBuf);
        gl!.bufferSubData(gl!.ARRAY_BUFFER, 0, dotPos, 0, nDots * 3);
        gl!.bindBuffer(gl!.ARRAY_BUFFER, dotRBuf);
        gl!.bufferSubData(gl!.ARRAY_BUFFER, 0, dotR, 0, nDots);
        gl!.bindBuffer(gl!.ARRAY_BUFFER, dotColBuf);
        gl!.bufferSubData(gl!.ARRAY_BUFFER, 0, dotCol, 0, nDots * 3);
        gl!.bindBuffer(gl!.ARRAY_BUFFER, dotABuf);
        gl!.bufferSubData(gl!.ARRAY_BUFFER, 0, dotA, 0, nDots);

        gl!.useProgram(dotProg);
        gl!.uniform2fv(dotLoc.tilt, uTilt);
        gl!.uniform1f(dotLoc.far, lensBuf[0] ? lensBuf[0].R * 0.5 : 150);
        gl!.bindVertexArray(dotVao);
        gl!.drawArrays(gl!.POINTS, 0, nDots);
      }

      gl!.bindVertexArray(null);
    },
    onLost(cb) {
      lost.push(cb);
    },
    dispose() {
      if (disposed) return;
      disposed = true;
      canvas.removeEventListener('webglcontextlost', onLostEvent);
      gl!.bindVertexArray(null);
      gl!.deleteVertexArray(dotVao);
      gl!.deleteVertexArray(fieldVao);
      gl!.deleteVertexArray(dustVao);
      gl!.deleteVertexArray(lensVao);
      gl!.deleteBuffer(dotPosBuf);
      gl!.deleteBuffer(dotRBuf);
      gl!.deleteBuffer(dotColBuf);
      gl!.deleteBuffer(dotABuf);
      gl!.deleteBuffer(fieldPosBuf);
      gl!.deleteBuffer(fieldBaseBuf);
      gl!.deleteBuffer(dustSeedBuf);
      gl!.deleteBuffer(lensQuadBuf);
      gl!.deleteProgram(dotProg);
      gl!.deleteProgram(fieldProg);
      gl!.deleteProgram(dustProg);
      gl!.deleteProgram(lensProg);
      gl!.getExtension('WEBGL_lose_context')?.loseContext();
    },
  };
  return api;
}
