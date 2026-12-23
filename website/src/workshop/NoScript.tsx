// What a reader without JavaScript gets under the Workshop: every part's features, guarantees,
// and decisions as a plain list inside <noscript>.
import { buildPlan, featureBadge } from './plan';
import type { BuildData, Row } from './plan';
import { CodeName } from './RichText';

export const NOSCRIPT_LINE = 'Searching, reading notes, and choosing a color theme need JavaScript.';

function plainStatus(row: Row): string {
  if (row.of === 'feature') return featureBadge(row);
  return row.status === 'decided' ? 'Decided' : row.status === 'undecided' ? 'Open' : row.status;
}

export function NoScript({ data }: { data: BuildData }) {
  const plan = buildPlan(data);
  const wholeDecisions = plan.decisions.filter((d) => d.part === null && d.status !== 'dropped' && d.status !== 'replaced');
  return (
    <div className="ws-noscript">
      <p className="ws-quiet">{NOSCRIPT_LINE}</p>
      {plan.parts.map((group) => (
        <section key={group.part.id} data-part={group.part.id}>
          <h2>{group.part.title}</h2>
          {group.part.line ? <p>{group.part.line}</p> : null}
          {group.features.length ? (
            <div>
              <h3>Features</h3>
              <ul className="ws-noscript-rows">
                {group.features.map((row) => (
                  <li key={row.key}>
                    <code>{row.id}</code>{' '}<CodeName text={row.name} />{' '}<span className="ws-noscript-state">{plainStatus(row)}</span>
                  </li>
                ))}
              </ul>
            </div>
          ) : null}
          {group.decisions.length ? (
            <div>
              <h3>Decisions</h3>
              <ul className="ws-noscript-rows">
                {group.decisions.map((row) => (
                  <li key={row.key}>
                    <code>{row.id}</code>{' '}<CodeName text={row.name} />{' '}<span className="ws-noscript-state">{plainStatus(row)}</span>
                  </li>
                ))}
              </ul>
            </div>
          ) : null}
        </section>
      ))}
      {wholeDecisions.length ? (
        <section data-part="product">
          <h2>Whole product decisions</h2>
          <ul className="ws-noscript-rows">
            {wholeDecisions.map((row) => (
              <li key={row.key}>
                <code>{row.id}</code>{' '}<CodeName text={row.name} />{' '}<span className="ws-noscript-state">{plainStatus(row)}</span>
              </li>
            ))}
          </ul>
        </section>
      ) : null}
      {plan.guarantees.length ? (
        <section data-part="properties">
          <h2>Properties</h2>
          <ul className="ws-noscript-rows">
            {plan.guarantees.map((g) => (
              <li key={g.id}>
                <code>{g.id}</code>{' '}<CodeName text={g.says} />{' '}<span className="ws-noscript-state">{g.at.length ? 'Checked' : 'Not yet checked'}</span>
              </li>
            ))}
          </ul>
        </section>
      ) : null}
    </div>
  );
}
