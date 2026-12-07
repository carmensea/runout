import { screen, within } from '@testing-library/react';
import { describe, expect, it } from 'vitest';
import { ApiError } from '../../data/api';
import { connectedApi, makeArtist } from '../../test/fixtures';
import { renderApp } from '../../test/renderApp';

describe('Artist page', () => {
  it('renders header numbers, rotations, zero months and missing-duration note', async () => {
    renderApp(connectedApi(), '/artists/a1?period=year:2020');
    expect(await screen.findByRole('heading', { name: 'The Lanterns' })).toBeInTheDocument();
    expect(screen.getByText('#4')).toBeInTheDocument();
    expect(screen.getByText('12.3%')).toBeInTheDocument();
    expect(screen.getByText('10h 21m')).toBeInTheDocument();
    expect(screen.getByText('3 plays without a known length')).toBeInTheDocument();
    expect(screen.getByText(/Jan 2020 – Mar 2020 · 3 months · 14 plays · peak Mar 2020 \(9\)/)).toBeInTheDocument();
    expect(screen.getByRole('img', { name: /Monthly plays:.*2020-02 0/ })).toBeInTheDocument();
    expect(screen.queryByRole('radiogroup', { name: 'Period type' })).not.toBeInTheDocument();
    expect(screen.getByText(/ · busiest$/)).toBeInTheDocument();
  });

  it('links tracks only when the memories feature is on', async () => {
    const { unmount } = renderApp(connectedApi(), '/artists/a1?period=all');
    const tracks = await screen.findByRole('table', { name: 'Top tracks' });
    expect(within(tracks).getByRole('link', { name: 'Harbour Lights' })).toHaveAttribute('href', '/tracks/t1?period=all');
    unmount();

    const api = { ...connectedApi(), getConnection: async () => ({ status: 'synced' as const, displayName: 'test', username: 'test', timezone: 'Europe/London', lastSyncedAt: '2026-12-01T00:00:00Z', features: [] }) };
    renderApp(api, '/artists/a1?period=all');
    const noLinks = await screen.findByRole('table', { name: 'Top tracks' });
    expect(within(noLinks).queryByRole('link', { name: 'Harbour Lights' })).not.toBeInTheDocument();
    expect(within(noLinks).getByText('Harbour Lights')).toBeInTheDocument();
  });

  it('shows the not-found state for an unknown artist', async () => {
    renderApp({ ...connectedApi(), getArtist: async () => { throw new ApiError(404, 'not found'); } }, '/artists/missing');
    expect(await screen.findByText('This artist isn’t in your listening history.')).toBeInTheDocument();
  });

  it('links top albums to album detail', async () => {
    renderApp(connectedApi(), '/artists/a1?period=year:2020');
    expect(await screen.findByRole('link', { name: 'Low Tide' })).toHaveAttribute('href', '/albums/al1?period=year%3A2020');
  });

  it('uses a plain sentence when there are no rotations', async () => {
    renderApp({ ...connectedApi(), getArtist: async () => makeArtist('a1', { rotations: [] }) }, '/artists/a1');
    expect(await screen.findByText('No sustained rotations yet.')).toBeInTheDocument();
  });
});
