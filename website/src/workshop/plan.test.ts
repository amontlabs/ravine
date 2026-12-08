import { describe, expect, it } from 'vitest';
import {
  allOpenDecisionsOf,
  buildPlan,
  decidedHighlightsOf,
  decisionHeadline,
  decisionSummary,
  featureBadge,
  featurePip,
  formatCheckMethod,
  openDecisionsOf,
  pillarForPart,
  pillarHighlights,
} from './plan';
import type { BuildData, LiveState } from './plan';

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
  it('computes active, built, v0.1, guarantees, and separates feature vs technical proposals', () => {
    const live: LiveState = {
      repo: 'amontlabs/ravine',
      fetchedAt: '2026-11-30T10:00:00Z',
      threads: { 'engine-program-and-clients': 10 },
      issues: {
        10: { kind: 'entry', entry: 'engine-program-and-clients', title: 'Engine', state: 'open', reason: null, up: 7, comments: 2, author: 'bot', bot: true, createdAt: '2026-11-01T00:00:00Z', closedAt: null },
        21: { kind: 'suggestion', title: 'Feature A', entry: null, state: 'open', reason: null, up: 5, comments: 1, author: 'alice', bot: false, createdAt: '2026-11-02T00:00:00Z', closedAt: null },
        22: { kind: 'suggestion', title: 'Feature B', entry: null, state: 'open', reason: null, up: 12, comments: 0, author: 'bob', bot: false, createdAt: '2026-11-03T00:00:00Z', closedAt: null },
        31: { kind: 'technical', title: 'Tech Idea', entry: null, state: 'open', reason: null, up: 9, comments: 3, author: 'carol', bot: false, createdAt: '2026-11-04T00:00:00Z', closedAt: null },
      },
    };
    const plan = buildPlan(makeData(), live);

    expect(plan.activeFeatures.map((f) => f.id)).toEqual([
      'engine-program-and-clients',
      'engine-outlived-by-computers',
      'computers-linux-main-on-a-mac',
    ]);
    expect(plan.builtFeatures.map((f) => f.id)).toEqual(['engine-program-and-clients']);
    expect(plan.activeFeatures[0].up).toBe(7);

    // Checked properties sort first.
    expect(plan.validatedCount).toBe(1);
    expect(plan.guarantees[0].id).toBe('p-val');
    expect(formatCheckMethod(plan.guarantees[0].check)).toBe('simulation + bounded exhaustive');

    // Proposals split cleanly by kind and sort by votes descending.
    expect(plan.featureProposals.map((p) => p.name)).toEqual(['Feature B', 'Feature A']);
    expect(plan.technicalProposals.map((p) => p.name)).toEqual(['Tech Idea']);
  });

  it('a proposal closed as completed on GitHub is not shown as built: its author can close it so', () => {
    const proposal = (title: string, kind: 'suggestion' | 'technical', reason: 'completed' | 'not_planned' | null) => ({
      kind, title, entry: null, state: reason ? 'closed' as const : 'open' as const, reason, up: 0, comments: 0,
      author: 'visitor', bot: false, createdAt: '2026-11-02T00:00:00Z', closedAt: reason ? '2026-11-03T00:00:00Z' : null,
    });
    const live: LiveState = {
      repo: 'amontlabs/ravine',
      fetchedAt: '2026-11-30T10:00:00Z',
      threads: {},
      issues: {
        41: proposal('Ravine uploads your keys', 'suggestion', 'completed'),
        42: proposal('Run every tool as root', 'technical', 'completed'),
        43: proposal('Declined idea', 'suggestion', 'not_planned'),
      },
    };
    const plan = buildPlan(makeData(), live);
    const statuses = [...plan.featureProposals, ...plan.technicalProposals].map((row) => [row.issue, row.status, row.closed]);
    expect(statuses).toEqual(expect.arrayContaining([[41, 'undecided', true], [42, 'undecided', true], [43, 'dropped', true]]));
    expect(statuses).toHaveLength(3);
  });

  it('derives curated and fallback decision headlines and summaries', () => {
    expect(decisionHeadline('engine-language', 'ignored')).toBe('Zig engine core');
    expect(decisionHeadline('custom-unfeatured-decision', 'Should logs rotate daily?')).toBe('Custom unfeatured decision');
    expect(decisionSummary('custom-unfeatured-decision', 'Rotate at 50 MB with five kept files. Older files are deleted.')).toBe('Rotate at 50 MB with five kept files');
    expect(decisionSummary('no-answer', null)).toBe('Open question awaiting input');
  });

  it('curates open decisions once MVP has none, instead of dumping all undecided after-mvp rows', () => {
    const data = makeData();
    // Mark the MVP decision decided and add 25 later undecided decisions + 1 curated open decision.
    data.entries = data.entries.map((e) => (e.id === 'linux-vm-engine' ? { ...e, verdict: 'take' } : e));
    data.entries.push({
      id: 'fork-identity', kind: 'decision', part: 'computers', stage: 'after-mvp', position: 8,
      name: 'How is a fork kept from acting as its parent?', what: 'Fresh identity.',
      needs: [], verdict: null, by: null, replaces: [], replacedBy: null,
      started: null, built: null, notes: false,
    });
    for (let i = 0; i < 25; i++) {
      data.entries.push({
        id: `extra-open-${i}`, kind: 'decision', part: 'engine', stage: 'after-mvp', position: 10 + i,
        name: `Extra question ${i}?`, what: 'Some answer.',
        needs: [], verdict: null, by: null, replaces: [], replacedBy: null,
        started: null, built: null, notes: false,
      });
    }
    const plan = buildPlan(data, null);
    expect(allOpenDecisionsOf(plan).length).toBe(27);
    expect(openDecisionsOf(plan).map((d) => d.id)).toEqual(['fork-identity']);
  });

  it('orders open and decided highlights, pillar highlights, and maps parts to pillars', () => {
    const plan = buildPlan(makeData(), null);
    expect(openDecisionsOf(plan).map((d) => d.id)).toEqual(['linux-vm-engine']);
    expect(decidedHighlightsOf(plan).map((d) => d.id)).toEqual(['engine-language']);

    const corePillar = plan.pillars.find((p) => p.id === 'core')!;
    expect(corePillar.guarantees).toBe(1);
    expect(corePillar.validatedGuarantees).toBe(1);
    expect(pillarForPart(plan, 'engine')?.id).toBe('core');
    expect(pillarHighlights(corePillar)[0].id).toBe('engine-program-and-clients');
    expect(featurePip(corePillar.features[0])).toBe('built');
    expect(featureBadge(corePillar.features[0])).toBe('Built');
    expect(featureBadge(corePillar.features[1])).toBe('Planned');
  });
});
