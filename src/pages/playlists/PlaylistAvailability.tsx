import { useMemo, type ReactNode } from 'react';
import { ApiError } from '../../data/api';
import { createPlaylistApi } from '../../data/playlists';
import { useAppData } from '../../data/AppDataContext';
import { useAsync } from '../../data/useAsync';

import { PlaylistAvailabilityContext } from './playlistAvailabilityContext';

export function PlaylistAvailabilityProvider({ children }: { children: ReactNode }) {
  const { specimen } = useAppData();
  const api = useMemo(() => createPlaylistApi(), []);
  const probe = useAsync(specimen ? null : 'spotify-playlists-availability', (signal) => api.status(signal));
  const unavailable = probe.status === 'error' && probe.error instanceof ApiError && probe.error.status === 404;
  const value = { api, available: !specimen && probe.status === 'success', loading: !specimen && probe.status === 'loading' && !unavailable };
  return <PlaylistAvailabilityContext.Provider value={value}>{children}</PlaylistAvailabilityContext.Provider>;
}
