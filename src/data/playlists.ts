import { ApiError, NotAvailableError } from './api';

export interface PlaylistRun {
  id: number;
  state: 'queued' | 'running' | 'completed' | 'failed' | string;
  started_at: string | null;
  finished_at: string | null;
  counts: PlaylistCounts | null;
  last_error: string | null;
}

export interface PlaylistCounts {
  playlists: number;
  readable: number;
  unreadable: number;
  entries: number;
  episodes_skipped: number;
  tracks: number;
  mbid: Record<'pending' | 'found' | 'not_found' | 'ambiguous' | 'no_isrc' | 'error', number>;
  library: Record<'unknown' | 'present' | 'missing', number>;
}

export interface PlaylistStatus {
  run: PlaylistRun | null;
  counts: PlaylistCounts;
  needs_reconnect: boolean;
  navidrome_configured: boolean;
  navidrome_message: string | null;
  mbid_pending: number;
}

export interface SpotifyPlaylist {
  id: number;
  spotify_id: string;
  name: string;
  description: string | null;
  owner_name: string | null;
  owned: boolean;
  collaborative: boolean;
  status: 'readable' | 'unreadable' | string;
  unreadable_reason: string | null;
  position: number;
  tracks_total: number;
  imported_at: string | null;
  removed_at: string | null;
  entry_count: number;
  present_count: number;
  missing_count: number;
  unknown_count: number;
}

export interface PlaylistEntry {
  position: number;
  spotify_track_id: string | null;
  title: string;
  artists: string[];
  album: string | null;
  duration_ms: number | null;
  isrc: string | null;
  is_local: boolean;
  uri: string | null;
  added_at: string | null;
  recording_mbid: string | null;
  candidate_mbids: string[];
  mbid_status: 'pending' | 'found' | 'not_found' | 'ambiguous' | 'no_isrc' | 'error' | string;
  library_status: 'present' | 'missing' | 'unknown' | string;
  library_match: unknown;
  library_song_id: string | null;
}

export interface PlaylistDetail extends SpotifyPlaylist {
  entries: PlaylistEntry[];
}

export interface MissingSong {
  id: number;
  title: string;
  artists: string;
  album: string | null;
  duration: number | null;
  isrc: string | null;
  recording_mbid: string | null;
  mbid_status: string;
  candidate_mbids: string[];
  musicbrainz_url: string | null;
  spotify_url: string | null;
  playlists: string;
  playlist_count: number;
}

export interface MissingSongs { songs: MissingSong[]; unknown: number }

export interface PlaylistApi {
  status(signal?: AbortSignal): Promise<PlaylistStatus>;
  list(signal?: AbortSignal): Promise<SpotifyPlaylist[]>;
  detail(id: string, signal?: AbortSignal): Promise<PlaylistDetail>;
  missing(signal?: AbortSignal): Promise<MissingSongs>;
  startImport(): Promise<{ run: PlaylistRun; started: boolean }>;
  missingCsvUrl(): string;
}

const WRITE_HEADERS = { Accept: 'application/json', 'Content-Type': 'application/json', 'X-Requested-With': 'XMLHttpRequest' };

export function createPlaylistApi(baseUrl = (import.meta.env.VITE_RUNOUT_API_URL as string | undefined) ?? '/api'): PlaylistApi {
  const root = `${baseUrl.replace(/\/+$/, '')}/spotify_playlists`;

  async function get<T>(path: string, signal?: AbortSignal): Promise<T> {
    const res = await fetch(`${root}${path}`, { signal, credentials: 'include', headers: { Accept: 'application/json' } });
    if (res.status === 501) throw new NotAvailableError();
    if (!res.ok) throw new ApiError(res.status, `Request to /api/spotify_playlists${path} failed with HTTP ${res.status}.`);
    return (await res.json()) as T;
  }

  return {
    status: (signal) => get('/status', signal),
    list: async (signal) => (await get<{ playlists: SpotifyPlaylist[] }>('', signal)).playlists,
    detail: (id, signal) => get(`/${encodeURIComponent(id)}`, signal),
    missing: (signal) => get('/missing', signal),
    startImport: async () => {
      const res = await fetch(`${root}/import`, { method: 'POST', credentials: 'include', headers: WRITE_HEADERS, body: JSON.stringify({}) });
      const data = (await res.json().catch(() => null)) as PlaylistRun | ({ error?: string } & Partial<PlaylistRun>) | null;
      if (res.status === 409 && data?.id != null) return { run: data as PlaylistRun, started: false };
      const error = data && 'error' in data ? data.error ?? null : null;
      if (!res.ok || data?.id == null) throw new ApiError(res.status, `Request to /api/spotify_playlists/import failed with HTTP ${res.status}.`, error, data);
      return { run: data as PlaylistRun, started: true };
    },
    missingCsvUrl: () => `${root}/missing.csv`,
  };
}
