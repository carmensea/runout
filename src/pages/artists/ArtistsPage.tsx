import { useEffect, useRef, useState } from 'react';
import { Link, useSearchParams } from 'react-router-dom';
import { LoadingState, MessageState } from '../../components/states/States';
import stateStyles from '../../components/states/States.module.css';
import { useAppData } from '../../data/AppDataContext';
import type { ArtistListPage, ArtistListRow } from '../../data/types';
import { serializePeriod } from '../../lib/period';
import { usePeriod } from '../../state/PeriodContext';
import pageStyles from '../overview/OverviewPage.module.css';
import styles from './ArtistsPage.module.css';

/** Period-ranked artists with URL-backed search and cursor paging. */
export function ArtistsPage() {
  const { api, fmt } = useAppData();
  const { current, withPeriod } = usePeriod();
  const [params, setParams] = useSearchParams();
  const query = params.get('q') ?? '';
  const [search, setSearch] = useState({ query, value: query });
  const [retry, setRetry] = useState(0);
  const attempt = useRef(0);
  const moreController = useRef<AbortController | null>(null);
  const periodKey = serializePeriod(current);
  const requestKey = `${periodKey}\n${query}\n${retry}`;
  type PageState = { key: string; status: 'loading' } | { key: string; status: 'error'; error: Error } | { key: string; status: 'success'; data: ArtistListPage; rows: ArtistListRow[] };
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
    api.getArtists(current, query, null, controller.signal).then(
      (data) => request === attempt.current && setState({ key: requestKey, status: 'success', data, rows: data.artists }),
      (error: unknown) => !controller.signal.aborted && request === attempt.current && setState({ key: requestKey, status: 'error', error: error instanceof Error ? error : new Error(String(error)) }),
    );
    return () => controller.abort();
    // The serialised period is the request identity.
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [api, periodKey, query, retry, requestKey]);

  useEffect(() => { document.title = 'Artists · Runout'; }, []);

  async function loadMore() {
    if (state.status !== 'success' || !state.data.next_cursor || loadingMore) return;
    const controller = new AbortController();
    moreController.current?.abort();
    moreController.current = controller;
    setMore({ key: requestKey, loading: true });
    try {
      const data = await api.getArtists(current, query, state.data.next_cursor, controller.signal);
      if (controller.signal.aborted) return;
      setState((previous) => previous.key === requestKey && previous.status === 'success' ? { key: requestKey, status: 'success', data, rows: [...previous.rows, ...data.artists] } : previous);
    } catch (error) {
      if (controller.signal.aborted) return;
      setState({ key: requestKey, status: 'error', error: error instanceof Error ? error : new Error(String(error)) });
    } finally {
      if (!controller.signal.aborted) setMore({ key: requestKey, loading: false });
    }
  }

  return (
    <main id="main" className={pageStyles.main}>
      <header className={pageStyles.header}>
        <div>
          <div className="eyebrow">03 / Artists</div>
          <h1 className={pageStyles.title}>Artists</h1>
          {state.status === 'success' && <p className={pageStyles.intro}>{fmt.count(state.data.total_artists)} artists · {fmt.count(state.data.total_plays)} plays in this period</p>}
        </div>
      </header>
      <label className={styles.search}>
        <span>Search artists</span>
        <input type="search" value={input} onChange={(event) => setSearch({ query, value: event.target.value })} placeholder="Search by name" />
      </label>
      {state.status === 'loading' && <LoadingState label="Loading artists" />}
      {state.status === 'error' && (
        <MessageState icon="error" tone="error" message="Artists could not be loaded." detail={state.error.message}>
          <div className={stateStyles.actions}><button type="button" className={stateStyles.secondary} onClick={() => setRetry((value) => value + 1)}>Try again</button></div>
        </MessageState>
      )}
      {state.status === 'success' && state.rows.length === 0 && (
        <MessageState message={query ? `No artists match “${query}”` : 'No artists in this period'} />
      )}
      {state.status === 'success' && state.rows.length > 0 && (
        <>
          <div className={styles.tableWrap}>
            <table className={styles.table}>
              <caption className="sr-only">Artists ranked for the selected period</caption>
              <thead><tr><th>#</th><th>Artist</th><th className={styles.num}>Plays</th><th>Share</th><th>First</th><th>Last</th><th>History</th></tr></thead>
              <tbody>{state.rows.map((artist) => (
                <tr key={artist.key}>
                  <td className={styles.rank}>{artist.rank}</td>
                  <th scope="row"><Link to={withPeriod(`/artists/${encodeURIComponent(artist.key)}`)}>{artist.name}</Link></th>
                  <td className={styles.num}>{fmt.count(artist.plays)}</td>
                  <td><span className={styles.shareText}>{fmt.percent(artist.share, 1)}</span><span className={styles.shareBar} aria-hidden="true"><span style={{ width: `${Math.min(100, artist.share * 100)}%` }} /></span></td>
                  <td>{fmt.date(artist.first_play_at)}</td><td>{fmt.date(artist.last_play_at)}</td><td>since {artist.first_ever_play_at.slice(0, 4)}</td>
                </tr>
              ))}</tbody>
            </table>
          </div>
          {state.data.next_cursor && <button type="button" className={styles.more} disabled={loadingMore} onClick={loadMore}>{loadingMore ? 'Loading…' : 'Load more'}</button>}
        </>
      )}
    </main>
  );
}
