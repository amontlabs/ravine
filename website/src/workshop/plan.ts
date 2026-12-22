// The Workshop's model: the plan as it was when the site was built.
// Every feature, decision, guarantee, and count comes straight from plan/ via tools/plan/model.
import { entryStatus as modelStatus } from '../../../tools/plan/model/index.js';
import type { Verdict } from '../../../tools/plan/model/status.js';

export type { Verdict };

export type Status = 'built' | 'building' | 'decided' | 'undecided' | 'dropped' | 'replaced';

export interface Entry {
  id: string;
  kind: 'decision' | 'feature';
  /** The part it belongs to; null for a decision of the whole product. */
  part: string | null;
  stage: string;
  /** Place in order.json, from 1. */
  position: number;
  /** A feature's `name`, a decision's `asks`. */
  name: string;
  /** A feature's `what`, a decision's `answer` (null while it has none). */
  what: string | null;
  needs?: string[];
  /** Pre-resolved status (set by clientBuildData so `needs` can be stripped from the client bundle). */
  status?: Status;
  verdict: Verdict | null;
  by: 'agents' | null;
  replaces: string[];
  replacedBy: string | null;
  started: string | null;
  built: string | null;
  notes: boolean;
}

export interface Guarantee {
  id: string;
  part: string | null;
  says: string;
  kind: 'safety' | 'liveness' | 'measured';
  check: string[];
  at: string[];
  from: string | null;
}

export interface Principle {
  id: string;
  says: string;
  asks: string;
  knownAs: string | null;
  why: string | null;
}

export interface Stage {
  id: string;
  title: string;
  line: string;
}

export interface Part {
  id: string;
  title: string;
  line: string;
}

export type Notes = Record<string, string>;

export interface BuildData {
  parts: Part[];
  stages: Stage[];
  entries: Entry[];
  properties: Guarantee[];
  /** Minimal property counts when `properties` is stripped from the browser bundle. */
  propertyCounts?: {
    total: number;
    validated: number;
    byPart?: Record<string, readonly [number, number]>;
  };
  principles: Principle[];
  /** True when the plan holds all 13 parts of the Ravine architecture map. */
  hasMap: boolean;
}

export interface Row {
  key: string;
  id: string;
  of: Entry['kind'];
  name: string;
  what: string | null;
  status: Status;
  stage: string | null;
  part: string | null;
  n: number | null;
  notes: boolean;
  verdict: Verdict | null;
  by: 'agents' | null;
  started: string | null;
  built: string | null;
  replaces: string[];
  replacedBy: string | null;
}

export interface PillarDef {
  id: string;
  num: string;
  short: string;
  title: string;
  desc: string;
  parts: string[];
}

export interface PillarGroup extends PillarDef {
  features: Row[];
  built: number;
  building: number;
  total: number;
  guarantees: number;
  validatedGuarantees: number;
}

export interface PartSummary {
  part: Part;
  features: Row[];
  decisions: Row[];
  built: number;
  building: number;
  total: number;
  guarantees: number;
  validatedGuarantees: number;
}

export interface Plan {
  parts: PartSummary[];
  partById: ReadonlyMap<string, PartSummary>;
  features: Row[];
  decisions: Row[];
  /** Active features (not dropped). */
  activeFeatures: Row[];
  /** Features already built. */
  builtFeatures: Row[];
  /** Seven product capability areas mapped 1-to-1 to the interactive sculpture. */
  pillars: PillarGroup[];
  /** Guarantees (plan properties), validated first. Empty on trimmed client data. */
  guarantees: Guarantee[];
  guaranteeCount: number;
  validatedCount: number;
  principles: Principle[];
  hasMap: boolean;
}

