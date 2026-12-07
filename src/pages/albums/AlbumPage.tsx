import { useEffect } from 'react';
import { Link, useParams } from 'react-router-dom';
import { useNav } from '../../app/useNav';
import { DataTable } from '../../components/charts/DataTable';
import { MonthlyHistory } from '../../components/charts/MonthlyHistory';
import { Section } from '../../components/layout/Section';
import { LoadingState, MessageState } from '../../components/states/States';
import stateStyles from '../../components/states/States.module.css';
import { Artwork } from '../../components/ui/Artwork';
import { ApiError } from '../../data/api';
import { useAppData } from '../../data/AppDataContext';
import { useAsync } from '../../data/useAsync';
import { usePeriod } from '../../state/PeriodContext';
import statStyles from '../overview/sections/ListeningSection.module.css';
import pageStyles from '../overview/OverviewPage.module.css';
import styles from './AlbumPage.module.css';

export function AlbumPage() {
  const { albumId = '' } = useParams();
  const { api, fmt } = useAppData();
  const { withPeriod } = usePeriod();
  const nav = useNav();
  const album = useAsync(albumId ? `album:${albumId}` : null, (signal) => api.getAlbum(albumId, signal));
  const data = album.status === 'success' ? album.data : null;
  useEffect(() => { document.title = data ? `${data.header.name} · ${data.header.artist.name} · Runout` : 'Album · Runout'; }, [data]);

  if (album.status === 'loading') return <LoadingState label="Loading the album" />;
  if (album.status === 'error') {
    const missing = album.error instanceof ApiError && album.error.status === 404;
    return <main id="main" className={pageStyles.main}><MessageState icon={missing ? 'music_off' : 'error'} tone={missing ? undefined : 'error'} message={missing ? 'This album isn’t in your listening history.' : 'The album could not be loaded.'} detail={missing ? 'Albums appear here through your plays.' : album.error.message}><div className={stateStyles.actions}>{missing ? <Link to={withPeriod('/artists')} className={stateStyles.secondary}>Back to artists</Link> : <button type="button" className={stateStyles.secondary} onClick={album.retry}>Try again</button>}</div></MessageState></main>;
  }

  const d = album.data;
  const h = d.header;
  return (
    <main id="main" className={pageStyles.main}>
      <header className={`${pageStyles.header} ${styles.hero}`}>
        <Artwork src={h.coverUrl} name={h.name} size={180} />
        <div><div className="eyebrow">03 / Album</div><h1 className={pageStyles.title}>{h.name}</h1><p className={styles.artist}>by <Link to={withPeriod(`/artists/${encodeURIComponent(h.artist.key)}`)}>{h.artist.name}</Link></p></div>
      </header>

      <dl className={`${statStyles.stats} ${styles.heroStats}`}>
        {[
          ['Plays', fmt.count(h.totalPlays), 'all time'], ['Rank', `#${fmt.count(h.rankAllTime)}`, 'all time'], ['Share', fmt.percent(h.shareAllTime, 1), 'of all plays'],
          ['Tracks', fmt.count(h.uniqueTracks), 'unique'], ['Listening time', formatListening(h.listeningMs), 'estimated'],
        ].map(([label, value, note]) => <div key={label} className={statStyles.stat}><dt>{label}</dt><dd><span className={statStyles.value}>{value}</span><span className={statStyles.note}>{note}</span></dd></div>)}
      </dl>
      {h.playsMissingDuration > 0 && <p className={styles.durationNote}>{fmt.count(h.playsMissingDuration)} plays without a known length</p>}

      <Section id="discovery" eyebrow="01 / Discovery" title="First and latest" description="Where this album begins and ends in your listening history.">
        <div className={styles.discovery}>
          <p><strong>First played {fmt.date(d.discovery.firstPlay.at)}</strong><span>{d.discovery.firstPlay.track}</span><small>{fmt.count(d.discovery.daysSinceFirst)} days ago</small></p>
          <p><strong>Last played {fmt.date(d.discovery.lastPlay.at)}</strong><span>{d.discovery.lastPlay.track}</span></p>
        </div>
      </Section>

      <Section id="history" eyebrow="02 / Listening history" title="Over time" description="Every month from the first play to the latest, including months with none.">
        <MonthlyHistory months={d.monthly} rotations={d.rotations} />
        {d.rotations.length === 0 ? <p className={styles.plain}>No sustained rotations yet.</p> : <ol className={styles.rotations}>{[...d.rotations].reverse().map((rotation) => <li key={`${rotation.startMonth}-${rotation.endMonth}`}>{fmt.monthShort(rotation.startMonth)} – {fmt.monthShort(rotation.endMonth)} · {fmt.count(rotation.months)} months · {fmt.count(rotation.plays)} plays · peak {fmt.monthShort(rotation.peakMonth)} ({fmt.count(rotation.peakPlays)})</li>)}</ol>}
      </Section>

      <Section id="days" eyebrow="03 / Listening days" title="Days" description={`Local time in ${d.meta.timezone.replace(/_/g, ' ')}.`}>
        <p className={styles.streak}><strong>Longest streak:</strong> {fmt.count(d.days.longestStreak.days)} days in a row, from {fmt.date(d.days.longestStreak.from)} to {fmt.date(d.days.longestStreak.to)}</p>
        <DataTable caption="Top listening days" rows={d.days.topDays} rowKey={(row) => row.date} columns={[
          { header: 'Date', cell: (row) => <span className={row.date === d.days.busiestDay?.date ? styles.busiest : undefined}>{fmt.date(row.date)}{row.date === d.days.busiestDay?.date ? ' · busiest' : ''}</span> },
          { header: 'Plays', numeric: true, cell: (row) => fmt.count(row.plays) },
        ]} />
      </Section>

      <Section id="tracks" eyebrow="04 / Tracks" title="Track breakdown" description="Every track on this album that appears in your listening history.">
        <DataTable caption="Album track breakdown" rows={d.tracks} rowKey={(row) => row.key} columns={[
          { header: 'Track', cell: (row) => nav.has('memories') ? <Link to={withPeriod(`/tracks/${encodeURIComponent(row.key)}`)}>{row.name}</Link> : row.name },
          { header: 'Plays', numeric: true, cell: (row) => fmt.count(row.plays) },
          { header: 'Share', cell: (row) => <span className={styles.share}><span>{fmt.percent(row.share, 1)}</span><i aria-hidden="true"><i style={{ width: `${Math.min(100, row.share * 100)}%` }} /></i></span> },
          { header: 'First', cell: (row) => fmt.date(row.firstPlayAt) }, { header: 'Last', cell: (row) => fmt.date(row.lastPlayAt) },
        ]} />
      </Section>
      <footer className={pageStyles.footer}>Updated {relativeTime(d.meta.computedAt)}</footer>
    </main>
  );
}

function formatListening(ms: number) { const minutes = Math.floor(ms / 60000); return `${Math.floor(minutes / 60)}h ${minutes % 60}m`; }
function relativeTime(iso: string) {
  const seconds = Math.max(0, Math.floor((Date.now() - new Date(iso).getTime()) / 1000));
  if (seconds < 60) return 'just now';
  if (seconds < 3600) return `${Math.floor(seconds / 60)}m ago`;
  if (seconds < 86400) return `${Math.floor(seconds / 3600)}h ago`;
  return `${Math.floor(seconds / 86400)}d ago`;
}
