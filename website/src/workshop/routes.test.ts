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

const plan = buildPlan(DATA);

describe('routes.ts', () => {
  it('parses and serializes single-view Workshop routes', () => {
    expect(parseRoute('', plan)).toEqual(defaultRoute());
    expect(toHash(defaultRoute())).toBe('');

    const area = parseRoute('#area/rules', plan);
    expect(area).toMatchObject({ area: 'rules', lens: 'all' });
    expect(toHash(area)).toBe('#area/rules');

    // Orthogonal Area x Status persists in hash
    const areaPlanned = parseRoute('#area/rules/planned', plan);
    expect(areaPlanned).toMatchObject({ area: 'rules', lens: 'planned' });
    expect(toHash(areaPlanned)).toBe('#area/rules/planned');

    // Legacy alias #area/edge resolves cleanly to rules
    expect(parseRoute('#area/edge', plan)).toMatchObject({ area: 'rules', lens: 'all' });

    const built = parseRoute('#built', plan);
    expect(built).toMatchObject({ area: null, lens: 'built' });
    expect(toHash(built)).toBe('#built');
  });

  it('keeps legacy #technical, #checked, #map, #features, #v0.1, #suggested, and #<part>/<id> deep links working', () => {
    expect(parseRoute('#technical', plan)).toEqual(defaultRoute());
    expect(parseRoute('#technical/area/rules', plan)).toMatchObject({ area: 'rules' });
    expect(parseRoute('#checked', plan)).toEqual(defaultRoute());
    expect(parseRoute('#checked/rules', plan)).toMatchObject({ area: 'rules' });
    expect(parseRoute('#map/boundary', plan)).toMatchObject({ area: 'rules' });
    expect(parseRoute('#v0.1', plan)).toMatchObject({ lens: 'built', area: null });
    expect(parseRoute('#features/v0.1', plan)).toMatchObject({ lens: 'built', area: null });
    expect(parseRoute('#features/core', plan)).toMatchObject({ area: 'core' });
    expect(parseRoute('#proposed', plan)).toMatchObject({ lens: 'proposed', scrollTo: 'proposals', openKey: null });
    expect(parseRoute('#suggested/42', plan)).toMatchObject({ lens: 'proposed', scrollTo: 'proposals', openKey: null });
    expect(parseRoute('#engine/engine-program-and-clients', plan)).toMatchObject({ area: 'core', openKey: 'entry-engine-program-and-clients' });
  });

  it('opens a linked feature in the area it is in now, though the plan has moved it since the link was made', () => {
    // The engine feature, linked when it stood in another part, in a part gone since, and by another area.
    for (const hash of ['#boundary/engine-program-and-clients', '#a-part-gone/engine-program-and-clients', '#area/rules/engine-program-and-clients', '#area/gone/engine-program-and-clients']) {
      expect(parseRoute(hash, plan), hash).toMatchObject({ area: 'core', openKey: 'entry-engine-program-and-clients' });
    }
    // An area that is there with a feature that is not: the area.
    expect(parseRoute('#boundary/nothing', plan)).toMatchObject({ area: 'rules', openKey: null });
    expect(parseRoute('#a-part-gone/nothing', plan)).toEqual(defaultRoute());
  });
});