export const PILLAR_DEFS: readonly PillarDef[] = [
  {
    id: 'compute',
    num: '01',
    short: 'Computers',
    title: 'Computers',
    desc: 'Isolated macOS and Linux VMs built from plain-text recipes. Agents get sudo and a dedicated display without touching your host files, ports or local network.',
    parts: ['computers', 'agent-programs', 'recipes'],
  },
  {
    id: 'record',
    num: '02',
    short: 'Outside record',
    title: 'Outside record',
    desc: 'Disk writes and network calls, including model calls, logged outside the VM so the agent cannot alter them. Inside process context stays separate.',
    parts: ['record', 'traffic', 'opinions'],
  },
  {
    id: 'rules',
    num: '03',
    short: 'Rules & secrets',
    title: 'Rules & secrets',
    desc: 'Rules match facts at the boundary to allow, hold for approval or deny requests. Secrets stay off the VM and swap in only on permitted hosts.',
    parts: ['boundary', 'rules'],
  },
  {
    id: 'checkpoints',
    num: '04',
    short: 'Rewind & forks',
    title: 'Rewind & forks',
    desc: 'Automatic whole-computer checkpoints beyond Git. Rewind any time, or fork copy-on-write into parallel runs scoped to their own secrets.',
    parts: ['going-back'],
  },
  {
    id: 'extensions',
    num: '05',
    short: 'Extensions',
    title: 'Extensions',
    desc: 'Built-in and custom extensions add rules or run code in isolated VMs for any workflow, using a scoped API that can’t widen access or break state.',
    parts: ['extensions'],
  },
  {
    id: 'surfaces',
    num: '06',
    short: 'App & CLI',
    title: 'App & CLI',
    desc: 'Native Mac app, command-line tool, and run receipts built from the outside record and checkpoint diffs.',
    parts: ['views'],
  },
  {
    id: 'core',
    num: '07',
    short: 'Engine & checks',
    title: 'Engine & checks',
    desc: 'Small core engine, per-VM isolation helpers, fault simulators, and hostile boundary tests.',
    parts: ['engine', 'checking'],
  },
];

type ModelEntry = Parameters<typeof modelStatus>[0];

function modelEntry(entry: Entry): ModelEntry {
  return {
    kind: entry.kind,
    ...(entry.verdict ? { verdict: entry.verdict } : {}),
    ...(entry.kind === 'decision' && entry.what !== null ? { answer: entry.what } : {}),
    ...(entry.started ? { started: entry.started } : {}),
    ...(entry.built ? { built: entry.built } : {}),
    ...(entry.kind === 'decision' && entry.replacedBy !== null ? { replaced_by: entry.replacedBy } : {}),
    needs: entry.needs ?? [],
  };
}

export function entryStatuses(entries: Entry[]): Map<string, Status> {
  const models: Record<string, ModelEntry> = Object.fromEntries(entries.map((entry) => [entry.id, modelEntry(entry)]));
  return new Map(entries.map((entry) => {
    switch (modelStatus(models[entry.id], models)) {
      case 'built': return [entry.id, 'built'];
      case 'building': return [entry.id, 'building'];
      case 'dropped': return [entry.id, 'dropped'];
      case 'replaced': return [entry.id, 'replaced'];
      case 'taken': case 'ready': return [entry.id, 'decided'];
      default: return [entry.id, 'undecided'];
    }
  }));
}

export function featurePip(row: Row): 'built' | 'building' | 'plan' {
  if (row.status === 'built') return 'built';
  if (row.status === 'building') return 'building';
  return 'plan';
}

export function featureBadge(row: Row): string {
  if (row.status === 'built') return 'Built';
  if (row.status === 'building') return 'Building';
  return 'Planned';
}

/** Trims build data for the single-view browser bundle (features + property counts; full properties stay in NoScript & plan/). */
export function clientBuildData(data: BuildData): BuildData {
  const statuses = entryStatuses(data.entries);
  const byPart: Record<string, [number, number]> = {};
  let validated = 0;
  for (const prop of data.properties) {
    const isVal = prop.at.length > 0 ? 1 : 0;
    validated += isVal;
    if (prop.part) {
      const slot = (byPart[prop.part] ??= [0, 0]);
      slot[0] += 1;
      slot[1] += isVal;
    }
  }
  return {
    ...data,
    entries: data.entries
      .filter((entry) => entry.kind === 'feature')
      .map(({ needs: _needs, ...rest }) => ({ ...rest, status: statuses.get(rest.id) })),
    properties: [],
    propertyCounts: { total: data.properties.length, validated, byPart },
    principles: [],
  };
}

