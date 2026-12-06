import { describe, expect, it } from 'vitest';
import { buildPlan } from './plan';
import type { BuildData } from './plan';
import { defaultRoute, parseRoute, toHash } from './routes';

const DATA: BuildData = {
  parts: [
    { id: 'engine', title: 'The engine', line: 'Core.' },
    { id: 'boundary', title: 'The boundary', line: 'Edge.' },
  ],
  stages: [{ id: 'mvp', title: 'v0.1', line: 'First.' }],
  entries: [
    {
      id: 'engine-program-and-clients', kind: 'feature', part: 'engine', stage: 'mvp', position: 1,
      name: 'Engine program', what: 'Runs.', needs: [], verdict: 'take', by: null,
      replaces: [], replacedBy: null, started: null, built: '2026-10-01', notes: false,
    },
    {
      id: 'secrets-held-outside', kind: 'feature', part: 'boundary', stage: 'mvp', position: 2,
      name: 'Secrets outside', what: 'Swapped on wire.', needs: [], verdict: 'take', by: null,
      replaces: [], replacedBy: null, started: null, built: '2026-10-02', notes: false,
    },
    {
      id: 'engine-language', kind: 'decision', part: 'engine', stage: 'mvp', position: 3,
      name: 'Language?', what: 'Zig.', needs: [], verdict: 'take', by: null,
      replaces: [], replacedBy: null, started: null, built: null, notes: false,
    },
  ],
  properties: [],
  principles: [],
  hasMap: false,
};

const plan = buildPlan(DATA, null);

describe('routes.ts', () => {
  it('parses and serializes Product and Technical routes', () => {
    expect(parseRoute('', plan)).toEqual(defaultRoute());
    expect(toHash(defaultRoute())).toBe('');

    const area = parseRoute('#area/rules', plan);
    expect(area).toMatchObject({ tab: 'product', area: 'rules', lens: 'all' });
    expect(toHash(area)).toBe('#area/rules');

    // Legacy alias #area/edge resolves cleanly to rules
    expect(parseRoute('#area/edge', plan)).toMatchObject({ tab: 'product', area: 'rules', lens: 'all' });

    const built = parseRoute('#built', plan);
    expect(built).toMatchObject({ tab: 'product', area: null, lens: 'built' });
    expect(toHash(built)).toBe('#built');

    const techProp = parseRoute('#technical/proposed', plan);
    expect(techProp).toMatchObject({ tab: 'technical', decFilter: 'proposed' });
    expect(toHash(techProp)).toBe('#technical/proposed');
  });

  it('keeps legacy #map, #features, #v0.1, #suggested, #product, and #<part>/<id> deep links working', () => {
    expect(parseRoute('#map/boundary', plan)).toMatchObject({ tab: 'product', area: 'rules' });
    expect(parseRoute('#v0.1', plan)).toMatchObject({ tab: 'product', lens: 'built', area: null });
    expect(parseRoute('#features/v0.1', plan)).toMatchObject({ tab: 'product', lens: 'built', area: null });
    expect(parseRoute('#features/core', plan)).toMatchObject({ tab: 'product', area: 'core' });
    expect(parseRoute('#suggested/42', plan)).toMatchObject({ tab: 'product', lens: 'proposed', openKey: 'issue-42' });
    expect(parseRoute('#product/engine-language', plan)).toMatchObject({ tab: 'technical', decFilter: 'decided', openKey: 'entry-engine-language' });
    expect(parseRoute('#engine/engine-program-and-clients', plan)).toMatchObject({ tab: 'product', area: 'core', openKey: 'entry-engine-program-and-clients' });
    expect(parseRoute('#engine/engine-language', plan)).toMatchObject({ tab: 'technical', decFilter: 'decided', openKey: 'entry-engine-language' });
    expect(parseRoute('#technical/engine-language', plan)).toMatchObject({ tab: 'technical', decFilter: 'decided', openKey: 'entry-engine-language' });
  });
});
