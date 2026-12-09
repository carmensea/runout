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
