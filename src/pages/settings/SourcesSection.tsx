import { useEffect, useRef, useState } from 'react';
import { Link, useLocation } from 'react-router-dom';
import stateStyles from '../../components/states/States.module.css';
import { ApiError } from '../../data/api';
import { useAppData } from '../../data/AppDataContext';
import type { Import as FileImport, LastfmSync, LastfmSyncRun, ListenbrainzSource, ListeningReviewItem, ListeningSources, ScrobblerToken, SpotifyPoll, SpotifySource } from '../../data/types';
import { usePolling } from '../../hooks/usePolling';
import { describeListenbrainzError } from '../../lib/listenbrainzErrors';
import { ListenbrainzConnectForm, ListenbrainzHelp } from './ListenbrainzConnect';
import { SpotifySetupHelp } from './SpotifySetupHelp';
import styles from './Settings.module.css';

/** Every 30 s while a poll is running or due soon, otherwise every minute. */
const BUSY_INTERVAL = 30_000;
const IDLE_INTERVAL = 60_000;
const IMPORT_INTERVAL = 5_000;

/** What came back from connecting Spotify (`?spotify_error=` on the return to Settings). */
const CONNECT_ERRORS: Record<string, string> = {
  denied: 'Spotify access wasn’t granted, so nothing was connected.',
  state: 'That connection link expired or was opened in another browser. Start again from here.',
  account_taken: 'That Spotify account is already connected to another Runout account.',
  scope: 'Spotify didn’t grant access to your recently played tracks, which Runout needs. Connect again and allow it.',
  forbidden: 'Spotify refused this account. In Development Mode, the account must be added to the Spotify app’s users.',
  spotify_rejected: 'Spotify refused the connection. Try again.',
  spotify_unavailable: 'Spotify couldn’t be reached. Try again in a few minutes.',
  unavailable: 'Spotify isn’t set up on this server yet.',
  signed_out: 'Sign in first, then connect Spotify.',
  rate_limited: 'Rate limited. Try later.',
};

const ACTION_ERRORS: Record<string, string> = {
  ingestion_disabled: 'Storing plays from Spotify is switched off on this server.',
  paused: 'Scrobbling is paused. Resume it first.',
  not_connected: 'Spotify isn’t connected.',
  too_soon: 'Synced moments ago. Try again in a minute.',
};

const POLL_OUTCOMES: Record<SpotifyPoll['outcome'], string> = {
  ok: 'Checked',
  rate_limited: 'Spotify asked Runout to wait',
  quota_exceeded: 'Spotify’s quota for the developer account is used up',
  unauthorized: 'Spotify refused Runout’s access',
  unavailable: 'Spotify couldn’t be reached',
  forbidden: 'Spotify refused',
  needs_reauth: 'Spotify access ended',
  failed: 'Stopped by an error',
  running: 'Checking',
};

/**
 * Settings → Listening sources: Last.fm as the historical archive, Spotify scrobbled directly.
 * Spotify's sync status is its own: the Last.fm import's coverage is under Listening history.
 * Tokens never reach the browser.
 */
export function SourcesSection() {
  const { api, auth } = useAppData();
  const sources = usePolling(
    (signal) => api.sources.status(signal),
    (data) => (data?.spotify.recentPolls?.[0]?.outcome === 'running' || data?.lastfm.sync?.activeRun ? BUSY_INTERVAL : IDLE_INTERVAL),
  );
  const params = new URLSearchParams(useLocation().search);
  const connected = params.get('spotify') === 'connected';
  const error = params.get('spotify_error');

  if (sources.status === 'loading') return <p className={stateStyles.statusText} role="status">Loading your listening sources</p>;
  if (sources.status === 'error') {
    return (
      <div className={styles.panel} role="alert">
        <span>Your listening sources couldn’t be loaded.</span>
        <div className={styles.actions}>
          <button type="button" className={stateStyles.secondary} onClick={sources.refresh}>Try again</button>
        </div>
      </div>
    );
  }
  const spotify = sources.data.spotify;
  const providers = auth.status === 'success' && auth.data?.signedIn === true ? auth.data.providers : undefined;
  const available = (id: string) => providers?.some((provider) => provider.id === id && provider.available);
  const spotifyHosted = providers?.some((provider) => provider.id === 'spotify' && provider.reason === 'hosted_mode');
  const spotifyReason = providers?.find((provider) => provider.id === 'spotify')?.reason;
  const importProviders: FileImport['provider'][] = [];
  if (available('spotify_history')) importProviders.push('spotify_history');
  if (available('listenbrainz_import')) importProviders.push('listenbrainz');
  return (
    <>
      {connected && spotify.state === 'connected' && <p className={styles.note} role="status">Spotify is connected.</p>}
      {error && !(error === 'unavailable' && spotifyReason === 'not_configured') && <p className={styles.error} role="alert">{CONNECT_ERRORS[error] ?? 'Spotify couldn’t be connected. Try again.'}</p>}
      <LastfmPanel lastfm={sources.data.lastfm} onChanged={sources.refresh} />
      {!spotifyHosted && <SpotifyPanel spotify={spotify} connectAvailable={available('spotify')} reason={spotifyReason} onChanged={sources.refresh} />}
      {importProviders.length > 0 && <HistoryFilePanels providers={importProviders} />}
      {available('scrobbler') && <ScrobblerTokensPanel />}
      {sources.data.listenbrainz.enabled && <ListenbrainzPanel listenbrainz={sources.data.listenbrainz} onChanged={sources.refresh} />}
      {heldForReview(sources.data) > 0 && <ReviewPanel onChanged={sources.refresh} />}
    </>
  );
}

