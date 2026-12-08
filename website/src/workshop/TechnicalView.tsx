// Technical view: two clean hairline bands matching the home page's architecture:
// 1) Guarantees ledger (Validated / Not yet / All) with direct GitHub code links
// 2) Curated Decisions & technical proposals (Open / Decided / Proposed + full search)
import { useState } from 'react';
import { repoAddress } from '../../../tools/workshop/model/index.js';
import {
  allOpenDecisionsOf,
  decidedHighlightsOf,
  formatCheckMethod,
  openDecisionsOf,
  pillarForPart,
} from './plan';
import type { Guarantee, Plan, ProposalKind, Row } from './plan';
import type { DecisionFilter } from './routes';
import { Chevron, ProposalsList } from './ProductView';
import { Thread } from './Thread';
import type { Workshop } from './useWorkshop';
import { UpMark } from './UpMark';

export type GuaranteeFilter = 'validated' | 'unvalidated' | 'all';

function fileLabel(path: string): string {
  const parts = path.split('/');
  return parts[parts.length - 1] ?? path;
}

function decisionMatches(row: Row, needle: string, partTitle: string): boolean {
  return (row.headline?.toLowerCase().includes(needle) ?? false)
    || (row.summary?.toLowerCase().includes(needle) ?? false)
    || row.name.toLowerCase().includes(needle)
    || (row.what?.toLowerCase().includes(needle) ?? false)
    || row.id.toLowerCase().includes(needle)
    || partTitle.toLowerCase().includes(needle);
}

