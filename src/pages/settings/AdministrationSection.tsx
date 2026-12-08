import { useState } from 'react';
import stateStyles from '../../components/states/States.module.css';
import { ApiError } from '../../data/api';
import { useAppData } from '../../data/AppDataContext';
import type { AdminAccount, Invitation } from '../../data/types';
import { useAsync } from '../../data/useAsync';
import pending from '../PendingScreen.module.css';
import styles from './Settings.module.css';

const FEATURES = [
  ['memories', 'Memories'],
  ['lastfm_sync', 'Last.fm sync'],
  ['spotify_playlists', 'Spotify playlists'],
] as const;

export function AdministrationSection() {
  const { api } = useAppData();
  const [version, setVersion] = useState(0);
  const accounts = useAsync(`admin-accounts:${version}`, (signal) => api.admin.accounts(signal));
  const invitations = useAsync(`admin-invitations:${version}`, (signal) => api.admin.invitations(signal));
  const refresh = () => setVersion((value) => value + 1);

  return (
    <>
      <AccountsPanel state={accounts} onChanged={refresh} />
      <InvitationsPanel state={invitations} onChanged={refresh} />
    </>
  );
}

function AccountsPanel({ state, onChanged }: { state: ReturnType<typeof useAsync<AdminAccount[]>>; onChanged(): void }) {
  const { api, fmt, timeZone } = useAppData();
  const [confirming, setConfirming] = useState<{ account: AdminAccount; role: AdminAccount['role'] } | null>(null);
  const [busy, setBusy] = useState<string | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [featureOverrides, setFeatureOverrides] = useState<Record<string, boolean>>({});

  async function changeRole() {
    if (!confirming) return;
    setBusy(`role:${confirming.account.id}`);
    setError(null);
    try {
      await api.admin.setRole(confirming.account.id, confirming.role);
      setConfirming(null);
      onChanged();
    } catch (caught) {
      setError(caught instanceof ApiError && caught.code === 'last_admin'
        ? 'Grant admin to another account first.'
        : 'That role was not changed. Try again.');
    } finally {
      setBusy(null);
    }
  }

  async function changeFeature(account: AdminAccount, feature: string, enabled: boolean) {
    const key = `${account.id}:${feature}`;
    setFeatureOverrides((current) => ({ ...current, [key]: enabled }));
    setBusy(`feature:${account.id}:${feature}`);
    setError(null);
    try {
      await api.admin.setFeature(account.id, feature, enabled);
      onChanged();
    } catch {
      setError('That feature was not changed. Try again.');
      setFeatureOverrides((current) => {
        const next = { ...current };
        delete next[key];
        return next;
      });
    } finally {
      setBusy(null);
    }
  }

  return (
    <section className={styles.panel} aria-labelledby="admin-accounts-title">
      <span id="admin-accounts-title" className={styles.panelTitle}>Accounts</span>
      {state.status === 'loading' && <p role="status">Loading accounts</p>}
      {state.status === 'error' && <p className={styles.error} role="alert">Accounts couldn’t be loaded.</p>}
      {state.status === 'success' && (
        <div className={styles.tableWrap}>
          <table className={styles.adminTable}>
            <thead><tr><th>Name</th><th>Role</th><th>Sign-in</th><th>Last active</th><th>Invited by</th><th>Created</th><th>Features</th></tr></thead>
            <tbody>
              {state.data.map((account) => (
                <tr key={account.id}>
                  <td>{account.displayName}</td>
                  <td>
                    <button type="button" className={stateStyles.secondary} disabled={busy !== null} onClick={() => setConfirming({ account, role: account.role === 'admin' ? 'member' : 'admin' })}>
                      {account.role === 'admin' ? 'Admin' : 'Member'}
                    </button>
                  </td>
                  <td>{account.passkeys} passkeys<br />{account.recoveryCodesLeft} codes left</td>
                  <td>{account.lastActiveAt ? relative(account.lastActiveAt) : 'Never'}</td>
                  <td>{account.invitedBy ?? '—'}</td>
                  <td>{fmt.dateTime(account.createdAt, timeZone)}</td>
                  <td className={styles.features}>
                    {FEATURES.map(([id, label]) => (
                      <label key={id}>
                        <input type="checkbox" checked={featureOverrides[`${account.id}:${id}`] ?? account.features.includes(id)} disabled={busy !== null} onChange={(event) => void changeFeature(account, id, event.target.checked)} /> {label}
                      </label>
                    ))}
                  </td>
                </tr>
              ))}
            </tbody>
          </table>
        </div>
      )}
      {confirming && (
        <div className={styles.confirm} role="group" aria-label="Confirm role change">
          <span>Change {confirming.account.displayName} to {confirming.role}?</span>
          <div className={styles.actions}>
            <button type="button" className={stateStyles.primary} disabled={busy !== null} onClick={() => void changeRole()}>{busy ? 'Saving' : 'Confirm'}</button>
            <button type="button" className={stateStyles.secondary} disabled={busy !== null} onClick={() => setConfirming(null)}>Cancel</button>
          </div>
        </div>
      )}
      {error && <p className={styles.error} role="alert">{error}</p>}
    </section>
  );
}

