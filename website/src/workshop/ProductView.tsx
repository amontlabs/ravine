// Product view: live interactive particle sculpture mapped 1-to-1 to the 6 high-level
// capability areas, with status lenses, search, inline threads, and community proposals.
import { useCallback, useEffect, useRef, useState } from 'react';
import { DotMeter } from './DotMeter';
import { featureBadge, featurePip, pillarForPart, pillarHighlights, relativeTime } from './plan';
import type { PillarGroup, Plan, ProposalKind, Row } from './plan';
import type { FeatureLens } from './routes';
import { SculptureMap } from './SculptureMap';
import { CodeName } from './RichText';
import { Thread } from './Thread';
import type { PendingProposal, Workshop } from './useWorkshop';
import { UpMark } from './UpMark';

function sortFeatures(rows: Row[]): Row[] {
  const rank = (row: Row) => {
    if (row.status === 'built') return 0;
    if (row.status === 'building') return 1;
    return 2;
  };
  return [...rows].sort((a, b) => rank(a) - rank(b) || (a.n ?? 0) - (b.n ?? 0));
}

function matchesSearch(row: Row, needle: string, partTitle: string, pillarTitle: string): boolean {
  return row.name.toLowerCase().includes(needle)
    || (row.what?.toLowerCase().includes(needle) ?? false)
    || row.id.toLowerCase().includes(needle)
    || partTitle.toLowerCase().includes(needle)
    || pillarTitle.toLowerCase().includes(needle)
    || (row.author?.toLowerCase().includes(needle) ?? false);
}

