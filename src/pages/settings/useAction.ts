import { useRef, useState } from 'react';
import { ApiError } from '../../data/api';
import { useAppData } from '../../data/AppDataContext';

/** Shared by Listening history and Sources → Last.fm: one action at a time, with the server's error in words. */
const ACTION_ERRORS: Record<string, string> = {
  storage_disabled: 'History storage is switched off on this server, so nothing can be imported or changed.',
  sync_disabled: 'Syncing from Last.fm is switched off on this server.',
  busy: 'Something else is already running for your history. Try again when it has finished.',
  not_eligible: 'Sync can’t run yet: the import hasn’t completed.',
  not_active: 'There is nothing to pause or resume right now.',
  not_stopped: 'That period isn’t stopped any more.',
};

function actionError(e: unknown, fmt: (iso: string) => string): string {
  if (e instanceof ApiError && e.code === 'too_soon') {
    const at = (e.body as { retryAfter?: string } | null)?.retryAfter;
    return at ? `Checked moments ago. You can check again at ${fmt(at)}.` : 'Checked moments ago. Try again in a few minutes.';
  }
  const known = e instanceof ApiError && e.code ? ACTION_ERRORS[e.code] : undefined;
  if (known) return known;
  return 'That didn’t work. Check your connection and try again.';
}

export function useAction(onChanged: () => void) {
  const { fmt, timeZone } = useAppData();
  const [pending, setPending] = useState<string | null>(null);
  const [error, setError] = useState<string | null>(null);
  const inFlight = useRef(false); // set at once, so even a double-click sends one request
  async function run(name: string, action: () => Promise<void>) {
    if (inFlight.current) return;
    inFlight.current = true;
    setPending(name);
    setError(null);
    try {
      await action();
      onChanged();
    } catch (e) {
      setError(actionError(e, (iso) => fmt.time(iso, timeZone)));
    } finally {
      inFlight.current = false;
      setPending(null);
    }
  }
  return { pending, error, run };
}
