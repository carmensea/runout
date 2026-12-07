import { screen, within } from '@testing-library/react';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { connectedApi } from '../../test/fixtures';
import { renderApp } from '../../test/renderApp';

const counts = { playlists: 1, readable: 1, unreadable: 0, entries: 2, episodes_skipped: 0, tracks: 2, mbid: { pending: 0, found: 1, not_found: 1, ambiguous: 0, no_isrc: 0, error: 0 }, library: { unknown: 0, present: 1, missing: 1 } };
const status = { run: null, counts, needs_reconnect: false, navidrome_configured: true, navidrome_message: null, mbid_pending: 0 };
function json(body: unknown) { return new Response(JSON.stringify(body), { status: 200, headers: { 'Content-Type': 'application/json' } }); }

afterEach(() => vi.restoreAllMocks());

describe('Playlist detail', () => {
  it('keeps missing songs as visible placeholders in playlist order', async () => {
    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input) => {
      const url = String(input);
      if (url.endsWith('/status')) return json(status);
      if (url.endsWith('/12')) return json({ id: 12, spotify_id: 'p12', name: 'Road Trip', description: null, owner_name: 'Listener', owned: true, collaborative: false, status: 'readable', unreadable_reason: null, position: 0, tracks_total: 2, imported_at: null, removed_at: null, entry_count: 2, present_count: 1, missing_count: 1, unknown_count: 0, entries: [
        { position: 0, spotify_track_id: 'one', title: 'First Song', artists: ['The Lanterns'], album: 'Low Tide', duration_ms: 180000, isrc: 'ONE', is_local: false, uri: null, added_at: null, recording_mbid: 'mbid-one', candidate_mbids: [], mbid_status: 'found', library_status: 'present', library_match: null, library_song_id: '1' },
        { position: 1, spotify_track_id: 'two', title: 'Missing Song', artists: ['Slow River'], album: 'Far Shore', duration_ms: 200000, isrc: 'TWO', is_local: false, uri: null, added_at: null, recording_mbid: null, candidate_mbids: [], mbid_status: 'not_found', library_status: 'missing', library_match: null, library_song_id: null },
      ] });
      return json({});
    });
    renderApp(connectedApi(), '/playlists/12');
    const list = await screen.findByRole('list', { name: 'Playlist songs' });
    const entries = within(list).getAllByRole('listitem');
    expect(entries.map((entry) => entry.textContent)).toEqual([expect.stringContaining('First Song'), expect.stringContaining('Missing Song')]);
    expect(entries[1]).toHaveTextContent('missing');
    expect(entries[1]).toHaveTextContent('not found');
  });
});
