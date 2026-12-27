// @vitest-environment jsdom
import { describe, expect, it, vi } from 'vitest';
import type { SceneMeta, StageEngineApi } from '../types';
import { makeFallbackPoster, makeFallbackScene } from './fallback';

describe('trilogy fallback DOM rendering (F-09)', () => {
  const engine: StageEngineApi = {
    setCamera: vi.fn(),
    RAVINE_MARK: () => '<svg></svg>',
  };

  it('renders scene title and lines via textContent without interpreting HTML', () => {
    const host = document.createElement('div');
    const meta: SceneMeta = {
      index: 0,
      id: 'hook',
      title: '<img src=x onerror=alert(1)>',
      start: 0,
      end: 1,
      duration: 1,
      lines: [
        {
          index: 0,
          text: '<script>window.__xss = 1</script> & <b>safe</b>',
          start: 0,
          end: 1,
          localStart: 0,
          localEnd: 1,
          duration: 1,
        },
      ],
    };
    makeFallbackScene(host, meta, engine);
    expect(host.querySelector('img')).toBeNull();
    expect(host.querySelector('script')).toBeNull();
    expect(host.querySelector('b')).toBeNull();
    expect(host.textContent).toContain('<img src=x onerror=alert(1)>');
    expect(host.textContent).toContain('<script>window.__xss = 1</script> & <b>safe</b>');
  });

  it('renders poster label via textContent and builds SVG mark via DOM APIs', () => {
    const host = document.createElement('div');
    makeFallbackPoster('<img src=x onerror=alert(2)>')(host, engine);
    expect(host.querySelector('img')).toBeNull();
    expect(host.querySelector('svg')).not.toBeNull();
    expect(host.querySelectorAll('svg path')).toHaveLength(2);
    expect(host.textContent).toContain('<img src=x onerror=alert(2)>');
  });
});
