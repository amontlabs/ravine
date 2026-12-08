// Single-view Workshop body: interactive particle sculpture, 7 capability areas (orthogonal Area × Status),
// and Community proposals.
import { useCallback, useEffect, useRef, useState } from 'react';
import { loginUrl } from './api';
import { featureBadge, featurePip, pillarForPart, relativeTime } from './plan';
import type { PillarGroup, Plan, Row } from './plan';
import type { FeatureLens } from './routes';
import { SculptureMap } from './SculptureMap';
import { CodeName, RichText } from './RichText';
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
  active = true,
  onSelectArea,
  onLens,
  onSearch,
  onToggleRow,
  onOpenPropose,
  workshop,
  returnHash,
}: {
  plan: Plan;
  areaId: string | null;
  lens: FeatureLens;
  search: string;
  openRows: ReadonlySet<string>;
  active?: boolean;
  onSelectArea: (areaId: string | null) => void;
  onLens: (lens: FeatureLens) => void;
  onSearch: (q: string) => void;
  onToggleRow: (key: string) => void;
  onOpenPropose: () => void;
  workshop: Workshop;
  returnHash: string;
}) {
  const [hoveredArea, setHoveredArea] = useState<string | null>(null);
  const leaveTimerRef = useRef<number | null>(null);
  const mapWrapRef = useRef<HTMLDivElement | null>(null);
  const capBandRef = useRef<HTMLElement | null>(null);
  const areaStripRef = useRef<HTMLElement | null>(null);
  const activeChipRef = useRef<HTMLButtonElement | null>(null);
  const focusTitleRef = useRef<HTMLHeadingElement | null>(null);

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

  // Scroll ONLY the horizontal area strip container (never window.scrollY) so active chip stays visible on narrow screens.
  useEffect(() => {
    if (!areaId) return;
    const strip = areaStripRef.current;
    const chip = activeChipRef.current;
    if (!strip || !chip) return;
    const targetLeft = Math.max(0, chip.offsetLeft - (strip.clientWidth - chip.offsetWidth) / 2);
    strip.scrollLeft = targetLeft;
  }, [areaId]);

  // Bring the area heading into view cleanly on desktop & mobile, and keep keyboard focus grounded.
  const scrollAreaIntoView = useCallback((source: 'card' | 'map' | 'chip') => {
    if (typeof window === 'undefined') return;
    requestAnimationFrame(() => {
      const capEl = capBandRef.current;
      const focusEl = focusTitleRef.current;
      const mapEl = mapWrapRef.current;
      const header = document.querySelector<HTMLElement>('.site-header');
      const stickyBottom = (header?.offsetHeight ?? 48) + 8;
      const reduced = window.matchMedia?.('(prefers-reduced-motion: reduce)').matches;
      const instant = 'instant' as ScrollBehavior;
      const behavior: ScrollBehavior = reduced ? instant : 'smooth';
      const isPhone = window.innerWidth <= 640;

      if (source === 'card' || (source === 'map' && isPhone)) {
        if (capEl) {
          const capTop = capEl.getBoundingClientRect().top + window.scrollY;
          const target = Math.max(0, capTop - stickyBottom - 6);
          const dist = Math.abs(target - window.scrollY);
          window.scrollTo({ top: target, behavior: dist > 600 ? instant : behavior });
        }
        focusEl?.focus({ preventScroll: true });
      } else if (source === 'map' && mapEl && focusEl) {
        const focusRect = focusEl.getBoundingClientRect();
        if (focusRect.top < stickyBottom || focusRect.bottom > window.innerHeight - 60) {
          const mapTop = mapEl.getBoundingClientRect().top + window.scrollY;
          window.scrollTo({ top: Math.max(0, mapTop - stickyBottom - 8), behavior });
        }
      } else if (source === 'chip' && capEl) {
        const capRect = capEl.getBoundingClientRect();
        if (capRect.top < stickyBottom) {
          const capTop = capRect.top + window.scrollY;
          window.scrollTo({ top: Math.max(0, capTop - stickyBottom - 6), behavior });
        }
      }
    });
  }, []);

  const handleSelectArea = useCallback((next: string | null, fromMap = false) => {
    onSearch('');
    onSelectArea(next);
    if (next) scrollAreaIntoView(fromMap ? 'map' : 'card');
  }, [onSearch, onSelectArea, scrollAreaIntoView]);

  const handleSelectAreaFromChip = useCallback((next: string | null) => {
    onSearch('');
    onSelectArea(next);
    scrollAreaIntoView('chip');
    if (next === null) {
      requestAnimationFrame(() => focusTitleRef.current?.focus({ preventScroll: true }));
    }
  }, [onSearch, onSelectArea, scrollAreaIntoView]);

  const trimmed = search.trim();
  const needle = trimmed.toLowerCase();
  const pendingProps = workshop.proposalsSending.filter((p) => p.kind === 'suggestion');
  const proposalCount = plan.featureProposals.length + pendingProps.length;
  const activePillar: PillarGroup | null = areaId ? plan.pillars.find((p) => p.id === areaId) ?? null : null;

  const statusLens: 'all' | 'built' | 'planned' = lens === 'built' ? 'built' : lens === 'planned' ? 'planned' : 'all';

  const scopeFeatures = activePillar ? activePillar.features : plan.activeFeatures;
  const builtScope = scopeFeatures.filter((f) => f.status === 'built');
  const plannedScope = scopeFeatures.filter((f) => f.status !== 'built');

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
  if (needle) {
    headTitle = `Search “${trimmed}”`;
  } else if (activePillar) {
    headTitle = activePillar.title;
  } else if (statusLens === 'built') {
    headTitle = 'Built';
  } else if (statusLens === 'planned') {
    headTitle = 'Planned';
  }

  let headSub = `${plan.pillars.length} ${plan.pillars.length === 1 ? 'area' : 'areas'}`;
  if (needle) {
    headSub = `${searchMatches.length} ${searchMatches.length === 1 ? 'match' : 'matches'}`;
  } else if (activePillar) {
    headSub = `${activePillar.built} of ${activePillar.total} built`;
  } else if (statusLens === 'built') {
    headSub = `${builtScope.length} of ${plan.activeFeatures.length} features`;
  } else if (statusLens === 'planned') {
    headSub = `${plannedScope.length} of ${plan.activeFeatures.length} features`;
  }

  return (
    <div className="ws-product">
      {plan.hasMap ? (
        <div className="ws-map-wrap" ref={mapWrapRef}>
          <SculptureMap
            plan={plan}
            selectedArea={areaId}
            hoveredArea={hoveredArea}
            lens={statusLens}
            active={active}
            onSelectArea={handleSelectArea}
            onHoverArea={handleHoverArea}
          />
        </div>
      ) : null}

      <section ref={capBandRef} className="ws-band ws-cap-band" aria-label="Capabilities">
        {/* Single horizontal area bar when drilling into an area (replaces back button + wrapped 3-line jump strip) */}
        {activePillar && !needle && plan.pillars.length > 1 ? (
          <nav ref={areaStripRef} className="ws-area-strip" aria-label="Architecture areas">
            <button
              type="button"
              className="ws-area-chip"
              onClick={() => handleSelectAreaFromChip(null)}
            >
              All areas
            </button>
            {plan.pillars.map((pil) => {
              const isCurrent = pil.id === activePillar.id;
              return (
                <button
                  key={pil.id}
                  ref={isCurrent ? activeChipRef : undefined}
                  type="button"
                  className={`ws-area-chip${isCurrent ? ' is-active' : ''}`}
                  aria-current={isCurrent ? 'true' : undefined}
                  onMouseEnter={() => handleHoverArea(pil.id, true)}
                  onMouseLeave={() => handleHoverArea(null, false)}
                  onClick={() => handleSelectAreaFromChip(pil.id)}
                >
                  <span className="ws-jump-num">{pil.num}</span>
                  <span>{pil.short}</span>
                </button>
              );
            })}
          </nav>
        ) : null}

        <div className="ws-band-head">
          <div className={`ws-band-head-left${!activePillar && !needle ? ' ws-mob-sr' : ''}`}>
            <h2 className="ws-band-title" ref={focusTitleRef} tabIndex={-1}>{headTitle}</h2>
            <span className="ws-band-sub">{headSub}</span>
          </div>
          <div className="ws-lens-controls">
            <div className="ws-subtabs cal-track" role="group" aria-label="Capability lens">
              <span className="cal-bar" aria-hidden="true" />
              <button
                type="button"
                className="ws-lens-btn"
                aria-pressed={!needle && statusLens === 'all'}
                onClick={() => { onSearch(''); onLens('all'); }}
              >
                All <span className={`ws-count${scopeFeatures.length ? '' : ' is-zero'}`}>{scopeFeatures.length}</span>
              </button>
              <button
                type="button"
                className="ws-lens-btn"
                aria-pressed={!needle && statusLens === 'built'}
                onClick={() => { onSearch(''); onLens('built'); }}
              >
                Built <span className={`ws-count${builtScope.length ? '' : ' is-zero'}`}>{builtScope.length}</span>
              </button>
              <button
                type="button"
                className="ws-lens-btn"
                aria-pressed={!needle && statusLens === 'planned'}
                onClick={() => { onSearch(''); onLens('planned'); }}
              >
                Planned <span className={`ws-count${plannedScope.length ? '' : ' is-zero'}`}>{plannedScope.length}</span>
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
          searchMatches.length > 0 ? (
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
          )
        ) : activePillar ? (
          <div key={activePillar.id} className="ws-view-enter">
            <div className="ws-focus-intro">
              <p className="ws-focus-desc">{activePillar.desc}</p>
            </div>

            {statusLens === 'built' ? (
              builtScope.length > 0 ? (
                <FeatureRowList
                  rows={sortFeatures(builtScope)}
                  plan={plan}
                  openRows={openRows}
                  onToggleRow={onToggleRow}
                  onSelectArea={onSelectArea}
                  workshop={workshop}
                  returnHash={returnHash}
                  hideAreaLink
                  hideStatusTag
                />
              ) : (
                <p className="ws-empty">No features in {activePillar.title} are marked built yet.</p>
              )
            ) : statusLens === 'planned' ? (
              plannedScope.length > 0 ? (
                <FeatureRowList
                  rows={sortFeatures(plannedScope)}
                  plan={plan}
                  openRows={openRows}
                  onToggleRow={onToggleRow}
                  onSelectArea={onSelectArea}
                  workshop={workshop}
                  returnHash={returnHash}
                  hideAreaLink
                  hideStatusTag
                />
              ) : (
                <p className="ws-empty">Every feature in {activePillar.title} is built.</p>
              )
            ) : (
              <GroupedFeatureList
                rows={sortFeatures(activePillar.features)}
                plan={plan}
                openRows={openRows}
                onToggleRow={onToggleRow}
                onSelectArea={onSelectArea}
                workshop={workshop}
                returnHash={returnHash}
              />
            )}
          </div>
        ) : statusLens === 'built' ? (
          builtScope.length > 0 ? (
            <FeatureRowList
              rows={sortFeatures(builtScope)}
              plan={plan}
              openRows={openRows}
              onToggleRow={onToggleRow}
              onSelectArea={onSelectArea}
              workshop={workshop}
              returnHash={returnHash}
              hideStatusTag
            />
          ) : (
            <p className="ws-empty">No features are marked built yet.</p>
          )
        ) : statusLens === 'planned' ? (
          plannedScope.length > 0 ? (
            <FeatureRowList
              rows={sortFeatures(plannedScope)}
              plan={plan}
              openRows={openRows}
              onToggleRow={onToggleRow}
              onSelectArea={onSelectArea}
              workshop={workshop}
              returnHash={returnHash}
              hideStatusTag
            />
          ) : (
            <p className="ws-empty">No planned features in this list.</p>
          )
        ) : plan.pillars.length > 0 ? (
          <div className="ws-pillar-grid">
            {plan.pillars.map((pil) => {
              const pct = pil.total > 0 ? Math.round((pil.built / pil.total) * 100) : 0;
              const partNames = !plan.hasMap
                ? pil.parts
                    .map((id) => plan.partById.get(id)?.part.title)
                    .filter((title): title is string => Boolean(title))
                    .join(' · ')
                : '';
              return (
                <button
                  key={pil.id}
                  type="button"
                  className={`ws-pillar-cell${hoveredArea === pil.id ? ' is-hovered' : ''}`}
                  data-area={pil.id}
                  data-part={pil.parts[0]}
                  onMouseEnter={() => handleHoverArea(pil.id, true)}
                  onMouseLeave={() => handleHoverArea(null, false)}
                  onFocus={() => handleHoverArea(pil.id, true)}
                  onBlur={() => handleHoverArea(null, false)}
                  onClick={() => handleSelectArea(pil.id, false)}
                >
                  <span className="ws-area-num">{pil.num}</span>
                  <span className="ws-area-copy">
                    <span className="ws-area-title">{pil.title}</span>
                    <span className="ws-area-desc">{pil.desc}</span>
                  </span>
                  <span className="ws-area-right">
                    <span className={`ws-area-stat${pil.built > 0 ? ' is-hot' : ''}`}>
                      <b>{pil.built}</b>
                      <span><span className="ws-wide"> / </span><span className="ws-mob-only">/</span>{pil.total} built</span>
                    </span>
                    <span className="ws-prog" aria-hidden="true">
                      <i style={{ width: `${pct}%` }} />
                    </span>
                    {partNames ? (
                      <span className="ws-area-stat">{partNames}</span>
                    ) : null}
                  </span>
                  <span className="ws-area-go" aria-hidden="true">→</span>
                </button>
              );
            })}
          </div>
        ) : (
          <p className="ws-empty">No capabilities in this plan yet.</p>
        )}
      </section>

      {/* Persistent Community proposals band */}
      {!needle ? (
        <section id="ws-proposals" className="ws-band ws-prop-band" aria-label="Community proposals">
          <div className="ws-band-head">
            <div className="ws-band-head-left">
              <h2 className="ws-band-title">Community proposals</h2>
              <span className="ws-band-sub">
                {workshop.waiting && proposalCount === 0
                  ? 'Loading from GitHub…'
                  : workshop.offline && !workshop.liveOk && proposalCount === 0
                    ? 'Live proposals unavailable'
                    : `${proposalCount} open on GitHub`}
              </span>
            </div>
            <button type="button" className="ws-btn-soft" aria-haspopup="dialog" onClick={onOpenPropose}>
              + Propose<span className="ws-wide"> a feature</span>
            </button>
          </div>
          <ProposalsList
            pending={pendingProps}
            rows={plan.featureProposals}
            openRows={openRows}
            onToggleRow={onToggleRow}
            workshop={workshop}
            returnHash={returnHash}
            waiting={workshop.waiting}
            emptyText={
              workshop.offline && !workshop.liveOk
                ? 'Live proposals are unavailable right now. Retry above or browse open issues on GitHub.'
                : 'No feature proposals yet. Open one above to start a thread on GitHub.'
            }
          />
        </section>
      ) : null}
    </div>
  );
}

