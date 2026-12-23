import { resolve } from 'node:path';
import { StrictMode } from 'react';
import { act, render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { beforeEach, describe, expect, it, vi } from 'vitest';
import { App } from './App';
import { SiteChanged } from './chunks';
import { readBuildData } from './data';
import { PLAN_URL, PROPOSALS_URL, PROPOSE_URL } from './links';
import { clientBuildData } from './plan';
import { prerender } from './prerender';

const REPOSITORY = resolve(process.cwd(), '..');
const REAL_DATA = readBuildData(REPOSITORY);
const ENGINE_ROW = 'entry-engine-program-and-clients';

beforeEach(() => {
  window.history.replaceState(null, '', '/workshop');
});

describe('Workshop App', () => {
  it('renders a single-view Workshop with sculpture, 7 capability areas, lenses, search and feature details', async () => {
    const user = userEvent.setup();
    const loadNotes = vi.fn(async () => ({ 'engine-program-and-clients': 'Engine notes text.' }));
    render(<App data={REAL_DATA} loadNotes={loadNotes} />);

    expect(screen.getByRole('heading', { name: 'Workshop' })).toBeInTheDocument();
    expect(screen.queryByRole('tablist')).toBeNull();
    expect(screen.queryByRole('heading', { name: 'Checked in code' })).toBeNull();
    expect(document.querySelector('.ws-map-stage')).not.toBeNull();
    expect(document.querySelectorAll('.ws-pillar-cell')).toHaveLength(7);

    // Focus area 07 (Engine & checks) via the area directory.
    const coreRow = document.querySelector('.ws-pillar-cell[data-area="core"]') as HTMLElement;
    await user.click(coreRow);
    expect(screen.getByRole('heading', { name: 'Engine & checks' })).toBeInTheDocument();

    // Status tabs apply orthogonally inside the focused area without deselecting it.
    const lensGroup = screen.getByRole('group', { name: 'Capability lens' });
    expect(within(lensGroup).getByRole('button', { name: /^All / })).toHaveAttribute('aria-pressed', 'true');
    await user.click(within(lensGroup).getByRole('button', { name: /^Built / }));
    expect(screen.getByRole('heading', { name: 'Engine & checks' })).toBeInTheDocument();
    expect(window.location.hash).toBe('#area/core/built');

    // Expand the built engine feature: its text, its build date, its file in the plan, and its notes on demand.
    await user.click(screen.getByRole('button', { name: /The engine and the programs that follow it/ }));
    const row = document.getElementById(ENGINE_ROW) as HTMLElement;
    expect(row.querySelector('.ws-row-what')).not.toBeNull();
    expect(within(row).getByText(/^Built \d{4}-\d{2}-\d{2}$/)).toBeInTheDocument();
    expect(within(row).getByRole('link', { name: 'Source spec' })).toHaveAttribute(
      'href', 'https://github.com/amontlabs/ravine/blob/main/plan/engine/features/engine-program-and-clients.json',
    );
    expect(loadNotes).not.toHaveBeenCalled();
    await user.click(within(row).getByRole('button', { name: 'Design notes' }));
    await waitFor(() => expect(within(row).getByText('Engine notes text.')).toBeInTheDocument());
    expect(loadNotes).toHaveBeenCalledTimes(1);
    expect(within(row).getByRole('link', { name: 'Read full notes on GitHub' })).toHaveAttribute(
      'href', 'https://github.com/amontlabs/ravine/blob/main/plan/engine/features/engine-program-and-clients.md',
    );
    await user.click(within(row).getByRole('button', { name: 'Hide design notes' }));
    expect(within(row).queryByText('Engine notes text.')).toBeNull();

    // Return to All areas and switch to Planned lens & test search.
    await user.click(screen.getByRole('button', { name: 'All areas' }));
    await user.click(within(lensGroup).getByRole('button', { name: /^Planned / }));
    expect(screen.getByRole('heading', { name: 'Planned' })).toBeInTheDocument();

    await user.type(screen.getByLabelText('Search features'), 'checkpoint');
    expect(screen.getByRole('heading', { name: /Search “checkpoint”/ })).toBeInTheDocument();
    await user.clear(screen.getByLabelText('Search features'));
    await user.type(screen.getByLabelText('Search features'), 'zzz-no-such-feature');
    expect(screen.getByText('No features match “zzz-no-such-feature”.')).toBeInTheDocument();
  });

  it('sends proposing, discussing and upvoting to GitHub as plain links, with no dialog, vote or comment control', async () => {
    const user = userEvent.setup();
    render(<App data={REAL_DATA} />);

    const head = document.querySelector('.ws-head') as HTMLElement;
    const propose = within(head).getByRole('link', { name: 'Propose a feature on GitHub' });
    expect(propose).toHaveTextContent('+ Propose');
    expect(propose).toHaveAttribute('href', PROPOSE_URL);

    const band = screen.getByRole('region', { name: 'Community proposals' });
    expect(within(band).getByRole('link', { name: 'Propose a feature on GitHub' })).toHaveAttribute('href', PROPOSE_URL);
    const browse = within(band).getByRole('link', { name: /Open proposals on GitHub/ });
    expect(browse).toHaveAttribute('href', PROPOSALS_URL);
    expect(browse).toHaveTextContent('Browse, discuss and upvote');
    expect(screen.getByRole('link', { name: /Full plan, properties & decisions on GitHub/ })).toHaveAttribute('href', PLAN_URL);
    for (const link of [propose, browse]) {
      expect(link).toHaveAttribute('target', '_blank');
      expect(link).toHaveAttribute('rel', 'noopener noreferrer');
    }

    // A planned row, open: nothing in it votes, comments or signs in.
    const lensGroup = screen.getByRole('group', { name: 'Capability lens' });
    await user.click(within(lensGroup).getByRole('button', { name: /^Planned / }));
    await user.click(document.querySelector('.ws-row-btn') as HTMLElement);
    expect(document.querySelector('.ws-row-panel')).not.toBeNull();
    expect(screen.queryByRole('dialog')).toBeNull();
    expect(document.querySelector('textarea, form, [aria-pressed][class*="vote"], .ws-row-vote, .ws-vote-btn')).toBeNull();
    expect(screen.queryAllByRole('button', { name: /^(\+ Propose|Comment$|Vote \(|Upvote |Sign out$)/ })).toEqual([]);
    expect(screen.queryByRole('link', { name: /sign in/i })).toBeNull();
    expect(document.body.textContent).not.toMatch(/Sign in with GitHub|Sign out/);
  });

  it('never asks the network, reads no cookie and stores nothing while the page is used', async () => {
    const user = userEvent.setup();
    const fetched = vi.spyOn(globalThis, 'fetch');
    const cookieRead = vi.spyOn(document, 'cookie', 'get');
    const stored = vi.spyOn(Storage.prototype, 'setItem');
    render(<StrictMode><App data={clientBuildData(REAL_DATA)} /></StrictMode>);

    await user.click(document.querySelector('.ws-pillar-cell[data-area="compute"]') as HTMLElement);
    await user.click(document.querySelector('.ws-row-btn') as HTMLElement);
    await user.type(screen.getByLabelText('Search features'), 'fork');

    expect(fetched).not.toHaveBeenCalled();
    expect(cookieRead).not.toHaveBeenCalled();
    expect(stored).not.toHaveBeenCalled();
  });

  it('opens the feature a deep link names, and scrolls #proposed to the links to GitHub once', async () => {
    const scrollSpy = vi.fn();
    Element.prototype.scrollIntoView = scrollSpy;

    window.history.replaceState(null, '', '/workshop#area/core/engine-program-and-clients');
    const first = render(<App data={REAL_DATA} />);
    expect(screen.getByRole('heading', { name: 'Engine & checks' })).toBeInTheDocument();
    expect(document.getElementById(ENGINE_ROW)?.classList.contains('is-open')).toBe(true);
    await waitFor(() => expect(scrollSpy).toHaveBeenCalledTimes(1));
    expect(scrollSpy.mock.contexts[0]).toBe(document.getElementById(ENGINE_ROW));
    first.unmount();

    scrollSpy.mockClear();
    window.history.replaceState(null, '', '/workshop#proposed');
    render(<StrictMode><App data={REAL_DATA} /></StrictMode>);
    await waitFor(() => expect(scrollSpy).toHaveBeenCalledTimes(1));
    expect(scrollSpy.mock.contexts[0]).toBe(document.getElementById('ws-proposals'));

    // A later render does not scroll again or take the focus.
    const searchInput = screen.getByLabelText('Search features');
    searchInput.focus();
    scrollSpy.mockClear();
    await new Promise((r) => setTimeout(r, 30));
    expect(scrollSpy).not.toHaveBeenCalled();
    expect(document.activeElement).toBe(searchInput);
  });

  it('goes to what an address names on a first visit, and leaves a page come back to where it was left', async () => {
    const jump = vi.fn();
    Element.prototype.scrollIntoView = jump;
    const settle = () => act(() => new Promise<void>((done) => requestAnimationFrame(() => requestAnimationFrame(() => done()))));
    // An entry visited before carries the name the router gave it (nav.ts).
    const arrive = async (hash: string, state: unknown) => {
      window.history.replaceState(state, '', `/workshop${hash}`);
      act(() => {
        window.dispatchEvent(new PopStateEvent('popstate', { state }));
        window.dispatchEvent(new HashChangeEvent('hashchange'));
      });
      await settle();
    };
    const row = '#area/core/engine-program-and-clients';
    const before = { ravineVisit: 'before' };

    window.history.replaceState(before, '', '/workshop#proposed');
    const view = render(<App data={REAL_DATA} />);
    await settle();
    expect(jump).toHaveBeenCalledTimes(1);

    // Home and back, to the same address.
    view.rerender(<App data={REAL_DATA} active={false} />);
    view.rerender(<App data={REAL_DATA} navTick={1} />);
    await settle();
    expect(jump).toHaveBeenCalledTimes(1);

    // Back and forward inside the Workshop, with another view in between.
    for (const hash of ['#built', '#proposed', '#built', row, '#built', row]) await arrive(hash, before);
    expect(jump).toHaveBeenCalledTimes(1);
    expect(document.getElementById(ENGINE_ROW)?.classList.contains('is-open')).toBe(true);

    // Home, then back to an entry whose address is not the one shown last.
    view.rerender(<App data={REAL_DATA} active={false} />);
    window.history.replaceState(before, '', '/workshop#proposed');
    view.rerender(<App data={REAL_DATA} navTick={2} />);
    await settle();
    expect(jump).toHaveBeenCalledTimes(1);

    // A link followed or an address typed is a new entry: it goes there.
    await arrive(row, null);
    expect(jump).toHaveBeenCalledTimes(2);
    await arrive('#proposed', null);
    expect(jump).toHaveBeenCalledTimes(3);
  });

  it('says so when the notes cannot load, and loads them on the next try', async () => {
    const user = userEvent.setup();
    window.history.replaceState(null, '', '/workshop#area/core/engine-program-and-clients');
    let fail: Error | null = new Error('offline');
    const loadNotes = vi.fn(async () => {
      if (fail) throw fail;
      return { 'engine-program-and-clients': 'Engine notes text.' };
    });
    render(<App data={REAL_DATA} loadNotes={loadNotes} />);
    const row = document.getElementById(ENGINE_ROW) as HTMLElement;

    await user.click(within(row).getByRole('button', { name: 'Design notes' }));
    await waitFor(() => expect(within(row).getByText('Notes could not load. Reload the page to try again.')).toBeInTheDocument());

    fail = null;
    await user.click(within(row).getByRole('button', { name: 'Hide design notes' }));
    await user.click(within(row).getByRole('button', { name: 'Design notes' }));
    await waitFor(() => expect(within(row).getByText('Engine notes text.')).toBeInTheDocument());
    expect(loadNotes).toHaveBeenCalledTimes(2);
  });

  it('does not ask again for notes the site no longer serves', async () => {
    const user = userEvent.setup();
    window.history.replaceState(null, '', '/workshop#area/core/engine-program-and-clients');
    const loadNotes = vi.fn(async () => { throw new SiteChanged(); });
    render(<App data={REAL_DATA} loadNotes={loadNotes} />);
    const row = document.getElementById(ENGINE_ROW) as HTMLElement;

    await user.click(within(row).getByRole('button', { name: 'Design notes' }));
    await waitFor(() => expect(within(row).getByText(/Notes could not load/)).toBeInTheDocument());
    await user.click(within(row).getByRole('button', { name: 'Hide design notes' }));
    await user.click(within(row).getByRole('button', { name: 'Design notes' }));
    expect(loadNotes).toHaveBeenCalledTimes(1);
  });

  it('keeps the area in view when "Skip to content" is used', async () => {
    const user = userEvent.setup();
    window.history.replaceState(null, '', '/workshop#area/core');
    const skip = document.body.appendChild(Object.assign(document.createElement('a'), { href: '#main', className: 'skip-link' }));
    const main = document.body.appendChild(Object.assign(document.createElement('main'), { id: 'main' }));
    render(<App data={REAL_DATA} />, { container: main });
    const focus = vi.spyOn(main, 'focus');
    // jsdom scrolls nothing and has no scrollIntoView: the test only hears that it is asked for.
    const shown = vi.fn();
    main.scrollIntoView = shown;
    await user.click(skip);
    await new Promise((done) => setTimeout(done, 0));
    // The focus the page gives leaves the scroll where it is.
    expect(focus.mock.calls).toEqual([[{ preventScroll: true }]]);
    // The link itself brings the start of the content into sight.
    expect(shown.mock.calls).toEqual([[{ block: 'start' }]]);
    expect(screen.getByRole('heading', { name: 'Engine & checks' })).toBeInTheDocument();
    expect(window.location.hash).toBe('#area/core');
    expect(document.activeElement).toBe(main);
    skip.remove();
    main.remove();
  });

  it('shows the address it goes back to, not the search typed since', async () => {
    const user = userEvent.setup();
    render(<App data={REAL_DATA} />);
    await user.type(screen.getByLabelText('Search features'), 'fork');
    window.history.replaceState(null, '', '/workshop#built');
    window.dispatchEvent(new PopStateEvent('popstate'));
    await waitFor(() => expect(screen.getByRole('heading', { name: 'Built' })).toBeInTheDocument());
    expect(screen.getByLabelText('Search features')).toHaveValue('');
  });

  it('keeps the keyboard in the page when an open row leads to its area', async () => {
    const user = userEvent.setup();
    vi.stubGlobal('scrollTo', () => {});
    window.history.replaceState(null, '', '/workshop#built');
    render(<App data={REAL_DATA} />);
    await user.click(screen.getByRole('button', { name: /The engine and the programs that follow it/ }));
    const row = document.getElementById(ENGINE_ROW) as HTMLElement;
    within(row).getByRole('button', { name: /07 Engine & checks/ }).focus();
    await user.keyboard('{Enter}');
    await waitFor(() => expect(document.activeElement).toBe(screen.getByRole('heading', { name: 'Engine & checks' })));
  });

  it('gives the keyboard the search field when "Clear search" leaves with the search', async () => {
    const user = userEvent.setup();
    render(<App data={REAL_DATA} />);
    const field = screen.getByLabelText('Search features');
    await user.type(field, 'zzz-no-such-feature');
    screen.getByRole('button', { name: 'Clear search' }).focus();
    await user.keyboard('{Enter}');
    expect(field).toHaveValue('');
    expect(document.activeElement).toBe(field);

    // A press with a finger or the mouse does not open a phone's keyboard.
    await user.type(field, 'zzz-no-such-feature');
    await user.click(screen.getByRole('button', { name: 'Clear search' }));
    expect(field).toHaveValue('');
    expect(document.activeElement).not.toBe(field);
  });

  it('leaves no area highlighted once the card that was clicked has gone', async () => {
    const user = userEvent.setup();
    vi.stubGlobal('scrollTo', () => {});
    render(<App data={REAL_DATA} />);
    await user.click(document.querySelector('.ws-pillar-cell[data-area="rules"]') as HTMLElement);
    // The click hands focus to the area's heading a frame later.
    await waitFor(() => expect(document.activeElement).toBe(screen.getByRole('heading', { name: 'Rules & secrets' })));
    screen.getByRole('button', { name: 'All areas' }).focus();
    await user.keyboard('{Enter}');
    await waitFor(() => expect(document.querySelectorAll('.ws-pillar-cell')).toHaveLength(7));
    expect(document.querySelectorAll('.ws-pillar-cell.is-hovered')).toHaveLength(0);
  });

  it('brings the current area chip back into sight with its strip', async () => {
    const user = userEvent.setup();
    // Seven chips of 100 px in a strip 300 px wide, which jsdom does not lay out.
    vi.spyOn(HTMLElement.prototype, 'offsetLeft', 'get').mockImplementation(function (this: HTMLElement) {
      return this.parentElement ? [...this.parentElement.children].indexOf(this) * 100 : 0;
    });
    vi.spyOn(HTMLElement.prototype, 'offsetWidth', 'get').mockReturnValue(100);
    vi.spyOn(Element.prototype, 'clientWidth', 'get').mockReturnValue(300);
    const scrolled = new WeakMap<Element, number>();
    vi.spyOn(Element.prototype, 'scrollLeft', 'get').mockImplementation(function (this: Element) { return scrolled.get(this) ?? 0; });
    vi.spyOn(Element.prototype, 'scrollLeft', 'set').mockImplementation(function (this: Element, value: number) { scrolled.set(this, value); });
    window.history.replaceState(null, '', '/workshop#area/core');
    const view = render(<App data={REAL_DATA} />);
    const strip = () => document.querySelector('.ws-area-strip') as HTMLElement;
    expect(strip().scrollLeft).toBe(600);
    await user.type(screen.getByLabelText('Search features'), 'x');
    await user.clear(screen.getByLabelText('Search features'));
    expect(strip().scrollLeft).toBe(600);
    // The router takes the page off the document and puts it back: its strip is at the start again.
    view.rerender(<App data={REAL_DATA} active={false} />);
    strip().scrollLeft = 0;
    view.rerender(<App data={REAL_DATA} navTick={1} />);
    expect(strip().scrollLeft).toBe(600);
  });

  it('finds a feature by the words the page shows, and shows no backtick of the plan', async () => {
    const user = userEvent.setup();
    const named = REAL_DATA.entries.find((entry) => entry.kind === 'feature' && entry.name === 'The `ravine` command')!;
    const data = { ...REAL_DATA, entries: [{ ...named, what: 'Run `ravine up` to start one.' }] };
    render(<App data={data} />);
    for (const query of ['the ravine command', 'run ravine up to', '`ravine` command']) {
      await user.clear(screen.getByLabelText('Search features'));
      await user.type(screen.getByLabelText('Search features'), query);
      const row = document.getElementById(`entry-${named.id}`);
      expect(row, query).not.toBeNull();
      expect(row!.querySelector('b')).toHaveTextContent('The ravine command');
      expect(row!.querySelector('.ws-row-preview')).toHaveTextContent('Run ravine up to start one.');
    }
    // The plain list a reader without JavaScript gets.
    const { noscript } = prerender(data);
    expect(noscript).toContain('ravine</code> command');
    expect(noscript).not.toContain('`');
  });

  it('trims decisions, principles, properties and needs from the data the browser gets', () => {
    const trimmed = clientBuildData(REAL_DATA);
    expect(trimmed.entries.every((e) => e.kind === 'feature' && e.needs === undefined && e.status !== undefined)).toBe(true);
    expect(trimmed.principles).toHaveLength(0);
    expect(trimmed.properties).toHaveLength(0);
    expect(trimmed.propertyCounts).toMatchObject({
      total: REAL_DATA.properties.length,
      validated: REAL_DATA.properties.filter((p) => p.at.length > 0).length,
    });
  });
});
