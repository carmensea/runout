import { useEffect, useId, useState } from 'react';
import { useNav } from '../../app/useNav';
import { Link, useLocation, useNavigate } from 'react-router-dom';
import { Tabs } from '../../components/ui/Tabs';
import { SignIn } from '../../components/auth/SignIn';
import stateStyles from '../../components/states/States.module.css';
import { useAppData } from '../../data/AppDataContext';
import type { SignedInState } from '../../data/types';
import { usePeriod } from '../../state/PeriodContext';
import styles from '../PendingScreen.module.css';
import { CatalogueReviewSection } from './CatalogueReviewSection';
import { HistorySection } from './HistorySection';
import { ReviewSection } from './ReviewSection';
import { SignInSection } from './SignInSection';
import { AppearancePanel } from './AppearancePanel';
import { SourcesSection } from './SourcesSection';
import { AdministrationSection } from './AdministrationSection';
import settings from './Settings.module.css';

const BASE_TABS = [
  { id: 'sources', label: 'Sources' },
  { id: 'history', label: 'History' },
  { id: 'appearance', label: 'Appearance' },
  { id: 'account', label: 'Account' },
] as const;
type Tab = (typeof BASE_TABS)[number]['id'] | 'administration';
/** Hashes that links elsewhere in the app use; each opens the tab that holds that panel. */
const HASH_TAB: Record<string, Tab> = {
  spotify: 'sources', review: 'history', 'sign-in': 'account', passkeys: 'account', 'recovery-codes': 'account', sessions: 'account', lastfm: 'account', data: 'account',
};

/**
 * Settings: listening sources (Last.fm, Spotify), the listening-history import and sync,
 * differences to review (under History), appearance, and the account (sign-in, sign out, delete): one tab each,
 * chosen by the URL hash. Preferences, metadata coverage and export arrive later.
 */
