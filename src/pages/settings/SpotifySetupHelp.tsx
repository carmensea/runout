import { useEffect, useId, useRef, useState } from 'react';
import stateStyles from '../../components/states/States.module.css';
import styles from './Settings.module.css';

export function SpotifySetupHelp({ redirectUri }: { redirectUri?: string }) {
  const [open, setOpen] = useState(false);
  const [copyState, setCopyState] = useState<'idle' | 'copied' | 'failed'>('idle');
  const panelId = useId();
  const titleId = `${panelId}-title`;
  const trigger = useRef<HTMLButtonElement>(null);
  const title = useRef<HTMLHeadingElement>(null);

  useEffect(() => {
    if (open) title.current?.focus();
  }, [open]);

  function close() {
    setOpen(false);
    setCopyState('idle');
    requestAnimationFrame(() => trigger.current?.focus());
  }

  return (
    <>
      <button
        ref={trigger}
        type="button"
        className={stateStyles.secondary}
        aria-expanded={open}
        aria-controls={panelId}
        onClick={() => setOpen(true)}
      >
        Set up
      </button>
      {open && (
        <div
          id={panelId}
          className={styles.confirm}
          role="dialog"
          aria-labelledby={titleId}
          onKeyDown={(event) => {
            if (event.key === 'Escape') close();
          }}
        >
          <h3 ref={title} id={titleId} tabIndex={-1} className={styles.panelTitle}>Set up Spotify</h3>
          <p>You need your own Spotify developer account and app. Spotify Premium is required.</p>
          <ol className={styles.setupSteps}>
            <li>
              Sign up as a Spotify developer: log in at{' '}
              <a href="https://developer.spotify.com" target="_blank" rel="noreferrer">developer.spotify.com</a>{' '}
              with your Spotify account and accept the terms.
            </li>
            <li>
              Create an app in the{' '}
              <a href="https://developer.spotify.com/dashboard" target="_blank" rel="noreferrer">Spotify developer dashboard</a>{' '}
              and choose Web API.
            </li>
            <li>
              Add this redirect URI to the app:
              {redirectUri ? (
                <div className={styles.redirectValue}>
                  <code>{redirectUri}</code>
                  <button
                    type="button"
                    className={stateStyles.secondary}
                    aria-label="Copy Spotify redirect URI"
                    onClick={async () => {
                      try {
                        if (!navigator.clipboard?.writeText) throw new Error('Clipboard unavailable');
                        await navigator.clipboard.writeText(redirectUri);
                        setCopyState('copied');
                      } catch {
                        setCopyState('failed');
                      }
                    }}
                  >
                    {copyState === 'copied' ? 'Copied' : 'Copy'}
                  </button>
                  {copyState === 'failed' && <span className={styles.note} role="status">Select and copy</span>}
                </div>
              ) : (
                <span className={styles.note}> Find the exact value in <code>selfhost/README.md</code>.</span>
              )}
            </li>
            <li>
              In the Runout install folder, put the app&apos;s client ID and secret in <code>.env.settings</code> as{' '}
              <code>SPOTIFY_CLIENT_ID</code> and <code>SPOTIFY_CLIENT_SECRET</code>, and set{' '}
              <code>SPOTIFY_INGESTION_ENABLED=true</code>. Never put the secret in this browser.
            </li>
            <li>
              Restart Runout: in that folder, run <code>./runout up -d --no-build --pull never --wait</code>, then connect here.
            </li>
          </ol>
          <div className={styles.actions}>
            <button type="button" className={stateStyles.secondary} onClick={close}>Close</button>
          </div>
        </div>
      )}
    </>
  );
}
