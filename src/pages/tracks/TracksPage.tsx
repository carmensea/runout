import { useEffect, useRef, useState } from 'react';
import { Link, useSearchParams } from 'react-router-dom';
import { useNav } from '../../app/useNav';
import { LoadingState, MessageState } from '../../components/states/States';
import stateStyles from '../../components/states/States.module.css';
import { useAppData } from '../../data/AppDataContext';
import type { TrackListPage, TrackListRow } from '../../data/types';
import { serializePeriod } from '../../lib/period';
import { usePeriod } from '../../state/PeriodContext';
import pageStyles from '../overview/OverviewPage.module.css';
import styles from './TracksPage.module.css';

export function TracksPage() {
  const { api, fmt } = useAppData();
  const { current, withPeriod } = usePeriod();
  const nav = useNav();
  const [params, setParams] = useSearchParams();
  const query = params.get('q') ?? '';
  const [search, setSearch] = useState({ query, value: query });
  const [retry, setRetry] = useState(0);
  const attempt = useRef(0);
  const moreController = useRef<AbortController | null>(null);
  const periodKey = serializePeriod(current);
  const requestKey = `${periodKey}\n${query}\n${retry}`;
  type PageState = { key: string; status: 'loading' } | { key: string; status: 'error'; error: Error } | { key: string; status: 'success'; data: TrackListPage; rows: TrackListRow[] };
  const [state, setState] = useState<PageState>({ key: requestKey, status: 'loading' });
  const [more, setMore] = useState({ key: requestKey, loading: false });
  if (search.query !== query) setSearch({ query, value: query });
  if (state.key !== requestKey) setState({ key: requestKey, status: 'loading' });
  const input = search.query === query ? search.value : query;
  const loadingMore = more.key === requestKey && more.loading;

  useEffect(() => {
    if (input === query) return;
    const timer = window.setTimeout(() => {
      setParams((previous) => {
        const next = new URLSearchParams(previous);
        if (input.trim()) next.set('q', input.trim());
        else next.delete('q');
        return next;
      }, { replace: true });
    }, 250);
    return () => window.clearTimeout(timer);
  }, [input, query, setParams]);

  useEffect(() => {
    moreController.current?.abort();
    const controller = new AbortController();
    const request = ++attempt.current;
    api.getTracks(current, query, null, controller.signal).then(
      (data) => request === attempt.current && setState({ key: requestKey, status: 'success', data, rows: data.tracks }),
      (error: unknown) => !controller.signal.aborted && request === attempt.current && setState({ key: requestKey, status: 'error', error: error instanceof Error ? error : new Error(String(error)) }),
    );
    return () => controller.abort();
    // The serialised period is the request identity.
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [api, periodKey, query, retry, requestKey]);

  useEffect(() => { document.title = 'Tracks · Runout'; }, []);

  async function loadMore() {
    if (state.status !== 'success' || !state.data.next_cursor || loadingMore) return;
    const controller = new AbortController();
    moreController.current?.abort();
    moreController.current = controller;
    setMore({ key: requestKey, loading: true });
    try {
      const data = await api.getTracks(current, query, state.data.next_cursor, controller.signal);
      if (controller.signal.aborted) return;
      setState((previous) => previous.key === requestKey && previous.status === 'success' ? { key: requestKey, status: 'success', data, rows: [...previous.rows, ...data.tracks] } : previous);
    } catch (error) {
      if (controller.signal.aborted) return;
      setState({ key: requestKey, status: 'error', error: error instanceof Error ? error : new Error(String(error)) });
    } finally {
      if (!controller.signal.aborted) setMore({ key: requestKey, loading: false });
    }
  }

  return (
    <main id="main" className={pageStyles.main}>
      <header className={pageStyles.header}><div><div className="eyebrow">04 / Tracks</div><h1 className={pageStyles.title}>Tracks</h1>{state.status === 'success' && <p className={pageStyles.intro}>{fmt.count(state.data.total_tracks)} tracks · {fmt.count(state.data.total_plays)} plays in this period</p>}</div></header>
      <label className={styles.search}><span>Search tracks</span><input type="search" value={input} onChange={(event) => setSearch({ query, value: event.target.value })} placeholder="Search by track or artist" /></label>
      {state.status === 'loading' && <LoadingState label="Loading tracks" />}
      {state.status === 'error' && <MessageState icon="error" tone="error" message="Tracks could not be loaded." detail={state.error.message}><div className={stateStyles.actions}><button type="button" className={stateStyles.secondary} onClick={() => setRetry((value) => value + 1)}>Try again</button></div></MessageState>}
      {state.status === 'success' && state.rows.length === 0 && <MessageState message={query ? `No tracks match “${query}”` : 'No tracks in this period'} />}
      {state.status === 'success' && state.rows.length > 0 && <><div className={styles.tableWrap}><table className={styles.table}><caption className="sr-only">Tracks ranked for the selected period</caption><thead><tr><th>#</th><th>Track</th><th>Artist</th><th>Album</th><th className={styles.num}>Plays</th><th>Share</th><th>First</th><th>Last</th><th>History</th></tr></thead><tbody>{state.rows.map((track) => <tr key={track.key}>
        <td className={styles.rank}>{track.rank}</td>
        <th scope="row">{nav.has('memories') ? <Link to={withPeriod(`/tracks/${encodeURIComponent(track.key)}`)}>{track.name}</Link> : track.name}</th>
        <td><Link to={withPeriod(`/artists/${encodeURIComponent(track.artist.key)}`)}>{track.artist.name}</Link></td>
        <td>{track.album ? <Link to={withPeriod(`/albums/${encodeURIComponent(track.album.key)}`)}>{track.album.name}</Link> : '—'}</td>
        <td className={styles.num}>{fmt.count(track.plays)}</td>
        <td><span className={styles.shareText}>{fmt.percent(track.share, 1)}</span><span className={styles.shareBar} aria-hidden="true"><span style={{ width: `${Math.min(100, track.share * 100)}%` }} /></span></td>
        <td>{fmt.date(track.first_play_at)}</td><td>{fmt.date(track.last_play_at)}</td><td>since {track.first_ever_play_at.slice(0, 4)}</td>
      </tr>)}</tbody></table></div>{state.data.next_cursor && <button type="button" className={styles.more} disabled={loadingMore} onClick={loadMore}>{loadingMore ? 'Loading…' : 'Load more'}</button>}</>}
    </main>
  );
}
