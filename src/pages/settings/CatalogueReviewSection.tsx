import { useState } from 'react';
import stateStyles from '../../components/states/States.module.css';
import { ApiError } from '../../data/api';
import { useAppData } from '../../data/AppDataContext';
import type { CatalogueDecision, CatalogueEntity, CatalogueReviewItem } from '../../data/types';
import { usePolling } from '../../hooks/usePolling';
import styles from './Settings.module.css';

const LEVEL = { artist: 'Artist', album: 'Album', track: 'Recording' } as const;
const SAME = { artist: 'Same artist', album: 'Same album', track: 'Same recording' } as const;

/**
 * Settings → Listening history → Catalogue matches: which artist, album or recording plays belong to
 * (docs/navidrome-plan.md §1.10). Decisions move catalogue links only; no play is added, removed or
 * changed. Hidden when there is nothing to decide.
 */
export function CatalogueReviewSection() {
  const { api } = useAppData();
  const queue = usePolling((signal) => api.catalogue.reviews(signal), () => 60_000);
  const [notice, setNotice] = useState<string | null>(null);

  if (queue.status === 'loading') return null;
  if (queue.status === 'error') return <p className={styles.error} role="alert">Catalogue matches couldn’t be loaded.</p>;
  const { items, total, enabled } = queue.data;
  if (total === 0) return null;

  return (
    <section aria-labelledby="catalogue-review-title">
      <h3 id="catalogue-review-title" className={styles.panelTitle}>Catalogue matches</h3>
      <p className={styles.lede}>
        {total} {total === 1 ? 'question about which artist, album or recording plays belong to' : 'questions about which artist, album or recording plays belong to'}.
        Deciding moves only these links; no play is added, removed or changed.
      </p>
      {!enabled && (
        <p className={styles.note} role="status">
          Catalogue decisions are switched off on this server (CATALOGUE_DECISIONS_ENABLED), so these can be read but not decided.
        </p>
      )}
      {notice && <p className={styles.note} role="status">{notice}</p>}
      <div>
        {items.map((item) => (
          <CatalogueItem key={`${item.id}-${item.version}`} item={item} enabled={enabled}
            onDecided={(message) => { setNotice(message); queue.refresh(); }} />
        ))}
      </div>
    </section>
  );
}

function entityText(e: CatalogueEntity): string {
  return `${e.name}${e.artist ? ` by ${e.artist}` : ''}`;
}

function CatalogueItem({ item, enabled, onDecided }: { item: CatalogueReviewItem; enabled: boolean; onDecided(message: string | null): void }) {
  const { api } = useAppData();
  const [pending, setPending] = useState<string | null>(null);
  const [confirming, setConfirming] = useState<CatalogueEntity | null>(null);
  const [failed, setFailed] = useState(false);
  const busy = !enabled || pending !== null;
  const reported = `${item.reported.artist} – ${item.reported.track}${item.reported.album ? ` (${item.reported.album})` : ''}`;

  async function decide(decision: CatalogueDecision, candidate?: CatalogueEntity, confirm = false) {
    setPending(`${decision}:${candidate?.id ?? ''}`);
    setFailed(false);
    try {
      await api.catalogue.decide(item, decision, { candidateId: candidate?.id, confirm });
      onDecided(null);
    } catch (e) {
      if (e instanceof ApiError && e.code === 'changed') onDecided('That question changed while it was open. Here it is as it is now.');
      else setFailed(true);
    } finally {
      setPending(null);
      setConfirming(null);
    }
  }

  return (
    <article className={styles.item} aria-label={`${LEVEL[item.level]}: ${reported}`}>
      <div className={styles.itemHead}>
        <span className={`${styles.tag} ${styles.tagAttention}`}>{item.kind === 'possible_match' ? `${LEVEL[item.level]}: possible match` : `${LEVEL[item.level]}: which one?`}</span>
        <span className={styles.label}>{item.plays} {item.plays === 1 ? 'play' : 'plays'} with these names</span>
      </div>
      <span className={styles.rowTitle}>{reported}</span>
      {item.current && (
        <span className={styles.rowBody}>
          Now linked to {entityText(item.current)}, {item.current.mbid ? `MusicBrainz ${item.current.mbid}` : 'known only by name'}, {item.current.plays} {item.current.plays === 1 ? 'play' : 'plays'}
        </span>
      )}
      <ul className={styles.list}>
        {item.candidates.map((c) => (
          <li key={c.id} className={styles.actions}>
            <span className={styles.rowBody}>
              {entityText(c)}, {c.mbid ? `MusicBrainz ${c.mbid}` : 'known only by name'}, {c.plays} {c.plays === 1 ? 'play' : 'plays'}
            </span>
            {item.kind === 'possible_match' && item.current && (
              <button type="button" className={stateStyles.primary} disabled={busy || confirming !== null} onClick={() => setConfirming(c)}>
                {SAME[item.level]}
              </button>
            )}
            <button type="button" className={stateStyles.secondary} disabled={busy || confirming !== null} onClick={() => decide('resolve', c)}>
              {pending === `resolve:${c.id}` ? 'Saving' : item.kind === 'possible_match' ? 'Only these plays' : 'This one'}
            </button>
          </li>
        ))}
      </ul>
      <div className={styles.actions}>
        <button type="button" className={stateStyles.secondary} disabled={busy || confirming !== null} onClick={() => decide('reject')}>
          {pending === 'reject:' ? 'Saving' : 'None of these'}
        </button>
      </div>
      {confirming && item.current && (
        <div className={styles.confirm} role="group" aria-label="Confirm decision">
          <span>
            Join {entityText(item.current)} ({item.current.plays} {item.current.plays === 1 ? 'play' : 'plays'}, every name linked to it) with{' '}
            {entityText(confirming)}? Plays stay as they are; only what they are counted under changes.
          </span>
          <div className={styles.actions}>
            <button type="button" className={stateStyles.primary} disabled={pending !== null} onClick={() => decide('approve', confirming, true)}>
              {pending ? 'Saving' : 'Join them'}
            </button>
            <button type="button" className={stateStyles.secondary} disabled={pending !== null} onClick={() => setConfirming(null)}>Cancel</button>
          </div>
        </div>
      )}
      {failed && <p className={styles.error} role="alert">That decision didn’t save. Try again.</p>}
    </article>
  );
}
