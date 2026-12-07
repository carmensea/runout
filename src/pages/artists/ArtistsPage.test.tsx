import { screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { describe, expect, it, vi } from 'vitest';
import type { RunoutApi } from '../../data/api';
import { connectedApi, makeArtistList } from '../../test/fixtures';
import { renderApp } from '../../test/renderApp';

describe('Artists page', () => {
  it('renders ranked rows with period-preserving artist links', async () => {
    renderApp(connectedApi(), '/artists?period=year:2020');
    const table = await screen.findByRole('table', { name: 'Artists ranked for the selected period' });
    expect(within(table).getByRole('link', { name: 'The Lanterns' })).toHaveAttribute('href', '/artists/a1?period=year%3A2020');
    expect(table).toHaveTextContent('60');
    expect(table).toHaveTextContent('since 2014');
  });

  it('debounces search into the URL-backed API request', async () => {
    const getArtists = vi.fn<RunoutApi['getArtists']>(async (_period, query) => makeArtistList({ artists: query ? [] : makeArtistList().artists }));
    renderApp({ ...connectedApi(), getArtists }, '/artists?period=all');
    await screen.findByText('The Lanterns');
    await userEvent.type(screen.getByRole('searchbox', { name: 'Search artists' }), 'zz');
    await waitFor(() => expect(getArtists).toHaveBeenLastCalledWith(expect.anything(), 'zz', null, expect.any(AbortSignal)));
    expect(await screen.findByText('No artists match “zz”')).toBeInTheDocument();
  });

  it('appends cursor pages and shows the period empty state', async () => {
    const getArtists = vi.fn<RunoutApi['getArtists']>(async (_period, _query, cursor) => cursor
      ? makeArtistList({ artists: [{ ...makeArtistList().artists[1]!, key: 'a3', name: 'Third Artist' }], next_cursor: null })
      : makeArtistList({ artists: [makeArtistList().artists[0]!], next_cursor: 'next' }));
    const { unmount } = renderApp({ ...connectedApi(), getArtists }, '/artists?period=all');
    await userEvent.click(await screen.findByRole('button', { name: 'Load more' }));
    expect(await screen.findByText('Third Artist')).toBeInTheDocument();
    expect(screen.getByText('The Lanterns')).toBeInTheDocument();
    unmount();

    renderApp({ ...connectedApi(), getArtists: async () => makeArtistList({ artists: [], next_cursor: null }) }, '/artists?period=all');
    expect(await screen.findByText('No artists in this period')).toBeInTheDocument();
  });
});