export function ProductView({
  plan,
  areaId,
  lens,
  search,
  openRows,
  onSelectArea,
  onOpenFeature,
  onLens,
  onSearch,
  onToggleRow,
  onOpenTechnical,
  onOpenPropose,
  workshop,
  returnHash,
}: {
  plan: Plan;
  areaId: string | null;
  lens: FeatureLens;
  search: string;
  openRows: ReadonlySet<string>;
  onSelectArea: (areaId: string | null) => void;
  onOpenFeature: (areaId: string, rowKey: string) => void;
  onLens: (lens: FeatureLens) => void;
  onSearch: (q: string) => void;
  onToggleRow: (key: string) => void;
  onOpenTechnical: () => void;
  onOpenPropose: (kind: ProposalKind) => void;
  workshop: Workshop;
  returnHash: string;
}) {
  const [hoveredArea, setHoveredArea] = useState<string | null>(null);
  const leaveTimerRef = useRef<number | null>(null);

  // Brief grace window when leaving a zone/tab/cell so sliding across a 1px hairline seam never flickers through null.
  const handleHoverArea = useCallback((next: string | null, immediate = false) => {
    if (leaveTimerRef.current !== null) {
      window.clearTimeout(leaveTimerRef.current);
      leaveTimerRef.current = null;
    }
    if (next !== null || immediate) {
      setHoveredArea(next);
      return;
    }
    leaveTimerRef.current = window.setTimeout(() => {
      leaveTimerRef.current = null;
      setHoveredArea(null);
    }, 65);
  }, []);

  useEffect(() => () => {
    if (leaveTimerRef.current !== null) window.clearTimeout(leaveTimerRef.current);
  }, []);

  const trimmed = search.trim();
  const needle = trimmed.toLowerCase();
  const pendingProps = workshop.proposalsSending.filter((p) => p.kind === 'suggestion');
  const proposalCount = plan.featureProposals.length + pendingProps.length;
  const activePillar: PillarGroup | null = areaId ? plan.pillars.find((p) => p.id === areaId) ?? null : null;

  const searchMatches: Row[] = needle
    ? [
        ...sortFeatures(plan.activeFeatures).filter((f) => {
          const partTitle = f.part ? plan.partById.get(f.part)?.part.title ?? '' : '';
          const pilTitle = pillarForPart(plan, f.part)?.title ?? '';
          return matchesSearch(f, needle, partTitle, pilTitle);
        }),
        ...plan.featureProposals.filter((p) => matchesSearch(p, needle, '', '')),
      ]
    : [];

  let headTitle = 'Capabilities';
  let headSub = `${plan.pillars.length} ${plan.pillars.length === 1 ? 'area' : 'areas'}`;
  if (needle) {
    headTitle = `Search “${trimmed}”`;
    headSub = `${searchMatches.length} ${searchMatches.length === 1 ? 'match' : 'matches'}`;
  } else if (activePillar) {
    headTitle = 'Focused area';
    headSub = `${activePillar.num} · ${activePillar.built} / ${activePillar.total} built`;
  } else if (lens === 'built') {
    headTitle = 'Built in main';
    headSub = `${plan.builtFeatures.length} / ${plan.activeFeatures.length} built`;
  } else if (lens === 'proposed') {
    headTitle = 'Proposed by people';
    headSub = `${proposalCount} open on GitHub`;
  }

  const showProposalsBand = !needle && lens !== 'proposed' && lens !== 'built';

  return (
    <div className="ws-product">
      {plan.hasMap ? (
        <SculptureMap
          plan={plan}
          selectedArea={areaId}
          hoveredArea={hoveredArea}
          lens={lens}
          onSelectArea={(next) => {
            onSearch('');
            onSelectArea(next);
          }}
          onHoverArea={handleHoverArea}
          onOpenFeature={onOpenFeature}
        />
      ) : null}

      <section className="ws-band joint" aria-label="Capabilities">
        <div className="ws-band-head">
          <div className="ws-band-head-left">
            <h2 className="ws-band-title">{headTitle}</h2>
            <span className="ws-band-sub">{headSub}</span>
          </div>
          <div className="ws-lens-controls">
            <div className="ws-pills cal-track" role="group" aria-label="Capability lens">
              <span className="cal-bar" aria-hidden="true" />
              <button
                type="button"
                className="ws-lens-btn"
                aria-pressed={!activePillar && !needle && lens === 'all'}
                onClick={() => { onSearch(''); onLens('all'); }}
              >
                All <span className={`ws-count${plan.activeFeatures.length ? '' : ' is-zero'}`}>{plan.activeFeatures.length}</span>
              </button>
              <button
                type="button"
                className="ws-lens-btn"
                aria-pressed={!activePillar && !needle && lens === 'built'}
                onClick={() => { onSearch(''); onLens('built'); }}
              >
                Built <span className={`ws-count${plan.builtFeatures.length ? '' : ' is-zero'}`}>{plan.builtFeatures.length}</span>
              </button>
              <button
                type="button"
                className="ws-lens-btn"
                aria-pressed={!activePillar && !needle && lens === 'proposed'}
                onClick={() => { onSearch(''); onLens('proposed'); }}
              >
                Proposed <span className={`ws-count${proposalCount ? '' : ' is-zero'}`}>{proposalCount}</span>
              </button>
            </div>
            <label className="ws-search">
              <input
                type="search"
                className="ws-search-in"
                placeholder="Search features"
                aria-label="Search features"
                data-slash-focus
                value={search}
                onChange={(event) => onSearch(event.target.value)}
              />
              <kbd className="ws-keycap" aria-hidden="true">/</kbd>
            </label>
          </div>
        </div>

        {needle ? (
          <>
            {searchMatches.length > 0 ? (
              <FeatureRowList
                rows={searchMatches}
                plan={plan}
                openRows={openRows}
                onToggleRow={onToggleRow}
                onSelectArea={(id) => { onSearch(''); onSelectArea(id); }}
                workshop={workshop}
                returnHash={returnHash}
              />
            ) : (
              <div className="ws-empty-bar">
                <span>No features match “{trimmed}”.</span>
                <button type="button" className="ws-btn-soft" onClick={() => onSearch('')}>
                  Clear search
                </button>
              </div>
            )}
          </>
        ) : activePillar ? (
          <div key={activePillar.id} className="ws-view-enter">
            <div className="ws-focus-head">
              <div>
                <div className="ws-focus-kicker">
                  <button type="button" className="ws-link-accent" onClick={() => onSelectArea(null)}>
                    ← All {plan.pillars.length} areas
                  </button>
                  <span aria-hidden="true">·</span>
                  <span>{activePillar.num}</span>
                  <span aria-hidden="true">·</span>
                  <span>{activePillar.built} / {activePillar.total} built</span>
                </div>
                <h3 className="ws-focus-title">{activePillar.title}</h3>
                <p className="ws-focus-desc">{activePillar.desc}</p>
                <div className="ws-focus-meter">
                  <DotMeter
                    rows={activePillar.features}
                    label={`${activePillar.built} of ${activePillar.total} built`}
                    onOpen={(row) => onOpenFeature(activePillar.id, row.key)}
                  />
                </div>
              </div>
              <div className="ws-focus-right">
                {activePillar.guarantees > 0 ? (
                  <button type="button" className="ws-btn-soft" onClick={onOpenTechnical}>
                    {activePillar.validatedGuarantees} / {activePillar.guarantees} guarantees →
                  </button>
                ) : null}
              </div>
            </div>
            <FeatureRowList
              rows={sortFeatures(activePillar.features)}
              plan={plan}
              openRows={openRows}
              onToggleRow={onToggleRow}
              onSelectArea={onSelectArea}
              workshop={workshop}
              returnHash={returnHash}
              hideAreaLink
            />
          </div>
        ) : lens === 'built' ? (
          plan.builtFeatures.length > 0 ? (
            <FeatureRowList
              rows={sortFeatures(plan.builtFeatures)}
              plan={plan}
              openRows={openRows}
              onToggleRow={onToggleRow}
              onSelectArea={onSelectArea}
              workshop={workshop}
              returnHash={returnHash}
            />
          ) : (
            <p className="ws-empty">No features are marked built yet.</p>
          )
        ) : lens === 'proposed' ? (
          <ProposalsList
            pending={pendingProps}
            rows={plan.featureProposals}
            openRows={openRows}
            onToggleRow={onToggleRow}
            workshop={workshop}
            returnHash={returnHash}
            emptyText="No feature proposals yet. Open + Propose above to start a thread on GitHub."
          />
        ) : plan.pillars.length > 0 ? (
          <div className="ws-pillar-grid">
            {plan.pillars.map((pil) => {
              const highlights = pillarHighlights(pil);
              const partNames = pil.parts
                .map((id) => plan.partById.get(id)?.part.title)
                .filter((title): title is string => Boolean(title))
                .join(' · ');
              return (
                <article
                  key={pil.id}
                  className={`ws-pillar-cell lit-edge${hoveredArea === pil.id ? ' is-hovered' : ''}`}
                  data-area={pil.id}
                  data-part={pil.parts[0]}
                  onMouseEnter={() => handleHoverArea(pil.id, true)}
                  onMouseLeave={() => handleHoverArea(null, false)}
                >
                  <div className="ws-pc-hd">
                    <span className="ws-pc-num">{pil.num}</span>
                    <h3 className="ws-pc-title">{pil.title}</h3>
                    <span className={`ws-counter${pil.built > 0 ? ' is-hot' : ''}`} title={`${pil.built} of ${pil.total} built`}>
                      <b>{String(pil.built).padStart(2, '0')}</b>
                      <span>/{pil.total}</span>
                    </span>
                  </div>
                  <p className="ws-pc-desc">{pil.desc}</p>
                  <div className="ws-pc-meter">
                    <DotMeter
                      rows={pil.features}
                      label={`${pil.title}: ${pil.built} of ${pil.total} built`}
                      onOpen={(row) => onOpenFeature(pil.id, row.key)}
                    />
                  </div>
                  <div className="ws-pc-list">
                    {highlights.map((feat) => {
                      const votes = workshop.voteCountOf(feat);
                      return (
                        <button
                          key={feat.id}
                          type="button"
                          className="ws-feat-mini"
                          onClick={() => onOpenFeature(pil.id, feat.key)}
                        >
                          <i className={`ws-pip ${featurePip(feat)}`} title={featureBadge(feat)} />
                          <span className="ws-feat-mini-name"><CodeName text={feat.name} /></span>
                          <span className="ws-feat-mini-tag">
                            {votes ? <><UpMark />{votes}</> : ''}
                          </span>
                        </button>
                      );
                    })}
                  </div>
                  <div className="ws-pc-foot">
                    {plan.hasMap && pil.validatedGuarantees > 0 ? (
                      <span className="ws-verified">
                        <i className="ws-dot is-ok" aria-hidden="true" />
                        {pil.validatedGuarantees} / {pil.guarantees} verified
                      </span>
                    ) : (
                      <span className="ws-pc-parts">
                        {plan.hasMap && pil.guarantees > 0 ? `0 / ${pil.guarantees} verified` : partNames}
                      </span>
                    )}
                    <button type="button" className="ws-link-accent" onClick={() => onSelectArea(pil.id)}>
                      Inspect {pil.total} →
                    </button>
                  </div>
                </article>
              );
            })}
          </div>
        ) : (
          <p className="ws-empty">No capabilities in this plan yet.</p>
        )}
      </section>

      {showProposalsBand ? (
        <section className="ws-band joint" aria-label="Proposed by people">
          <div className="ws-band-head">
            <div className="ws-band-head-left">
              <h2 className="ws-band-title">Proposed by people</h2>
              <span className="ws-band-sub">{proposalCount} open on GitHub</span>
            </div>
            <button type="button" className="ws-btn-soft" onClick={() => onOpenPropose('suggestion')}>
              + Propose a feature
            </button>
          </div>
          <ProposalsList
            pending={pendingProps}
            rows={plan.featureProposals}
            openRows={openRows}
            onToggleRow={onToggleRow}
            workshop={workshop}
            returnHash={returnHash}
            emptyText="No feature proposals yet. Open one above to start a thread on GitHub."
          />
        </section>
      ) : null}
    </div>
  );
}

