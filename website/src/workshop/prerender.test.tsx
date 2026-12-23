import { resolve } from 'node:path';
import { act, render } from '@testing-library/react';
import { describe, expect, it, vi } from 'vitest';
import { App } from './App';
import { readBuildData } from './data';
import { PROPOSALS_URL, PROPOSE_URL } from './links';
import { clientBuildData } from './plan';
import { inject, prerender } from './prerender';
import { takeOver } from './takeover';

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

  /** The page as the build wrote it, used before the script takes over in `use`. */
  const takenOver = (use: (root: HTMLElement) => void, check: (root: HTMLElement) => void) => {
    const root = document.body.appendChild(document.createElement('div'));
    root.innerHTML = prerender(realData).root;
    use(root);
    let react: ReturnType<typeof takeOver>;
    act(() => { react = takeOver(root, <App data={clientBuildData(realData)} />); });
    try {
      check(root);
    } finally {
      act(() => react.unmount());
      root.remove();
    }
  };
  const field = (root: HTMLElement) => root.querySelector<HTMLInputElement>('[data-slash-focus]')!;

  it('keeps what was typed in the search before the script arrived, and searches for it', () => {
    takenOver((root) => {
      field(root).focus();
      field(root).value = 'checkpoint';
      field(root).setSelectionRange(5, 5);
    }, (root) => {
      expect(field(root).value).toBe('checkpoint');
      expect(document.activeElement).toBe(field(root));
      expect(field(root).selectionStart).toBe(5);
      expect(root.querySelector('.ws-cap-band .ws-band-title')?.textContent).toBe('Search “checkpoint”');
    });
  });

  it('keeps the keyboard where it was when the script takes over', () => {
    const card = (root: HTMLElement) => root.querySelector<HTMLElement>('.ws-pillar-cell[data-area="rules"]')!;
    takenOver((root) => card(root).focus(), (root) => expect(document.activeElement).toBe(card(root)));
    // Nothing held the focus: nothing takes it.
    takenOver(() => {}, () => expect(document.activeElement).toBe(document.body));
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
