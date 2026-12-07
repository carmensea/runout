import { createContext, useContext } from 'react';
import type { PlaylistApi } from '../../data/playlists';

export interface PlaylistAvailability {
  api: PlaylistApi;
  available: boolean;
  loading: boolean;
}

export const PlaylistAvailabilityContext = createContext<PlaylistAvailability | null>(null);

export function usePlaylistAvailability(): PlaylistAvailability {
  const value = useContext(PlaylistAvailabilityContext);
  if (!value) throw new Error('usePlaylistAvailability must be used inside <PlaylistAvailabilityProvider>');
  return value;
}
