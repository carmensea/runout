import { useEffect } from 'react';
import { Link, useParams } from 'react-router-dom';
import { LoadingState, MessageState } from '../../components/states/States';
import { useAsync } from '../../data/useAsync';
import pageStyles from '../overview/OverviewPage.module.css';
import { usePlaylistAvailability } from './playlistAvailabilityContext';
import styles from './Playlists.module.css';

function mbid(entry: { mbid_status: string; recording_mbid: string | null }) {
  if (entry.mbid_status === 'found' && entry.recording_mbid) return <a href={`https://musicbrainz.org/recording/${encodeURIComponent(entry.recording_mbid)}`}>MusicBrainz</a>;
  if (entry.mbid_status === 'ambiguous') return 'several candidates';
  if (entry.mbid_status === 'not_found') return 'not found';
  if (entry.mbid_status === 'no_isrc') return 'no ISRC';
  return entry.mbid_status;
}

export function PlaylistDetailPage() {
  const { id = '' } = useParams();
  const { api } = usePlaylistAvailability();
  const detail = useAsync(id ? `playlist:${id}` : null, (signal) => api.detail(id, signal));
  const data = detail.status === 'success' ? detail.data : null;
  useEffect(() => { document.title = `${data?.name ?? 'Playlist'} · Runout`; }, [data?.name]);
  return <main id="main" className={pageStyles.main}>
    <Link className={styles.back} to="/playlists">← All playlists</Link>
    {detail.status === 'loading' && <LoadingState label="Loading playlist" />}
    {detail.status === 'error' && <MessageState tone="error" icon="error" message="This playlist could not be loaded." detail={detail.error.message} />}
    {data && <><header className={pageStyles.header}><div><div className="eyebrow">Playlist</div><h1 className={pageStyles.title}>{data.name}</h1><p className={pageStyles.intro}>{data.entry_count} songs · {data.present_count} present · {data.missing_count} missing · {data.unknown_count} unknown</p></div></header>
      {data.entries.length === 0 ? <p className={styles.empty}>This playlist has no readable songs.</p> : <ol className={styles.entries} aria-label="Playlist songs">{data.entries.map((entry) => <li key={`${entry.position}-${entry.spotify_track_id ?? entry.title}`} className={entry.library_status === 'missing' ? styles.missingEntry : styles.entry}>
        <span className={styles.position}>{entry.position + 1}</span><div><strong>{entry.title}</strong><span>{entry.artists.join(', ')}{entry.album ? ` · ${entry.album}` : ''}</span></div><span className={styles.mbid}>{mbid(entry)}</span>{entry.library_status === 'missing' && <span className={styles.missingTag}>missing</span>}
      </li>)}</ol>}
    </>}
  </main>;
}