export function TechnicalView({
  plan,
  guarFilter,
  decFilter,
  search,
  openRows,
  onGuarFilter,
  onDecFilter,
  onSearch,
  onToggleRow,
  onOpenAreaForPart,
  onOpenPropose,
  workshop,
  returnHash,
}: {
  plan: Plan;
  guarFilter: GuaranteeFilter;
  decFilter: DecisionFilter;
  search: string;
  openRows: ReadonlySet<string>;
  onGuarFilter: (filter: GuaranteeFilter) => void;
  onDecFilter: (filter: DecisionFilter) => void;
  onSearch: (q: string) => void;
  onToggleRow: (key: string) => void;
  onOpenAreaForPart: (partId: string) => void;
  onOpenPropose: (kind: ProposalKind) => void;
  workshop: Workshop;
  returnHash: string;
}) {
  const [showAllOpen, setShowAllOpen] = useState(false);
  const [showAllDecided, setShowAllDecided] = useState(false);

  const repo = workshop.live.state?.repo ?? 'amontlabs/ravine';
  const repoUrl = repoAddress(repo);

  const visibleGuarantees: Guarantee[] = plan.guarantees.filter((g) => {
    if (guarFilter === 'validated') return g.at.length > 0;
    if (guarFilter === 'unvalidated') return g.at.length === 0;
    return true;
  });
  const unvalidatedCount = plan.guarantees.length - plan.validatedCount;
  const count = (n: number) => <span className={`ws-count${n ? '' : ' is-zero'}`}>({n})</span>;

  const curatedOpen = openDecisionsOf(plan);
  const allOpen = allOpenDecisionsOf(plan);
  const decidedHighlights = decidedHighlightsOf(plan);
  const activeDecisions = plan.decisions.filter((d) => d.status !== 'dropped' && d.status !== 'replaced');
  const allDecided = activeDecisions.filter((d) => d.status === 'decided' || d.status === 'built');
  const pendingTech = workshop.proposalsSending.filter((p) => p.kind === 'technical');
  const techProposalCount = plan.technicalProposals.length + pendingTech.length;

  const trimmed = search.trim();
  const needle = trimmed.toLowerCase();

  let shownDecisions: Row[] = [];
  if (needle) {
    shownDecisions = activeDecisions.filter((d) =>
      decisionMatches(d, needle, d.part ? plan.partById.get(d.part)?.part.title ?? '' : ''),
    );
  } else if (decFilter === 'open') {
    shownDecisions = showAllOpen ? allOpen : curatedOpen;
  } else if (decFilter === 'decided') {
    shownDecisions = showAllDecided ? allDecided : decidedHighlights;
  }

  // Ensure any deep-linked decision open in openRows stays visible even if outside curated highlights.
  if (!needle && decFilter !== 'proposed') {
    const shownKeys = new Set(shownDecisions.map((d) => d.key));
    for (const key of openRows) {
      if (shownKeys.has(key)) continue;
      const found = plan.decisions.find((d) => d.key === key);
      if (found) shownDecisions = [found, ...shownDecisions];
    }
  }

  return (
    <div className="ws-technical">
      {/* Band 1: Properties Ledger */}
      <section className="ws-band joint" aria-label="Properties">
        <div className="ws-band-head">
          <div className="ws-band-head-left">
            <h2 className="ws-band-title">Properties</h2>
            <div className="ws-bar-mini">
              <span className="ws-counter is-ok">
                <b>{plan.validatedCount}</b>
                <span>/{plan.guarantees.length}</span>
              </span>
              <span>checked</span>
              <span className="ws-meter" role="img" aria-label={`${plan.validatedCount} of ${plan.guarantees.length} properties checked`}>
                {[...plan.guarantees]
                  .sort((a, b) => Number(b.at.length > 0) - Number(a.at.length > 0))
                  .map((g) => (
                    <i key={g.id} className={`ws-mdot ${g.at.length > 0 ? 'is-ok' : 'is-plan'}`} />
                  ))}
              </span>
            </div>
          </div>
          <div className="ws-seg cal-track" role="group" aria-label="Filter properties">
            <span className="cal-bar" aria-hidden="true" />
            <button type="button" aria-pressed={guarFilter === 'validated'} onClick={() => onGuarFilter('validated')}>
              Checked {count(plan.validatedCount)}
            </button>
            <button type="button" aria-pressed={guarFilter === 'unvalidated'} onClick={() => onGuarFilter('unvalidated')}>
              Not yet {count(unvalidatedCount)}
            </button>
            <button type="button" aria-pressed={guarFilter === 'all'} onClick={() => onGuarFilter('all')}>
              All {count(plan.guarantees.length)}
            </button>
          </div>
        </div>

        {visibleGuarantees.length > 0 ? (
          <ul className="ws-ledger">
            {visibleGuarantees.map((g) => {
              const ok = g.at.length > 0;
              const partTitle = g.part ? plan.partById.get(g.part)?.part.title ?? g.part : 'Whole product';
              const method = formatCheckMethod(g.check);
              return (
                <li key={g.id} className={`ws-lrow${ok ? '' : ' is-unval'}`}>
                  <span className={`ws-chk ${ok ? 'is-ok' : 'is-no'}`} role="img" aria-label={ok ? 'Checked' : 'Not yet checked'}>
                    {ok ? (
                      <svg viewBox="0 0 16 16" aria-hidden="true"><path d="M3.5 8.4 6.6 11.4 12.6 4.6" /></svg>
                    ) : (
                      <svg viewBox="0 0 16 16" aria-hidden="true"><circle cx="8" cy="8" r="4.6" /></svg>
                    )}
                  </span>
                  <span className="ws-ltext">{g.says}</span>
                  <span className="ws-lmethod" title={method}>{method}</span>
                  <span className="ws-levidence">
                    {ok ? (
                      g.at.map((path) => (
                        <a
                          key={path}
                          className="ws-code-pill"
                          href={`${repoUrl}/blob/main/${path}`}
                          target="_blank"
                          rel="noopener noreferrer"
                          title={path}
                        >
                          {fileLabel(path)} ↗
                        </a>
                      ))
                    ) : (
                      <span className="ws-lpart">{partTitle}</span>
                    )}
                  </span>
                </li>
              );
            })}
          </ul>
        ) : (
          <p className="ws-empty">
            {guarFilter === 'validated' ? 'No properties checked in code yet.' : 'No properties in this list.'}
          </p>
        )}
      </section>

      {/* Band 2: Decisions & Technical Proposals */}
      <section className="ws-band joint" aria-label="Decisions and technical proposals">
        <div className="ws-band-head">
          <div className="ws-band-head-left">
            <h2 className="ws-band-title">Decisions</h2>
            <span className="ws-band-sub">
              {needle
                ? `${shownDecisions.length} ${shownDecisions.length === 1 ? 'match' : 'matches'} of ${activeDecisions.length}`
                : `${activeDecisions.length} decisions · search finds every one`}
            </span>
          </div>
          <div className="ws-lens-controls">
            <div className="ws-pills cal-track" role="group" aria-label="Filter decisions">
              <span className="cal-bar" aria-hidden="true" />
              <button
                type="button"
                className="ws-lens-btn"
                aria-pressed={!needle && decFilter === 'open'}
                onClick={() => { onSearch(''); onDecFilter('open'); }}
              >
                Open {count(allOpen.length)}
              </button>
              <button
                type="button"
                className="ws-lens-btn"
                aria-pressed={!needle && decFilter === 'decided'}
                onClick={() => { onSearch(''); onDecFilter('decided'); }}
              >
                Decided {count(allDecided.length)}
              </button>
              <button
                type="button"
                className="ws-lens-btn"
                aria-pressed={!needle && decFilter === 'proposed'}
                onClick={() => { onSearch(''); onDecFilter('proposed'); }}
              >
                Proposed {count(techProposalCount)}
              </button>
            </div>
            <label className="ws-search">
              <input
                type="search"
                className="ws-search-in"
                placeholder={`Search all ${activeDecisions.length}`}
                aria-label="Search all technical decisions"
                data-slash-focus
                value={search}
                onChange={(event) => onSearch(event.target.value)}
              />
              <kbd className="ws-keycap" aria-hidden="true">/</kbd>
            </label>
          </div>
        </div>

        {!needle && decFilter === 'proposed' ? (
          <>
            <ProposalsList
              pending={pendingTech}
              rows={plan.technicalProposals}
              openRows={openRows}
              onToggleRow={onToggleRow}
              workshop={workshop}
              returnHash={returnHash}
              emptyText="No technical proposals yet. Propose an architecture question or property below."
            />
            <div className="ws-list-foot">
              <span>Tracked as public GitHub issues</span>
              <button type="button" className="ws-link-accent" onClick={() => onOpenPropose('technical')}>
                + Propose technical idea
              </button>
            </div>
          </>
        ) : shownDecisions.length > 0 ? (
          <>
            <ul className="ws-rows">
              {shownDecisions.map((row) => {
                const isOpen = openRows.has(row.key);
                const votes = workshop.voteCountOf(row);
                const partTitle = row.part ? plan.partById.get(row.part)?.part.title ?? row.part : 'Whole product';
                const pillar = pillarForPart(plan, row.part);
                const isDecided = row.status === 'decided' || row.status === 'built';
                return (
                  <li key={row.key} id={row.key} className={`ws-row-item${isOpen ? ' is-open' : ''}`}>
                    <button
                      type="button"
                      className="ws-row-btn"
                      aria-expanded={isOpen}
                      onClick={() => onToggleRow(row.key)}
                    >
                      <i className={`ws-pip ${isDecided ? 'decided' : 'open'}`} />
                      <span className="ws-dline">
                        <b>{row.headline ?? row.name}</b>
                        {row.summary ? <span> — {row.summary}</span> : null}
                      </span>
                      <span className="ws-row-end">
                        <span className="sr-only">{isDecided ? 'Decided' : 'Open'}</span>
                        {votes ? <span className="ws-hint ws-votes"><UpMark />{votes}</span> : null}
                        <Chevron />
                      </span>
                    </button>
                    {isOpen ? (
                      <div className="ws-row-panel">
                        <p className="ws-dec-asks">{row.name}</p>
                        {row.what ? <p className="ws-row-what">{row.what}</p> : null}
                        <div className="ws-row-meta">
                          {row.part && pillar ? (
                            <button type="button" className="ws-inline-link" onClick={() => onOpenAreaForPart(row.part!)}>
                              {pillar.num} {pillar.short} ({partTitle}) →
                            </button>
                          ) : (
                            <span>{partTitle}</span>
                          )}
                          {row.by === 'agents' ? (
                            <span title="Internal engineering practice (non-user-facing, reviewed by a judge agent and verified by checks)">
                              Engine practice · agent-decided
                            </span>
                          ) : null}
                        </div>
                        <Thread
                          row={row}
                          workshop={workshop}
                          returnHash={returnHash}
                          placeholder="Weigh in on this decision…"
                          showPlanLink
                        />
                      </div>
                    ) : null}
                  </li>
                );
              })}
            </ul>
            {!needle && decFilter === 'open' && allOpen.length > curatedOpen.length ? (
              <div className="ws-list-foot">
                <span>
                  {showAllOpen
                    ? `Showing all ${allOpen.length} open decisions`
                    : `Showing ${curatedOpen.length} highlighted of ${allOpen.length} open · search finds all ${activeDecisions.length}`}
                </span>
                <button
                  type="button"
                  className="ws-link-accent"
                  onClick={() => setShowAllOpen((cur) => !cur)}
                >
                  {showAllOpen ? `Show highlighted ${curatedOpen.length}` : `Show all ${allOpen.length}`}
                </button>
              </div>
            ) : !needle && decFilter === 'decided' ? (
              <div className="ws-list-foot">
                <span>
                  {showAllDecided
                    ? `Showing all ${allDecided.length} decided entries`
                    : `Showing ${decidedHighlights.length} highlighted of ${allDecided.length} decided · search finds all ${activeDecisions.length}`}
                </span>
                {allDecided.length > decidedHighlights.length ? (
                  <button
                    type="button"
                    className="ws-link-accent"
                    onClick={() => setShowAllDecided((cur) => !cur)}
                  >
                    {showAllDecided ? `Show highlighted ${decidedHighlights.length}` : `Show all ${allDecided.length}`}
                  </button>
                ) : (
                  <button type="button" className="ws-link-accent" onClick={() => onOpenPropose('technical')}>
                    + Propose technical idea
                  </button>
                )}
              </div>
            ) : null}
          </>
        ) : (
          <p className="ws-empty">
            {needle ? `No decisions match “${trimmed}”.` : 'No decisions in this filter.'}
          </p>
        )}
      </section>
    </div>
  );
}
