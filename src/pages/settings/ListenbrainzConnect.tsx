import { useState } from 'react';
import stateStyles from '../../components/states/States.module.css';
import { useAppData } from '../../data/AppDataContext';
import type { ListenbrainzSource } from '../../data/types';
import { describeListenbrainzError } from '../../lib/listenbrainzErrors';
import styles from './Settings.module.css';

/**
 * The token form shared by Settings → Sources and the welcome page: the token proves the account
 * is yours, is checked once with ListenBrainz, and is never kept or shown.
 */
export function ListenbrainzConnectForm({ state, onConnected }: { state: ListenbrainzSource['state']; onConnected(): void }) {
  const { api } = useAppData();
  const [token, setToken] = useState('');
  const [pending, setPending] = useState(false);
  const [acknowledged, setAcknowledged] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const inputId = 'listenbrainz-token';
  const label = state === 'not_connected' ? 'Connect ListenBrainz' : 'Connect ListenBrainz again';

  async function connect() {
    setPending(true);
    setError(null);
    try {
      await api.sources.connectListenbrainz(token.trim(), true);
      setToken('');
      setAcknowledged(false);
      onConnected();
    } catch (e) {
      setError(describeListenbrainzError(e));
    } finally {
      setPending(false);
    }
  }

  return (
    <>
      <span className={styles.note}>
        ListenBrainz history is public and published as open data.
      </span>
      <details className={styles.technical}>
        <summary>Token help</summary>
        <span>Open ListenBrainz Settings and copy the user token. Runout checks it once and never stores it.</span>
      </details>
      <label className={styles.fieldLabel} htmlFor={inputId}>
        ListenBrainz user token
        <input id={inputId} className={styles.select} type="password" autoComplete="off" value={token} onChange={(e) => setToken(e.target.value)} />
      </label>
      <label className={styles.checkLabel}>
        <input type="checkbox" required checked={acknowledged} onChange={(e) => setAcknowledged(e.target.checked)} />
        I understand
      </label>
      <div className={styles.actions}>
        <button type="button" className={stateStyles.primary} disabled={pending || token.trim() === '' || !acknowledged} onClick={connect}>
          {pending ? 'Checking with ListenBrainz' : label}
        </button>
      </div>
      {error && <p className={styles.error} role="alert">{error}</p>}
    </>
  );
}

/**
 * How plays reach ListenBrainz in the first place: its Spotify connection, or a scrobbler for
 * YouTube Music. Once the account is connected the list is about adding a player, and what Runout
 * keeps is already on the panel above.
 */
export function ListenbrainzHelp({ connected = false }: { connected?: boolean }) {
  return (
    <details className={styles.technical}>
      <summary>{connected ? 'Adding a player that reports to ListenBrainz' : 'Getting your plays into ListenBrainz'}</summary>
      <dl className={styles.help}>
        <div className={styles.helpItem}>
          <dt>Spotify</dt>
          <dd>
            In ListenBrainz Settings → Music services, connect Spotify and enable recording. This route is not yet checked; direct Spotify is preferred.
          </dd>
        </div>
        <div className={styles.helpItem}>
          <dt>YouTube Music on Android</dt>
          <dd>
            Install Pano Scrobbler, add ListenBrainz, and paste the user token. This route is checked.
          </dd>
        </div>
        <div className={styles.helpItem}>
          <dt>YouTube Music in a browser</dt>
          <dd>
            Install Web Scrobbler, add ListenBrainz under Accounts, and paste the user token. This route is checked.
          </dd>
        </div>
        {!connected && (
          <div className={styles.helpItem}>
            <dt>What Runout keeps</dt>
            <dd>
              Connecting publishes nothing new. ListenBrainz stays public; Runout’s copy is private to your account.
            </dd>
          </div>
        )}
      </dl>
    </details>
  );
}
