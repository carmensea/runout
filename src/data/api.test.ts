import { afterEach, describe, expect, it, vi } from 'vitest';
import { createHttpApi } from './api';

afterEach(() => vi.unstubAllGlobals());

describe('imports API', () => {
  it('uploads every file as files[] without setting a multipart Content-Type', async () => {
    const fetch = vi.fn(async () => new Response(JSON.stringify({ imports: [] }), {
      status: 202,
      headers: { 'Content-Type': 'application/json' },
    }));
    vi.stubGlobal('fetch', fetch);
    const files = [new File(['[]'], 'one.json', { type: 'application/json' }), new File(['[]'], 'two.json', { type: 'application/json' })];

    await createHttpApi('/api').imports.uploadSpotifyHistory(files);

    expect(fetch).toHaveBeenCalledTimes(1);
    const [url, init] = fetch.mock.calls[0] as unknown as [string, RequestInit];
    expect(url).toBe('/api/imports/spotify-history');
    expect(init.credentials).toBe('include');
    expect(init.headers).toMatchObject({ Accept: 'application/json', 'X-Requested-With': 'XMLHttpRequest' });
    expect(init.headers).not.toHaveProperty('Content-Type');
    const body = init.body as FormData;
    expect(body.getAll('files[]')).toEqual(files);
  });
});

describe('scrobbler tokens API', () => {
  it('lists, creates and revokes tokens with the normal authenticated write headers', async () => {
    const fetch = vi.fn(async (_url: string, init?: RequestInit) => init?.method === 'DELETE'
      ? new Response(null, { status: 204 })
      : new Response(init?.method === 'POST' ? JSON.stringify({ token: 'rst_secret', item: {} }) : JSON.stringify({ tokens: [], apiRoot: '/api/listenbrainz/1/' }),
        { status: 200, headers: { 'Content-Type': 'application/json' } }));
    vi.stubGlobal('fetch', fetch);
    const api = createHttpApi('/api').scrobblerTokens;

    await api.list();
    await api.create('Pano phone');
    await api.revoke(7);

    expect(fetch).toHaveBeenNthCalledWith(1, '/api/scrobbler-tokens', expect.objectContaining({ credentials: 'include' }));
    expect(fetch).toHaveBeenNthCalledWith(2, '/api/scrobbler-tokens', expect.objectContaining({
      method: 'POST', credentials: 'include', headers: expect.objectContaining({ 'X-Requested-With': 'XMLHttpRequest' }), body: JSON.stringify({ name: 'Pano phone' }),
    }));
    expect(fetch).toHaveBeenNthCalledWith(3, '/api/scrobbler-tokens/7', expect.objectContaining({
      method: 'DELETE', credentials: 'include', headers: expect.objectContaining({ 'X-Requested-With': 'XMLHttpRequest' }),
    }));
  });
});