export function SettingsScreen() {
  const { api, connection, auth } = useAppData();
  const navigate = useNavigate();
  const location = useLocation();
  const { withPeriod } = usePeriod();
  // The hash is the tab, so links like /settings#review open the right one and reload keeps it.
  const admin = auth.status === 'success' && auth.data?.signedIn === true && auth.data.user.admin === true;
  const tabs: ReadonlyArray<{ id: Tab; label: string }> = admin ? [...BASE_TABS, { id: 'administration', label: 'Administration' }] : BASE_TABS;
  const hash = location.hash.slice(1);
  const mapped = HASH_TAB[hash] ?? hash;
  const tab: Tab = tabs.some((item) => item.id === mapped) ? mapped as Tab : 'sources';
  const openTab = (id: Tab) => navigate({ search: location.search, hash: `#${id}` }, { replace: true });
  // An operator session: the server refuses every change, so the controls are disabled here too.
  const { operator } = useAppData();
  const readOnly = operator !== null;

  useEffect(() => {
    document.title = 'Settings · Runout';
  }, []);
  const [state, setState] = useState<'idle' | 'busy' | 'error'>('idle');
  // While the connection reloads (after any action here), keep showing the account it last
  // reported, so the sections below don't unmount and lose what they show.
  const current = connection.status === 'success' ? (connection.data.status !== 'signed_out' ? connection.data : null) : undefined;
  const [lastKnown, setLastKnown] = useState<SignedInState | null>(null);
  if (current !== undefined && current !== lastKnown) setLastKnown(current);
  const signedIn = current === undefined ? lastKnown : current;
  // Likewise for Runout's own sign-in: while it reloads after an action, keep the section mounted.
  const [authOn, setAuthOn] = useState(false);
  if (auth.status === 'success' && (auth.data !== null) !== authOn) setAuthOn(auth.data !== null);
  const [deleted, setDeleted] = useState<{ revokeAccessUrl: string | null; spotifyAppsUrl: string | null } | null>(null);

  async function signOut() {
    setState('busy');
    try {
      await api.signOut();
      connection.retry();
      auth.retry();
      navigate('/overview');
    } catch {
      setState('error');
    }
  }

  return (
    <main id="main" className={settings.main}>
      <div className="eyebrow">{useNav().eyebrow('settings')}</div>
      <h1 className={settings.title}>Settings</h1>
      {!signedIn && !deleted && (
        <p className={settings.lede}>Sign in to see your listening history and manage it here.</p>
      )}
      {!signedIn && !deleted && authOn && (
        <div className={settings.panel} id="sign-in">
          <SignIn lastfmUrl={api.signInUrl()} align="left" />
        </div>
      )}
      {signedIn && (
        <Tabs
          idBase="settings"
          label="Settings"
          className={settings.tabs}
          tabs={tabs}
          value={tab}
          onChange={openTab}
        />
      )}
      <div id="settings-panel" role={signedIn ? 'tabpanel' : undefined} aria-labelledby={signedIn ? `settings-tab-${tab}` : undefined} className={signedIn ? settings.tabpanel : undefined}>
      {readOnly && <p className={settings.note} role="note">Operator view: these settings are shown as the person sees them and cannot be changed from here.</p>}
      <fieldset disabled={readOnly} className={settings.plainGroup}>
      {signedIn && tab === 'sources' && (
        <section className={settings.section} id="sources" aria-labelledby="sources-title">
          <h2 id="sources-title" className={settings.h2}>Listening sources</h2>
          <SourcesSection />
        </section>
      )}
      {signedIn && tab === 'history' && (
        <section className={settings.section} id="history" aria-labelledby="history-title">
          <h2 id="history-title" className={settings.h2}>Listening history</h2>
          <HistorySection onChanged={connection.retry} lastfm={signedIn.status !== 'none'} />
        </section>
      )}
      {signedIn && tab === 'history' && (
        <section className={settings.section} id="review" aria-labelledby="review-title">
          <h2 id="review-title" className={settings.h2}>To review</h2>
          <ReviewSection onChanged={connection.retry} />
          <CatalogueReviewSection />
        </section>
      )}
      {(!signedIn || tab === 'appearance') && (
      <section className={settings.section} id="appearance" aria-labelledby="appearance-title">
        <h2 id="appearance-title" className={settings.h2}>Appearance</h2>
        <p className={settings.lede}>Five looks for the same Runout. The choice is kept in this browser.</p>
        <AppearancePanel />
      </section>
      )}
      {signedIn && authOn && tab === 'account' && !readOnly && (
        <section className={settings.section} id="sign-in" aria-labelledby="sign-in-title">
          <h2 id="sign-in-title" className={settings.h2}>Sign-in</h2>
          <SignInSection />
        </section>
      )}
      {signedIn && admin && tab === 'administration' && (
        <section className={settings.section} id="administration" aria-labelledby="administration-title">
          <h2 id="administration-title" className={settings.h2}>Administration</h2>
          <p className={settings.lede}>Manage account access and invitations. Listening data is not shown here.</p>
          <AdministrationSection />
        </section>
      )}
      {(!signedIn || tab === 'account') && (
      <section className={settings.section} aria-labelledby="account-title">
        <h2 id="account-title" className={settings.h2}>Account</h2>
      {deleted && (
        <div className={settings.panel} role="status">
          <strong style={{ color: 'var(--fg)', fontWeight: 600 }}>Your Runout account and its data were deleted.</strong>
          {deleted.revokeAccessUrl && (
            <span>
              Runout cannot remove its own access on Last.fm. To do that, open your{' '}
              <a href={deleted.revokeAccessUrl} target="_blank" rel="noreferrer">Last.fm application settings</a> and remove Runout.
            </span>
          )}
          {deleted.spotifyAppsUrl && (
            <span>
              Runout’s keys to your Spotify account went with your data. Spotify still lists Runout under{' '}
              <a href={deleted.spotifyAppsUrl} target="_blank" rel="noreferrer">Manage apps</a> until you remove it there.
            </span>
          )}
          {!deleted.revokeAccessUrl && !deleted.spotifyAppsUrl && <span>Nothing else is left to do.</span>}
          <span className={settings.note}>Backups made before today keep a copy until they age out: daily ones for 30 days, monthly ones for 12 months.</span>
        </div>
      )}
      {signedIn && !readOnly && (
        <DisplayName
          name={signedIn.displayName}
          onSaved={() => {
            connection.retry();
            auth.retry();
          }}
        />
      )}
      {signedIn && (
        <div className={settings.panel} id="lastfm">
          <span>
            Signed in as <strong style={{ color: 'var(--fg)', fontWeight: 600 }}>{signedIn.displayName}</strong>.
            {signedIn.status === 'none' ? ' No Last.fm account is connected.' : ` Last.fm account: ${signedIn.username}.`}
          </span>
          <span>Reporting timezone: {signedIn.timezone.replace(/_/g, ' ')}. Hour and weekday patterns assume this timezone for your whole history.</span>
          <div className={stateStyles.actions}>
            <button type="button" className={stateStyles.secondary} onClick={signOut} disabled={state === 'busy'}>
              {state === 'busy' ? 'Signing out' : 'Sign out'}
            </button>
          </div>
          {state === 'error' && <p role="alert" style={{ color: 'var(--err)', margin: 0 }}>Sign-out failed. Try again.</p>}
        </div>
      )}
      {signedIn && !readOnly && (
        <DeleteAccount
          name={signedIn.displayName}
          onDeleted={(result) => {
            setDeleted(result);
            connection.retry();
          }}
        />
      )}
      </section>
      )}
      </fieldset>
      </div>
      <p className={settings.note} style={{ marginTop: 32 }}>Preferences, metadata coverage and data export arrive in later versions.</p>
      <Link to={withPeriod('/overview')} className={styles.back}>Back to Overview</Link>
    </main>
  );
}

