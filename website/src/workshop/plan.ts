// The Workshop's model: the plan built into the page, merged with live GitHub state.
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
  needs: string[];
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
  principles: Principle[];
  /** True when the plan holds all 13 parts of the Ravine architecture map. */
  hasMap: boolean;
}

export type ProposalKind = 'suggestion' | 'technical';

export interface LiveIssue {
  kind: 'entry' | ProposalKind;
  entry: string | null;
  title: string;
  state: 'open' | 'closed';
  reason: null | 'completed' | 'not_planned';
  up: number;
  comments: number;
  author: string;
  bot: boolean;
  createdAt: string;
  closedAt: string | null;
}

export interface LiveState {
  repo: string;
  fetchedAt: string;
  issues: Record<string, LiveIssue>;
  threads?: Record<string, number>;
  old?: boolean;
}

export type RowKind = 'entry' | ProposalKind;

export interface Row {
  key: string;
  id: string;
  kind: RowKind;
  of: Entry['kind'] | null;
  name: string;
  what: string | null;
  /** Curated short headline for technical decisions, or null. */
  headline: string | null;
  /** Curated short one-line summary for technical decisions, or null. */
  summary: string | null;
  issue: number | null;
  status: Status;
  stage: string | null;
  part: string | null;
  n: number | null;
  notes: boolean;
  verdict: Verdict | null;
  by: 'agents' | null;
  started: string | null;
  built: string | null;
  author: string | null;
  up: number | null;
  comments: number | null;
  replaces: string[];
  replacedBy: string | null;
  date: string | null;
  closedAt: string | null;
  closed: boolean;
}

export interface PillarDef {
  id: string;
  num: string;
  short: string;
  title: string;
  desc: string;
  parts: string[];
  highlights: string[];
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
  /** Community feature proposals (workshop:suggestion). */
  featureProposals: Row[];
  /** Community technical proposals (workshop:technical). */
  technicalProposals: Row[];
  /** Guarantees (plan properties), validated first. */
  guarantees: Guarantee[];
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
    highlights: ['computers-linux-main-on-a-mac', 'agent-programs-reach-every-computer', 'computers-main-on-a-mac', 'made-from-a-recipe'],
  },
  {
    id: 'record',
    num: '02',
    short: 'Outside record',
    title: 'Outside record',
    desc: 'Disk writes and network calls, including model calls, logged outside the VM so the agent cannot alter them. Inside process context stays separate.',
    parts: ['record', 'traffic', 'opinions'],
    highlights: ['record-of-a-computer', 'file-changes-in-the-record', 'model-calls-in-the-record', 'opinions-beside-the-record'],
  },
  {
    id: 'rules',
    num: '03',
    short: 'Rules & secrets',
    title: 'Rules & secrets',
    desc: 'Rules match facts at the boundary to allow, hold for approval or deny requests. Secrets stay off the VM and swap in only on permitted hosts.',
    parts: ['boundary', 'rules'],
    highlights: ['open-limited-or-closed', 'secrets-held-outside', 'allow-hold-or-deny', 'held-requests-and-asks'],
  },
  {
    id: 'checkpoints',
    num: '04',
    short: 'Rewind & forks',
    title: 'Rewind & forks',
    desc: 'Automatic whole-computer checkpoints beyond Git. Rewind any time, or fork copy-on-write into parallel runs scoped to their own secrets.',
    parts: ['going-back'],
    highlights: ['checkpoints-taken-on-their-own', 'restore-to-a-checkpoint', 'forking-a-computer', 'a-path-from-a-checkpoint'],
  },
  {
    id: 'extensions',
    num: '05',
    short: 'Extensions',
    title: 'Extensions',
    desc: 'Built-in and custom extensions add rules or run code in isolated VMs for any workflow, using a scoped API that can’t widen access or break state.',
    parts: ['extensions'],
    highlights: ['spend-per-conversation', 'said-compared-with-done', 'transaction-guard', 'extension-that-protects'],
  },
  {
    id: 'surfaces',
    num: '06',
    short: 'App & CLI',
    title: 'App & CLI',
    desc: 'Native Mac app, command-line tool, and run receipts built from the outside record and checkpoint diffs.',
    parts: ['views'],
    highlights: ['mac-app', 'ravine-command', 'receipts-of-work', 'receipts-on-pull-requests'],
  },
  {
    id: 'core',
    num: '07',
    short: 'Engine & checks',
    title: 'Engine & checks',
    desc: 'Small core engine, per-VM isolation helpers, fault simulators, and hostile boundary tests.',
    parts: ['engine', 'checking'],
    highlights: ['engine-program-and-clients', 'engine-outlived-by-computers', 'simulated-core-histories', 'hostile-tests-on-the-real-thing'],
  },
];

