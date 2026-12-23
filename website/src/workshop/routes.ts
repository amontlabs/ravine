// Clean shareable URL hashes for the single-view Workshop, preserving backward compatibility
// for legacy #technical, #checked, #map, #features, #v0.1, #suggested, and #<part>/<id> links.
import { PILLAR_DEFS, pillarForPart } from './plan';
import type { Plan } from './plan';

export type FeatureLens = 'all' | 'built' | 'planned' | 'proposed';
export type ScrollTarget = 'proposals' | null;

export interface RouteState {
  /** Focused capability area (pillar id), or null for the 7-area overview. */
  area: string | null;
  /** Active status lens (orthogonal with area). */
  lens: FeatureLens;
  /** Section jump encoded in the URL (`#proposed`, to the links to the proposals on GitHub). */
  scrollTo: ScrollTarget;
  /** Row key expanded from a deep link (`entry-<id>`). */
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

/**
 * The view of one feature: its row, open, in the area it is in. The plan moves features between parts, so what a link
 * says of the area counts only for a feature the plan does not have.
 */
function featureRoute(id: string, plan: Plan): RouteState | null {
  const feat = plan.features.find((f) => f.id === id);
  if (!feat) return null;
  return { ...defaultRoute(), area: pillarForPart(plan, feat.part)?.id ?? null, openKey: feat.key };
}

export function defaultRoute(): RouteState {
  return {
    area: null,
    lens: 'all',
    scrollTo: null,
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

  // Canonical lenses (plus legacy #v0.1 -> built)
  if (first === 'built' || first === 'planned') {
    return { ...base, lens: first };
  }
  if (first === 'proposed') {
    return { ...base, lens: 'proposed', scrollTo: 'proposals' };
  }
  if (first === 'v0.1') {
    return { ...base, lens: 'built' };
  }

  // Canonical focused area: #area/<pillarId>, #area/<pillarId>/built|planned, or #area/<pillarId>/<featureId>
  if (first === 'area') {
    if (!second) return base;
    const area = resolveArea(second, plan);
    if (third === 'built' || third === 'planned') {
      return area ? { ...base, area, lens: third } : base;
    }
    if (third) {
      const feature = featureRoute(third, plan);
      if (feature) return feature;
      return area ? { ...base, area, openKey: `entry-${third}` } : base;
    }
    return area ? { ...base, area } : base;
  }

  // Legacy addresses kept working gracefully on the single-view page
  if (first === 'suggested') {
    return { ...base, lens: 'proposed', scrollTo: 'proposals' };
  }

  if (first === 'checked') {
    return second ? { ...base, area: resolveArea(second, plan) } : base;
  }

  if (first === 'technical') {
    if (second === 'area' && third) {
      return { ...base, area: resolveArea(third, plan) };
    }
    return base;
  }

  if (first === 'map') {
    if (!second) return base;
    return { ...base, area: resolveArea(second, plan) };
  }

  if (first === 'features') {
    if (!second || second === 'full' || second === 'all') return base;
    if (second === 'built' || second === 'planned') return { ...base, lens: second };
    if (second === 'proposed') return { ...base, lens: 'proposed', scrollTo: 'proposals' };
    if (second === 'v0.1') return { ...base, lens: 'built' };
    const directArea = resolveArea(second, plan);
    if (directArea) return { ...base, area: directArea };
    return featureRoute(second, plan) ?? base;
  }

  // Direct pillar id, legacy alias, or #<part>/<featureId>
  const feature = second ? featureRoute(second, plan) : null;
  if (feature) return feature;
  const directArea = resolveArea(first, plan);
  return directArea ? { ...base, area: directArea } : base;
}

export function toHash(route: RouteState): string {
  if (route.area) {
    if (route.lens === 'built' || route.lens === 'planned') return `#area/${route.area}/${route.lens}`;
    return `#area/${route.area}`;
  }
  if (route.lens !== 'all') return `#${route.lens}`;
  return '';
}
