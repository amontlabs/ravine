// The capability meter: one 3px dot per feature on a 4px pitch, built first. Solid ink is built,
// half-filled Clay is being built, a hollow ring is planned. Each dot names its feature, and in an
// interactive meter a click opens that feature.
import { featureBadge, featurePip } from './plan';
import type { Row } from './plan';
import { plainName } from './RichText';

const RANK = { built: 0, building: 1, plan: 2 } as const;

export function meterOrder(rows: readonly Row[]): Row[] {
  return [...rows].sort((a, b) => RANK[featurePip(a)] - RANK[featurePip(b)] || (a.n ?? 0) - (b.n ?? 0));
}

export function DotMeter({
  rows,
  label,
  onOpen,
}: {
  rows: readonly Row[];
  label: string;
  /**
   * When given, each dot is a button that opens its feature. It is a pointer shortcut only, hidden from
   * the keyboard and screen readers: the feature list beside every meter is the path for them.
   */
  onOpen?: (row: Row) => void;
}) {
  const ordered = meterOrder(rows);
  return (
    <span className="ws-meter" role="img" aria-label={label}>
      {ordered.map((row) => {
        const state = featurePip(row);
        const tip = `${plainName(row.name)} · ${featureBadge(row)}`;
        return onOpen ? (
          <button
            key={row.key}
            type="button"
            tabIndex={-1}
            aria-hidden="true"
            className={`ws-mdot is-${state}`}
            title={tip}
            onClick={(event) => {
              event.stopPropagation();
              onOpen(row);
            }}
          />
        ) : (
          <i key={row.key} className={`ws-mdot is-${state}`} title={tip} data-feature={row.key} />
        );
      })}
    </span>
  );
}
