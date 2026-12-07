import { act, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { connectedApi } from '../../test/fixtures';
import { renderApp } from '../../test/renderApp';

const counts = {
  playlists: 2, readable: 1, unreadable: 1, entries: 4, episodes_skipped: 0, tracks: 3,
  mbid: { pending: 1, found: 2, not_found: 0, ambiguous: 0, no_isrc: 0, error: 0 },
  library: { unknown: 1, present: 1, missing: 1 },
};
const status = { run: { id: 9, state: 'completed', started_at: '2026-12-01T10:00:00Z', finished_at: '2026-12-01T10:01:00Z', counts, last_error: null }, counts, needs_reconnect: false, navidrome_configured: true, navidrome_message: null, mbid_pending: 1 };
const playlists = { playlists: [{ id: 1, spotify_id: 'liked', name: 'Liked Songs', description: null, owner_name: 'Listener', owned: true, collaborative: false, status: 'readable', unreadable_reason: null, position: 0, tracks_total: 3, imported_at: null, removed_at: null, entry_count: 3, present_count: 1, missing_count: 1, unknown_count: 1 }] };
const missing = { unknown: 1, songs: [{ id: 4, title: 'Paper Boats', artists: 'The Lanterns', album: 'Low Tide', duration: 185000, isrc: 'USABC1', recording_mbid: 'mbid-1', mbid_status: 'found', candidate_mbids: [], musicbrainz_url: 'https://musicbrainz.org/recording/mbid-1', spotify_url: 'https://open.spotify.com/track/sp1', playlists: 'Liked Songs; Road Trip', playlist_count: 2 }] };

function json(body: unknown, statusCode = 200) { return new Response(JSON.stringify(body), { status: statusCode, headers: { 'Content-Type': 'application/json' } }); }

function mockApi(options: { status?: unknown; importStatus?: 202 | 409; playlists?: unknown; onStatus?: (request: number) => Response | Promise<Response> } = {}) {
  const responseStatus = options.status ?? status;
  let statusRequests = 0;
  return vi.spyOn(globalThis, 'fetch').mockImplementation(async (input, init) => {
    const url = String(input);
    if (url.endsWith('/status')) {
      statusRequests += 1;
      return options.onStatus?.(statusRequests) ?? json(responseStatus);
    }
    if (url.endsWith('/missing')) return json(missing);
    if (url.endsWith('/import') && init?.method === 'POST') return json({ ...status.run, state: 'running', finished_at: null }, options.importStatus ?? 202);
    if (/\/spotify_playlists\/\d+$/.test(url)) return json({ ...playlists.playlists[0], entries: [] });
    if (url.endsWith('/api/spotify_playlists')) return json(options.playlists ?? playlists);
    return json({ error: 'not_found' }, 404);
  });
}

afterEach(() => { vi.restoreAllMocks(); vi.useRealTimers(); });

describe('Spotify playlists', () => {
  it('hides the navigation and route when the availability probe answers 404', async () => {
    vi.spyOn(globalThis, 'fetch').mockResolvedValue(json({}, 404));
    renderApp(connectedApi(), '/playlists');
    expect(await screen.findByRole('heading', { name: 'Page not found' })).toBeInTheDocument();
    expect(screen.queryByRole('link', { name: 'Playlists' })).toBeNull();
  });

  it('shows running, reconnect and library states, and polls active status', async () => {
    vi.useFakeTimers({ shouldAdvanceTime: true });
    const activeStatus = { ...status, run: { ...status.run, state: 'running', finished_at: null }, needs_reconnect: true, navidrome_configured: false };
    let finishRefresh: (response: Response) => void = () => undefined;
    const pendingRefresh = new Promise<Response>((resolve) => { finishRefresh = resolve; });
    const fetch = mockApi({ status: activeStatus, onStatus: (request) => request === 3 ? pendingRefresh : json(activeStatus) });
    renderApp(connectedApi(), '/playlists');
    expect(await screen.findByText(/Reconnect Spotify in Settings/)).toBeInTheDocument();
    expect(screen.getByText(/Navidrome library not connected/)).toBeInTheDocument();
    expect(screen.getByRole('button', { name: 'Import running' })).toBeDisabled();
    const before = fetch.mock.calls.filter(([input]) => String(input).endsWith('/status')).length;
    await act(() => vi.advanceTimersByTimeAsync(10_000));
    expect(fetch.mock.calls.filter(([input]) => String(input).endsWith('/status')).length).toBeGreaterThan(before);
    expect(screen.getByRole('heading', { name: 'Import status' })).toBeInTheDocument();
    expect(screen.queryByText('Loading playlist status')).toBeNull();
    await act(async () => { finishRefresh(json(activeStatus)); });
  });

  it('refetches both lists when an import run finishes', async () => {
    vi.useFakeTimers({ shouldAdvanceTime: true });
    const activeStatus = { ...status, run: { ...status.run, state: 'running', finished_at: null } };
    const fetch = mockApi({ onStatus: (request) => json(request < 3 ? activeStatus : status) });
    renderApp(connectedApi(), '/playlists');
    expect(await screen.findByRole('heading', { name: 'Import status' })).toBeInTheDocument();
    const listCalls = () => fetch.mock.calls.filter(([input]) => String(input).endsWith('/api/spotify_playlists')).length;
    const missingCalls = () => fetch.mock.calls.filter(([input]) => String(input).endsWith('/missing')).length;
    expect(listCalls()).toBe(1);
    expect(missingCalls()).toBe(1);
    await act(() => vi.advanceTimersByTimeAsync(10_000));
    await waitFor(() => {
      expect(listCalls()).toBe(2);
      expect(missingCalls()).toBe(2);
    });
  });

  it('shows Liked Songs before the remaining playlists without reordering them', async () => {
    const roadTrip = { ...playlists.playlists[0], id: 2, spotify_id: 'road-trip', name: 'Road Trip' };
    const lateNight = { ...playlists.playlists[0], id: 3, spotify_id: 'late-night', name: 'Late Night' };
    mockApi({ playlists: { playlists: [roadTrip, playlists.playlists[0], lateNight] } });
    renderApp(connectedApi(), '/playlists');
    const heading = await screen.findByRole('heading', { name: 'Your playlists' });
    const list = await within(heading.closest('section')!).findByRole('list');
    expect(within(list).getAllByRole('link').map((link) => link.textContent)).toEqual(['Liked Songs', 'Road Trip', 'Late Night']);
  });

  it('renders missing songs and its CSV download', async () => {
    mockApi();
    renderApp(connectedApi(), '/playlists');
    const table = await screen.findByRole('table');
    expect(within(table).getByText('Paper Boats')).toBeInTheDocument();
    expect(within(table).getByText('3:05')).toBeInTheDocument();
    expect(screen.getByRole('link', { name: 'Download CSV' })).toHaveAttribute('href', '/api/spotify_playlists/missing.csv');
  });

  it.each([202, 409] as const)('shows the active run when import answers %s', async (importStatus) => {
    mockApi({ importStatus });
    const user = userEvent.setup();
    renderApp(connectedApi(), '/playlists');
    await user.click(await screen.findByRole('button', { name: 'Import from Spotify' }));
    expect(await screen.findByText('Import is running.')).toBeInTheDocument();
  });
});