const SCROBBLER_ERRORS: Record<string, string> = {
  invalid_name: 'Enter a name between 1 and 60 characters.',
  too_many_tokens: 'All 10 token slots are in use. Revoke one before creating another.',
  ingestion_disabled: 'Scrobbler apps are switched off on this server.',
  rate_limited: 'Rate limited. Try later.',
  not_found: 'That token could not be found. Reload the page and try again.',
};

function ScrobblerTokensPanel() {
  const { api, fmt, operator, timeZone } = useAppData();
  const listing = usePolling((signal) => api.scrobblerTokens.list(signal), () => null);
  const [name, setName] = useState('');
  const [pending, setPending] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const [created, setCreated] = useState<{ token: string; apiRoot: string } | null>(null);
  const [confirming, setConfirming] = useState<number | null>(null);
  const tokens = listing.status === 'success'
    ? [...listing.data.tokens].sort((a, b) => Number(a.revokedAt !== null) - Number(b.revokedAt !== null)
      || b.createdAt.localeCompare(a.createdAt) || b.id - a.id)
    : [];
  const activeCount = tokens.filter((token) => token.revokedAt === null).length;
  const atCap = activeCount >= 10;

  async function create() {
    const trimmed = name.trim();
    if (!trimmed || trimmed.length > 60 || pending || atCap || operator || listing.status !== 'success') return;
    setPending(true);
    setError(null);
    try {
      const result = await api.scrobblerTokens.create(trimmed);
      setCreated({ token: result.token, apiRoot: listing.data.apiRoot });
      setName('');
      listing.refresh();
    } catch (e) {
      const code = e instanceof ApiError ? e.code : null;
      setError((code && SCROBBLER_ERRORS[code]) ?? 'That token could not be created. Try again.');
    } finally {
      setPending(false);
    }
  }

  async function revoke(id: number) {
    setPending(true);
    setError(null);
    try {
      await api.scrobblerTokens.revoke(id);
      setConfirming(null);
      listing.refresh();
    } catch (e) {
      const code = e instanceof ApiError ? e.code : null;
      setError((code && SCROBBLER_ERRORS[code]) ?? 'That token could not be revoked. Try again.');
    } finally {
      setPending(false);
    }
  }

  return (
    <section className={styles.panel} aria-labelledby="source-scrobbler-apps">
      <span id="source-scrobbler-apps" className={styles.panelTitle}>Scrobbler apps</span>
      <span>Send plays privately to Runout. Create one token per app.</span>
      <span className={styles.note}>New tokens are shown once.</span>
      <label className={styles.fieldLabel}>
        App name
        <input
          type="text"
          value={name}
          minLength={1}
          maxLength={60}
          placeholder="Pano Scrobbler on my phone"
          disabled={Boolean(operator) || pending || atCap || listing.status !== 'success'}
          onChange={(event) => setName(event.target.value)}
        />
      </label>
      <div className={styles.actions}>
        <button type="button" className={stateStyles.primary} disabled={Boolean(operator) || pending || atCap || listing.status !== 'success' || name.trim().length === 0} onClick={create}>
          {pending ? 'Working' : 'Create'}
        </button>
        {atCap && <span className={styles.note}>{activeCount} of 10 tokens in use</span>}
      </div>
      {created && (
        <div className={styles.tokenBox} role="status">
          <strong>Copy these details now</strong>
          <TokenValue label="Token" value={created.token} />
          <TokenValue label="API URL" value={created.apiRoot} />
          <span>In the app&apos;s ListenBrainz settings, set the API URL to the address above and paste this token. The token is shown only now.</span>
          <div className={styles.actions}>
            <button type="button" className={stateStyles.secondary} onClick={() => setCreated(null)}>Dismiss</button>
          </div>
        </div>
      )}
      {error && <p className={styles.error} role="alert">{error}</p>}
      {listing.status === 'loading' && <p className={styles.note} role="status">Loading tokens</p>}
      {listing.status === 'error' && <p className={styles.error} role="alert">Your scrobbler tokens could not be loaded.</p>}
      {tokens.length > 0 && (
        <ul className={`${styles.list} ${styles.tokenList}`}>
          {tokens.map((token) => (
            <ScrobblerTokenRow
              key={token.id}
              token={token}
              confirming={confirming === token.id}
              disabled={Boolean(operator) || pending}
              formatDate={(iso) => fmt.dateTime(iso, timeZone)}
              onConfirm={() => setConfirming(token.id)}
              onCancel={() => setConfirming(null)}
              onRevoke={() => revoke(token.id)}
            />
          ))}
        </ul>
      )}
    </section>
  );
}

function TokenValue({ label, value }: { label: string; value: string }) {
  return (
    <div className={styles.tokenValue}>
      <span>{label}</span>
      <code>{value}</code>
      <button type="button" className={stateStyles.secondary} aria-label={`Copy ${label}`} onClick={() => void navigator.clipboard.writeText(value)}>Copy</button>
    </div>
  );
}

function ScrobblerTokenRow({ token, confirming, disabled, formatDate, onConfirm, onCancel, onRevoke }: {
  token: ScrobblerToken;
  confirming: boolean;
  disabled: boolean;
  formatDate(iso: string): string;
  onConfirm(): void;
  onCancel(): void;
  onRevoke(): void;
}) {
  return (
    <li className={styles.tokenRow}>
      <div className={styles.tokenDetails}>
        <strong>{token.name}</strong>
        <span>{token.revokedAt ? `Revoked ${formatDate(token.revokedAt)}` : token.lastUsedAt ? `Last used ${formatDate(token.lastUsedAt)}` : 'Never used'}</span>
        <span>{token.plays === 1 ? '1 play' : `${token.plays} plays`} · Created {formatDate(token.createdAt)}</span>
      </div>
      {!token.revokedAt && !confirming && <button type="button" className={stateStyles.secondary} disabled={disabled} onClick={onConfirm}>Revoke</button>}
      {confirming && (
        <div className={`${styles.confirm} ${styles.tokenConfirm}`} role="group" aria-label={`Revoke ${token.name}`}>
          <span>Revoke this token? The app stops sending plays; plays already received stay.</span>
          <div className={styles.actions}>
            <button type="button" className={styles.danger} disabled={disabled} onClick={onRevoke}>Revoke token</button>
            <button type="button" className={stateStyles.secondary} disabled={disabled} onClick={onCancel}>Keep token</button>
          </div>
        </div>
      )}
    </li>
  );
}