export function buildPlan(data: BuildData): Plan {
  const needsStatuses = data.entries.some((entry) => entry.status === undefined);
  const statuses = needsStatuses ? entryStatuses(data.entries) : null;

  const entryRows: Row[] = [];
  for (const entry of data.entries) {
    const status = (entry.status ?? statuses?.get(entry.id)) as Status;
    const isDecision = entry.kind === 'decision';
    const row: Row = {
      key: `entry-${entry.id}`,
      id: entry.id,
      of: entry.kind,
      name: entry.name,
      what: entry.what,
      status,
      stage: entry.stage,
      part: entry.part,
      n: entry.position,
      notes: entry.notes,
      verdict: entry.verdict,
      by: entry.by,
      started: entry.started,
      built: entry.built,
      replaces: isDecision && status !== 'dropped' ? entry.replaces : [],
      replacedBy: entry.replacedBy,
    };
    entryRows.push(row);
  }

  const features = entryRows.filter((row) => row.of === 'feature');
  const decisions = entryRows.filter((row) => row.of === 'decision');
  const activeFeatures = features.filter((row) => row.status !== 'dropped');
  const builtFeatures = activeFeatures.filter((row) => row.status === 'built');

  const guarantees = [...data.properties].sort((a, b) => Number(b.at.length > 0) - Number(a.at.length > 0));
  const guaranteeCount = data.propertyCounts?.total ?? guarantees.length;
  const validatedCount = data.propertyCounts?.validated ?? guarantees.filter((g) => g.at.length > 0).length;

  const byPartCounts = data.propertyCounts?.byPart;
  const parts: PartSummary[] = data.parts.map((part) => {
    const partFeats = activeFeatures.filter((f) => f.part === part.id);
    const partDecs = decisions.filter((d) => d.part === part.id && d.status !== 'dropped' && d.status !== 'replaced');
    const partProps = guarantees.filter((g) => g.part === part.id);
    const counts = byPartCounts?.[part.id];
    return {
      part,
      features: partFeats,
      decisions: partDecs,
      built: partFeats.filter((f) => f.status === 'built').length,
      building: partFeats.filter((f) => f.status === 'building').length,
      total: partFeats.length,
      guarantees: counts ? counts[0] : partProps.length,
      validatedGuarantees: counts ? counts[1] : partProps.filter((g) => g.at.length > 0).length,
    };
  });
  const partById = new Map(parts.map((p) => [p.part.id, p]));

  // Build 6 visual pillars for Ravine's plan, or fall back to one pillar per part for fixture plans.
  const matchedPillarParts = new Set<string>();
  const curatedPillars: PillarGroup[] = PILLAR_DEFS
    .map((def) => {
      const presentParts = def.parts.filter((pid) => partById.has(pid));
      for (const pid of presentParts) matchedPillarParts.add(pid);
      const list = activeFeatures.filter((f) => f.part !== null && presentParts.includes(f.part));
      const pGuarantees = presentParts.reduce((acc, pid) => acc + (partById.get(pid)?.guarantees ?? 0), 0);
      const pValidated = presentParts.reduce((acc, pid) => acc + (partById.get(pid)?.validatedGuarantees ?? 0), 0);
      return {
        ...def,
        parts: presentParts,
        features: list,
        built: list.filter((f) => f.status === 'built').length,
        building: list.filter((f) => f.status === 'building').length,
        total: list.length,
        guarantees: pGuarantees,
        validatedGuarantees: pValidated,
      };
    })
    .filter((p) => p.parts.length > 0 && (p.total > 0 || p.guarantees > 0 || p.parts.some((pid) => (partById.get(pid)?.decisions.length ?? 0) > 0)));

  const fallbackPillars: PillarGroup[] = parts
    .filter((p) => !matchedPillarParts.has(p.part.id))
    .map((p, i) => ({
      id: p.part.id,
      num: String(curatedPillars.length + i + 1).padStart(2, '0'),
      short: p.part.title,
      title: p.part.title,
      desc: p.part.line,
      parts: [p.part.id],
      features: p.features,
      built: p.built,
      building: p.building,
      total: p.total,
      guarantees: p.guarantees,
      validatedGuarantees: p.validatedGuarantees,
    }));

  const pillars = [...curatedPillars, ...fallbackPillars];

  return {
    parts,
    partById,
    features,
    decisions,
    activeFeatures,
    builtFeatures,
    pillars,
    guarantees,
    guaranteeCount,
    validatedCount,
    principles: data.principles,
    hasMap: data.hasMap,
  };
}

/** Finds the capability pillar containing a given plan part id. */
export function pillarForPart(plan: Plan, partId: string | null): PillarGroup | null {
  if (!partId) return null;
  return plan.pillars.find((p) => p.parts.includes(partId)) ?? null;
}
