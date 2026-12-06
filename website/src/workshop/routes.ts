// Clean shareable URL hashes for the two Workshop views (Product & Technical),
// preserving backward compatibility for legacy #map, #features, #v0.1, #suggested, #product, and #<part>/<id> links.
import { PILLAR_DEFS, pillarForPart } from './plan';
import type { Plan } from './plan';

export type Tab = 'product' | 'technical';
export type FeatureLens = 'all' | 'built' | 'proposed';
export type DecisionFilter = 'open' | 'decided' | 'proposed';

export interface RouteState {
  tab: Tab;
  /** Focused capability area (pillar id) in Product view, or null for the 6-area overview. */
  area: string | null;
  /** Active lens in Product view when no area is focused. */
  lens: FeatureLens;
  /** Active filter in Technical decisions list. */
  decFilter: DecisionFilter;
  /** Row key expanded from a deep link (`entry-<id>` or `issue-<n>`). */
  openKey: string | null;
}

const PILLAR_IDS = new Set(PILLAR_DEFS.map((p) => p.id));

const LEGACY_AREA_ALIAS: Readonly<Record<string, string>> = {
  edge: 'rules',
  memory: 'checkpoints',
  policy: 'extensions',
};

function resolveArea(id: string, plan: Plan): string | null {
  const mapped = LEGACY_AREA_ALIAS[id] ?? id;
  if (PILLAR_IDS.has(mapped) || plan.pillars.some((p) => p.id === mapped)) return mapped;
  return pillarForPart(plan, id)?.id ?? null;
}

export function defaultRoute(): RouteState {
  return {
    tab: 'product',
    area: null,
    lens: 'all',
    decFilter: 'open',
    openKey: null,
  };
}

export function parseRoute(hash: string, plan: Plan): RouteState {
  const base = defaultRoute();
  const raw = hash.replace(/^#/, '').trim();
  if (!raw) return base;
  const segments = raw.split('/').map((s) => {
    try { return decodeURIComponent(s); } catch { return s; }
  }).filter(Boolean);
  const [first, second, third] = segments;
  if (!first) return base;

  // Canonical Product lenses (plus legacy #v0.1 -> built)
  if (first === 'built' || first === 'proposed') {
    return { ...base, tab: 'product', lens: first };
  }
  if (first === 'v0.1') {
    return { ...base, tab: 'product', lens: 'built' };
  }

  // Canonical focused area: #area/<pillarId> or #area/<pillarId>/<featureId>
  if (first === 'area') {
    if (!second) return base;
    const area = resolveArea(second, plan);
    if (!area) return base;
    if (third) {
      const feat = plan.features.find((f) => f.id === third);
      return { ...base, tab: 'product', area, openKey: feat ? feat.key : `entry-${third}` };
    }
    return { ...base, tab: 'product', area };
  }

  // Legacy addresses kept working cleanly
  if (first === 'suggested') {
    return { ...base, tab: 'product', lens: 'proposed', openKey: second ? `issue-${second}` : null };
  }
  if (first === 'product') {
    if (!second) return base;
    const dec = plan.decisions.find((d) => d.id === second);
    if (dec) return { ...base, tab: 'technical', decFilter: dec.status === 'decided' ? 'decided' : 'open', openKey: dec.key };
    return { ...base, tab: 'technical', openKey: `entry-${second}` };
  }

  if (first === 'map') {
    if (!second) return base;
    const area = resolveArea(second, plan);
    return { ...base, tab: 'product', area };
  }

  if (first === 'features') {
    if (!second || second === 'full' || second === 'all') return base;
    if (second === 'built' || second === 'proposed') {
      return { ...base, tab: 'product', lens: second };
    }
    if (second === 'v0.1') {
      return { ...base, tab: 'product', lens: 'built' };
    }
    const directArea = resolveArea(second, plan);
    if (directArea) return { ...base, tab: 'product', area: directArea };
    const feat = plan.features.find((f) => f.id === second);
    if (feat) {
      const pil = pillarForPart(plan, feat.part);
      return { ...base, tab: 'product', area: pil?.id ?? null, openKey: feat.key };
    }
    return base;
  }

  if (first === 'technical') {
    if (!second) return { ...base, tab: 'technical' };
    if (second === 'open' || second === 'decided' || second === 'proposed') {
      return { ...base, tab: 'technical', decFilter: second };
    }
    const dec = plan.decisions.find((d) => d.id === second);
    if (dec) {
      return { ...base, tab: 'technical', decFilter: dec.status === 'decided' ? 'decided' : 'open', openKey: dec.key };
    }
    return { ...base, tab: 'technical' };
  }

  // Direct pillar id, legacy alias, or #<part>/<entryId>
  const directArea = resolveArea(first, plan);
  if (directArea) {
    if (!second) return { ...base, tab: 'product', area: directArea };
    const dec = plan.decisions.find((d) => d.id === second);
    if (dec) {
      return { ...base, tab: 'technical', decFilter: dec.status === 'decided' ? 'decided' : 'open', openKey: dec.key };
    }
    const feat = plan.features.find((f) => f.id === second);
    if (feat) return { ...base, tab: 'product', area: directArea, openKey: feat.key };
    return { ...base, tab: 'product', area: directArea };
  }

  return base;
}

export function toHash(route: RouteState): string {
  if (route.tab === 'product') {
    if (route.area) return `#area/${route.area}`;
    if (route.lens !== 'all') return `#${route.lens}`;
    return '';
  }
  if (route.decFilter === 'proposed') return '#technical/proposed';
  if (route.decFilter === 'decided') return '#technical/decided';
  return '#technical';
}
