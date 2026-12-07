// The 13 plan parts that populate Ravine's interactive 7-area architecture sculpture.

export const RAVINE_MAP_PARTS = [
  'views',
  'engine',
  'extensions',
  'opinions',
  'record',
  'rules',
  'computers',
  'agent-programs',
  'going-back',
  'recipes',
  'traffic',
  'boundary',
  'checking',
] as const;

export type RavineMapPartId = (typeof RAVINE_MAP_PARTS)[number];

/** True when a plan contains every part represented on Ravine's architecture sculpture. */
export function hasRavineMap(partIds: readonly string[]): boolean {
  const set = new Set(partIds);
  return RAVINE_MAP_PARTS.every((id) => set.has(id));
}
