import { useCallback, useEffect, useRef, useState } from 'react';
import { Link } from 'react-router-dom';
import type { PlaylistRun, PlaylistStatus } from '../../data/playlists';
import { usePolling } from '../../hooks/usePolling';
import { LoadingState, MessageState } from '../../components/states/States';
import pageStyles from '../overview/OverviewPage.module.css';
import { usePlaylistAvailability } from './playlistAvailabilityContext';
import styles from './Playlists.module.css';

function duration(milliseconds: number | null) {
  if (milliseconds == null) return '—';
  const seconds = Math.floor(milliseconds / 1000);
  return `${Math.floor(seconds / 60)}:${String(seconds % 60).padStart(2, '0')}`;
}

function runActive(run: PlaylistRun | null) {
  return run?.state === 'queued' || run?.state === 'running';
}

export function PlaylistsPage() {
  const { api } = usePlaylistAvailability();
  const status = usePolling((signal) => api.status(signal), (data) => data && (runActive(data.run) || data.mbid_pending > 0) ? 10_000 : null);
  const playlists = usePolling((signal) => api.list(signal), () => null);
  const missing = usePolling((signal) => api.missing(signal), () => null);
  const [importState, setImportState] = useState<{ busy: boolean; run: PlaylistRun | null; error: string | null }>({ busy: false, run: null, error: null });
  const statusData = status.status === 'success' ? status.data : null;
  const shownRun = importState.run && statusData?.run?.id !== importState.run.id ? importState.run : statusData?.run ?? importState.run;
  const previousStatus = useRef<PlaylistStatus | null>(null);
  const lastMbidRefreshAt = useRef<number | null>(null);
  const refreshPlaylists = playlists.refresh;
  const refreshMissing = missing.refresh;
  const refreshLists = useCallback(() => {
    refreshPlaylists();
    refreshMissing();
  }, [refreshMissing, refreshPlaylists]);
  const orderedPlaylists = playlists.status === 'success'
    ? [...playlists.data.filter((playlist) => playlist.spotify_id === 'liked'), ...playlists.data.filter((playlist) => playlist.spotify_id !== 'liked')]
    : [];

  useEffect(() => { document.title = 'Playlists · Runout'; }, []);
  useEffect(() => {
    if (!statusData) return;
    const previous = previousStatus.current;
    const runFinished = previous !== null && runActive(previous.run) && !runActive(statusData.run);
    const mbidPendingDecreased = previous !== null && statusData.mbid_pending < previous.mbid_pending;
    const now = Date.now();
    const mbidRefreshDue = mbidPendingDecreased && (lastMbidRefreshAt.current === null || now - lastMbidRefreshAt.current >= 30_000);
    if (runFinished || mbidRefreshDue) {
      refreshLists();
      if (mbidPendingDecreased) lastMbidRefreshAt.current = now;
    }
    previousStatus.current = statusData;
  }, [refreshLists, statusData]);

  async function startImport() {
    setImportState({ busy: true, run: null, error: null });
    try {
      const result = await api.startImport();
      setImportState({ busy: false, run: result.run, error: null });
      refreshLists();
      status.refresh();
    } catch (error) {
      setImportState({ busy: false, run: null, error: error instanceof Error ? error.message : String(error) });
    }
  }

  return (
    <main id="main" className={pageStyles.main}>
      <header className={pageStyles.header}>
        <div><div className="eyebrow">Playlists</div><h1 className={pageStyles.title}>Playlists</h1><p className={pageStyles.intro}>See what Spotify playlists contain, and which songs still need a home in your library.</p></div>
      </header>

      {status.status === 'loading' && <LoadingState label="Loading playlist status" />}
      {status.status === 'error' && <MessageState tone="error" icon="error" message="Playlist status could not be loaded." detail={status.error.message} />}
      {statusData && (
        <section className={styles.panel} aria-labelledby="playlist-status-heading">
          <div className={styles.panelHead}>
            <div><h2 id="playlist-status-heading">Import status</h2><p className={styles.runState}>{shownRun ? `${shownRun.state}${shownRun.finished_at ? ` · ${new Date(shownRun.finished_at).toLocaleString()}` : shownRun.started_at ? ` · started ${new Date(shownRun.started_at).toLocaleString()}` : ''}` : 'Not imported yet'}</p></div>
            <button type="button" className={styles.primary} onClick={startImport} disabled={importState.busy || runActive(shownRun)}>{importState.busy ? 'Starting…' : runActive(shownRun) ? 'Import running' : 'Import from Spotify'}</button>
          </div>
          {statusData.needs_reconnect && <p className={styles.notice}>Reconnect Spotify in Settings to allow reading playlists. <Link to="/settings">Open Settings</Link></p>}
          {!statusData.navidrome_configured && <p className={styles.notice}>Navidrome library not connected: every song shows as unknown.</p>}
          {importState.run && !runActive(importState.run) && <p role="status">Import request accepted.</p>}
          {importState.run && runActive(importState.run) && <p role="status">Import is {importState.run.state}.</p>}
          {importState.error && <p className={styles.error} role="alert">{importState.error}</p>}
          <dl className={styles.stats}>
            <div><dt>Playlists</dt><dd>{statusData.counts.readable} readable · {statusData.counts.unreadable} unreadable</dd></div>
            <div><dt>Songs</dt><dd>{statusData.counts.tracks}</dd></div>
            <div><dt>MusicBrainz</dt><dd>{statusData.counts.mbid.found} found · {statusData.mbid_pending} pending</dd></div>
            <div><dt>Library</dt><dd>{statusData.counts.library.present} in library · {statusData.counts.library.missing} missing · {statusData.counts.library.unknown} unknown</dd></div>
          </dl>
          {shownRun?.last_error && <p className={styles.error}>Last import error: {shownRun.last_error}</p>}
        </section>
      )}

      <section className={styles.section} aria-labelledby="missing-heading">
        <div className={styles.sectionHead}><div><h2 id="missing-heading">Missing songs</h2>{missing.status === 'success' && <p>{missing.data.unknown} songs still have unknown library status.</p>}</div><a className={styles.secondary} href={api.missingCsvUrl()} download>Download CSV</a></div>
        {missing.status === 'loading' && <p role="status">Loading missing songs…</p>}
        {missing.status === 'error' && <p className={styles.error} role="alert">Missing songs could not be loaded: {missing.error.message}</p>}
        {missing.status === 'success' && missing.data.songs.length === 0 && <p>No missing songs found.</p>}
        {missing.status === 'success' && missing.data.songs.length > 0 && (
          <div className={styles.tableWrap}><table><thead><tr><th>Song</th><th>Album</th><th>Time</th><th>Playlists</th><th>Links</th></tr></thead><tbody>
            {missing.data.songs.map((song) => <tr key={song.id}><td><strong>{song.title}</strong><span>{song.artists}</span></td><td>{song.album ?? '—'}</td><td>{duration(song.duration)}</td><td><details><summary title={song.playlists}>{song.playlist_count}</summary>{song.playlists}</details></td><td className={styles.links}>{song.musicbrainz_url && <a href={song.musicbrainz_url}>MusicBrainz</a>}{song.spotify_url && <a href={song.spotify_url}>Spotify</a>}</td></tr>)}
          </tbody></table></div>
        )}
      </section>

      <section className={styles.section} aria-labelledby="playlists-heading">
        <h2 id="playlists-heading">Your playlists</h2>
        {playlists.status === 'loading' && <p role="status">Loading playlists…</p>}
        {playlists.status === 'error' && <p className={styles.error} role="alert">Playlists could not be loaded: {playlists.error.message}</p>}
        {playlists.status === 'success' && playlists.data.length === 0 && <p>No playlists imported yet.</p>}
        {playlists.status === 'success' && <ul className={styles.playlistList}>{orderedPlaylists.map((playlist) => (
          <li key={playlist.id} className={styles.playlistRow}>
            <div><Link to={`/playlists/${playlist.id}`}>{playlist.name}</Link><div className={styles.badges}>{playlist.owned && <span>Owned</span>}{playlist.collaborative && <span>Collaborative</span>}{playlist.status === 'unreadable' && <span>Unreadable</span>}</div>{playlist.unreadable_reason && <p>{playlist.unreadable_reason}</p>}</div>
            <div className={styles.counts}>{playlist.entry_count} songs · {playlist.present_count} present · {playlist.missing_count} missing · {playlist.unknown_count} unknown</div>
          </li>
        ))}</ul>}
      </section>
    </main>
  );
}
