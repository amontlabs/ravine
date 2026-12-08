import { resolve } from 'node:path';
import { StrictMode } from 'react';
import { render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { App } from './App';
import { api } from './api';
import { readBuildData } from './data';
import { memoryConfig } from './memory';
import { clientBuildData } from './plan';
import type { LiveState } from './plan';

const REPOSITORY = resolve(process.cwd(), '..');
const REAL_DATA = readBuildData(REPOSITORY);

function liveState(): LiveState {
  return {
    repo: 'amontlabs/ravine',
    fetchedAt: new Date().toISOString(),
    threads: {
      'engine-program-and-clients': 101,
    },
    issues: {
      101: {
        kind: 'entry', entry: 'engine-program-and-clients', title: 'Engine program and clients',
        state: 'open', reason: null, up: 6, comments: 1, author: 'ravine-workshop[bot]', bot: true,
        createdAt: '2026-11-01T10:00:00Z', closedAt: null,
      },
      201: {
        kind: 'suggestion', entry: null, title: 'Start a task from Slack',
        state: 'open', reason: null, up: 14, comments: 0, author: 'mara-k', bot: false,
        createdAt: '2026-11-10T10:00:00Z', closedAt: null,
      },
    },
  };
}

let origApi: typeof api;

beforeEach(() => {
  localStorage.clear();
  sessionStorage.clear();
  window.history.replaceState(null, '', '/workshop');
  document.cookie = 'workshop-hint=1; path=/';
  memoryConfig.on = false;
  origApi = { ...api };
  api.state = vi.fn(async () => liveState());
  api.me = vi.fn(async () => ({ login: 'alice', avatar: '' }));
  api.issue = vi.fn(async (n: number) => ({
    number: n,
    title: `Issue ${n}`,
    body: n === 201 ? 'Trigger a fork from Slack.' : '',
    url: `https://github.com/amontlabs/ravine/issues/${n}`,
    up: 6,
    comments: n === 101 ? [{ id: 501, author: 'bob', avatar: '', bot: false, createdAt: '2026-11-15T10:00:00Z', text: 'Great foundation.', up: 2 }] : [],
  }));
  api.myVote = vi.fn(async () => ({ on: false, comments: [] }));
  api.vote = vi.fn(async () => ({ up: 7, n: 101 }));
  api.comment = vi.fn(async () => ({ comments: 2, id: 502, n: 101 }));
  api.commentVote = vi.fn(async () => ({ up: 3 }));
  api.suggest = vi.fn(async () => ({ number: 301, kind: 'suggestion' as const }));
  api.logout = vi.fn(async () => ({}));
});

afterEach(() => {
  Object.assign(api, origApi);
  memoryConfig.on = true;
  document.cookie = 'workshop-hint=; expires=Thu, 01 Jan 1970 00:00:00 GMT; path=/';
  vi.restoreAllMocks();
});

describe('Workshop App', () => {
  it('renders a single-view Workshop with sculpture, 7 capability areas, and community proposals', async () => {
    const user = userEvent.setup();
    render(<App data={REAL_DATA} accountSlot={false} loadNotes={async () => ({ 'engine-program-and-clients': 'Engine notes text.' })} />);

    expect(screen.getByRole('heading', { name: 'Workshop' })).toBeInTheDocument();
    expect(screen.queryByRole('tablist')).toBeNull();
    expect(screen.queryByRole('heading', { name: 'Checked in code' })).toBeNull();
    expect(document.querySelector('.ws-map-stage')).not.toBeNull();
    expect(document.querySelectorAll('.ws-pillar-cell')).toHaveLength(7);

    // Community feature proposals appear directly on the page.
    await waitFor(() => expect(screen.getByText('Start a task from Slack')).toBeInTheDocument());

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

    // Expand the built engine feature to load comments, vote, and comment.
    await user.click(screen.getByRole('button', { name: /The engine and the programs that follow it/ }));
    await waitFor(() => expect(screen.getByText('Great foundation.')).toBeInTheDocument());

    const row = document.getElementById('entry-engine-program-and-clients') as HTMLElement;
    await user.click(within(row).getByRole('button', { name: /^Vote \(/ }));
    await waitFor(() => expect(api.vote).toHaveBeenCalledWith({ entry: 'engine-program-and-clients' }, true));

    const input = within(row).getByPlaceholderText('Add a comment on this feature…');
    await user.type(input, 'Looks super clean!');
    await user.click(within(row).getByRole('button', { name: 'Comment' }));
    await waitFor(() => expect(api.comment).toHaveBeenCalledWith({ entry: 'engine-program-and-clients' }, 'Looks super clean!'));

    // Return to All areas and switch to Planned lens & test search.
    await user.click(screen.getByRole('button', { name: 'All areas' }));
    await user.click(within(lensGroup).getByRole('button', { name: /^Planned / }));
    expect(screen.getByRole('heading', { name: 'Planned' })).toBeInTheDocument();

    await user.type(screen.getByLabelText('Search features'), 'checkpoint');
    expect(screen.getByRole('heading', { name: /Search “checkpoint”/ })).toBeInTheDocument();
  });

  it('submits a feature proposal via the single-form + Propose modal dialog and manages focus cleanly', async () => {
    const user = userEvent.setup();
    render(<App data={REAL_DATA} accountSlot={false} />);
    await waitFor(() => expect(api.me).toHaveBeenCalled());

    const head = document.querySelector('.ws-head') as HTMLElement;
    const proposeTrigger = within(head).getByRole('button', { name: '+ Propose' });
    expect(proposeTrigger).toHaveAttribute('aria-haspopup', 'dialog');

    // Open and close on Escape, verifying focus restores to + Propose.
    proposeTrigger.focus();
    await user.click(proposeTrigger);
    expect(screen.getByRole('dialog')).toBeInTheDocument();
    expect(document.activeElement?.id).toBe('ws-propose-title');
    await user.keyboard('{Escape}');
    expect(screen.queryByRole('dialog')).not.toBeInTheDocument();
    expect(document.activeElement).toBe(proposeTrigger);

    // Submit a feature proposal and verify focus moves to the opened proposal row instead of header + Propose.
    await user.click(proposeTrigger);
    const dialog = screen.getByRole('dialog');
    await user.type(within(dialog).getByLabelText('Title'), 'Linear issue trigger');
    await user.type(within(dialog).getByLabelText('Details'), 'Start a fork from a Linear ticket.');
    await user.click(within(dialog).getByRole('button', { name: 'Submit proposal' }));

    await waitFor(() => expect(api.suggest).toHaveBeenCalledWith('Linear issue trigger', 'Start a fork from a Linear ticket.', 'suggestion'));
    await waitFor(() => expect(screen.getByText('Linear issue trigger')).toBeInTheDocument());
    await waitFor(() => {
      const row = document.getElementById('issue-301');
      expect(row?.querySelector('.ws-row-btn')).toBe(document.activeElement);
    });
  });

  it('does not re-scroll or steal focus from #proposed when delayed live GitHub state arrives', async () => {
    window.history.replaceState(null, '', '/workshop#proposed');
    let resolveState!: (state: LiveState) => void;
    api.state = vi.fn(() => new Promise<LiveState>((resolve) => { resolveState = resolve; }));
    const scrollSpy = vi.fn();
    Element.prototype.scrollIntoView = scrollSpy;

    render(<StrictMode><App data={REAL_DATA} accountSlot={false} /></StrictMode>);
    await waitFor(() => expect(scrollSpy).toHaveBeenCalledTimes(1));

    // User scrolls back up and moves focus elsewhere before live state resolves.
    const searchInput = screen.getByLabelText('Search features');
    searchInput.focus();
    scrollSpy.mockClear();

    resolveState(liveState());
    await waitFor(() => expect(screen.getByText('Start a task from Slack')).toBeInTheDocument());
    await new Promise((r) => setTimeout(r, 30));

    expect(scrollSpy).not.toHaveBeenCalled();
    expect(document.activeElement).toBe(searchInput);
  });

  it('shows unavailable copy rather than false zero proposals when GitHub state is offline and omits (0) in vote labels', async () => {
    const user = userEvent.setup();
    api.state = vi.fn(async () => { throw new Error('offline'); });
    api.me = vi.fn(async () => null);
    document.cookie = 'workshop-hint=; expires=Thu, 01 Jan 1970 00:00:00 GMT; path=/';

    render(<App data={REAL_DATA} accountSlot={false} />);

    await waitFor(() => expect(screen.getByText('Live proposals unavailable')).toBeInTheDocument());
    expect(screen.queryByText('0 open on GitHub')).toBeNull();
    expect(screen.queryByText(/No feature proposals yet/)).toBeNull();

    // Planned rows show named signed-out vote links without a misleading (0) count.
    const lensGroup = screen.getByRole('group', { name: 'Capability lens' });
    await user.click(within(lensGroup).getByRole('button', { name: /^Planned / }));
    const firstVote = document.querySelector('a.ws-row-vote') as HTMLAnchorElement;
    expect(firstVote).not.toBeNull();
    expect(firstVote.getAttribute('aria-label')).toMatch(/^Sign in with GitHub to upvote .+/);
    expect(firstVote.getAttribute('aria-label')).not.toContain('(0)');
  });

  it('moves focus inside the Propose dialog while GitHub auth is still resolving and trims decisions from clientBuildData', async () => {
    const user = userEvent.setup();
    api.me = vi.fn(() => new Promise<null>(() => {}));
    const trimmed = clientBuildData(REAL_DATA);
    expect(trimmed.entries.every((e) => e.kind === 'feature')).toBe(true);
    expect(trimmed.principles).toHaveLength(0);
    expect(trimmed.properties.length).toBe(REAL_DATA.properties.length);

    render(<App data={trimmed} accountSlot={false} />);
    const head = document.querySelector('.ws-head') as HTMLElement;
    await user.click(within(head).getByRole('button', { name: '+ Propose' }));
    const dialog = screen.getByRole('dialog');
    expect(within(dialog).getByText('Checking GitHub session…')).toBeInTheDocument();
    expect(dialog.contains(document.activeElement)).toBe(true);
  });
});
