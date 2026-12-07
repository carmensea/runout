import { screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { describe, expect, it, vi } from 'vitest';
import type { RunoutApi } from '../../data/api';
import { connectedApi, makeTrackList } from '../../test/fixtures';
import { renderApp } from '../../test/renderApp';

describe('Tracks page', () => {
  it('renders row links and preserves the selected period', async () => {
    renderApp(connectedApi(), '/tracks?period=year:2020');
    const table = await screen.findByRole('table', { name: 'Tracks ranked for the selected period' });
    expect(within(table).getByRole('link', { name: 'Harbour Lights' })).toHaveAttribute('href', '/tracks/t1?period=year%3A2020');
    expect(within(table).getAllByRole('link', { name: 'The Lanterns' })[0]).toHaveAttribute('href', '/artists/a1?period=year%3A2020');
    expect(within(table).getByRole('link', { name: 'Low Tide' })).toHaveAttribute('href', '/albums/al1?period=year%3A2020');
    expect(table).toHaveTextContent('since 2014');
  });

  it('renders plain track names when memories are off', async () => {
    const api = { ...connectedApi(), getConnection: async () => ({ status: 'synced' as const, displayName: 'test', username: 'test', timezone: 'Europe/London', lastSyncedAt: '2026-12-01T00:00:00Z', features: [] }) };
    renderApp(api, '/tracks?period=all');
    const table = await screen.findByRole('table', { name: 'Tracks ranked for the selected period' });
    expect(within(table).queryByRole('link', { name: 'Harbour Lights' })).not.toBeInTheDocument();
    expect(within(table).getByText('Harbour Lights')).toBeInTheDocument();
  });

  it('debounces search into the URL-backed API request', async () => {
    const getTracks = vi.fn<RunoutApi['getTracks']>(async (_period, query) => makeTrackList({ tracks: query ? [] : makeTrackList().tracks }));
    renderApp({ ...connectedApi(), getTracks }, '/tracks?period=all');
    await screen.findByText('Harbour Lights');
    await userEvent.type(screen.getByRole('searchbox', { name: 'Search tracks' }), 'zz');
    await waitFor(() => expect(getTracks).toHaveBeenLastCalledWith(expect.anything(), 'zz', null, expect.any(AbortSignal)));
    expect(await screen.findByText('No tracks match “zz”')).toBeInTheDocument();
  });

  it('appends cursor pages and shows the period empty state', async () => {
    const getTracks = vi.fn<RunoutApi['getTracks']>(async (_period, _query, cursor) => cursor
      ? makeTrackList({ tracks: [{ ...makeTrackList().tracks[1]!, key: 't3', name: 'Third Track' }], next_cursor: null })
      : makeTrackList({ tracks: [makeTrackList().tracks[0]!], next_cursor: 'next' }));
    const { unmount } = renderApp({ ...connectedApi(), getTracks }, '/tracks?period=all');
    await userEvent.click(await screen.findByRole('button', { name: 'Load more' }));
    expect(await screen.findByText('Third Track')).toBeInTheDocument();
    expect(screen.getByText('Harbour Lights')).toBeInTheDocument();
    unmount();

    renderApp({ ...connectedApi(), getTracks: async () => makeTrackList({ tracks: [], next_cursor: null }) }, '/tracks?period=all');
    expect(await screen.findByText('No tracks in this period')).toBeInTheDocument();
  });
});
