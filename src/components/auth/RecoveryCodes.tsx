import { useState } from 'react';
import stateStyles from '../states/States.module.css';
import styles from './RecoveryCodes.module.css';

/** Recovery codes are deliberately kept only in component state and are never logged or persisted. */
export function RecoveryCodes({ codes, onSaved }: { codes: string[]; onSaved(): void }) {
  const [copied, setCopied] = useState(false);

  async function copy() {
    await navigator.clipboard.writeText(codes.join('\n'));
    setCopied(true);
  }

  function download() {
    const url = URL.createObjectURL(new Blob([`${codes.join('\n')}\n`], { type: 'text/plain' }));
    const link = document.createElement('a');
    link.href = url;
    link.download = 'runout-recovery-codes.txt';
    link.click();
    URL.revokeObjectURL(url);
  }

  return (
    <div className={styles.codes} role="region" aria-label="Your recovery codes">
      <p>These codes are shown once. Save them now.</p>
      <ul className="mono" aria-label="Your recovery codes">
        {codes.map((code) => <li key={code}>{code}</li>)}
      </ul>
      <div className={styles.actions}>
        <button type="button" className={stateStyles.secondary} onClick={() => void copy()}>{copied ? 'Copied' : 'Copy codes'}</button>
        <button type="button" className={stateStyles.secondary} onClick={download}>Download</button>
        <button type="button" className={stateStyles.primary} onClick={onSaved}>I saved them</button>
      </div>
    </div>
  );
}
