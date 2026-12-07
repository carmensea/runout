import { Navigate, Route, Routes } from 'react-router-dom';
import { useNav } from './useNav';
import { AppShell } from '../components/shell/AppShell';
import { GenrePage } from '../pages/genres/GenrePage';
import { LovedPage } from '../pages/loved/LovedPage';
import { MemoriesPage } from '../pages/memories/MemoriesPage';
import { TrackPage } from '../pages/tracks/TrackPage';
import { TimeMachinePage } from '../pages/time-machine/TimeMachinePage';
import { OnboardingPage } from '../pages/onboarding/OnboardingPage';
import { OverviewPage } from '../pages/overview/OverviewPage';
import { PendingScreen } from '../pages/PendingScreen';
import { SettingsScreen } from '../pages/settings/SettingsScreen';
import { LovedProvider } from '../state/LovedContext';
import { PeriodProvider } from '../state/PeriodContext';
import { PlaylistAvailabilityProvider } from '../pages/playlists/PlaylistAvailability';
import { PlaylistsPage } from '../pages/playlists/PlaylistsPage';
import { PlaylistDetailPage } from '../pages/playlists/PlaylistDetailPage';

export function App() {
  return <PlaylistAvailabilityProvider><AppRoutes /></PlaylistAvailabilityProvider>;
}

function AppRoutes() {
  const nav = useNav();
  // Pages behind a flag exist only for accounts that have it; while the account is unknown they
  // render, and the API answers for it.
  const memories = nav.loading || nav.has('memories');
  // Playlists are discovered by a dedicated status probe. Avoid mounting the page (and starting
  // its list/missing requests) until that probe has succeeded.
  const playlists = nav.has('spotify_playlists');
  const playlistRoute = nav.loading || playlists;
  return (
    <PeriodProvider>
      <LovedProvider>
      <Routes>
        <Route element={<AppShell />}>
          <Route path="/" element={<Navigate to="/overview" replace />} />
          <Route path="/overview" element={<OverviewPage />} />
          <Route path="/time-machine" element={<TimeMachinePage />} />
          <Route path="/genres/:slug" element={<GenrePage />} />
          <Route path="/loved" element={<LovedPage />} />
          <Route path="/artists" element={<PendingScreen eyebrow="03 / Artists" title="Artists" description="Every artist in your history, ranked for the selected period." />} />
          <Route path="/artists/:artistId" element={<PendingScreen eyebrow="03 / Artists" title="Artist" description="Listening history for one artist: monthly scrobbles, rotation periods and first scrobble." />} />
          <Route path="/albums/:albumId" element={<PendingScreen eyebrow="03 / Artists" title="Album" description="Listening history for one album." />} />
          <Route path="/tracks" element={<PendingScreen eyebrow="04 / Tracks" title="Tracks" description="Every track in your history, ranked for the selected period." />} />
          {memories && <Route path="/tracks/:trackId" element={<TrackPage />} />}
          {memories && <Route path="/memories" element={<MemoriesPage />} />}
          {playlistRoute && <Route path="/playlists" element={playlists ? <PlaylistsPage /> : null} />}
          {playlistRoute && <Route path="/playlists/:id" element={playlists ? <PlaylistDetailPage /> : null} />}
          <Route path="/lyrics" element={<PendingScreen eyebrow={nav.eyebrow('lyrics')} title="Lyrics" planned description="Lyrics search across songs in your own history, with excerpts only where a licensed provider allows them." />} />
          <Route path="/mood" element={<PendingScreen eyebrow={nav.eyebrow('mood')} title="Mood" planned description="How the music you played shifts over time, from fixed and visible tag lists. It describes the music, not you." />} />
          <Route path="/settings" element={<SettingsScreen />} />
          <Route path="/welcome" element={<OnboardingPage />} />
          <Route path="/connect" element={<PendingScreen eyebrow="Onboarding" title="Connect a listening source" description="Connect Spotify, or Last.fm for the archive's owner, and Runout records what it reports." />} />
          <Route path="*" element={<PendingScreen eyebrow="Not found" title="Page not found" description="There is no page at this address." />} />
        </Route>
      </Routes>
      </LovedProvider>
    </PeriodProvider>
  );
}