/** The name the account is addressed by, and what deletion asks to be typed. */
function DisplayName({ name, onSaved }: { name: string; onSaved(): void }) {
  const { api } = useAppData();
  const inputId = useId();
  const [typed, setTyped] = useState(name);
  const [state, setState] = useState<'idle' | 'busy' | 'saved' | 'error'>('idle');
  const next = typed.trim();
  const changed = next !== '' && next.length <= 80 && next !== name;

  async function save() {
    setState('busy');
    try {
      await api.setDisplayName(next);
      setState('saved');
      onSaved();
    } catch {
      setState('error');
    }
  }

  return (
    <form className={settings.panel} id="name" onSubmit={(e) => { e.preventDefault(); if (changed) void save(); }}>
      <label className={styles.field} htmlFor={inputId}>
        Your name
        <input id={inputId} className={styles.input} value={typed} maxLength={80} autoComplete="nickname" onChange={(e) => { setTyped(e.target.value); setState('idle'); }} />
      </label>
      <span className={settings.note}>How Runout addresses you. It is not your Last.fm or Spotify name, and nobody else sees it.</span>
      <div className={stateStyles.actions}>
        <button type="submit" className={stateStyles.secondary} disabled={!changed || state === 'busy'}>{state === 'busy' ? 'Saving' : 'Save name'}</button>
        {state === 'saved' && <span role="status">Saved.</span>}
      </div>
      {state === 'error' && <p role="alert" style={{ color: 'var(--err)', margin: 0 }}>Your name was not saved. Try again.</p>}
    </form>
  );
}

function DeleteAccount({ name, onDeleted }: { name: string; onDeleted(result: { revokeAccessUrl: string | null; spotifyAppsUrl: string | null }): void }) {
  const { api } = useAppData();
  const inputId = useId();
  const [typed, setTyped] = useState('');
  const [state, setState] = useState<'idle' | 'busy' | 'error'>('idle');
  const matches = typed.trim().toLowerCase() === name.toLowerCase();

  async function remove() {
    setState('busy');
    try {
      onDeleted(await api.deleteAccount(typed.trim()));
    } catch {
      setState('error');
    }
  }

  return (
    <section className={settings.panel} id="data" aria-labelledby={`${inputId}-title`}>
      <strong id={`${inputId}-title`} style={{ color: 'var(--fg)', fontWeight: 600 }}>Delete account</strong>
      <span>
        Deletes your Runout account and everything stored for it, including the keys of any connected account. This cannot be undone.
      </span>
      <label className={styles.field} htmlFor={inputId}>
        Type your name, {name}, to confirm
        <input
          id={inputId}
          className={styles.input}
          value={typed}
          autoComplete="off"
          spellCheck={false}
          onChange={(e) => setTyped(e.target.value)}
        />
      </label>
      <button type="button" className={styles.danger} disabled={!matches || state === 'busy'} onClick={remove}>
        {state === 'busy' ? 'Deleting' : 'Delete account'}
      </button>
      {state === 'error' && <p role="alert" style={{ color: 'var(--err)', margin: 0 }}>Deletion did not complete. Check your connection and try again.</p>}
    </section>
  );
}
