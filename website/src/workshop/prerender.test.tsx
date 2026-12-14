import { resolve } from 'node:path';
import { act, render } from '@testing-library/react';
import { describe, expect, it, vi } from 'vitest';
import { App } from './App';
import { readBuildData } from './data';
import { PROPOSALS_URL, PROPOSE_URL } from './links';
import { clientBuildData } from './plan';
import { inject, prerender } from './prerender';

const REPOSITORY = resolve(process.cwd(), '..');
const realData = readBuildData(REPOSITORY);
const attr = (url: string) => url.replace(/&/g, '&amp;');

describe('prerender.tsx', () => {
  it('renders the real Ravine plan into root and noscript markup, with the links to GitHub and no sign-in', () => {
    const out = prerender(realData);
    expect(Object.keys(out).sort()).toEqual(['noscript', 'root']);
    expect(out.root).toContain('Workshop');
    expect(out.root).toContain('ws-map-stage');
    expect(out.root).toContain('data-area="rules"');
    expect(out.root).toContain('data-area="record"');
    expect(out.root).toContain('data-area="checkpoints"');
    expect(out.root).toContain('ws-pillar-grid');
    expect(out.root).toContain(`href="${attr(PROPOSE_URL)}"`);
    expect(out.root).toContain(`href="${attr(PROPOSALS_URL)}"`);
    expect(out.root + out.noscript).not.toMatch(/Sign in|\/api\/workshop|workshop-account/);
    expect(out.noscript).toContain('Properties');
  });

  it('draws the same markup on the first client render as the build wrote, without asking the network for anything', () => {
    const fetched = vi.spyOn(globalThis, 'fetch');
    const client = clientBuildData(realData);
    const { container } = render(<App data={client} />);
    expect(container.querySelector('.ws-map-stage')).not.toBeNull();
    expect(container.querySelectorAll('.ws-pillar-cell')).toHaveLength(7);
    const built = document.createElement('div');
    built.innerHTML = prerender(realData).root;
    const texts = (root: Element) => [...root.querySelectorAll('.ws-head, .ws-pillar-cell, .ws-prop-band, .ws-bottom')].map((node) => node.textContent);
    expect(texts(container)).toEqual(texts(built));
    expect(fetched).not.toHaveBeenCalled();
  });

  it('injects markup into the template and rejects templates missing required containers', () => {
    const template = '<div id="workshop-root"></div><noscript id="workshop-noscript"></noscript>';
    const parts = prerender({ parts: [], stages: [], entries: [], properties: [], principles: [], hasMap: false });
    const built = inject(template, parts);
    expect(built).toContain('id="workshop-root" data-prerendered');
    expect(built).toContain('ws-noscript');
    expect(() => inject('<main></main>', parts)).toThrow(/must hold/);
  });

  it('handles an empty plan cleanly without crashing', () => {
    const empty = { parts: [], stages: [], entries: [], properties: [], principles: [], hasMap: false };
    const out = prerender(empty);
    expect(out.root).toContain('Workshop');
    act(() => {
      render(<App data={empty} />);
    });
  });
});
