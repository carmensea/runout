import { useEffect, useId, useState, type FormEvent } from 'react';
import { Link, useLocation, useNavigate } from 'react-router-dom';
import { RecoveryCodes } from '../../components/auth/RecoveryCodes';
import { TimeZoneSelect } from '../../components/auth/TimeZoneSelect';
import stateStyles from '../../components/states/States.module.css';
import { ApiError } from '../../data/api';
import { useAppData } from '../../data/AppDataContext';
import { browserTimeZone } from '../../lib/dates';
import { PasskeyCancelledError } from '../../lib/webauthn';
import styles from './AuthPage.module.css';

const ERRORS: Record<string, string> = {
  invite_invalid: 'That code isn’t valid. Check it, or ask for a new one.',
  invalid_profile: 'Check your display name and timezone, then try again.',
  challenge_expired: 'That took too long. Try again.',
  passkey_rejected: 'That passkey wasn’t accepted. Try again.',
  rate_limited: 'Too many attempts. Wait a while and try again.',
};

export function JoinPage() {
  const { api, auth, connection } = useAppData();
  const navigate = useNavigate();
  const { hash, pathname, search } = useLocation();
  const codeId = useId();
  const nameId = useId();
  const timezoneId = useId();
  const [code, setCode] = useState('');
  const [displayName, setDisplayName] = useState('');
  const [timezone, setTimezone] = useState(browserTimeZone);
  const [setupCode] = useState(() => new URLSearchParams(hash.slice(1)).get('setup'));
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const [codes, setCodes] = useState<string[] | null>(null);
  const signedIn = auth.status === 'success' && auth.data?.signedIn === true;

  useEffect(() => { document.title = 'Create account · Runout'; }, []);
  useEffect(() => {
    if (new URLSearchParams(hash.slice(1)).has('setup')) {
      void navigate({ pathname, search }, { replace: true });
    }
  }, [hash, pathname, search, navigate]);

  async function join(event: FormEvent) {
    event.preventDefault();
    setBusy(true);
    setError(null);
    try {
      const result = await api.auth.join({ code: (setupCode ?? code).replace(/-/g, '').toUpperCase(), displayName: displayName.trim(), timezone });
      setCodes(result.recoveryCodes);
      auth.retry();
      connection.retry();
    } catch (caught) {
      const errorCode = caught instanceof ApiError ? caught.code : null;
      const message = setupCode && errorCode === 'invite_invalid'
        ? 'This setup link is no longer valid. Run selfhost:setup_link for a new link.'
        : errorCode && ERRORS[errorCode];
      setError(caught instanceof PasskeyCancelledError
        ? 'The passkey prompt was closed. Try again when you’re ready.'
        : message ?? 'Your account could not be created. Check your connection and try again.');
    } finally {
      setBusy(false);
    }
  }

  return (
    <main id="main" className={styles.main}>
      <section className={styles.card}>
        <div className="eyebrow">{setupCode ? 'First-run setup' : 'Invitation only'}</div>
        <h1>Create your Runout account</h1>
        {codes ? (
          <RecoveryCodes codes={codes} onSaved={() => navigate('/welcome', { replace: true })} />
        ) : signedIn ? (
          <p>You’re already signed in. <Link to="/overview">Go to your Overview</Link>.</p>
        ) : (
          <>
            {!setupCode && <p className={styles.note}>Registration is by invitation only.</p>}
            <form className={styles.form} onSubmit={(event) => void join(event)}>
              {!setupCode && <label className={styles.field} htmlFor={codeId}>Invitation code
                <input id={codeId} className={styles.input} value={code} autoComplete="one-time-code" spellCheck={false} placeholder="XXXX-XXXX-XXXX-XXXX" onChange={(event) => setCode(event.target.value)} required />
              </label>}
              <label className={styles.field} htmlFor={nameId}>Display name
                <input id={nameId} className={styles.input} value={displayName} maxLength={80} autoComplete="nickname" onChange={(event) => setDisplayName(event.target.value)} required />
              </label>
              <label className={styles.field} htmlFor={timezoneId}>Timezone
                <TimeZoneSelect id={timezoneId} className={styles.input} value={timezone} onChange={setTimezone} />
              </label>
              <button type="submit" className={stateStyles.primary} disabled={busy}>
                {busy ? 'Waiting for your device' : 'Create account with a passkey'}
              </button>
            </form>
            {error && <p className={styles.error} role="alert">{error}</p>}
          </>
        )}
      </section>
    </main>
  );
}