const IMPORT_ERRORS: Record<string, string> = {
  too_large: 'Those files are too large to upload.',
  zip_invalid: 'That zip file could not be read.',
  not_streaming_history: 'Those files do not look like Spotify Extended streaming history.',
  not_listenbrainz_export: 'That zip does not look like a ListenBrainz export. Download it from Export data in ListenBrainz Settings.',
  rate_limited: 'Rate limited. Try later.',
  internal: 'The upload could not be saved. Try again.',
  import_parsing: 'That import is being read and cannot be removed yet.',
};

const IMPORT_FAILURES: Record<string, string> = {
  invalid_files: 'The selected files were invalid.',
  zip_invalid: 'The zip file could not be read.',
  not_streaming_history: 'No Spotify streaming history was found.',
  not_listenbrainz_export: 'No ListenBrainz export was found in that zip.',
  too_large: 'The upload was too large.',
  storage_disabled: 'The import stopped because play storage was switched off.',
  internal: 'The import stopped because of an internal error.',
};

function HistoryFilePanels({ providers }: { providers: FileImport['provider'][] }) {
  const { api } = useAppData();
  const imports = usePolling(
    (signal) => api.imports.list(signal),
    (data) => data?.some((item) => providers.includes(item.provider) && (item.state === 'received' || item.state === 'parsing')) ? IMPORT_INTERVAL : null,
  );
  return providers.map((provider) => <HistoryFilePanel key={provider} provider={provider} imports={imports} />);
}

function HistoryFilePanel({ provider, imports }: {
  provider: FileImport['provider'];
  imports: ReturnType<typeof usePolling<FileImport[]>>;
}) {
  const { api, fmt, timeZone } = useAppData();
  const [files, setFiles] = useState<File[]>([]);
  const fileInput = useRef<HTMLInputElement>(null);
  const [pending, setPending] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const [confirming, setConfirming] = useState<number | null>(null);
  const spotify = provider === 'spotify_history';
  const source = spotify ? 'Spotify' : 'ListenBrainz';
  const panelId = spotify ? 'spotify-history' : 'listenbrainz-history';
  const invalidFiles = spotify ? 'Choose 1–20 JSON files, or one zip file.' : 'Choose one ListenBrainz export zip file.';

  async function upload() {
    const file = files[0];
    if (!file || pending) return;
    if (!spotify && (files.length !== 1 || !/\.zip$/i.test(file.name))) {
      setError(invalidFiles);
      return;
    }
    setPending(true);
    setError(null);
    try {
      if (spotify) await api.imports.uploadSpotifyHistory(files);
      else await api.imports.uploadListenbrainz(file);
      setFiles([]);
      if (fileInput.current) fileInput.current.value = '';
      imports.refresh();
    } catch (e) {
      const code = e instanceof ApiError ? e.code : null;
      if (code === 'invalid_files') setError(invalidFiles);
      else if (code === 'import_disabled') setError(`${source} history imports are switched off on this server.`);
      else setError((code && IMPORT_ERRORS[code]) ?? 'That upload did not work. Try again.');
    } finally {
      setPending(false);
    }
  }

  async function remove(id: number) {
    setPending(true);
    setError(null);
    try {
      await api.imports.remove(id);
      setConfirming(null);
      imports.refresh();
    } catch (e) {
      const code = e instanceof ApiError ? e.code : null;
      setError((code && IMPORT_ERRORS[code]) ?? 'That import could not be removed. Try again.');
    } finally {
      setPending(false);
    }
  }

  const items = imports.status === 'success'
    ? imports.data.filter((item) => item.provider === provider).sort((a, b) => b.createdAt.localeCompare(a.createdAt) || b.id - a.id)
    : [];
  return (
    <section className={styles.panel} aria-labelledby={`source-${panelId}`} id={panelId}>
      <span id={`source-${panelId}`} className={styles.panelTitle}>{spotify ? 'Spotify history' : 'ListenBrainz history'}</span>
      {spotify ? (
        <>
          <div className={styles.actions}>
            <a href="https://www.spotify.com/account/privacy/" target="_blank" rel="noreferrer">Request export</a>
            <details className={styles.technical}>
              <summary>Help</summary>
              <span>Request “Extended streaming history,” then upload the Streaming_History_Audio files or the whole ZIP.</span>
            </details>
          </div>
          <span className={styles.note}>Drops IP address, country, device and private-session plays. Existing plays are matched.</span>
        </>
      ) : (
        <>
          <div className={styles.actions}>
            <a href="https://listenbrainz.org/settings/export/" target="_blank" rel="noreferrer">Get export</a>
            <details className={styles.technical}>
              <summary>Help</summary>
              <span>Download the ListenBrainz export and upload its ZIP. Existing plays are matched.</span>
            </details>
          </div>
        </>
      )}
      <label className={styles.fieldLabel}>
        {spotify ? 'JSON or ZIP' : 'ZIP'}
        <input ref={fileInput} type="file" accept={spotify ? '.json,.zip' : '.zip'} multiple={spotify} disabled={pending} onChange={(event) => setFiles(Array.from(event.target.files ?? []))} />
      </label>
      <div className={styles.actions}>
        <button type="button" className={stateStyles.primary} disabled={pending || files.length === 0} onClick={upload}>
          {pending ? 'Uploading' : 'Upload'}
        </button>
      </div>
      {error && <p className={styles.error} role="alert">{error}</p>}
      {imports.status === 'loading' && <p className={styles.note} role="status">Loading imports</p>}
      {imports.status === 'error' && <p className={styles.error} role="alert">Your imports could not be loaded.</p>}
      {items.length > 0 && (
        <ul className={`${styles.list} ${styles.importList}`}>
          {items.map((item) => (
            <li key={item.id} className={styles.importRow}>
              <div className={styles.importDetails}>
                <strong>{item.originalFilename}</strong>
                <span>{importState(item)} · {fmt.dateTime(item.createdAt, timeZone)}</span>
                {item.state === 'done' && <ImportSummary item={item} />}
                {item.state === 'failed' && item.errorCode && <span>{IMPORT_FAILURES[item.errorCode] ?? 'The import did not finish.'}</span>}
              </div>
              {item.state !== 'parsing' && confirming !== item.id && (
                <button type="button" className={stateStyles.secondary} disabled={pending} onClick={() => setConfirming(item.id)}>Remove</button>
              )}
              {confirming === item.id && (
                <div className={`${styles.confirm} ${styles.importConfirm}`} role="group" aria-label={`Remove ${item.originalFilename}`}>
                  <span>Remove this import? Plays that only this file added are removed; plays other sources also recorded stay.</span>
                  <div className={styles.actions}>
                    <button type="button" className={styles.danger} disabled={pending} onClick={() => remove(item.id)}>Remove import</button>
                    <button type="button" className={stateStyles.secondary} disabled={pending} onClick={() => setConfirming(null)}>Keep import</button>
                  </div>
                </div>
              )}
            </li>
          ))}
        </ul>
      )}
    </section>
  );
}