/** Inline upvote button rendered on Planned features, Open decisions, and Community proposals. */
export function RowVoteControl({
  row,
  workshop,
  returnHash,
}: {
  row: Row;
  workshop: Workshop;
  returnHash: string;
}) {
  const votes = workshop.voteCountOf(row);
  const voteOn = workshop.voteOnOf(row);
  const voting = workshop.votePending.has(row.key);
  const rowLabel = row.headline ?? row.name;
  const countSuffix = votes !== null ? ` (${votes})` : '';

  if (workshop.me) {
    return (
      <button
        type="button"
        className="ws-row-vote"
        aria-label={`Upvote ${rowLabel}${countSuffix}`}
        aria-pressed={voteOn}
        data-tip={voteOn ? 'Remove your upvote' : 'Upvote to help prioritize'}
        disabled={!workshop.liveOk || voting || row.closed}
        onClick={() => void workshop.toggleVote(row)}
      >
        <UpMark />
        <span>{votes ?? '–'}</span>
      </button>
    );
  }
  return (
    <a
      className="ws-row-vote"
      href={loginUrl(returnHash)}
      aria-label={`Sign in with GitHub to upvote ${rowLabel}${countSuffix}`}
      data-tip="Sign in with GitHub to upvote"
    >
      <UpMark />
      <span>{votes ?? '–'}</span>
    </a>
  );
}