/** Curated statement headlines + scannable summaries for key architectural decisions. */
export const DECISION_META: Readonly<Record<string, { head: string; sum: string; featured?: 'open' | 'decided' }>> = {
  // High-impact open after-mvp decisions curated for "Open for input"
  'fork-identity': {
    head: 'Fork identity & services',
    sum: 'Fresh machine ID, SSH keys, and paused background jobs so forks never impersonate their parent',
    featured: 'open',
  },
  'enforcing-and-recording': {
    head: 'Enforcing under recorder backpressure',
    sum: 'Boundary holds new decisions when the record buffer fills rather than dropping them in a gap',
    featured: 'open',
  },
  'ask-reaches-you': {
    head: 'Where held asks can be answered',
    sum: 'Chat apps can notify and link back; only Ravine apps can approve a held ask',
    featured: 'open',
  },
  'asks-for-a-burst': {
    head: 'Coalescing bursts of held asks',
    sum: 'One versioned open ask per computer with a 2-second gather window and retry deduplication',
    featured: 'open',
  },
  'made-undoable': {
    head: 'Making destructive calls undoable',
    sum: 'Third ask option takes a provider snapshot or copy before letting a destructive request pass',
    featured: 'open',
  },
  'classifier-asked-synchronously': {
    head: 'Synchronous classifier check on tool calls',
    sum: 'Optional precaution holds model tool calls at the boundary while a classifier weighs in',
    featured: 'open',
  },
  'budgets-in-dollars-or-a-window': {
    head: 'Dollar rules vs. window precautions',
    sum: 'Dollar and reserve limits enforce as rules; estimated run and plan shares stay precautions',
    featured: 'open',
  },
  'agents-making-computers': {
    head: 'Agents spawning forks or fresh computers',
    sum: 'Requested via ravine CLI inside the VM, capped to the parent’s rules, secrets, and budget',
    featured: 'open',
  },
  'agent-summary-checked': {
    head: 'Auditing agent claims against receipts',
    sum: 'Isolated Audit extension checks claims, prompt drift, and unmentioned edits as opinions',
    featured: 'open',
  },
  'files-through-a-channel': {
    head: 'Moving files across the boundary',
    sum: 'Files enter or leave a computer only through an explicitly granted channel',
    featured: 'open',
  },
  'blockchain-keys': {
    head: 'Signing keys in a wallet computer',
    sum: 'Keys stay in a separate wallet computer reached through a rule-gated signing channel',
    featured: 'open',
  },
  'when-the-engine-stops': {
    head: 'Computers outliving engine restarts',
    sum: 'Per-VM helpers keep computers running under active rules while the engine is down',
    featured: 'open',
  },
  'what-ravine-cannot-see': {
    head: 'Limits of outside observation',
    sum: 'Names every blind spot explicitly and separates facts, inside reports, and opinions',
    featured: 'open',
  },

  // Settled early decisions (keep curated headlines for search & deep links)
  'linux-vm-engine': { head: 'Linux VM engine', sum: 'libkrun with Ravine patches on Mac & Linux', featured: 'decided' },
  'ending-the-encrypted-connection-v2': { head: 'Model traffic inspection', sum: 'Selective TLS termination at the boundary' },
  'secret-and-prompt-cache': { head: 'Secret wire swap & prompt cache', sum: 'Byte-preserving substitution keeps provider caches warm' },
  'network-stack-v2': { head: 'Boundary network stack', sum: 'One Ravine-owned stack across Linux and macOS VMs' },
  'which-process-holds-the-boundary': { head: 'Per-VM helper boundary', sum: 'Helper holds VM + boundary so rules survive engine restarts' },
  'fork-shares-disk-blocks-v2': { head: 'Copy-on-write fork storage', sum: 'Forks share parent disk blocks via APFS CoW' },
  'processes-from-inside-linux-v2': { head: 'In-kernel Linux probe', sum: 'Small probe built into Ravine’s Linux kernel for process reports' },
  'matching-reports-to-facts-v2': { head: 'Identifier-keyed report matching', sum: 'Match inside reports to facts by identifiers, never timestamps' },
  'guarantees-outside-the-computer': { head: 'Outside property boundary', sum: 'Every safety and liveness property enforced outside the VM' },
  'computer-reached-over-ssh': { head: 'Named SSH computer access', sum: 'Reach every VM over SSH from any terminal, editor, or agent app' },
  'network-modes-v3': { head: 'Open, limited, or closed network', sum: 'Three modes per computer; Mac, LAN, VPN, and metadata always blocked' },
  'secret-placeholder-v2': { head: 'Placeholder wire swap', sum: 'VM sees only placeholders; boundary swaps real values mid-flight' },
  'checkpoint-per-system-v2': { head: 'Outside copy-on-write checkpoints', sum: 'Snapshots taken from outside the VM without trusting the guest' },
  'mac-app-design-v3': { head: 'Mac app design', sum: 'Native Swift views-only client following engine events' },
  'what-a-receipt-is-v2': { head: 'Work receipts', sum: 'Outside account of model calls, file diffs, and hosts for a run or fork' },
  'record-path-and-core': { head: 'Dedicated record path', sum: 'Facts flow to storage on their own path without stalling the core' },

  // Key decided architectural foundations
  'engine-language': { head: 'Zig engine core', sum: 'Deterministic memory, compile-time exhaustiveness, C ABI', featured: 'decided' },
  'engine-shape': { head: 'Pure core + effect drivers', sum: 'Core decides transitions and touches zero I/O', featured: 'decided' },
  'protocol-model-before-code-v2': { head: 'Upfront TLA+ before code', sum: 'TLC checks multi-process protocols before implementation; permanent checks run in Zig', featured: 'decided' },
  'file-changes-from-outside-v2': { head: 'Outside file diffs', sum: 'Parse virtual disk writes and journals outside the VM', featured: 'decided' },
  'record-queried-with-ordinary-tools': { head: 'JSON-lines record export', sum: 'Read-only JSONL stream via ravine for grep, jq, and SIEMs', featured: 'decided' },
  'security-framing': { head: 'Hostile-agent threat model', sum: 'Assume prompt injection inside; zero prompts, hard outside limits', featured: 'decided' },
  'what-a-report-may-trigger': { head: 'Less sure, less power', sum: 'Opinions and inside reports trigger precautions only, never grants', featured: 'decided' },
  'extension-manifest': { head: 'Isolated extension VMs', sum: 'Every extension runs in its own VM from a manifest', featured: 'decided' },
  'core-and-its-loop-simulated': { head: 'Deterministic core simulator', sum: 'Single-process simulation under injected crashes, drops, and OOM', featured: 'decided' },
  'device-not-shared': { head: 'Zero host sharing', sum: 'Nothing from your Mac is mounted or shared into a computer', featured: 'decided' },
  'computers-are-peers': { head: 'Peer computers & forks', sum: 'Every computer is a peer VM; fork any checkpoint into parallel runs', featured: 'decided' },
  'engine-design': { head: 'Single deterministic engine', sum: 'App, CLI, and helpers share one authenticated event protocol', featured: 'decided' },
};