function importState(item: FileImport): string {
  return { received: 'Queued', parsing: 'Importing', done: 'Done', failed: 'Failed' }[item.state];
}

function ImportSummary({ item }: { item: FileImport }) {
  const count = (key: string) => item.counts[key] ?? 0;
  const skipped = count('too_short') + count('podcast') + count('private_session');
  return (
    <span>
      {count('recorded_created')} new plays, {count('recorded_linked')} matched to plays already here,{' '}
      {count('pending_review') > 0 ? <Link to="/settings#review">{count('pending_review')} for review</Link> : '0 for review'},{' '}
      {item.provider === 'spotify_history'
        ? `${skipped} skipped (too short, podcasts, private sessions)`
        : `${count('seen')} already imported, ${count('malformed')} skipped (unreadable plays)`}
    </span>
  );
}

/** How long the button waits for the status to show a run just started, before it can be pressed again. */
const LASTFM_START_WAIT = 60_000;

const LASTFM_SYNC_REASONS: Record<string, string> = {
  storage_disabled: 'Storing Last.fm history is switched off on this server, so nothing can be synced.',
  not_imported: 'Your Last.fm history hasn’t been fully imported yet.',
  paused: 'Automatic sync is paused under Listening history. Resume it first.',
  not_linked: 'The Last.fm account needs connecting again.',
  not_allowed: 'This Last.fm account isn’t allowed on this server.',
  busy: 'An import or check is running. Try again when it has finished.',
};

const LASTFM_SYNC_ERRORS: Record<string, string> = {
  ...LASTFM_SYNC_REASONS,
  not_found: 'Syncing from Last.fm isn’t available for this account.',
  not_eligible: 'Syncing from Last.fm can’t start yet.',
};

const RUN_STATES: Record<LastfmSyncRun['state'], string> = {
  planning: 'Starting',
  running: 'Syncing',
  paused: 'Paused',
  needs_review: 'Waiting for your review',
  completed: 'Finished',
  failed: 'Didn’t finish',
  cancelled: 'Cancelled',
};

function LastfmPanel({ lastfm, onChanged }: { lastfm: ListeningSources['lastfm']; onChanged(): void }) {
  const { api, operator } = useAppData();
  const params = new URLSearchParams(useLocation().search);
  const callbackError = params.get('lastfm_error');
  const [pending, setPending] = useState(false);
  const [error, setError] = useState(false);

  async function connect() {
    setPending(true);
    setError(false);
    try {
      await api.sources.connectLastfm();
    } catch {
      setError(true);
      setPending(false);
    }
  }

  return (
    <section className={styles.panel} aria-labelledby="source-lastfm">
      <span id="source-lastfm" className={styles.panelTitle}>Last.fm</span>
      <span>{lastfm.connected && lastfm.username ? lastfm.username : 'Not connected'}</span>
      <Link to="/settings#history">History</Link>
      {lastfm.connectEnabled && !lastfm.connected && !operator && (
        <div className={styles.actions}>
          <button type="button" className={stateStyles.secondary} disabled={pending} onClick={() => void connect()}>
            {pending ? 'Opening Last.fm' : 'Connect Last.fm'}
          </button>
        </div>
      )}
      {error && <p className={styles.error} role="alert">Last.fm couldn’t be opened. Try again in a moment.</p>}
      {lastfm.connectEnabled && callbackError && <p className={styles.error} role="alert">
        {LASTFM_CONNECT_ERRORS[callbackError] ?? 'Last.fm couldn’t be connected. Try again.'}
      </p>}
      {lastfm.connectEnabled && lastfm.connected && params.get('lastfm') === 'connected' && (
        <p className={styles.note} role="status">Last.fm is connected. Start the full import in Listening history.</p>
      )}
      {lastfm.sync && <LastfmSyncControls sync={lastfm.sync} onChanged={onChanged} />}
    </section>
  );
}

