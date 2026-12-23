import { readFileSync } from 'node:fs';
import { resolve } from 'node:path';
import { describe, expect, it } from 'vitest';
import { SUGGESTION_LABEL } from '../../../tools/workshop/model/index.js';
import { entryGitHubUrl, entryNotesGitHubUrl, PLAN_URL, PROPOSALS_URL, PROPOSE_URL } from './links';
import { buildPlan } from './plan';
import type { BuildData } from './plan';

const DATA: BuildData = {
  parts: [{ id: 'engine', title: 'The engine', line: 'Core.' }],
  stages: [{ id: 'mvp', title: 'v0.1', line: 'First.' }],
  entries: [
    {
      id: 'engine-program-and-clients', kind: 'feature', part: 'engine', stage: 'mvp', position: 1,
      name: 'Engine program', what: 'Runs.', needs: [], verdict: 'take', by: null,
      replaces: [], replacedBy: null, started: null, built: '2026-10-01', notes: true,
    },
    {
      id: 'engine-outlived-by-computers', kind: 'feature', part: 'engine', stage: 'mvp', position: 2,
      name: 'Computers outlive the engine', what: 'Helpers.', needs: [], verdict: null, by: null,
      replaces: [], replacedBy: null, started: null, built: null, notes: false,
    },
  ],
  properties: [],
  principles: [],
  hasMap: false,
};

describe('links.ts', () => {
  it('opens a new issue from a template that gives the label the list asks for, to a visitor who may not label', () => {
    expect(PROPOSE_URL).toBe('https://github.com/amontlabs/ravine/issues/new?template=feature-proposal.md');
    const asked = new URL(PROPOSE_URL).searchParams;
    // GitHub refuses `labels` in an address to anyone who may not label. A template's labels are given to everybody.
    expect(asked.has('labels')).toBe(false);
    const template = readFileSync(resolve(process.cwd(), '../.github/ISSUE_TEMPLATE', asked.get('template')!), 'utf8');
    const head = template.match(/^---\n([\s\S]*?)\n---\n/)?.[1] ?? '';
    expect(head).toMatch(/^name: \S/m);
    expect(head).toMatch(/^about: \S/m);
    expect(JSON.parse(head.match(/^labels: (.*)$/m)?.[1] ?? 'null')).toEqual([SUGGESTION_LABEL]);
    expect(new URL(PROPOSALS_URL).searchParams.get('q')).toContain(`label:${SUGGESTION_LABEL}`);
  });

  it('lists the open issues labelled workshop:suggestion', () => {
    expect(PROPOSALS_URL).toBe('https://github.com/amontlabs/ravine/issues?q=is%3Aissue+is%3Aopen+label%3Aworkshop%3Asuggestion');
    expect(new URL(PROPOSALS_URL).searchParams.get('q')).toBe('is:issue is:open label:workshop:suggestion');
  });

  it('points at the plan folder, and at a feature\'s file and notes in it', () => {
    expect(PLAN_URL).toBe('https://github.com/amontlabs/ravine/tree/main/plan');
    const [withNotes, withoutNotes] = buildPlan(DATA).features;
    expect(entryGitHubUrl(withNotes)).toBe('https://github.com/amontlabs/ravine/blob/main/plan/engine/features/engine-program-and-clients.json');
    expect(entryNotesGitHubUrl(withNotes)).toBe('https://github.com/amontlabs/ravine/blob/main/plan/engine/features/engine-program-and-clients.md');
    expect(entryNotesGitHubUrl(withoutNotes)).toBeNull();
  });
});