function FeatureRowList({
  rows,
  plan,
  openRows,
  onToggleRow,
  onSelectArea,
  workshop,
  returnHash,
  hideAreaLink = false,
}: {
  rows: Row[];
  plan: Plan;
  openRows: ReadonlySet<string>;
  onToggleRow: (key: string) => void;
  onSelectArea: (areaId: string) => void;
  workshop: Workshop;
  returnHash: string;
  hideAreaLink?: boolean;
}) {
  return (
    <ul className="ws-rows">
      {rows.map((row) => {
        const isOpen = openRows.has(row.key);
        const votes = workshop.voteCountOf(row);
        const partTitle = row.part ? plan.partById.get(row.part)?.part.title ?? row.part : null;
        const pillar = pillarForPart(plan, row.part);
        const isProposal = row.kind !== 'entry';
        return (
          <li key={row.key} id={row.key} className={`ws-row-item${isOpen ? ' is-open' : ''}`}>
            <button
              type="button"
              className="ws-row-btn"
              aria-expanded={isOpen}
              onClick={() => onToggleRow(row.key)}
            >
              <i className={`ws-pip ${isProposal ? 'open' : featurePip(row)}`} />
              <span className="ws-dline">
                <b><CodeName text={row.name} /></b>
                {isProposal && row.author
                  ? <span> — by {row.author}</span>
                  : partTitle
                    ? <span> — {partTitle}</span>
                    : null}
              </span>
              <span className="ws-row-end">
                {votes ? <span className="ws-hint ws-votes"><UpMark />{votes}</span> : null}
                {isProposal || row.status !== 'built' ? (
                  <span className={`ws-tag${isProposal ? ' is-open' : ''}`}>
                    {isProposal ? 'Proposed' : featureBadge(row)}
                  </span>
                ) : null}
                <Chevron />
              </span>
            </button>
            {isOpen ? (
              <div className="ws-row-panel">
                {row.what ? <p className="ws-row-what">{row.what}</p> : null}
                <div className="ws-row-meta">
                  {!hideAreaLink && pillar ? (
                    <button type="button" className="ws-inline-link" onClick={() => onSelectArea(pillar.id)}>
                      {pillar.num} {pillar.short} →
                    </button>
                  ) : partTitle ? (
                    <span>{partTitle}</span>
                  ) : null}
                  {row.status === 'built' && row.built ? <span>Built {row.built}</span> : null}
                  {row.author ? <span>Proposed by {row.author}{row.date ? ` · ${relativeTime(row.date)}` : ''}</span> : null}
                </div>
                <Thread
                  row={row}
                  workshop={workshop}
                  returnHash={returnHash}
                  placeholder={isProposal ? 'Add a comment on this proposal…' : 'Add a comment on this feature…'}
                  showPlanLink={!isProposal}
                />
              </div>
            ) : null}
          </li>
        );
      })}
    </ul>
  );
}

