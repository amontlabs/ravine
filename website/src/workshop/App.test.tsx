import { resolve } from 'node:path';
import { render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { App } from './App';
import { api } from './api';
import { readBuildData } from './data';
import { memoryConfig } from './memory';
import type { LiveState } from './plan';

const REPOSITORY = resolve(process.cwd(), '..');
const REAL_DATA = readBuildData(REPOSITORY);

function liveState(): LiveState {
  return {
    repo: 'amontlabs/skerne',
    fetchedAt: new Date().toISOString(),
    threads: {
      'engine-program-and-clients': 101,
      'linux-vm-engine': 102,
    },
    issues: {
      101: {
        kind: 'entry', entry: 'engine-program-and-clients', title: 'Engine program and clients',
        state: 'open', reason: null, up: 6, comments: 1, author: 'skerne-workshop[bot]', bot: true,
        createdAt: '2026-11-01T10:00:00Z', closedAt: null,
      },
      102: {
        kind: 'entry', entry: 'linux-vm-engine', title: 'Linux VM engine',
        state: 'open', reason: null, up: 4, comments: 0, author: 'skerne-workshop[bot]', bot: true,
        createdAt: '2026-11-02T10:00:00Z', closedAt: null,
      },
      201: {
        kind: 'suggestion', entry: null, title: 'Start a task from Slack',
        state: 'open', reason: null, up: 14, comments: 0, author: 'mara-k', bot: false,
        createdAt: '2026-11-10T10:00:00Z', closedAt: null,
      },
      202: {
        kind: 'technical', entry: null, title: 'Export OTel spans from boundary',
        state: 'open', reason: null, up: 9, comments: 0, author: 'lin-qi', bot: false,
        createdAt: '2026-11-12T10:00:00Z', closedAt: null,
      },
    },
  };
}

let origApi: typeof api;

beforeEach(() => {
  localStorage.clear();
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
    url: `https://github.com/amontlabs/skerne/issues/${n}`,
    up: 6,
    comments: n === 101 ? [{ id: 501, author: 'bob', avatar: '', bot: false, createdAt: '2026-11-15T10:00:00Z', text: 'Great foundation.', up: 2 }] : [],
  }));
  api.myVote = vi.fn(async () => ({ on: false, comments: [] }));
  api.vote = vi.fn(async () => ({ up: 7, n: 101 }));
  api.comment = vi.fn(async () => ({ comments: 2, id: 502, n: 101 }));
  api.commentVote = vi.fn(async () => ({ up: 3 }));
  api.suggest = vi.fn(async (_title, _text, kind) => ({ number: kind === 'technical' ? 302 : 301, kind }));
  api.logout = vi.fn(async () => ({}));
});

afterEach(() => {
  Object.assign(api, origApi);
  memoryConfig.on = true;
  document.cookie = 'workshop-hint=; expires=Thu, 01 Jan 1970 00:00:00 GMT; path=/';
  vi.restoreAllMocks();
});

describe('Workshop App', () => {
  it('renders the interactive sculpture + 7 capability areas, focuses an area, expands a feature, and supports voting & commenting', async () => {
    const user = userEvent.setup();
    render(<App data={REAL_DATA} accountSlot={false} loadNotes={async () => ({ 'engine-program-and-clients': 'Engine notes text.' })} />);

    expect(screen.getByRole('heading', { name: 'Workshop' })).toBeInTheDocument();
    expect(document.querySelector('.ws-map-stage')).not.toBeNull();
    expect(document.querySelectorAll('.ws-zone-tab')).toHaveLength(7);
    expect(document.querySelectorAll('.ws-pillar-cell')).toHaveLength(7);

    // Community feature proposals appear in Product view.
    await waitFor(() => expect(screen.getByText('Start a task from Slack')).toBeInTheDocument());

    // Focus area 07 (Engine & checks) via the sculpture zone strip.
    const coreTab = document.querySelector('.ws-zone-tab[data-area="core"]') as HTMLElement;
    await user.click(coreTab);
    expect(screen.getByRole('heading', { name: 'Engine & checks' })).toBeInTheDocument();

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

    // Switch to Built lens & test feature search.
    const lensGroup = screen.getByRole('group', { name: 'Capability lens' });
    await user.click(within(lensGroup).getByRole('button', { name: /^Built / }));
    expect(screen.getByRole('heading', { name: 'Built in main' })).toBeInTheDocument();

    await user.type(screen.getByLabelText('Search features'), 'checkpoint');
    expect(screen.getByRole('heading', { name: /Search “checkpoint”/ })).toBeInTheDocument();
  });

  it('switches to Technical view with Guarantees ledger, curated open decisions, proposals, and full search', async () => {
    const user = userEvent.setup();
    render(<App data={REAL_DATA} accountSlot={false} />);

    await user.click(screen.getByRole('tab', { name: 'Technical' }));

    expect(screen.getByRole('heading', { name: 'Guarantees' })).toBeInTheDocument();
    expect(document.querySelectorAll('.ws-code-pill').length).toBeGreaterThan(0);

    // Open decisions stay curated instead of dumping hundreds of uncurated rows.
    const openRows = document.querySelectorAll('.ws-rows .ws-row-item');
    expect(openRows.length).toBeGreaterThan(0);
    expect(openRows.length).toBeLessThanOrEqual(20);

    // Toggle Guarantees to Not yet.
    await user.click(screen.getByRole('button', { name: /^Not yet \(/ }));
    expect(document.querySelectorAll('.ws-lrow.is-unval').length).toBeGreaterThan(0);

    // Switch Decisions to Proposed and verify workshop:technical proposal appears.
    await user.click(screen.getByRole('button', { name: /^Proposed \(/ }));
    await waitFor(() => expect(screen.getByText('Export OTel spans from boundary')).toBeInTheDocument());

    // Search across all decisions in plan/.
    await user.type(screen.getByLabelText('Search all technical decisions'), 'libkrun');
    expect(screen.getByText('Linux VM engine')).toBeInTheDocument();
  });

  it('submits both a feature proposal and a technical proposal via the + Propose drawer', async () => {
    const user = userEvent.setup();
    render(<App data={REAL_DATA} accountSlot={false} />);
    await waitFor(() => expect(api.me).toHaveBeenCalled());

    const head = document.querySelector('.ws-head') as HTMLElement;

    // Submit a Feature proposal.
    await user.click(within(head).getByRole('button', { name: '+ Propose' }));
    await user.type(screen.getByPlaceholderText('Name the feature'), 'Linear issue trigger');
    await user.type(screen.getByPlaceholderText('What should it do, and why?'), 'Start a fork from a Linear ticket.');
    await user.click(screen.getByRole('button', { name: 'Submit proposal' }));

    await waitFor(() => expect(api.suggest).toHaveBeenCalledWith('Linear issue trigger', 'Start a fork from a Linear ticket.', 'suggestion'));
    await waitFor(() => expect(screen.getByText('Linear issue trigger')).toBeInTheDocument());

    // Submit a Technical proposal.
    await user.click(within(head).getByRole('button', { name: '+ Propose' }));
    await user.click(screen.getByRole('button', { name: /^Technical$/ }));
    await user.type(screen.getByPlaceholderText(/Technical question/), 'Deterministic clock fuzzing');
    await user.click(screen.getByRole('button', { name: 'Submit proposal' }));

    await waitFor(() => expect(api.suggest).toHaveBeenCalledWith('Deterministic clock fuzzing', '', 'technical'));
    await waitFor(() => expect(screen.getByText('Deterministic clock fuzzing')).toBeInTheDocument());
  });
});
