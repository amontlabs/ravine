// The 13 plan parts that populate Skerne's interactive 7-area architecture sculpture.

export const SKERNE_MAP_PARTS = [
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

export type SkerneMapPartId = (typeof SKERNE_MAP_PARTS)[number];

/** True when a plan contains every part represented on Skerne's architecture sculpture. */
export function hasSkerneMap(partIds: readonly string[]): boolean {
  const set = new Set(partIds);
  return SKERNE_MAP_PARTS.every((id) => set.has(id));
}
