import type { Formatter } from '../../lib/format';
import { localDays, localDaysLabel } from '../../lib/ranges';
import type { HistoryActivity, PeriodRange, StopReason } from '../../data/types';

/**
 * Plain wording for import, sync and review states. The server sends codes; nothing here should
 * read like a job queue. Technical detail stays available under "Technical details".
 */

export const ACTIVITY: Record<HistoryActivity, string> = {
  idle: 'Up to date',
  importing: 'Importing',
  syncing: 'Checking for scrobbles',
  catching_up: 'Checking late scrobbles',
  comparing: 'Comparing with Last.fm',
  paused: 'Import paused',
  sync_paused: 'Sync paused',
  waiting_for_review: 'Waiting for you',
  working: 'Working',
};

/** Activities during which something is being fetched or saved right now. */
export const BUSY: ReadonlySet<HistoryActivity> = new Set(['importing', 'syncing', 'catching_up', 'comparing', 'working']);

export const REASON: Record<StopReason, string> = {
  undated_rows: 'Missing dates. This period was not saved.',
  malformed_rows: 'Unreadable entries. This period was not saved.',
  out_of_range_rows: 'Dates outside this period. Nothing was saved.',
  too_large: 'This period has too many plays to check in one go.',
  reconciliation_check: 'Result check failed. Nothing changed.',
  incomplete_answer: 'Last.fm omitted stored plays. Nothing was removed.',
  staging_inconsistent: 'Downloaded totals differed. Nothing was saved.',
  commit_error: 'Save failed. Nothing changed.',
  unstable: 'History changed during the check. Try later.',
  attempts_exhausted: 'Several attempts didn’t succeed.',
  budget_exhausted: 'This period needed more requests than allowed.',
  gave_up: 'Last.fm couldn’t be reached.',
};

export function reasonText(reason: StopReason | null | undefined): string {
  return reason ? REASON[reason] : 'This period stopped.';
}

/**
 * An import period (UTC, end exclusive) in the user's timezone, by the same rule as the Overview's
 * missing ranges: "March 2014" for a whole local month, local dates for whole days, and the time
 * where a day is only partly inside. Import periods are UTC months, so outside UTC they rarely
 * line up with local months.
 */
export function periodLabel(range: PeriodRange, fmt: Formatter, timeZone: string): string {
  return localDaysLabel(localDays(range.from, range.to, timeZone), fmt, timeZone, { months: true });
}

export const REVIEW_KIND = {
  removal: 'Missing from Last.fm',
  reappeared: 'Back on Last.fm',
  dispute: 'Different on Last.fm',
} as const;
