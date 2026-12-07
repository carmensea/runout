import { useEffect } from 'react';
import { Link, useParams } from 'react-router-dom';
import { useNav } from '../../app/useNav';
import { Heatmap, HeatRamp } from '../../components/charts/Heatmap';
import { DataTable } from '../../components/charts/DataTable';
import { Section } from '../../components/layout/Section';
import { LoadingState, MessageState } from '../../components/states/States';
import stateStyles from '../../components/states/States.module.css';
import { Artwork } from '../../components/ui/Artwork';
import { ApiError } from '../../data/api';
import { useAppData } from '../../data/AppDataContext';
import type { ArtistDetail } from '../../data/types';
import { useAsync } from '../../data/useAsync';
import { usePeriod } from '../../state/PeriodContext';
import statStyles from '../overview/sections/ListeningSection.module.css';
import pageStyles from '../overview/OverviewPage.module.css';
import styles from './ArtistPage.module.css';

export function ArtistPage() {
  const { artistId = '' } = useParams();
  const { api, fmt } = useAppData();
  const { withPeriod } = usePeriod();
  const nav = useNav();
  const artist = useAsync(artistId ? `artist:${artistId}` : null, (signal) => api.getArtist(artistId, signal));
  const data = artist.status === 'success' ? artist.data : null;
  useEffect(() => { document.title = data ? `${data.header.name} · Runout` : 'Artist · Runout'; }, [data]);

  if (artist.status === 'loading') return <LoadingState label="Loading the artist" />;
  if (artist.status === 'error') {
    const missing = artist.error instanceof ApiError && artist.error.status === 404;
    return <main id="main" className={pageStyles.main}><MessageState icon={missing ? 'music_off' : 'error'} tone={missing ? undefined : 'error'} message={missing ? 'This artist isn’t in your listening history.' : 'The artist could not be loaded.'} detail={missing ? 'Artists appear here through your plays.' : artist.error.message}><div className={stateStyles.actions}>{missing ? <Link to={withPeriod('/artists')} className={stateStyles.secondary}>Back to artists</Link> : <button type="button" className={stateStyles.secondary} onClick={artist.retry}>Try again</button>}</div></MessageState></main>;
  }

  const d = artist.data;
  const h = d.header;
  const listening = formatListening(h.listeningMs);
  const chips = [...Object.keys(h.genres.broad), ...Object.keys(h.genres.sub), ...(h.kind ? [h.kind] : [])];
  return (
    <main id="main" className={pageStyles.main}>
      <header className={pageStyles.header}>
        <div>
          <div className="eyebrow">03 / Artist</div>
          <h1 className={pageStyles.title}>{h.name}</h1>
          {chips.length > 0 && <ul className={styles.chips} aria-label="Artist genres and kind">{chips.map((chip) => <li key={chip}>{chip}</li>)}</ul>}
        </div>
      </header>

      <dl className={`${statStyles.stats} ${styles.heroStats}`}>
        {[
          ['Plays', fmt.count(h.totalPlays), 'all time'], ['Rank', `#${fmt.count(h.rankAllTime)}`, 'all time'], ['Share', fmt.percent(h.shareAllTime, 1), 'of all plays'],
          ['Tracks', fmt.count(h.uniqueTracks), 'unique'], ['Albums', fmt.count(h.uniqueAlbums), 'unique'], ['Listening time', listening, 'estimated'], ['Played once', fmt.count(h.tracksPlayedOnce), 'tracks'],
        ].map(([label, value, note]) => <div key={label} className={statStyles.stat}><dt>{label}</dt><dd><span className={statStyles.value}>{value}</span><span className={statStyles.note}>{note}</span></dd></div>)}
      </dl>
      {h.playsMissingDuration > 0 && <p className={styles.durationNote}>{fmt.count(h.playsMissingDuration)} plays without a known length</p>}

      <Section id="discovery" eyebrow="01 / Discovery" title="First and latest" description="Where this artist begins and ends in your listening history.">
        <div className={styles.discovery}>
          <p><strong>First heard {fmt.date(d.discovery.firstPlay.at)}</strong><span>{d.discovery.firstPlay.track}{d.discovery.firstPlay.album ? ` · ${d.discovery.firstPlay.album}` : ''}</span><small>{fmt.count(d.discovery.daysSinceFirst)} days ago · #{fmt.count(d.discovery.rankFirstYear)} of the artists you found in {d.discovery.firstYear}</small></p>
          <p><strong>Last played {fmt.date(d.discovery.lastPlay.at)}</strong><span>{d.discovery.lastPlay.track}{d.discovery.lastPlay.album ? ` · ${d.discovery.lastPlay.album}` : ''}</span></p>
        </div>
      </Section>

      <Section id="history" eyebrow="02 / Listening history" title="Over time" description="Every month from the first play to the latest, including months with none.">
        <MonthlyChart data={d} />
        {d.rotations.length === 0 ? <p className={styles.plain}>No sustained rotations yet.</p> : <ol className={styles.rotations}>{[...d.rotations].reverse().map((r) => <li key={`${r.startMonth}-${r.endMonth}`}>{fmt.monthShort(r.startMonth)} – {fmt.monthShort(r.endMonth)} · {fmt.count(r.months)} months · {fmt.count(r.plays)} plays · peak {fmt.monthShort(r.peakMonth)} ({fmt.count(r.peakPlays)})</li>)}</ol>}
      </Section>

      <Section id="when" eyebrow="03 / When you listen" title="Days and hours" description={`Local time in ${d.meta.timezone.replace(/_/g, ' ')}.`}>
        <div className={styles.heatScroll}><div className={styles.heatInner}><Heatmap values={d.days.weekdayHour} format={fmt.count} summary={`Listening by weekday and hour for ${h.name}`} /><HeatRamp /></div></div>
        <p className={styles.streak}><strong>Longest streak:</strong> {fmt.count(d.days.longestStreak.days)} days in a row, from {fmt.date(d.days.longestStreak.from)} to {fmt.date(d.days.longestStreak.to)}</p>
        <DataTable caption="Top listening days" rows={d.days.topDays} rowKey={(row) => row.date} columns={[
          { header: 'Date', cell: (row) => <span className={row.date === d.days.busiestDay?.date ? styles.busiest : undefined}>{fmt.date(row.date)}{row.date === d.days.busiestDay?.date ? ' · busiest' : ''}</span> },
          { header: 'Plays', numeric: true, cell: (row) => fmt.count(row.plays) },
        ]} />
      </Section>

      <Section id="tracks" eyebrow="04 / Tracks" title="Top tracks" description="The twenty tracks played most.">
        <DataTable caption="Top tracks" rows={d.topTracks} rowKey={(row) => row.key} columns={[
          { header: 'Track', cell: (row) => nav.has('memories') ? <Link to={withPeriod(`/tracks/${encodeURIComponent(row.key)}`)}>{row.name}</Link> : row.name },
          { header: 'Album', cell: (row) => row.album ?? '—' }, { header: 'Plays', numeric: true, cell: (row) => fmt.count(row.plays) },
          { header: 'First', cell: (row) => fmt.date(row.firstPlayAt) }, { header: 'Last', cell: (row) => fmt.date(row.lastPlayAt) },
        ]} />
      </Section>

      <Section id="albums" eyebrow="05 / Albums" title="Top albums" description="The ten albums played most.">
        <ul className={styles.albums}>{d.topAlbums.map((album) => <li key={album.key}><Artwork src={album.coverUrl} name={album.name} size={48} /><span>{album.name}</span><strong>{fmt.count(album.plays)} plays</strong></li>)}</ul>
      </Section>
      <footer className={pageStyles.footer}>Updated {relativeTime(d.meta.computedAt)}</footer>
    </main>
  );
}

function MonthlyChart({ data }: { data: ArtistDetail }) {
  const max = Math.max(1, ...data.monthly.map((m) => m.plays));
  const inRotation = (month: string) => data.rotations.some((r) => month >= r.startMonth && month <= r.endMonth);
  return (
    <>
      <div className={styles.monthly} role="img" aria-label={`Monthly plays: ${data.monthly.map((m) => `${m.month} ${m.plays}`).join(', ')}`}>
        {data.monthly.map((m) => <div key={m.month} className={`${styles.monthSlot} ${inRotation(m.month) ? styles.rotationMonth : ''}`} title={`${m.month}: ${m.plays} plays`}><span style={{ height: `${(m.plays / max) * 100}%` }} /></div>)}
      </div>
      <DataTable hidden caption="Monthly plays" rows={data.monthly} rowKey={(row) => row.month} columns={[{ header: 'Month', cell: (row) => row.month }, { header: 'Plays', numeric: true, cell: (row) => row.plays }]} />
    </>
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
