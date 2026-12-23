import { afterEach, describe, expect, it, vi } from 'vitest';
import type { Optics, OpticsView } from './chamber';

const created: Array<{ optics: Optics; canvas: HTMLCanvasElement; triggerLost: () => void; dispose: ReturnType<typeof vi.fn> }> = [];

vi.mock('./chamber', () => ({
  createOptics: vi.fn((canvas: HTMLCanvasElement, _view: OpticsView): Optics => {
    const lost: Array<() => void> = [];
    const dispose = vi.fn();
    const optics: Optics = {
      canvas,
      setView: vi.fn(),
      setPalette: vi.fn(),
      begin: vi.fn(),
      dot: vi.fn(),
      lens: vi.fn(),
      render: vi.fn(),
      onLost: (cb) => lost.push(cb),
      dispose,
    };
    created.push({ optics, canvas, triggerLost: () => lost.forEach((cb) => cb()), dispose });
    return optics;
  }),
}));

import { acquireOptics, acquireOpticsSync, disposeSharedOptics } from './optics';

const VIEW: OpticsView = { w: 1440, h: 540, bw: 1440, bh: 540, scale: 1, offX: 0, offY: 0 };

afterEach(() => {
  disposeSharedOptics();
  created.length = 0;
  document.body.innerHTML = '';
  vi.clearAllMocks();
});

describe('shared WebGL2 optics pool', () => {
  it('compiles once on cold acquire, detaches on release without disposing, and re-attaches synchronously warm', async () => {
    const homeHost = document.createElement('div');
    const home2d = document.createElement('canvas');
    homeHost.appendChild(home2d);
    document.body.appendChild(homeHost);

    expect(acquireOpticsSync(homeHost, home2d, 'stage-optics', () => {})).toBeNull();

    const first = await acquireOptics(homeHost, home2d, 'stage-optics', VIEW, () => {}, () => true);
    expect(first).not.toBeNull();
    expect(first!.warm).toBe(false);
    expect(created).toHaveLength(1);
    expect(first!.optics.canvas.parentElement).toBe(homeHost);
    expect(first!.optics.canvas.nextSibling).toBe(home2d);
    expect(first!.optics.canvas.className).toBe('stage-optics');

    // Releasing parks the canvas off-DOM without destroying the WebGL2 context.
    first!.release();
    expect(first!.optics.canvas.parentElement).toBeNull();
    expect(created[0].dispose).not.toHaveBeenCalled();

    // Workshop claims it synchronously on frame 0 with warm === true and zero new WebGL contexts.
    const wsHost = document.createElement('div');
    const ws2d = document.createElement('canvas');
    wsHost.appendChild(ws2d);
    document.body.appendChild(wsHost);

    const second = acquireOpticsSync(wsHost, ws2d, 'ws-map-optics', () => {});
    expect(second).not.toBeNull();
    expect(second!.warm).toBe(true);
    expect(second!.optics).toBe(first!.optics);
    expect(created).toHaveLength(1);
    expect(second!.optics.canvas.parentElement).toBe(wsHost);
    expect(second!.optics.canvas.nextSibling).toBe(ws2d);
    expect(second!.optics.canvas.className).toBe('ws-map-optics');

    // Calling release on an outdated lease does not steal from the active owner.
    first!.release();
    expect(second!.optics.canvas.parentElement).toBe(wsHost);
  });

  it('notifies the active owner and resets the pool on WebGL context loss', async () => {
    const host = document.createElement('div');
    document.body.appendChild(host);
    const onLost = vi.fn();
    const lease = await acquireOptics(host, null, 'stage-optics', VIEW, onLost, () => true);
    expect(lease).not.toBeNull();

    created[0].triggerLost();
    expect(onLost).toHaveBeenCalledTimes(1);
    expect(created[0].dispose).toHaveBeenCalledTimes(1);
    expect(acquireOpticsSync(host, null, 'stage-optics', () => {})).toBeNull();
  });

  it('disposes an in-flight optics creation immediately if disposeSharedOptics ran while loading', async () => {
    const host = document.createElement('div');
    document.body.appendChild(host);
    const pending = acquireOptics(host, null, 'stage-optics', VIEW, () => {}, () => true);
    disposeSharedOptics();
    const lease = await pending;
    expect(lease).toBeNull();
    expect(created).toHaveLength(1);
    expect(created[0].dispose).toHaveBeenCalledTimes(1);
    expect(acquireOpticsSync(host, null, 'stage-optics', () => {})).toBeNull();
  });

  it('leaves the chamber with the page shown when another page asked for it and was left before it came', async () => {
    const home = document.body.appendChild(document.createElement('div'));
    const map = document.body.appendChild(document.createElement('div'));
    let shown: 'home' | 'map' = 'home';
    const atHome = acquireOptics(home, null, 'st-optics', VIEW, () => {}, () => shown === 'home');
    shown = 'map';
    const onMap = acquireOptics(map, null, 'ws-map-optics', VIEW, () => {}, () => shown === 'map');
    shown = 'home';
    const [homeLease, mapLease] = await Promise.all([atHome, onMap]);
    mapLease?.release();
    expect(mapLease).toBeNull();
    expect(created).toHaveLength(1);
    expect(homeLease!.optics.canvas.parentElement).toBe(home);
    expect(homeLease!.optics.canvas.className).toBe('st-optics');
  });
});
