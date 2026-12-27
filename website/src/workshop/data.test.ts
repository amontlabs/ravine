import { cpSync, mkdirSync, mkdtempSync, readFileSync, rmSync, symlinkSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import { describe, expect, it } from 'vitest';
import { buildDataFrom, PlanFileError, readBuildData, readCheckedPlan, readNotes } from './data';
import { RAVINE_MAP_PARTS } from './map';
import { buildPlan } from './plan';

const REPOSITORY = resolve(process.cwd(), '..');
const SAMPLE = join(REPOSITORY, 'tools', 'plan', 'test', 'fixtures', 'sample');

describe('data.ts', () => {
  it('reads the real plan/ directory with all 13 architecture parts, guarantees, and principles', () => {
    const data = readBuildData(REPOSITORY);
    expect(data.hasMap).toBe(true);
    expect(data.parts.map((p) => p.id)).toEqual(expect.arrayContaining([...RAVINE_MAP_PARTS]));
    expect(data.entries.some((e) => e.kind === 'feature' && e.built !== null)).toBe(true);
    expect(data.properties.length).toBeGreaterThan(0);
    expect(data.properties.some((p) => p.at.length > 0)).toBe(true);
    expect(data.principles.length).toBeGreaterThan(0);

    const plan = buildPlan(data);
    expect(plan.pillars).toHaveLength(7);
    expect(plan.builtFeatures.length).toBeGreaterThan(0);
    expect(plan.validatedCount).toBeGreaterThan(0);
  });

  it('reads the sample fixture plan with hasMap=false and falls back to part-based pillars', () => {
    const prev = process.env.WORKSHOP_PLAN;
    process.env.WORKSHOP_PLAN = SAMPLE;
    try {
      const data = readBuildData(REPOSITORY);
      expect(data.hasMap).toBe(false);
      expect(data.parts.length).toBeGreaterThan(0);
      const plan = buildPlan(data);
      expect(plan.hasMap).toBe(false);
      expect(plan.pillars.length).toBeGreaterThan(0);
      const notes = readNotes(REPOSITORY);
      expect(typeof notes).toBe('object');
    } finally {
      if (prev === undefined) delete process.env.WORKSHOP_PLAN;
      else process.env.WORKSHOP_PLAN = prev;
    }
  });

  it('throws PlanFileError on invalid plan files', () => {
    const files = new Map<string, string>([
      ['parts.json', '{ bad json'],
      ['order.json', '[]'],
      ['words.json', '[]'],
      ['principles.json', '[]'],
      ['properties.json', '[]'],
    ]);
    expect(() => buildDataFrom(files)).toThrow(PlanFileError);
  });

  it('F-10: readCheckedPlan rejects directory paths and escaping symlinks in property `at` via existsIn()', () => {
    const dir = mkdtempSync(join(tmpdir(), 'ravine-workshop-data-'));
    const outside = mkdtempSync(join(tmpdir(), 'ravine-workshop-outside-'));
    try {
      const repo = join(dir, 'repo');
      mkdirSync(repo, { recursive: true });
      cpSync(SAMPLE, join(repo, 'plan'), { recursive: true });
      mkdirSync(join(repo, 'adir'), { recursive: true });
      const secret = join(outside, 'secret.txt');
      writeFileSync(secret, 'outside\n');
      symlinkSync(secret, join(repo, 'escape.txt'));

      const propsPath = join(repo, 'plan', 'record', 'properties.json');
      const props = JSON.parse(readFileSync(propsPath, 'utf8'));

      // Directory path in `at` must fail for both readCheckedPlan and readNotes (B-04).
      props[0].at = ['adir'];
      writeFileSync(propsPath, JSON.stringify(props, null, 2) + '\n');
      expect(() => readCheckedPlan(repo)).toThrow(/is not a regular file of the repository/);
      expect(() => readNotes(repo)).toThrow(/is not a regular file of the repository/);

      // Symlink pointing outside repository must fail for both readCheckedPlan and readNotes (B-04).
      props[0].at = ['escape.txt'];
      writeFileSync(propsPath, JSON.stringify(props, null, 2) + '\n');
      expect(() => readCheckedPlan(repo)).toThrow(/is not a regular file of the repository/);
      expect(() => readNotes(repo)).toThrow(/is not a regular file of the repository/);

      // Regular file inside repository succeeds.
      writeFileSync(join(repo, 'inside.txt'), 'ok\n');
      props[0].at = ['inside.txt'];
      writeFileSync(propsPath, JSON.stringify(props, null, 2) + '\n');
      expect(readCheckedPlan(repo).properties.length).toBeGreaterThan(0);
      expect(typeof readNotes(repo)).toBe('object');
    } finally {
      rmSync(dir, { recursive: true, force: true });
      rmSync(outside, { recursive: true, force: true });
    }
  });
});