const LASTFM_CONNECT_ERRORS: Record<string, string> = {
  state: 'This connection attempt expired. Start again from Settings.',
  denied: 'Last.fm access wasn’t granted. Try connecting again.',
  account_not_allowed: 'Use the Last.fm username configured for this install.',
  account_taken: 'This Last.fm account is already linked to another Runout account.',
};

/** "Sync from Last.fm": only when the server switched it on for this account. One run at a time. */
function LastfmSyncControls({ sync, onChanged }: { sync: LastfmSync; onChanged(): void }) {
  const { api, fmt, timeZone } = useAppData();
  const [pending, setPending] = useState(false);
  const [error, setError] = useState<string | null>(null);
  // After a start, the last run as it was then: the button stays disabled until the refreshed status
  // shows the new run (or a newer finished one), or at most LASTFM_START_WAIT if the status never
  // catches up. Clicking again is harmless: the server starts nothing while a run is active.
  const [startedAfter, setStartedAfter] = useState<number | null | undefined>(undefined);
  const waiting = startedAfter !== undefined && !sync.activeRun && (sync.lastRun?.id ?? null) === startedAfter;
  useEffect(() => {
    if (startedAfter === undefined) return;
    const timer = setTimeout(() => setStartedAfter(undefined), LASTFM_START_WAIT);
    return () => clearTimeout(timer);
  }, [startedAfter]);
  const run = sync.activeRun ?? sync.lastRun;
  const at = (iso: string | null | undefined) => (iso ? fmt.dateTime(iso, timeZone) : 'Not yet');

  async function start() {
    if (pending || waiting) return;
    setPending(true);
    setError(null);
    try {
      await api.sources.syncLastfm();
      setStartedAfter(sync.lastRun?.id ?? null);
      onChanged();
    } catch (e) {
      const code = e instanceof ApiError ? e.code : null;
      setError((code && LASTFM_SYNC_ERRORS[code]) ?? 'That didn’t work. Check your connection and try again.');
    } finally {
      setPending(false);
    }
  }

  return (
    <>
      <dl className={styles.facts}>
        <dt>Synced up to</dt>
        <dd>{at(sync.syncedThrough)}</dd>
        {run && (
          <>
            <dt>{sync.activeRun ? 'Now' : 'Last sync'}</dt>
            <dd>{lastfmRunText(run, at, fmt.count)}</dd>
          </>
        )}
      </dl>
      <span className={styles.note}>
        Plays Spotify or Navidrome already recorded are linked to Last.fm’s report, never counted twice. Anything unclear waits for your review.
      </span>
      {!sync.activeRun && sync.reason && <span className={styles.note}>{LASTFM_SYNC_REASONS[sync.reason] ?? 'Syncing from Last.fm can’t start right now.'}</span>}
      <div className={styles.actions}>
        <button type="button" className={stateStyles.primary} disabled={pending || waiting || !sync.canStart} onClick={start}>
          {pending || waiting || sync.activeRun ? 'Syncing from Last.fm' : 'Sync from Last.fm'}
        </button>
      </div>
      {error && <p role="alert" className={styles.error}>{error}</p>}
    </>
  );
}

function lastfmRunText(run: LastfmSyncRun, at: (iso: string | null) => string, count: (n: number) => string): string {
  const linked = (run.linked.spotify ?? 0) + (run.linked.navidrome ?? 0) + (run.linked.listenbrainz ?? 0);
  const parts = [`${RUN_STATES[run.state]} ${at(run.finishedAt ?? run.startedAt)}`, `${count(run.added)} new`];
  if (linked) parts.push(`${count(linked)} already recorded by another source`);
  if (run.linked.held) parts.push(`${count(run.linked.held)} held for review`);
  return parts.join(', ') + (run.error ? `. ${run.error}` : '');
}