export function ProposalsList({
  pending,
  rows,
  openRows,
  onToggleRow,
  workshop,
  returnHash,
  emptyText,
}: {
  pending: PendingProposal[];
  rows: Row[];
  openRows: ReadonlySet<string>;
  onToggleRow: (key: string) => void;
  workshop: Workshop;
  returnHash: string;
  emptyText: string;
}) {
  if (pending.length === 0 && rows.length === 0) {
    return <p className="ws-empty">{emptyText}</p>;
  }
  return (
    <ul className="ws-rows">
      {pending.map((item) => (
        <li key={`sending-${item.id}`} className="ws-row-item is-sending">
          <div className="ws-row-btn">
            <i className="ws-pip open" />
            <span className="ws-dline">
              <b>{item.title}</b> <span>— by {item.author}</span>
            </span>
            <span className="ws-tag is-open">Sending…</span>
          </div>
        </li>
      ))}
      {rows.map((row) => {
        const isOpen = openRows.has(row.key);
        const votes = workshop.voteCountOf(row);
        return (
          <li key={row.key} id={row.key} className={`ws-row-item${isOpen ? ' is-open' : ''}`}>
            <button
              type="button"
              className="ws-row-btn"
              aria-expanded={isOpen}
              onClick={() => onToggleRow(row.key)}
            >
              <i className={`ws-pip ${row.status === 'built' ? 'built' : 'open'}`} />
              <span className="ws-dline">
                <b><CodeName text={row.name} /></b>
                {row.author ? <span> — by {row.author}{row.date ? ` · ${relativeTime(row.date)}` : ''}</span> : null}
              </span>
              <span className="ws-row-end">
                {votes ? <span className="ws-hint ws-votes"><UpMark />{votes}</span> : null}
                {row.comments ? (
                  <span className="ws-hint ws-votes">
                    <CommentMark />
                    {row.comments}
                  </span>
                ) : null}
                <span className={`ws-tag${row.status === 'built' ? ' is-built' : ' is-open'}`}>
                  {row.status === 'built' ? 'Built' : row.status === 'dropped' ? 'Declined' : 'Proposed'}
                </span>
                <Chevron />
              </span>
            </button>
            {isOpen ? (
              <div className="ws-row-panel">
                <Thread
                  row={row}
                  workshop={workshop}
                  returnHash={returnHash}
                  placeholder="Add a comment on this proposal…"
                />
              </div>
            ) : null}
          </li>
        );
      })}
    </ul>
  );
}

/** The disclosure mark at the end of an expandable row; it turns when the row opens. */
export function Chevron() {
  return (
    <svg className="ws-chev" viewBox="0 0 12 12" aria-hidden="true">
      <path d="M4.25 2.5 7.75 6l-3.5 3.5" />
    </svg>
  );
}

function CommentMark() {
  return (
    <svg className="ws-cm" viewBox="0 0 12 12" fill="none" stroke="currentColor" strokeWidth="1.35" strokeLinecap="round" strokeLinejoin="round" aria-hidden="true">
      <path d="M2 2.5h8a1 1 0 0 1 1 1v4.8a1 1 0 0 1-1 1H5.5L3 11V9.3H2a1 1 0 0 1-1-1V3.5a1 1 0 0 1 1-1Z" />
    </svg>
  );
}
