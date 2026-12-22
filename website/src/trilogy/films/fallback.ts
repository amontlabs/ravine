import type { SceneBuilder, SceneMeta, StageEngineApi } from '../types';

// Typographic pictures of a film, for when its sculpture cannot be drawn: while its code is on the way or never
// comes, and where there is no 2D canvas.
export function makeFallbackScene(host: HTMLElement, meta: SceneMeta, E: StageEngineApi) {
  host.innerHTML = `
    <div style="position:absolute;inset:0;display:flex;flex-direction:column;align-items:center;justify-content:center;gap:22px;padding:120px;text-align:center;">
      <div class="st-mono" style="font-size:20px;letter-spacing:0.12em;text-transform:uppercase;color:var(--st-muted);">${meta.title}</div>
      <div style="max-width:1180px;font-family:var(--sans);font-size:38px;line-height:1.35;color:var(--st-ink);">${meta.lines.map((l) => l.text).join(' ') || 'Ravine · Open source · Apache-2.0'}</div>
    </div>
  `;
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
  return (host: HTMLElement, E: StageEngineApi) => {
    host.innerHTML = `
      <div style="position:absolute;inset:0;display:flex;flex-direction:column;align-items:center;justify-content:center;gap:24px;">
        ${E.RAVINE_MARK(76)}
        <div class="st-mono" style="font-size:22px;letter-spacing:0.08em;text-transform:uppercase;color:var(--st-muted);">${label}</div>
      </div>
    `;
  };
}
