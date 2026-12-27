import type { SceneBuilder, SceneMeta, StageEngineApi } from '../types';

const SVG_NS = 'http://www.w3.org/2000/svg';

function createRavineMarkSvg(doc: Document, size: number): SVGSVGElement {
  const svg = doc.createElementNS(SVG_NS, 'svg');
  svg.setAttribute('width', String(size));
  svg.setAttribute('height', String(size));
  svg.setAttribute('viewBox', '8 8 48 48');
  svg.setAttribute('aria-hidden', 'true');

  const hood = doc.createElementNS(SVG_NS, 'path');
  hood.setAttribute(
    'd',
    'M11.2 29.2C11.2 16.8 19.6 10.4 32 10.4H50.8C51.8 10.4 52.4 11 52.4 12V20.4C52.4 21.4 51.8 22 50.8 22H33.2C26.4 22 22.8 25.2 22.8 31.6V52C22.8 53 22.2 53.6 21.2 53.6H12.8C11.8 53.6 11.2 53 11.2 52V29.2Z',
  );
  hood.setAttribute('fill', 'currentColor');

  const core = doc.createElementNS(SVG_NS, 'path');
  core.setAttribute(
    'd',
    'M30 35.2C30 31.6 32.4 29.2 36 29.2H50.8C51.8 29.2 52.4 29.8 52.4 30.8V52C52.4 53 51.8 53.6 50.8 53.6H31.6C30.6 53.6 30 53 30 52V35.2Z',
  );
  core.setAttribute('fill', 'var(--accent)');

  svg.append(hood, core);
  return svg;
}

// Typographic pictures of a film, for when its sculpture cannot be drawn: while its code is on the way or never
// comes, and where there is no 2D canvas.
export function makeFallbackScene(host: HTMLElement, meta: SceneMeta, E: StageEngineApi) {
  const doc = host.ownerDocument;
  const container = doc.createElement('div');
  container.style.cssText =
    'position:absolute;inset:0;display:flex;flex-direction:column;align-items:center;justify-content:center;gap:22px;padding:120px;text-align:center;';

  const titleEl = doc.createElement('div');
  titleEl.className = 'st-mono';
  titleEl.style.cssText =
    'font-size:20px;letter-spacing:0.12em;text-transform:uppercase;color:var(--st-muted);';
  titleEl.textContent = meta.title;

  const bodyEl = doc.createElement('div');
  bodyEl.style.cssText =
    'max-width:1180px;font-family:var(--sans);font-size:38px;line-height:1.35;color:var(--st-ink);';
  bodyEl.textContent = meta.lines.map((l) => l.text).join(' ') || 'Ravine · Open source · Apache-2.0';

  container.append(titleEl, bodyEl);
  host.replaceChildren(container);
  return () => {
    E.setCamera(960, 540, 1);
  };
}

export function makeFallbackScenes(ids: readonly string[]): Record<string, SceneBuilder> {
  const scenes: Record<string, SceneBuilder> = {};
  for (const id of ids) scenes[id] = makeFallbackScene;
  return scenes;
}

export function makeFallbackPoster(label: string) {
  return (host: HTMLElement, _E: StageEngineApi) => {
    const doc = host.ownerDocument;
    const container = doc.createElement('div');
    container.style.cssText =
      'position:absolute;inset:0;display:flex;flex-direction:column;align-items:center;justify-content:center;gap:24px;';

    const labelEl = doc.createElement('div');
    labelEl.className = 'st-mono';
    labelEl.style.cssText =
      'font-size:22px;letter-spacing:0.08em;text-transform:uppercase;color:var(--st-muted);';
    labelEl.textContent = label;

    container.append(createRavineMarkSvg(doc, 76), labelEl);
    host.replaceChildren(container);
  };
}
