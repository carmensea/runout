import { useEffect, useId, useRef, useState } from 'react';
import stateStyles from '../../components/states/States.module.css';
import styles from './Settings.module.css';

export function SpotifySetupHelp({ redirectUri }: { redirectUri?: string }) {
  const [open, setOpen] = useState(false);
  const [copied, setCopied] = useState(false);
  const panelId = useId();
  const titleId = `${panelId}-title`;
  const trigger = useRef<HTMLButtonElement>(null);
  const title = useRef<HTMLHeadingElement>(null);

  useEffect(() => {
    if (open) title.current?.focus();
  }, [open]);

  function close() {
    setOpen(false);
    setCopied(false);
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
          <p>Spotify needs your own free developer account and app. The account needs active Spotify Premium.</p>
          <ol className={styles.list}>
            <li>
              Sign up as a Spotify developer: log in at{' '}
              <a href="https://developer.spotify.com" target="_blank" rel="noreferrer">developer.spotify.com</a>{' '}
              with your Spotify account and accept the terms. The account needs active Spotify Premium.
            </li>
            <li>
              Create an app in the{' '}
              <a href="https://developer.spotify.com/dashboard" target="_blank" rel="noreferrer">Spotify developer dashboard</a>{' '}
              and choose Web API.
            </li>
            <li>
              Add this redirect URI to the app:
              {redirectUri ? (
                <div className={styles.tokenValue}>
                  <code>{redirectUri}</code>
                  <button
                    type="button"
                    className={stateStyles.secondary}
                    aria-label="Copy Spotify redirect URI"
                    onClick={() => {
                      void navigator.clipboard.writeText(redirectUri);
                      setCopied(true);
                    }}
                  >
                    {copied ? 'Copied' : 'Copy'}
                  </button>
                </div>
              ) : (
                <span className={styles.note}> Find the exact value in <code>selfhost/README.md</code>.</span>
              )}
            </li>
            <li>
              Put the app&apos;s client ID and secret in <code>.env.settings</code> as{' '}
              <code>SPOTIFY_CLIENT_ID</code> and <code>SPOTIFY_CLIENT_SECRET</code>, and set{' '}
              <code>SPOTIFY_INGESTION_ENABLED=true</code>. Never put the secret in this browser.
            </li>
            <li>
              Restart Runout with <code>&quot;$runout&quot; up -d --no-build --pull never --wait</code>, then connect here.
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