function SpotifyPanel({ spotify, connectAvailable, reason, onChanged }: { spotify: SpotifySource; connectAvailable: boolean | undefined; reason?: string | null; onChanged(): void }) {
  const { api, fmt, timeZone } = useAppData();
  const [confirming, setConfirming] = useState(false);
  const [pending, setPending] = useState<string | null>(null);
  const [actionError, setActionError] = useState<string | null>(null);
  const [queued, setQueued] = useState(false);
  const connectUrl = api.sources.connectSpotifyUrl();
  const linked = spotify.state === 'connected' || spotify.state === 'needs_reauth';
  const active = spotify.state === 'connected';
  const at = (iso: string | null | undefined) => (iso ? fmt.dateTime(iso, timeZone) : 'Never');

  async function run(name: string, action: () => Promise<unknown>) {
    setPending(name);
    setActionError(null);
    try {
      await action();
      if (name === 'sync') setQueued(true);
      if (name === 'disconnect') setConfirming(false);
      onChanged();
    } catch (e) {
      const code = e instanceof ApiError ? e.code : null;
      setActionError((code && ACTION_ERRORS[code]) ?? 'That didn’t work. Check your connection and try again.');
    } finally {
      setPending(null);
    }
  }

  return (
    <section className={styles.panel} aria-labelledby="source-spotify" id="spotify">
      <span id="source-spotify" className={styles.panelTitle}>Spotify</span>
      {!spotify.configured && !linked ? (
        reason === 'not_configured' ? (
          <div className={styles.actions}>
            <span className={styles.note}>Not set up</span>
            <SpotifySetupHelp redirectUri={spotify.redirectUri} />
          </div>
        ) : <span>Not connected</span>
      ) : (
        <dl className={styles.facts}>
          <dt>Status</dt>
          <dd>{STATE_TEXT[spotify.state]}</dd>
          {spotify.account && linked && (
            <>
              <dt>Account</dt>
              <dd>{spotify.account.displayName}{spotify.account.displayName !== spotify.account.id && ` (${spotify.account.id})`}</dd>
            </>
          )}
          {linked && (
            <>
              <dt>Scrobbling</dt>
              <dd>{scrobblingText(spotify)}</dd>
              <dt>Last check</dt>
              <dd>{at(spotify.lastSuccessAt)}{spotify.lastPollAt && spotify.lastPollAt !== spotify.lastSuccessAt && ` (last attempt ${at(spotify.lastPollAt)})`}</dd>
              <dt>Last new play</dt>
              <dd>{spotify.lastNewPlayAt ? `${at(spotify.lastNewPlayAt)}, ${fmt.count(spotify.playsAdded ?? 0)} added in all` : 'None yet'}</dd>
              {spotify.coveredFrom && (
                <>
                  <dt>Recorded from</dt>
                  <dd>{at(spotify.coveredFrom)}</dd>
                </>
              )}
            </>
          )}
        </dl>
      )}

      {spotify.state === 'needs_reauth' && (
        <span className={styles.note}>Spotify stopped accepting Runout’s access{spotify.lastError ? ` (${spotify.lastError})` : ''}. Connect again to continue.</span>
      )}
      {active && spotify.lastError && (
        <p className={styles.error} role="status">
          Last problem, {at(spotify.lastErrorAt)}: {spotify.lastError}.
          {spotify.nextPollAt && ` Runout tries again after ${fmt.time(spotify.nextPollAt, timeZone)}.`}
        </p>
      )}
      {linked && (spotify.gaps?.length ?? 0) > 0 && (
        <div className={styles.confirm} role="status">
          <strong style={{ color: 'var(--fg)', fontWeight: 600 }}>Plays may be missing</strong>
          <span>
            Spotify only returns your most recent plays. Runout couldn’t reach back to the plays it already had, so anything played in
            these intervals may not be recorded. Runout hasn’t filled them in.
          </span>
          <ul className={styles.list}>
            {spotify.gaps!.map((g) => (
              <li key={g.from} className={styles.row}>
                <span className={`${styles.swatch} ${styles.swatchMissing}`} aria-hidden="true" />
                <span className={styles.rowTitle}>{at(g.from)} to {at(g.to)}</span>
              </li>
            ))}
          </ul>
        </div>
      )}

      <div className={styles.actions}>
        {spotify.configured && connectAvailable && connectUrl && !active && (
          <a className={stateStyles.primary} href={connectUrl}>{spotify.state === 'not_connected' ? 'Connect Spotify' : 'Connect Spotify again'}</a>
        )}
        {active && spotify.ingestionEnabled && !spotify.paused && (
          <button type="button" className={stateStyles.primary} disabled={!!pending} onClick={() => run('sync', api.sources.syncSpotify)}>
            {pending === 'sync' ? 'Queuing' : 'Sync now'}
          </button>
        )}
        {active && spotify.ingestionEnabled && (spotify.paused ? (
          <button type="button" className={stateStyles.primary} disabled={!!pending} onClick={() => run('resume', api.sources.resumeSpotify)}>Resume</button>
        ) : (
          <button type="button" className={stateStyles.secondary} disabled={!!pending} onClick={() => run('pause', api.sources.pauseSpotify)}>Pause</button>
        ))}
        {linked && !confirming && (
          <button type="button" className={stateStyles.secondary} disabled={!!pending} onClick={() => setConfirming(true)}>Disconnect Spotify</button>
        )}
      </div>
      {queued && !actionError && <p className={styles.note} role="status">Checking Spotify now. New plays appear within a minute.</p>}
      {actionError && <p className={styles.error} role="alert">{actionError}</p>}

      {confirming && (
        <div className={styles.confirm} role="group" aria-label="Disconnect Spotify">
          <span>Runout forgets its Spotify access and stops scrobbling. Plays already stored stay. To remove Runout on Spotify’s side too, use your Spotify account’s Manage apps page.</span>
          <div className={styles.actions}>
            <button type="button" className={styles.danger} disabled={!!pending} onClick={() => run('disconnect', api.sources.disconnectSpotify)}>
              {pending === 'disconnect' ? 'Disconnecting' : 'Disconnect'}
            </button>
            <button type="button" className={stateStyles.secondary} disabled={!!pending} onClick={() => setConfirming(false)}>Keep connected</button>
          </div>
        </div>
      )}

      {linked && (spotify.recentPolls?.length ?? 0) > 0 && (
        <details className={styles.technical}>
          <summary>Recent checks</summary>
          <ul className={styles.list}>
            {spotify.recentPolls!.map((p) => (
              <li key={p.startedAt} className={`${styles.row} ${styles.stacked}`}>
                <span className={styles.rowTitle}>{at(p.startedAt)} · {POLL_OUTCOMES[p.outcome]}{p.trigger === 'manual' ? ' (Sync now)' : ''}</span>
                <span className={styles.rowBody}>
                  {p.outcome === 'ok'
                    ? `${fmt.count(p.items)} recent plays read: ${fmt.count(p.added)} new${p.linked ? `, ${fmt.count(p.linked)} already in your archive` : ''}${p.held ? `, ${fmt.count(p.held)} to check` : ''}`
                    : p.error}
                </span>
              </li>
            ))}
          </ul>
        </details>
      )}
    </section>
  );
}

function scrobblingText(spotify: SpotifySource): string {
  if (!spotify.ingestionEnabled) return 'Off: Runout isn’t storing plays from Spotify yet';
  if (spotify.state !== 'connected') return 'Stopped until Spotify is connected again';
  if (spotify.paused) return 'Paused';
  return `On, ${spotify.pollSchedule ?? 'every few minutes'}`;
}

