import { useEffect, useId, useState } from 'react';
import { Link, useNavigate } from 'react-router-dom';
import stateStyles from '../../components/states/States.module.css';
import { useAppData } from '../../data/AppDataContext';
import type { ListeningSources } from '../../data/types';
import { describeAuthError } from '../../lib/authErrors';
import { passkeysSupported } from '../../lib/webauthn';
import { usePeriod } from '../../state/PeriodContext';
import { RecoveryCodes } from '../../components/auth/RecoveryCodes';
import pending from '../PendingScreen.module.css';
import { ListenbrainzConnectForm, ListenbrainzHelp } from '../settings/ListenbrainzConnect';
import { SpotifySetupHelp } from '../settings/SpotifySetupHelp';
import settings from '../settings/Settings.module.css';
import styles from './Onboarding.module.css';

type Step = 'passkey' | 'codes' | 'source';

/**
 * /welcome: an invited person's first visit. Three steps, nothing else: a passkey, the recovery
 * codes, then a listening source (or none for now). Provider-independent: the account is complete
 * once the passkey and codes exist; Spotify or anything else can be connected later in Settings.
 */
export function OnboardingPage() {
  const { api, auth, connection } = useAppData();
  const navigate = useNavigate();
  const { withPeriod } = usePeriod();
  const inputId = useId();
  const [nickname, setNickname] = useState('');
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const [codes, setCodes] = useState<string[] | null>(null);
  const [enrolled, setEnrolled] = useState(false);
  const [saved, setSaved] = useState(false);
  const [sources, setSources] = useState<ListeningSources | null>(null);
  const supported = passkeysSupported();

  useEffect(() => {
    document.title = 'Welcome · Runout';
  }, []);

  // Which sources this server offers (ListenBrainz is shown only while it is switched on there).
  const loadSources = () => api.sources.status().then(setSources).catch(() => setSources(null));
  useEffect(() => {
    void loadSources();
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [api]);

  const session = auth.status === 'success' ? auth.data : null;
  const hasPasskey = enrolled || (session?.signedIn === true && session.methods.passkeys > 0);
  const name = connection.status === 'success' && connection.data.status !== 'signed_out' ? connection.data.displayName : null;
  const step: Step = !hasPasskey ? 'passkey' : codes && !saved ? 'codes' : 'source';
  const providers = session?.signedIn === true ? session.providers : undefined;
  const spotifyProvider = providers?.find((provider) => provider.id === 'spotify');
  const spotifyNotConfigured = spotifyProvider?.reason === 'not_configured';
  const listenbrainz = sources?.listenbrainz ?? null;
  const importSources = [];
  if (providers?.some((provider) => provider.id === 'listenbrainz_import' && provider.available)) importSources.push('ListenBrainz');
  if (providers?.some((provider) => provider.id === 'spotify_history' && provider.available)) importSources.push('Spotify');
  const connectUrl = spotifyProvider?.available ? api.sources.connectSpotifyUrl() : null;

  async function addPasskey() {
    setBusy(true);
    setError(null);
    try {
      const { recoveryCodes } = await api.auth.addPasskey(nickname.trim());
      setCodes(recoveryCodes);
      setEnrolled(true);
      auth.retry();
    } catch (e) {
      setError(describeAuthError(e));
    } finally {
      setBusy(false);
    }
  }

  const done = (s: Step) => (s === 'passkey' ? hasPasskey : s === 'codes' ? hasPasskey && (saved || !codes) : false);
  const steps: Array<[Step, string]> = [['passkey', 'Passkey'], ['codes', 'Recovery codes'], ['source', 'Source']];

  return (
    <main id="main" className={settings.main}>
      <div className="eyebrow">Welcome</div>
      <h1 className={settings.title}>{name ? `Welcome to Runout, ${name}.` : 'Welcome to Runout.'}</h1>
      <ol className={styles.steps} aria-label="Steps">
        {steps.map(([id, label], i) => (
          <li key={id} className={`${styles.step} ${step === id ? styles.current : ''} ${done(id) ? styles.done : ''}`} aria-current={step === id ? 'step' : undefined}>
            <span className={`mono ${styles.stepNumber}`}>{done(id) ? '✓' : i + 1}</span>
            <span>{label}</span>
          </li>
        ))}
      </ol>

      {step === 'passkey' && (
        <section className={settings.panel} aria-labelledby="ob-passkey">
          <span id="ob-passkey" className={settings.panelTitle}>Add a passkey</span>
          <span>A passkey works only on this address, {window.location.host}.</span>
          {supported ? (
            <>
              <label className={pending.field} htmlFor={inputId}>
                Passkey name
                <input id={inputId} className={pending.input} value={nickname} maxLength={60} autoComplete="off" onChange={(e) => setNickname(e.target.value)} />
              </label>
              <div className={settings.actions}>
                <button type="button" className={stateStyles.primary} disabled={busy} onClick={addPasskey}>
                  {busy ? 'Waiting for your device' : 'Add a passkey'}
                </button>
              </div>
            </>
          ) : (
            <span className={settings.note}>This browser can’t make passkeys here. Open your invitation in a current browser on the device you will sign in from.</span>
          )}
          {error && <p className={settings.error} role="alert">{error}</p>}
        </section>
      )}

      {step === 'codes' && codes && (
        <section className={settings.panel} aria-labelledby="ob-codes">
          <span id="ob-codes" className={settings.panelTitle}>Save your recovery codes</span>
          <span>Each code works once and is shown once. Save them now.</span>
          <RecoveryCodes codes={codes} onSaved={() => setSaved(true)} />
        </section>
      )}

      {step === 'source' && (
        <section className={settings.panel} aria-labelledby="ob-source">
          <span id="ob-source" className={settings.panelTitle}>Source</span>
          <ul className={styles.disclosure} aria-label="What to know in this beta">
            <li>Spotify may miss plays. Runout never invents them.</li>
            <li>The server operator can read your listening history.</li>
            <li>Deleting your account removes all its data. Backups, if the server operator keeps any, may still hold the plays.</li>
          </ul>
          {listenbrainz?.enabled && listenbrainz.state === 'connected' && listenbrainz.account ? (
            <span className={settings.note} role="status">ListenBrainz is connected as {listenbrainz.account.displayName}. Its last 30 days are read first; the rest can be imported from Settings → Sources.</span>
          ) : listenbrainz?.enabled ? (
            <>
              <span className={settings.panelTitle}>ListenBrainz</span>
              <ListenbrainzConnectForm state={listenbrainz.state} onConnected={() => void loadSources()} />
              <ListenbrainzHelp />
            </>
          ) : null}
          {importSources.length > 0 && (
            <section className={styles.history} aria-labelledby="ob-history">
              <span id="ob-history" className={settings.panelTitle}>History</span>
              <Link to={withPeriod('/settings#sources')}>Import history</Link>
            </section>
          )}
          {(connectUrl || spotifyNotConfigured) && (
            <section className={styles.sourceSetup} aria-labelledby="ob-spotify">
              <span id="ob-spotify" className={settings.panelTitle}>Spotify</span>
              <div className={settings.actions}>
                {connectUrl && <a className={stateStyles.primary} href={connectUrl}>Connect Spotify</a>}
                {spotifyNotConfigured && (
                  <>
                    <span className={settings.note}>Not set up</span>
                    <SpotifySetupHelp redirectUri={sources?.spotify.redirectUri} />
                  </>
                )}
              </div>
            </section>
          )}
          <div className={settings.actions}>
            <button type="button" className={stateStyles.secondary} onClick={() => navigate(withPeriod('/overview'))}>
              {connectUrl || listenbrainz?.enabled ? (listenbrainz?.state === 'connected' ? 'Open your Overview' : 'Skip for now') : 'Open your Overview'}
            </button>
          </div>
        </section>
      )}
    </main>
  );
}
