import { useEffect, useState } from 'react';
import { Link, useNavigate, useSearchParams } from 'react-router-dom';
import stateStyles from '../../components/states/States.module.css';
import { ApiError } from '../../data/api';
import { useAppData } from '../../data/AppDataContext';
import styles from './AuthPage.module.css';

const ERRORS: Record<string, string> = {
  link_invalid: 'This invitation has expired or was already used. Ask for a new one.',
  rate_limited: 'Too many attempts. Wait a while and try again.',
};

export function AcceptInvitationPage() {
  const { api, auth, connection } = useAppData();
  const [params] = useSearchParams();
  const navigate = useNavigate();
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const [alreadySignedIn, setAlreadySignedIn] = useState(false);
  const token = params.get('token') ?? '';

  useEffect(() => { document.title = 'Accept invitation · Runout'; }, []);

  async function accept() {
    setBusy(true);
    setError(null);
    try {
      await api.auth.acceptInvitation(token);
      auth.retry();
      connection.retry();
      navigate('/welcome', { replace: true });
    } catch (caught) {
      const code = caught instanceof ApiError ? caught.code : null;
      if (code === 'already_signed_in') setAlreadySignedIn(true);
      else setError((code && ERRORS[code]) ?? 'The invitation could not be accepted. Check your connection and try again.');
    } finally {
      setBusy(false);
    }
  }

  return (
    <main id="main" className={styles.main}>
      <section className={styles.card}>
        <div className="eyebrow">Invitation</div>
        <h1>You’ve been invited to Runout</h1>
        <p>Accept this private invitation to finish setting up your account.</p>
        {alreadySignedIn ? (
          <p role="alert">You’re already signed in. <Link to="/overview">Go to your Overview</Link>.</p>
        ) : (
          <button type="button" className={stateStyles.primary} disabled={busy || !token} onClick={() => void accept()}>
            {busy ? 'Accepting' : 'Accept invitation'}
          </button>
        )}
        {error && <p className={styles.error} role="alert">{error}</p>}
      </section>
    </main>
  );
}
