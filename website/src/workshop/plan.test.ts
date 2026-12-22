import { describe, expect, it } from 'vitest';
import {
  buildPlan,
  featureBadge,
  featurePip,
  pillarForPart,
} from './plan';
import type { BuildData } from './plan';

function makeData(): BuildData {
  return {
    parts: [
      { id: 'engine', title: 'The engine', line: 'Deterministic Zig state machine.' },
      { id: 'computers', title: 'Computers', line: 'Isolated Linux and macOS VMs.' },
      { id: 'checking', title: 'How it is checked', line: 'TLA+ and fault simulators.' },
    ],
    stages: [
      { id: 'mvp', title: 'First version', line: 'First release.' },
      { id: 'later', title: 'Later', line: 'After first release.' },
    ],
    entries: [
      {
        id: 'engine-program-and-clients', kind: 'feature', part: 'engine', stage: 'mvp', position: 1,
        name: 'Engine program and clients', what: 'One authenticated engine process.',
        needs: [], verdict: 'take', by: null, replaces: [], replacedBy: null,
        started: '2026-10-01', built: '2026-10-12', notes: true,
      },
      {
        id: 'engine-outlived-by-computers', kind: 'feature', part: 'engine', stage: 'mvp', position: 2,
        name: 'Computers outlive engine restarts', what: 'Helpers survive restarts.',
        needs: ['engine-program-and-clients'], verdict: null, by: null, replaces: [], replacedBy: null,
        started: null, built: null, notes: false,
      },
      {
        id: 'computers-linux-main-on-a-mac', kind: 'feature', part: 'computers', stage: 'later', position: 3,
        name: 'Linux main on a Mac', what: 'Full-speed Linux VM.',
        needs: [], verdict: null, by: null, replaces: [], replacedBy: null,
        started: null, built: null, notes: false,
      },
      {
        id: 'dropped-feature', kind: 'feature', part: 'computers', stage: 'later', position: 4,
        name: 'Dropped feature', what: 'Should not count.',
        needs: [], verdict: 'drop', by: null, replaces: [], replacedBy: null,
        started: null, built: null, notes: false,
      },
      {
        id: 'engine-language', kind: 'decision', part: 'engine', stage: 'mvp', position: 5,
        name: 'What language is the engine written in?', what: 'Zig.',
        needs: [], verdict: 'take', by: null, replaces: [], replacedBy: null,
        started: null, built: null, notes: false,
      },
      {
        id: 'linux-vm-engine', kind: 'decision', part: 'computers', stage: 'mvp', position: 6,
        name: 'Which VM engine runs Linux computers?', what: 'libkrun with Ravine patches.',
        needs: [], verdict: null, by: null, replaces: [], replacedBy: null,
        started: null, built: null, notes: false,
      },
      {
        id: 'custom-unfeatured-decision', kind: 'decision', part: 'engine', stage: 'later', position: 7,
        name: 'Should logs rotate daily?', what: 'Rotate at 50 MB with five kept files. Older files are deleted.',
        needs: [], verdict: null, by: null, replaces: [], replacedBy: null,
        started: null, built: null, notes: false,
      },
    ],
    properties: [
      { id: 'p-unval', part: 'computers', says: 'VM cannot reach host LAN.', kind: 'safety', check: ['hostile test'], at: [], from: null },
      { id: 'p-val', part: 'engine', says: 'Engine transitions are deterministic.', kind: 'safety', check: ['simulation', 'bounded exhaustive test'], at: ['engine/src/core/sim.zig'], from: null },
    ],
    principles: [{ id: 'pr1', says: 'Boundary sits outside.', asks: 'Does this stay outside?', knownAs: null, why: null }],
    hasMap: false,
  };
}

describe('plan.ts', () => {
  it('computes active and built features, and sorts checked properties first', () => {
    const plan = buildPlan(makeData());

    expect(plan.activeFeatures.map((f) => f.id)).toEqual([
      'engine-program-and-clients',
      'engine-outlived-by-computers',
      'computers-linux-main-on-a-mac',
    ]);
    expect(plan.builtFeatures.map((f) => f.id)).toEqual(['engine-program-and-clients']);
    expect(plan.features.find((f) => f.id === 'dropped-feature')?.status).toBe('dropped');

    expect(plan.validatedCount).toBe(1);
    expect(plan.guarantees[0].id).toBe('p-val');
  });

  it('builds every row from the plan alone, with nothing read from GitHub', () => {
    const plan = buildPlan(makeData());
    const row = plan.features[0];
    expect(row).toMatchObject({ key: 'entry-engine-program-and-clients', of: 'feature', status: 'built', built: '2026-10-12', notes: true });
    for (const gone of ['issue', 'up', 'comments', 'author', 'closed']) expect(row).not.toHaveProperty(gone);
    expect(plan).not.toHaveProperty('featureProposals');
    expect(plan).not.toHaveProperty('technicalProposals');
  });

  it('maps parts to pillars and labels their features', () => {
    const plan = buildPlan(makeData());
    const corePillar = plan.pillars.find((p) => p.id === 'core')!;
    expect(corePillar.guarantees).toBe(1);
    expect(corePillar.validatedGuarantees).toBe(1);
    expect(pillarForPart(plan, 'engine')?.id).toBe('core');
    expect(featurePip(corePillar.features[0])).toBe('built');
    expect(featureBadge(corePillar.features[0])).toBe('Built');
    expect(featureBadge(corePillar.features[1])).toBe('Planned');
  });
});