/** Plays any source reported that wait for the owner (Spotify, ListenBrainz, Navidrome). */
function heldForReview(data: ListeningSources): number {
  return (data.lastfm.pendingReview ?? 0) + (data.spotify.pendingReview ?? 0) + (data.listenbrainz.pendingReview ?? 0) + (data.navidrome?.pendingReview ?? 0);
}

const SOURCE_NAME: Record<ListeningReviewItem['candidates'][number]['source'], string> = {
  lastfm: 'Last.fm', spotify: 'Spotify', listenbrainz: 'ListenBrainz', navidrome: 'Navidrome',
};

function ReviewPanel({ onChanged }: { onChanged(): void }) {
  const { api, fmt, timeZone } = useAppData();
  const reviews = usePolling((signal) => api.sources.reviews(signal), () => null);
  const [pending, setPending] = useState<number | null>(null);
  const [failed, setFailed] = useState(false);

  async function decide(item: ListeningReviewItem, decision: { link: number } | 'separate') {
    setPending(item.id);
    setFailed(false);
    try {
      await api.sources.decide(item.id, decision);
      reviews.refresh();
      onChanged();
    } catch {
      setFailed(true);
    } finally {
      setPending(null);
    }
  }

  return (
    <section className={styles.panel} aria-labelledby="source-review">
      <span id="source-review" className={styles.panelTitle}>Plays to check</span>
      <span>
        These plays might already be in your archive. They aren’t counted until you decide. Spotify’s time is believed to be when the
        track ended; Last.fm’s is when it started.
      </span>
      {reviews.status === 'loading' && <p className={stateStyles.statusText} role="status">Loading</p>}
      {reviews.status === 'error' && <p className={styles.error} role="alert">These plays couldn’t be loaded.</p>}
      {reviews.status === 'success' && (
        <ul className={styles.list}>
          {reviews.data.map((item) => (
            <li key={item.id} className={styles.item}>
              <span className={styles.rowTitle}>{item.play.artist} – {item.play.track}</span>
              <span className={styles.rowBody}>{SOURCE_NAME[item.provider]}: played {fmt.dateTime(item.reportedAt, timeZone)}</span>
              {item.reason === 'possible_retagged_retry' && (
                <span className={styles.rowBody}>
                  {SOURCE_NAME[item.provider]} sent this in the same second, with the same length, as a play it had already sent, but with
                  other names. It’s either that play sent again after the file was retagged, or a different recording from a second player.
                </span>
              )}
              {item.reason === 'changed_lastfm_report' && (
                <span className={styles.rowBody}>
                  Last.fm now reports this play with other names than when it was first synced. It’s most likely the same play, edited on Last.fm.
                </span>
              )}
              {item.candidates.map((c) => (
                <div key={c.scrobbleId} className={styles.actions}>
                  <span className={styles.rowBody}>
                    {SOURCE_NAME[c.source]}: {c.artist} – {c.track}, {c.source === 'lastfm' ? 'started' : 'played'} {fmt.dateTime(c.playedAt, timeZone)}
                  </span>
                  <button type="button" className={stateStyles.secondary} disabled={pending !== null || !c.present}
                    onClick={() => decide(item, { link: c.scrobbleId })}>
                    Same play
                  </button>
                </div>
              ))}
              <div className={styles.actions}>
                <button type="button" className={stateStyles.secondary} disabled={pending !== null} onClick={() => decide(item, 'separate')}>
                  A separate play
                </button>
              </div>
            </li>
          ))}
        </ul>
      )}
      {failed && <p className={styles.error} role="alert">That decision didn’t save. Try again.</p>}
    </section>
  );
}

/**
 * ListenBrainz: a verified username, no token kept. ListenBrainz gathers listens from its own
 * Spotify connection and from scrobblers (YouTube Music through Pano Scrobbler or Web Scrobbler);
 * Runout reads that public history. Shown only while the server has it switched on.
 */