function InvitationsPanel({ state, onChanged }: { state: ReturnType<typeof useAsync<Invitation[]>>; onChanged(): void }) {
  const { api, fmt, timeZone } = useAppData();
  const [note, setNote] = useState('');
  const [days, setDays] = useState(7);
  const [code, setCode] = useState<string | null>(null);
  const [confirming, setConfirming] = useState<Invitation | null>(null);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);

  async function create() {
    setBusy(true);
    setError(null);
    try {
      const result = await api.admin.createInvitation(note.trim(), days);
      setCode(result.code);
      setNote('');
      onChanged();
    } catch {
      setError('The invitation was not created. Check the note and validity, then try again.');
    } finally {
      setBusy(false);
    }
  }

  async function revoke() {
    if (!confirming) return;
    setBusy(true);
    setError(null);
    try {
      await api.admin.revokeInvitation(confirming.id);
      setConfirming(null);
      onChanged();
    } catch (caught) {
      if (caught instanceof ApiError && caught.code === 'invite_inactive') onChanged();
      else setError('The invitation was not revoked. Try again.');
      setConfirming(null);
    } finally {
      setBusy(false);
    }
  }

  return (
    <section className={styles.panel} aria-labelledby="admin-invitations-title">
      <span id="admin-invitations-title" className={styles.panelTitle}>Invitations</span>
      <form className={styles.inviteForm} onSubmit={(event) => { event.preventDefault(); void create(); }}>
        <label className={pending.field}>Private note (optional)
          <input className={pending.input} value={note} maxLength={120} onChange={(event) => setNote(event.target.value)} />
        </label>
        <label className={pending.field}>Valid for
          <select className={styles.select} value={days} onChange={(event) => setDays(Number(event.target.value))}>
            {Array.from({ length: 14 }, (_, index) => index + 1).map((value) => <option key={value} value={value}>{value} {value === 1 ? 'day' : 'days'}</option>)}
          </select>
        </label>
        <button type="submit" className={stateStyles.primary} disabled={busy}>Create invitation</button>
      </form>
      {code && (
        <div className={styles.invitationCode} role="status">
          <strong className="mono">{code}</strong>
          <span>This code is shown only now. Share it privately.</span>
          <div className={styles.actions}>
            <button type="button" className={stateStyles.secondary} onClick={() => void navigator.clipboard.writeText(code)}>Copy</button>
            <button type="button" className={stateStyles.secondary} onClick={() => setCode(null)}>Dismiss</button>
          </div>
        </div>
      )}
      {state.status === 'loading' && <p role="status">Loading invitations</p>}
      {state.status === 'error' && <p className={styles.error} role="alert">Invitations couldn’t be loaded.</p>}
      {state.status === 'success' && (
        <div className={styles.tableWrap}>
          <table className={styles.adminTable}>
            <thead><tr><th>Note</th><th>Status</th><th>Created by</th><th>Redeemed by</th><th>Expires</th><th /></tr></thead>
            <tbody>{state.data.map((invitation) => (
              <tr key={invitation.id}>
                <td>{invitation.note || '—'}</td><td><span className={styles.statusBadge}>{invitation.status}</span></td>
                <td>{invitation.createdBy ?? '—'}</td><td>{invitation.redeemedBy ?? '—'}</td><td>{fmt.dateTime(invitation.expiresAt, timeZone)}</td>
                <td>{invitation.status === 'active' && <button type="button" className={stateStyles.secondary} disabled={busy} onClick={() => setConfirming(invitation)}>Revoke</button>}</td>
              </tr>
            ))}</tbody>
          </table>
        </div>
      )}
      {confirming && (
        <div className={styles.confirm} role="group" aria-label="Confirm invitation revoke">
          <span>Revoke this invitation? Its code will stop working.</span>
          <div className={styles.actions}>
            <button type="button" className={styles.danger} disabled={busy} onClick={() => void revoke()}>Revoke</button>
            <button type="button" className={stateStyles.secondary} disabled={busy} onClick={() => setConfirming(null)}>Cancel</button>
          </div>
        </div>
      )}
      {error && <p className={styles.error} role="alert">{error}</p>}
    </section>
  );
}

function relative(iso: string): string {
  const seconds = Math.round((new Date(iso).getTime() - Date.now()) / 1000);
  const [amount, unit]: [number, Intl.RelativeTimeFormatUnit] = Math.abs(seconds) < 3600
    ? [Math.round(seconds / 60), 'minute']
    : Math.abs(seconds) < 86400 ? [Math.round(seconds / 3600), 'hour'] : [Math.round(seconds / 86400), 'day'];
  return new Intl.RelativeTimeFormat(undefined, { numeric: 'auto' }).format(amount, unit);
}