function GroupedFeatureList({
  rows,
  plan,
  openRows,
  onToggleRow,
  onSelectArea,
  workshop,
  returnHash,
}: {
  rows: Row[];
  plan: Plan;
  openRows: ReadonlySet<string>;
  onToggleRow: (key: string) => void;
  onSelectArea: (areaId: string) => void;
  workshop: Workshop;
  returnHash: string;
}) {
  const built = rows.filter((r) => r.status === 'built');
  const building = rows.filter((r) => r.status === 'building');
  const planned = rows.filter((r) => r.status !== 'built' && r.status !== 'building');
  const groups = [
    { key: 'built', label: 'Built', rows: built },
    { key: 'building', label: 'Building', rows: building },
    { key: 'planned', label: 'Planned', rows: planned },
  ].filter((g) => g.rows.length > 0);

  if (groups.length <= 1) {
    return (
      <FeatureRowList
        rows={rows}
        plan={plan}
        openRows={openRows}
        onToggleRow={onToggleRow}
        onSelectArea={onSelectArea}
        workshop={workshop}
        returnHash={returnHash}
        hideAreaLink
      />
    );
  }

  return (
    <div className="ws-groups">
      {groups.map((group) => (
        <div key={group.key} className="ws-group">
          <p className="ws-group-label">
            <i className={`ws-pip ${group.key === 'built' ? 'built' : group.key === 'building' ? 'building' : 'plan'}`} aria-hidden="true" />
            <span>{group.label}</span>
            <span className="ws-group-count">{group.rows.length}</span>
          </p>
          <FeatureRowList
            rows={group.rows}
            plan={plan}
            openRows={openRows}
            onToggleRow={onToggleRow}
            onSelectArea={onSelectArea}
            workshop={workshop}
            returnHash={returnHash}
            hideAreaLink
            hideStatusTag
            reserveVoteSlot={planned.length > 0 || building.length > 0}
          />
        </div>
      ))}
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
  hideStatusTag = false,
  reserveVoteSlot = false,
}: {
  rows: Row[];
  plan: Plan;
  openRows: ReadonlySet<string>;
  onToggleRow: (key: string) => void;
  onSelectArea: (areaId: string) => void;
  workshop: Workshop;
  returnHash: string;
  hideAreaLink?: boolean;
  hideStatusTag?: boolean;
  reserveVoteSlot?: boolean;
}) {
  const hasAnyVote = reserveVoteSlot || rows.some((r) => r.kind !== 'entry' || r.status !== 'built');
  return (
    <ul className="ws-rows">
      {rows.map((row) => {
        const isOpen = openRows.has(row.key);
        const pillar = pillarForPart(plan, row.part);
        const isProposal = row.kind !== 'entry';
        const showInlineVote = !isOpen && (isProposal || row.status !== 'built');
        return (
          <li key={row.key} id={row.key} className={`ws-row-item${isOpen ? ' is-open' : ''}`}>
            <div className={`ws-row-line${showInlineVote ? ' has-vote' : hasAnyVote ? ' is-no-vote' : ''}`}>
              <button
                type="button"
                className="ws-row-btn"
                aria-expanded={isOpen}
                onClick={() => onToggleRow(row.key)}
              >
                <i className={`ws-pip ${isProposal ? 'open' : featurePip(row)}`} title={isProposal ? 'Proposed' : featureBadge(row)} />
                <span className="ws-row-main">
                  <span className="ws-row-title">
                    <b><CodeName text={row.name} /></b>
                    {isProposal && row.author ? (
                      <span className="ws-row-sub">by {row.author}</span>
                    ) : !hideAreaLink && pillar ? (
                      <span className="ws-row-sub">{pillar.short}</span>
                    ) : null}
                  </span>
                  {!isOpen && row.what ? (
                    <span className="ws-row-preview">{row.what}</span>
                  ) : null}
                </span>
                <span className="ws-row-end">
                  {row.comments ? (
                    <span className="ws-hint ws-votes">
                      <CommentMark />
                      {row.comments}
                    </span>
                  ) : null}
                  {!hideStatusTag ? (
                    <span className={`ws-tag${isProposal ? ' is-open' : row.status === 'built' ? ' is-built' : ''}`}>
                      {isProposal ? 'Proposed' : featureBadge(row)}
                    </span>
                  ) : null}
                  <Chevron />
                </span>
              </button>
              {showInlineVote ? (
                <RowVoteControl row={row} workshop={workshop} returnHash={returnHash} />
              ) : null}
            </div>
            {isOpen ? (
              <div className="ws-row-panel">
                {row.what ? <RichText text={row.what} className="ws-row-what" /> : null}
                <div className="ws-row-meta">
                  {!hideAreaLink && pillar ? (
                    <button type="button" className="ws-inline-link" onClick={() => onSelectArea(pillar.id)}>
                      {pillar.num} {pillar.short} →
                    </button>
                  ) : pillar ? (
                    <span>{pillar.num} {pillar.short}</span>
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
  waiting = false,
  emptyText,
}: {
  pending: PendingProposal[];
  rows: Row[];
  openRows: ReadonlySet<string>;
  onToggleRow: (key: string) => void;
  workshop: Workshop;
  returnHash: string;
  waiting?: boolean;
  emptyText: string;
}) {
  if (pending.length === 0 && rows.length === 0) {
    if (waiting) {
      return (
        <div className="ws-ph-list" role="status" aria-label="Loading proposals from GitHub">
          <span className="ws-ph ws-ph-row" aria-hidden="true" />
          <span className="ws-ph ws-ph-row is-short" aria-hidden="true" />
        </div>
      );
    }
    return <p className="ws-empty">{emptyText}</p>;
  }
  return (
    <ul className="ws-rows">
      {pending.map((item) => (
        <li key={`sending-${item.id}`} className="ws-row-item is-sending">
          <div className="ws-row-line is-no-vote">
            <div className="ws-row-btn">
              <i className="ws-pip open" />
              <span className="ws-row-main">
                <span className="ws-row-title">
                  <b>{item.title}</b>
                  <span className="ws-row-sub">by {item.author}</span>
                </span>
              </span>
              <span className="ws-tag is-open">Sending…</span>
            </div>
          </div>
        </li>
      ))}
      {rows.map((row) => {
        const isOpen = openRows.has(row.key);
        const showInlineVote = !isOpen && row.status !== 'built';
        return (
          <li key={row.key} id={row.key} className={`ws-row-item${isOpen ? ' is-open' : ''}`}>
            <div className={`ws-row-line${showInlineVote ? ' has-vote' : ' is-no-vote'}`}>
              <button
                type="button"
                className="ws-row-btn"
                aria-expanded={isOpen}
                onClick={() => onToggleRow(row.key)}
              >
                <i className={`ws-pip ${row.status === 'built' ? 'built' : 'open'}`} />
                <span className="ws-row-main">
                  <span className="ws-row-title">
                    <b><CodeName text={row.name} /></b>
                    {row.author ? (
                      <span className="ws-row-sub">by {row.author}{row.date ? ` · ${relativeTime(row.date)}` : ''}</span>
                    ) : null}
                  </span>
                </span>
                <span className="ws-row-end">
                  {row.comments ? (
                    <span className="ws-hint ws-votes">
                      <CommentMark />
                      {row.comments}
                    </span>
                  ) : null}
                  {row.status === 'built' || row.status === 'dropped' ? (
                    <span className={`ws-tag${row.status === 'built' ? ' is-built' : ' is-open'}`}>
                      {row.status === 'built' ? 'Built' : 'Declined'}
                    </span>
                  ) : null}
                  <Chevron />
                </span>
              </button>
              {showInlineVote ? (
                <RowVoteControl row={row} workshop={workshop} returnHash={returnHash} />
              ) : null}
            </div>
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