function ListenbrainzPanel({ listenbrainz, onChanged }: { listenbrainz: ListenbrainzSource; onChanged(): void }) {
  const { api, fmt, timeZone } = useAppData();
  const [pending, setPending] = useState<string | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [confirming, setConfirming] = useState(false);
  const [queued, setQueued] = useState(false);
  const linked = listenbrainz.state === 'connected' || listenbrainz.state === 'needs_reauth';
  const active = listenbrainz.state === 'connected';
  const backfill = listenbrainz.backfill;
  const at = (iso: string | null | undefined) => (iso ? fmt.dateTime(iso, timeZone) : 'Never');

  async function run(name: string, action: () => Promise<unknown>) {
    setPending(name);
    setError(null);
    try {
      await action();
      if (name === 'backfill') setQueued(true);
      setConfirming(false);
      onChanged();
    } catch (e) {
      setError(describeListenbrainzError(e));
    } finally {
      setPending(null);
    }
  }

  return (
    <section className={styles.panel} aria-labelledby="source-listenbrainz" id="listenbrainz">
      <span id="source-listenbrainz" className={styles.panelTitle}>ListenBrainz</span>
      <span>
        ListenBrainz keeps a listening history gathered from the services and scrobblers you connect to it, such as its own Spotify
        connection or a YouTube Music scrobbler. Runout imports that history into your own archive.
      </span>
      <dl className={styles.facts}>
        <dt>Status</dt>
        <dd>{STATE_TEXT[listenbrainz.state]}</dd>
        {linked && listenbrainz.account && (
          <>
            <dt>Account</dt>
            <dd>{listenbrainz.account.displayName}</dd>
            {listenbrainz.acknowledgedAt && (
              <>
                <dt>Public data</dt>
                <dd>Public-data notice accepted {at(listenbrainz.acknowledgedAt)}</dd>
              </>
            )}
            <dt>Importing</dt>
            <dd>{importingText(listenbrainz)}</dd>
            <dt>Last import</dt>
            <dd>{at(listenbrainz.lastSuccessAt)}{listenbrainz.lastPollAt && listenbrainz.lastPollAt !== listenbrainz.lastSuccessAt && ` (last attempt ${at(listenbrainz.lastPollAt)})`}</dd>
            <dt>Last new play</dt>
            <dd>{listenbrainz.lastNewPlayAt ? `${at(listenbrainz.lastNewPlayAt)}, ${fmt.count(listenbrainz.playsAdded ?? 0)} added in all` : 'None yet'}</dd>
            {listenbrainz.coveredFrom && (
              <>
                <dt>Recorded from</dt>
                <dd>{at(listenbrainz.coveredFrom)}</dd>
              </>
            )}
            <dt>Full history</dt>
            <dd>{backfillText(listenbrainz, fmt.count, at)}</dd>
          </>
        )}
      </dl>

      {listenbrainz.state === 'needs_reauth' && (
        <span className={styles.note}>
          ListenBrainz no longer has an account by that name{listenbrainz.lastError ? ` (${listenbrainz.lastError})` : ''}. If you renamed it,
          connect again with the token from its Settings; plays already stored stay.
        </span>
      )}
      {active && listenbrainz.lastError && (
        <p className={styles.error} role="status">
          Last problem, {at(listenbrainz.lastErrorAt)}: {listenbrainz.lastError}.
          {listenbrainz.nextPollAt && ` Runout tries again after ${fmt.time(listenbrainz.nextPollAt, timeZone)}.`}
        </p>
      )}

      {!active && <ListenbrainzConnectForm state={listenbrainz.state} onConnected={onChanged} />}

      {active && (
        <div className={styles.actions}>
          {backfill?.state !== 'done' && (
            <button type="button" className={stateStyles.primary} disabled={!!pending} onClick={() => run('backfill', api.sources.backfillListenbrainz)}>
              {pending === 'backfill' ? 'Queuing' : backfill ? 'Continue the full import' : 'Import your full history'}
            </button>
          )}
          {!confirming && (
            <button type="button" className={stateStyles.secondary} disabled={!!pending} onClick={() => setConfirming(true)}>Disconnect ListenBrainz</button>
          )}
        </div>
      )}
      {queued && !error && <p className={styles.note} role="status">Reading ListenBrainz now. The full import carries on in the background; this page keeps up.</p>}
      {confirming && (
        <div className={styles.confirm} role="group" aria-label="Disconnect ListenBrainz">
          <span>Runout stops importing from ListenBrainz. Plays already stored stay, and connecting again continues where it left off.</span>
          <div className={styles.actions}>
            <button type="button" className={styles.danger} disabled={!!pending} onClick={() => run('disconnect', api.sources.disconnectListenbrainz)}>
              {pending === 'disconnect' ? 'Disconnecting' : 'Disconnect'}
            </button>
            <button type="button" className={stateStyles.secondary} disabled={!!pending} onClick={() => setConfirming(false)}>Keep connected</button>
          </div>
        </div>
      )}
      {error && <p className={styles.error} role="alert">{error}</p>}

      <ListenbrainzHelp connected={active} />
      {linked && (listenbrainz.recentPolls?.length ?? 0) > 0 && (
        <details className={styles.technical}>
          <summary>Recent imports</summary>
          <ul className={styles.list}>
            {listenbrainz.recentPolls!.map((p) => (
              <li key={p.startedAt} className={`${styles.row} ${styles.stacked}`}>
                <span className={styles.rowTitle}>{at(p.startedAt)} · {LB_OUTCOMES[p.outcome] ?? p.outcome}{p.trigger === 'backfill' ? ' (full history)' : p.trigger === 'manual' ? ' (asked for)' : ''}</span>
                <span className={styles.rowBody}>
                  {p.outcome === 'ok'
                    ? `${fmt.count(p.items)} plays read: ${fmt.count(p.added)} new${p.linked ? `, ${fmt.count(p.linked)} already in your archive` : ''}${p.held ? `, ${fmt.count(p.held)} to check` : ''}`
                    : p.error}
                </span>
              </li>
            ))}
          </ul>
        </details>
      )}
    </section>
  );
}

const LB_OUTCOMES: Record<string, string> = {
  ok: 'Imported',
  rate_limited: 'ListenBrainz asked Runout to wait',
  unavailable: 'ListenBrainz couldn’t be reached',
  needs_reauth: 'The account is gone or renamed',
  failed: 'Stopped by an error',
  running: 'Reading',
};

function importingText(lb: ListenbrainzSource): string {
  if (!lb.enabled) return 'Off: this server isn’t storing plays from ListenBrainz yet';
  if (lb.state !== 'connected') return 'Stopped until ListenBrainz is connected again';
  if (lb.paused) return 'Paused';
  return `On, ${lb.pollSchedule ?? 'every few minutes'}`;
}

function backfillText(lb: ListenbrainzSource, count: (n: number) => string, at: (iso: string | null | undefined) => string): string {
  const b = lb.backfill;
  if (!b) return lb.coveredFrom ? 'Not imported yet: only the last 30 days so far' : 'Starts after the first import';
  if (b.state === 'done') return `Imported, ${at(b.finishedAt)}`;
  const total = b.total ? ` of about ${count(b.total)}` : '';
  return `Importing: ${count(b.fetched)} plays read${total}, back to ${at(b.before)}`;
}

const STATE_TEXT: Record<SpotifySource['state'], string> = {
  not_connected: 'Not connected',
  connected: 'Connected',
  needs_reauth: 'Needs to be connected again',
  disconnected: 'Disconnected',
};
