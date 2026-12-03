import { screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { describe, expect, it } from 'vitest';
import type { CatalogueReviewItem } from '../../data/types';
import { connectedApi, fakeCatalogueApi } from '../../test/fixtures';
import { renderApp } from '../../test/renderApp';

const MBID = 'aaaaaaaa-1111-4111-8111-000000000001';

function item(overrides: Partial<CatalogueReviewItem> = {}): CatalogueReviewItem {
  return {
    id: 3, version: 'v1', level: 'track', kind: 'possible_match',
    reported: { artist: 'Test Band', track: 'Test Song', album: 'Live LP', artistMbid: null, trackMbid: null, albumMbid: null },
    plays: 4,
    current: { id: 10, name: 'Test Song', mbid: null, artist: 'Test Band', plays: 6 },
    candidates: [{ id: 11, name: 'Test Song', mbid: MBID, artist: 'Test Band', plays: 9 }],
    ...overrides,
  };
}

async function open(catalogue: ReturnType<typeof fakeCatalogueApi>) {
  renderApp({ ...connectedApi(), catalogue }, '/settings#history');
  return screen.findByRole('article', { name: 'Recording: Test Band – Test Song (Live LP)' });
}

describe('Catalogue matches in the Review tab', () => {
  it('shows the names as reported, the current link and the candidate, and joins them only after confirmation', async () => {
    const user = userEvent.setup();
    const catalogue = fakeCatalogueApi([item()]);
    const article = await open(catalogue);
    expect(within(article).getByText('4 plays with these names')).toBeInTheDocument();
    expect(within(article).getByText(/Now linked to Test Song by Test Band, known only by name, 6 plays/)).toBeInTheDocument();
    expect(within(article).getByText(`Test Song by Test Band, MusicBrainz ${MBID}, 9 plays`)).toBeInTheDocument();

    await user.click(within(article).getByRole('button', { name: 'Same recording' }));
    expect(catalogue.calls).toEqual([]);
    const confirm = within(article).getByRole('group', { name: 'Confirm decision' });
    expect(confirm).toHaveTextContent('Plays stay as they are');
    await user.click(within(confirm).getByRole('button', { name: 'Join them' }));
    await waitFor(() => expect(catalogue.calls).toEqual(['approve:3:11:confirmed']));
    await waitFor(() => expect(screen.queryByRole('heading', { name: 'Catalogue matches' })).not.toBeInTheDocument());
  });

  it('assigns only these plays, or rejects every candidate', async () => {
    const user = userEvent.setup();
    const catalogue = fakeCatalogueApi([item(), item({ id: 4, reported: { ...item().reported, album: 'Other' } })]);
    const article = await open(catalogue);
    await user.click(within(article).getByRole('button', { name: 'Only these plays' }));
    await waitFor(() => expect(catalogue.calls).toEqual(['resolve:3:11']));
    const second = await screen.findByRole('article', { name: 'Recording: Test Band – Test Song (Other)' });
    await user.click(within(second).getByRole('button', { name: 'None of these' }));
    await waitFor(() => expect(catalogue.calls).toEqual(['resolve:3:11', 'reject:4']));
  });

  it('offers a choice, not a merge, when the names fit several entities', async () => {
    const catalogue = fakeCatalogueApi([item({ kind: 'ambiguous', current: null, candidates: [
      { id: 21, name: 'Test Song', mbid: null, artist: 'Test Band', plays: 2 }, { id: 22, name: 'Test Song', mbid: null, artist: 'Test Band', plays: 1 },
    ] })]);
    const article = await open(catalogue);
    expect(within(article).getAllByRole('button', { name: 'This one' })).toHaveLength(2);
    expect(within(article).queryByRole('button', { name: 'Same recording' })).not.toBeInTheDocument();
  });

  it('can be read but not decided while the server has catalogue decisions off', async () => {
    const article = await open(fakeCatalogueApi([item()], false));
    expect(screen.getByText(/Catalogue decisions are switched off on this server/)).toBeInTheDocument();
    for (const button of within(article).getAllByRole('button')) expect(button).toBeDisabled();
  });

  it('is absent when there is nothing to decide', async () => {
    renderApp({ ...connectedApi(), catalogue: fakeCatalogueApi([]) }, '/settings#history');
    await screen.findByRole('heading', { name: 'To review' });
    expect(screen.queryByRole('heading', { name: 'Catalogue matches' })).not.toBeInTheDocument();
  });
});