/** Short, crisp headline for any decision, even uncurated ones found via search. */
export function decisionHeadline(id: string, asks: string): string {
  const curated = DECISION_META[id];
  if (curated) return curated.head;
  const words = id.replace(/-/g, ' ');
  if (words.length <= 44) return words.charAt(0).toUpperCase() + words.slice(1);
  return asks;
}

/** First concise clause of a decision's answer for one-line scanning. */
export function decisionSummary(id: string, answer: string | null): string {
  const curated = DECISION_META[id];
  if (curated) return curated.sum;
  if (!answer) return 'Open question awaiting input';
  const clean = answer.replace(/\s+/g, ' ').trim();
  const sentence = clean.match(/^[^.!?]+[.!?]/)?.[0] ?? clean;
  return sentence.length > 96 ? `${sentence.slice(0, 93).replace(/\s+\S*$/, '')}…` : sentence.replace(/\.$/, '');
}

type ModelEntry = Parameters<typeof modelStatus>[0];

function modelEntry(entry: Entry): ModelEntry {
  return {
    kind: entry.kind,
    ...(entry.verdict ? { verdict: entry.verdict } : {}),
    ...(entry.kind === 'decision' && entry.what !== null ? { answer: entry.what } : {}),
    ...(entry.started ? { started: entry.started } : {}),
    ...(entry.built ? { built: entry.built } : {}),
    ...(entry.kind === 'decision' && entry.replacedBy !== null ? { replaced_by: entry.replacedBy } : {}),
    needs: entry.needs,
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

// Only the plan says what is built: a proposal the plan takes is shown as its entry. A proposal's issue closed as
// "completed" says nothing, since its author, a visitor, can close it with either reason.
function proposalStatus(live: LiveIssue): Status {
  if (live.state === 'closed' && live.reason === 'not_planned') return 'dropped';
  return 'undecided';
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

/** Formats property check methods for compact pills. */
export function formatCheckMethod(checks: readonly string[]): string {
  if (!checks.length) return 'check';
  return checks.map((c) => {
    if (c === 'bounded exhaustive test') return 'bounded exhaustive';
    return c;
  }).join(' + ');
}

/** Trims build data for the single-view browser bundle (features + properties; decisions live in plan/ on GitHub). */
export function clientBuildData(data: BuildData): BuildData {
  return {
    ...data,
    entries: data.entries.filter((entry) => entry.kind === 'feature'),
    principles: [],
  };
}

export function buildPlan(data: BuildData, live: LiveState | null, closedKeys: ReadonlySet<string> = new Set()): Plan {
  const issues = live?.issues ?? {};
  const threads = live?.threads ?? {};
  const threadNumbers = new Set(Object.values(threads));
  const statuses = entryStatuses(data.entries);

  const attachLive = (row: Row) => {
    const issue = row.issue === null ? undefined : issues[row.issue];
    if (issue) {
      row.up = issue.up;
      row.comments = issue.comments;
      row.closedAt = issue.closedAt;
      row.closed = row.kind === 'entry' && (issue.state === 'closed' || closedKeys.has(row.key));
    } else if (live && row.kind === 'entry') {
      row.up = 0;
      row.comments = 0;
    }
  };

  const entryRows: Row[] = [];
  for (const entry of data.entries) {
    const status = statuses.get(entry.id) as Status;
    const isDecision = entry.kind === 'decision';
    const row: Row = {
      key: `entry-${entry.id}`,
      id: entry.id,
      kind: 'entry',
      of: entry.kind,
      name: entry.name,
      what: entry.what,
      headline: isDecision ? decisionHeadline(entry.id, entry.name) : null,
      summary: isDecision ? decisionSummary(entry.id, entry.what) : null,
      issue: Number.isSafeInteger(threads[entry.id]) ? threads[entry.id] : null,
      status,
      stage: entry.stage,
      part: entry.part,
      n: entry.position,
      notes: entry.notes,
      verdict: entry.verdict,
      by: entry.by,
      started: entry.started,
      built: entry.built,
      author: null,
      up: null,
      comments: null,
      replaces: isDecision && status !== 'dropped' ? entry.replaces : [],
      replacedBy: entry.replacedBy,
      date: null,
      closedAt: null,
      closed: false,
    };
    attachLive(row);
    entryRows.push(row);
  }

  const features = entryRows.filter((row) => row.of === 'feature');
  const decisions = entryRows.filter((row) => row.of === 'decision');
  const activeFeatures = features.filter((row) => row.status !== 'dropped');
  const builtFeatures = activeFeatures.filter((row) => row.status === 'built');

  const guarantees = [...data.properties].sort((a, b) => Number(b.at.length > 0) - Number(a.at.length > 0));
  const validatedCount = guarantees.filter((g) => g.at.length > 0).length;

  const parts: PartSummary[] = data.parts.map((part) => {
    const partFeats = activeFeatures.filter((f) => f.part === part.id);
    const partDecs = decisions.filter((d) => d.part === part.id && d.status !== 'dropped' && d.status !== 'replaced');
    const partProps = guarantees.filter((g) => g.part === part.id);
    return {
      part,
      features: partFeats,
      decisions: partDecs,
      built: partFeats.filter((f) => f.status === 'built').length,
      building: partFeats.filter((f) => f.status === 'building').length,
      total: partFeats.length,
      guarantees: partProps.length,
      validatedGuarantees: partProps.filter((g) => g.at.length > 0).length,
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
      highlights: p.features.slice(0, 4).map((f) => f.id),
      features: p.features,
      built: p.built,
      building: p.building,
      total: p.total,
      guarantees: p.guarantees,
      validatedGuarantees: p.validatedGuarantees,
    }));

  const pillars = [...curatedPillars, ...fallbackPillars];

  const makeProposals = (kind: ProposalKind): Row[] => {
    const out: Row[] = [];
    for (const [key, issue] of Object.entries(issues)) {
      if (issue.kind !== kind) continue;
      const number = Number(key);
      if (threadNumbers.has(number)) continue;
      const row: Row = {
        key: `issue-${number}`,
        id: `issue-${number}`,
        kind,
        of: null,
        name: issue.title,
        what: null,
        headline: null,
        summary: null,
        issue: number,
        status: proposalStatus(issue),
        stage: null,
        part: null,
        n: null,
        notes: false,
        verdict: null,
        by: null,
        started: null,
        built: null,
        author: issue.author,
        up: issue.up,
        comments: issue.comments,
        replaces: [],
        replacedBy: null,
        date: issue.createdAt,
        closedAt: issue.closedAt,
        closed: issue.state === 'closed',
      };
      out.push(row);
    }
    const dropped = (row: Row) => (row.status === 'dropped' ? 1 : 0);
    out.sort((a, b) => dropped(a) - dropped(b) || (b.up ?? 0) - (a.up ?? 0) || (a.issue ?? 0) - (b.issue ?? 0));
    return out;
  };

  return {
    parts,
    partById,
    features,
    decisions,
    activeFeatures,
    builtFeatures,
    pillars,
    featureProposals: makeProposals('suggestion'),
    technicalProposals: makeProposals('technical'),
    guarantees,
    validatedCount,
    principles: data.principles,
    hasMap: data.hasMap,
  };
}

export function allRows(plan: Plan): Row[] {
  return [...plan.features, ...plan.decisions, ...plan.featureProposals, ...plan.technicalProposals];
}

/** Finds the capability pillar containing a given plan part id. */
export function pillarForPart(plan: Plan, partId: string | null): PillarGroup | null {
  if (!partId) return null;
  return plan.pillars.find((p) => p.parts.includes(partId)) ?? null;
}

/** All undecided decisions in plan order. */
export function allOpenDecisionsOf(plan: Plan): Row[] {
  return plan.decisions
    .filter((d) => d.status === 'undecided')
    .sort((a, b) => {
      const af = DECISION_META[a.id]?.featured === 'open' ? 0 : 1;
      const bf = DECISION_META[b.id]?.featured === 'open' ? 0 : 1;
      return af - bf || (a.n ?? 0) - (b.n ?? 0);
    });
}

/** Curated open decisions for "Open for input" in Technical (avoids dumping hundreds of uncurated rows). */
export function openDecisionsOf(plan: Plan): Row[] {
  const open = allOpenDecisionsOf(plan);
  const mvp = open.filter((d) => d.stage === 'mvp');
  if (mvp.length > 0) return mvp;
  const featured = open.filter((d) => DECISION_META[d.id]?.featured === 'open');
  return featured.length > 0 ? featured : open.slice(0, 16);
}

/** Key decided architectural decisions for the "Decided" list in Technical (all decisions remain searchable). */
export function decidedHighlightsOf(plan: Plan): Row[] {
  const decided = plan.decisions.filter((d) => d.status === 'decided');
  const featured = decided.filter((d) => DECISION_META[d.id]?.featured === 'decided');
  return featured.length ? featured : decided.slice(0, 20);
}

/** Highlight features for a pillar cell: built first, then curated highlights, then remaining up to 4. */
export function pillarHighlights(pillar: PillarGroup): Row[] {
  const byId = new Map(pillar.features.map((f) => [f.id, f]));
  const picked: Row[] = [];
  const seen = new Set<string>();
  const add = (row: Row | undefined) => {
    if (!row || seen.has(row.id) || picked.length >= 4) return;
    seen.add(row.id);
    picked.push(row);
  };
  for (const row of pillar.features.filter((f) => f.status === 'built' || f.status === 'building')) add(row);
  for (const id of pillar.highlights) add(byId.get(id));
  for (const row of pillar.features) add(row);
  return picked;
}

const MONTHS = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];

export function shortDate(iso: string): string {
  const match = /^(\d{4})-(\d{2})-(\d{2})/.exec(iso);
  if (!match) return '';
  return `${Number(match[3])} ${MONTHS[Number(match[2]) - 1]}`;
}

export function relativeTime(iso: string, now = Date.now()): string {
  const then = Date.parse(iso);
  if (Number.isNaN(then)) return '';
  const days = Math.floor((now - then) / 86_400_000);
  if (days <= 0) {
    const hours = Math.floor((now - then) / 3_600_000);
    if (hours <= 0) return 'just now';
    return hours === 1 ? '1 hour ago' : `${hours} hours ago`;
  }
  if (days === 1) return 'yesterday';
  if (days < 30) return `${days} days ago`;
  return shortDate(iso);
}
