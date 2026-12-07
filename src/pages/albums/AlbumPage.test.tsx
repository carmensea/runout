import { screen, waitFor, within } from '@testing-library/react';
import { describe, expect, it } from 'vitest';
import { ApiError } from '../../data/api';
import { connectedApi } from '../../test/fixtures';
import { renderApp } from '../../test/renderApp';

describe('Album page', () => {
  it('renders the header, cover, artist, tracks and busiest day', async () => {
    const { container } = renderApp(connectedApi(), '/albums/al1?period=year:2020');
    expect(await screen.findByRole('heading', { name: 'Low Tide' })).toBeInTheDocument();
    expect(container.querySelector('img')).toHaveAttribute('src', 'https://coverartarchive.org/release/test/front-250');
    expect(screen.getByRole('link', { name: 'The Lanterns' })).toHaveAttribute('href', '/artists/a1?period=year%3A2020');
    const tracks = screen.getByRole('table', { name: 'Album track breakdown' });
    expect(within(tracks).getByRole('link', { name: 'Harbour Lights' })).toHaveAttribute('href', '/tracks/t1?period=year%3A2020');
    expect(within(tracks).getByText('62.5%')).toBeInTheDocument();
    expect(screen.getByText(/ · busiest$/)).toHaveClass(/busiest/);
    expect(screen.queryByRole('radiogroup', { name: 'Period type' })).not.toBeInTheDocument();
    await waitFor(() => expect(document.title).toBe('Low Tide · The Lanterns · Runout'));
  });

  it('shows the not-found state for an unknown album', async () => {
    renderApp({ ...connectedApi(), getAlbum: async () => { throw new ApiError(404, 'not found'); } }, '/albums/missing');
    expect(await screen.findByText('This album isn’t in your listening history.')).toBeInTheDocument();
  });
});
