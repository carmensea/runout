/**
 * Contracts between the UI and the Runout API. All counts are scrobbles (never minutes).
 * Dates are YYYY-MM-DD and bucket keys use the Time Machine grammar
 * (2014 | 2014-03 | 2014-W11 | 2014-03-15), already bucketed in the user's timezone.
 */

/**
 * `attention`: review items and problems that need the owner (never background work or automatic
 * retries). `syncPaused`: the owner paused automatic synchronisation. `theme`: the account's chosen
 * theme (src/theme/theme.ts), null until one is chosen. `features`: names of the features this
 * account can see before everyone does (src/app/navigation.ts), empty by default.
 */
/** The signed-in session is the operator's read-only look at this account (auth:sign_in_as), ending at `expiresAt`. */
export interface OperatorView { expiresAt: string }

export type ConnectionState =
  | { status: 'signed_out' }
  /** Signed in without a Last.fm connection; the archive still opens on stored plays. */
  | { status: 'none'; displayName: string; timezone: string; theme?: string | null; features: string[]; operator?: OperatorView }
  /** Signed in with Last.fm; listening history has not been imported. */
  | { status: 'connected'; displayName: string; username: string; timezone: string; theme?: string | null; features: string[]; operator?: OperatorView }
  | { status: 'importing'; displayName: string; username: string; timezone: string; theme?: string | null; features: string[]; operator?: OperatorView; progress: number; attention?: number }
  | { status: 'synced'; displayName: string; username: string; timezone: string; theme?: string | null; features: string[]; operator?: OperatorView; lastSyncedAt: string; syncPaused?: boolean; attention?: number }
  | { status: 'failed'; displayName: string; username: string; timezone: string; theme?: string | null; features: string[]; operator?: OperatorView; lastSyncedAt: string | null; message: string; attention?: number };

/** Any signed-in account. */
export type SignedInState = Exclude<ConnectionState, { status: 'signed_out' }>;
/** A signed-in account with a Last.fm connection. */
export type ConnectedState = Exclude<SignedInState, { status: 'none' }>;

/** GET /api/session: Runout's own sign-in (passkeys, recovery codes) beside the Last.fm fallback. */
export type SessionInfo =
  | { signedIn: false }
  | {
      signedIn: true;
      user: { displayName: string; timezone: string; admin?: boolean };
      methods: { passkeys: number; recoveryCodes: number; lastfm: boolean };
      /** Optional while older fixture servers are still in use. */
      providers?: ProviderAvailability[];
    };

export interface ProviderAvailability {
  id: string;
  available: boolean;
  reason: string | null;
}

export interface Import {
  id: number;
  provider: 'spotify_history' | 'listenbrainz';
  state: 'received' | 'parsing' | 'done' | 'failed';
  originalFilename: string;
  createdAt: string;
  finishedAt: string | null;
  counts: Record<string, number>;
  errorCode: string | null;
}

/** A named credential for one ListenBrainz-compatible scrobbler app. The raw token is never returned here. */
export interface ScrobblerToken {
  id: number;
  name: string;
  createdAt: string;
  lastUsedAt: string | null;
  revokedAt: string | null;
  plays: number;
}

export interface AdminAccount {
  /** A UUID. */
  id: string;
  displayName: string;
  role: 'member' | 'admin';
  features: string[];
  createdAt: string;
  lastActiveAt: string | null;
  passkeys: number;
  recoveryCodesLeft: number;
  invitedBy: string | null;
}

export interface Invitation {
  id: number;
  note: string | null;
  createdAt: string;
  expiresAt: string;
  status: 'active' | 'redeemed' | 'revoked' | 'expired';
  redeemedBy: string | null;
  createdBy: string | null;
}

export interface Passkey {
  id: number;
  nickname: string | null;
  createdAt: string;
  lastUsedAt: string | null;
  transports: string[];
}

/** A signed-in browser; `current` is the one asking. */
export interface BrowserSession {
  id: number;
  current: boolean;
  createdAt: string;
  lastSeenAt: string;
  ipAddress: string | null;
  userAgent: string | null;
  /** Opened by the operator's sign-in-as link, to see what you see; it reads memories as placeholder words. */
  operator?: boolean;
}

export interface ActivityBucket {
  key: string;
  scrobbles: number;
  topArtist: string | null;
}

export interface RankedPeriod {
  /** YYYY-MM-DD for days, YYYY-MM for months. */
  key: string;
  scrobbles: number;
}

export interface OverviewStats {
  scrobbles: number;
  firstScrobbleDate: string | null;
  uniqueArtists: number;
  artistsPlayedOverTen: number;
  uniqueTracks: number;
  tracksPlayedOnce: number;
  uniqueAlbums: number;
  /** Null until artwork is tracked (Milestone 4). */
  albumsWithoutArtwork: number | null;
}

export interface Habits {
  /** 24 values, index = hour 0..23. */
  byHour: number[];
  /** 7 values, Monday first. */
  byWeekday: number[];
  /** 7 rows (Monday first) × 24 hours. */
  byWeekdayHour: number[][];
  /** 12 values, average scrobbles per day for each calendar month, January first. */
  avgPerDayByMonth: number[];
}

export interface ArtistRef {
  id: string;
  name: string;
}

export interface GenreCategory {
  id: string;
  name: string;
  /** Share of scrobbles in the period, 0..1. */
  share: number;
  subgenres: string[];
  topArtists: Array<ArtistRef & { scrobbles: number }>;
}

export interface GenreBreakdown {
  /** Ordered by share, max seven entries mapped to chart slots c1..c7; the seventh may be "other". */
  categories: GenreCategory[];
  /** Share of scrobbles that are Unclassified, 0..1. Categories plus this add up to 1. */
  untaggedShare: number;
  /** Why plays are Unclassified, as shares of all plays (they add up to `untaggedShare`). */
  unclassified: { notIdentified: number; notLookedUp: number; noGenres: number };
  /** Per-year shares keyed by category id; "untagged" holds the remainder. */
  byYear: Array<{ year: number; shares: Record<string, number> }>;
}

export interface TopEntry {
  id: string;
  name: string;
  /** Artist name for albums and tracks. */
  artist: string | null;
  /** Distinct tracks played (artists only). */
  tracksPlayed: number | null;
  imageUrl: string | null;
  scrobbles: number;
  firstScrobble: string;
  latestScrobble: string;
  /** Evenly spaced scrobble counts across the period, oldest first. */
  trend: number[];
}

export type TopKind = 'artists' | 'albums' | 'tracks';

export interface TopLists {
  artists: TopEntry[];
  albums: TopEntry[];
  tracks: TopEntry[];
  totals: Record<TopKind, number>;
}

export interface RankHistory {
  years: number[];
  /** Up to five artists, each with a rank per year (null when outside the top 10). */
  series: Array<ArtistRef & { ranks: Array<number | null> }>;
}

export interface OnRepeatEntry {
  trackId: string;
  name: string;
  artist: string;
  plays: number;
  date: string;
}

export interface ReturnEntry extends ArtistRef {
  awayMonths: number;
  /** YYYY-MM */
  backMonth: string;
}

export interface Discovery {
  months: Array<{ key: string; newArtists: number; explorationShare: number }>;
  firstHeard: Array<ArtistRef & { firstScrobble: string; scrobbles: number }>;
  rediscovered: Array<ArtistRef & { lastYearBefore: number }>;
}

/**
 * Artists by their listed type and gender (MusicBrainz, or the owner's correction). Never inferred:
 * a group is a group whoever is in it. Missing values are categories of their own.
 */
export type ArtistKindKey =
  | 'female' | 'male' | 'nonbinary' | 'other_gender' | 'person_unlisted'
  | 'group' | 'orchestra_choir' | 'other_type' | 'type_unlisted' | 'not_looked_up' | 'not_identified';

export interface MetadataSource {
  provider: string;
  license: string;
  url: string;
}

export interface ArtistMetadata {
  byArtists: Record<ArtistKindKey, number>;
  byScrobbles: Record<ArtistKindKey, number>;
  /** Artists without a MusicBrainz ID. */
  unmatchedArtists: number;
  source: MetadataSource;
}

export interface OverviewData {
  /** Echo of the requested period, serialised. */
  period: string;
  stats: OverviewStats;
  activity: {
    month: ActivityBucket[];
    year: ActivityBucket[];
    /** Provided only for periods up to two years. */
    week: ActivityBucket[] | null;
  };
  mostActiveDays: RankedPeriod[];
  mostActiveMonths: RankedPeriod[];
  habits: Habits;
  /**
   * Null until enrichment has classified any artist; never estimated. Shares are allocated (each play
   * split over its artist's genres), at artist level: an approximation of the music played.
   */
  genres: { broad: GenreBreakdown; sub: GenreBreakdown | null; level: 'artist'; source: MetadataSource } | null;
  top: TopLists;
  rankHistory: RankHistory;
  onRepeat: OnRepeatEntry[];
  backInRotation: ReturnEntry[];
  discovery: Discovery;
  /** Null until artist metadata is available (Milestone 4); never estimated. */
  metadata: ArtistMetadata | null;
  /** Nearest periods that do have scrobbles, offered when this one is empty. */
  nearestWithData: string[];
  /** Whether the period lies within imported history (docs/milestone-3-plan.md §1). */
  coverage: OverviewCoverage;
}

export interface OverviewCoverage {
  /** complete: all of the period is imported; partial: some; none: none of it. */
  status: 'complete' | 'partial' | 'none';
  /** Ranges with no imported history, as local days. */
  missing: LocalDays[];
}

/**
 * A UTC interval [startsAt, endsAt) as the local calendar days it touches, inclusive
 * (Analytics::Period.local_days on the server, src/lib/ranges.ts here). The end is exclusive: an
 * interval ending at local midnight doesn't touch the next day.
 */
export interface LocalDays {
  from: string;
  to: string;
  startsAt: string;
  endsAt: string;
  /** The first or last day is only partly inside the interval. */
  partialFrom: boolean;
  partialTo: boolean;
}

// ---------- Genre drill-down (server/app/services/analytics/genre_detail.rb) ----------

/** One genre in a period. `allocated` plays split over artists' genres; `reach` overlaps and is never summed. */
export interface GenreDetail {
  period: string;
  genre: { slug: string; name: string; level: 'broad' | 'sub'; parent: { slug: string; name: string } | null };
  plays: number;
  allocated: number;
  share: number;
  reach: { plays: number; share: number };
  unclassifiedShare: number;
  /** For a broad genre; `slug` is null for "Other <genre>". */
  subgenres: Array<{ slug: string | null; name: string; allocated: number; share: number }>;
  topArtists: Array<{ id: string; name: string; allocated: number; plays: number; genreShare: number }>;
  topTracks: Array<{ id: string; name: string; artist: string; allocated: number }>;
  byYear: Array<{ year: number; plays: number; allocated: number; share: number; reachShare: number }>;
  methodology: { level: 'artist'; provider: string; license: string; url: string };
}

// ---------- Artist list and detail (server/app/services/analytics/artist_*.rb) ----------

export interface ArtistListRow {
  key: string;
  name: string;
  plays: number;
  share: number;
  rank: number;
  first_play_at: string;
  last_play_at: string;
  first_ever_play_at: string;
}

export interface ArtistListPage {
  period: string;
  total_artists: number;
  total_plays: number;
  artists: ArtistListRow[];
  next_cursor: string | null;
}

export interface ArtistDetail {
  header: {
    key: string;
    name: string;
    mbid: string | null;
    genres: { broad: Record<string, number>; sub: Record<string, number> };
    kind: string | null;
    totalPlays: number;
    rankAllTime: number;
    shareAllTime: number;
    uniqueTracks: number;
    uniqueAlbums: number;
    tracksPlayedOnce: number;
    listeningMs: number;
    playsMissingDuration: number;
  };
  discovery: {
    firstPlay: { at: string; track: string; album: string | null };
    lastPlay: { at: string; track: string; album: string | null };
    daysSinceFirst: number;
    firstYear: number;
    rankFirstYear: number;
  };
  monthly: Array<{ month: string; plays: number }>;
  rotations: Array<{ startMonth: string; endMonth: string; months: number; plays: number; peakMonth: string; peakPlays: number }>;
  days: {
    topDays: Array<{ date: string; plays: number }>;
    weekdayHour: number[][];
    longestStreak: { days: number; from: string; to: string };
    busiestDay: { date: string; plays: number } | null;
  };
  topTracks: Array<{ key: string; name: string; album: string | null; plays: number; firstPlayAt: string; lastPlayAt: string }>;
  topAlbums: Array<{ key: string; name: string; plays: number; coverUrl: string | null }>;
  meta: { computedAt: string; timezone: string; stale: boolean };
}

// ---------- Track list and album detail (server/app/services/analytics/{track_list,album_detail}.rb) ----------

export interface TrackListRow {
  key: string;
  name: string;
  artist: { key: string; name: string };
  album: { key: string; name: string } | null;
  plays: number;
  share: number;
  rank: number;
  first_play_at: string;
  last_play_at: string;
  first_ever_play_at: string;
}

export interface TrackListPage {
  period: string;
  total_tracks: number;
  total_plays: number;
  tracks: TrackListRow[];
  next_cursor: string | null;
}

export interface AlbumDetail {
  header: {
    key: string;
    name: string;
    artist: { key: string; name: string };
    coverUrl: string | null;
    mbid: string | null;
    totalPlays: number;
    rankAllTime: number;
    shareAllTime: number;
    uniqueTracks: number;
    listeningMs: number;
    playsMissingDuration: number;
  };
  discovery: {
    firstPlay: { at: string; track: string };
    lastPlay: { at: string; track: string };
    daysSinceFirst: number;
  };
  monthly: Array<{ month: string; plays: number }>;
  rotations: Array<{ startMonth: string; endMonth: string; months: number; plays: number; peakMonth: string; peakPlays: number }>;
  days: {
    topDays: Array<{ date: string; plays: number }>;
    longestStreak: { days: number; from: string; to: string };
    busiestDay: { date: string; plays: number } | null;
  };
  tracks: Array<{ key: string; name: string; plays: number; share: number; firstPlayAt: string; lastPlayAt: string }>;
  meta: { computedAt: string; timezone: string };
}

// ---------- Time Machine (server/app/services/analytics/calendar.rb, plays.rb, on_this_day.rb) ----------

/** The whole history at a glance. `lastDay` is the latest local day with a play, not today. */
export interface HistoryCalendar {
  firstDay: string | null;
  lastDay: string | null;
  years: Array<{ key: string; scrobbles: number }>;
  months: Array<{ key: string; scrobbles: number }>;
  coverage: OverviewCoverage;
}

/** Plays per local day from `from` to `to` (inclusive). Days without plays are left out. */
export interface CalendarDays {
  from: string;
  to: string;
  days: Array<{ date: string; scrobbles: number }>;
  coverage: OverviewCoverage;
}

/** Identity keys as in the Overview; names exactly as scrobbled. */
export interface PlayRef {
  id: string;
  name: string;
}

export interface Play {
  /** Stable per play: same-second plays differ. */
  id: string;
  /** UTC instant, ISO 8601. */
  playedAt: string;
  /** Local date and time in the reporting timezone. */
  date: string;
  time: string;
  artist: PlayRef;
  track: PlayRef;
  album: PlayRef | null;
}

export interface PlaysPage {
  period: string;
  /** Plays in the whole period, not just this page. */
  total: number;
  plays: Play[];
  /** Pass back for the next page; null on the last one. */
  nextCursor: string | null;
  coverage: OverviewCoverage;
}

export interface OnThisDayYear {
  date: string;
  scrobbles: number;
  /** complete: a zero is a day without listening; none: nothing is known about it. */
  coverage: OverviewCoverage['status'];
  topArtists: Array<{ id: string; name: string; scrobbles: number }>;
  topTrack: { id: string; name: string; artist: string; scrobbles: number } | null;
}

export interface OnThisDay {
  date: string;
  /** 29 February: only leap years are listed. */
  leapDay: boolean;
  /** Every other year of the history, newest first. */
  years: OnThisDayYear[];
}

export interface SearchResults {
  artists: ArtistRef[];
  albums: Array<{ id: string; name: string; artist: string }>;
  tracks: Array<{ id: string; name: string; artist: string }>;
}

/* ---- Loved songs (GET /api/loved-tracks) ---- */

/** How a loved song reaches the catalogue: linked to a track, held for a person's review, or not linked. */
export type LovedLink = 'linked' | 'review' | 'unlinked';

/**
 * One loved song with its listening. `lovedAt` is when the song was loved (never a play); the
 * `*PlayedAt` fields are plays, counted by the same identity (`track.id`) as the Overview, Search
 * and Time Machine. `namePlays` counts plays stored under the same names whatever their catalogue
 * link, so "no linked plays" can be told from "never played".
 */
export interface LovedTrack {
  id: number;
  source: 'lastfm' | 'runout';
  lovedAt: string;
  unlovedAt: string | null;
  manual: boolean;
  url: string | null;
  artist: PlayRef;
  track: PlayRef;
  /** The exact strings the source sent. */
  asLoved: { artist: string; track: string };
  link: LovedLink;
  plays: number;
  firstPlayedAt: string | null;
  lastPlayedAt: string | null;
  /** Local date of the last play, for Time Machine links. */
  lastPlayedDate: string | null;
  /** The last play before the recent window (`recentDays`), for "back in rotation". */
  previousPlayedAt: string | null;
  namePlays: number;
}

export interface LovedLibrary {
  total: number;
  recentDays: number;
  generatedAt: string;
  tracks: LovedTrack[];
}

/* ---- Listening-history import, sync and review (GET /api/import, /api/sync, /api/reviews) ---- */

/** UTC instants, ISO 8601, half-open [from, to). */
export interface PeriodRange {
  from: string;
  to: string;
}

/** What the archive is doing now, as a code the UI words (pages/settings/copy.ts). */
export type HistoryActivity =
  | 'idle' | 'importing' | 'syncing' | 'catching_up' | 'comparing' | 'paused' | 'sync_paused' | 'waiting_for_review' | 'working';

/** Why a period stopped. Codes from the server; see pages/settings/copy.ts. */
export type StopReason =
  | 'attempts_exhausted' | 'budget_exhausted' | 'unstable' | 'malformed_rows' | 'undated_rows' | 'out_of_range_rows'
  | 'too_large' | 'reconciliation_check' | 'incomplete_answer' | 'staging_inconsistent' | 'commit_error' | 'gave_up';

/** A period whose import or check stopped, or whose stored count disagrees. */
export interface ProblemPeriod extends PeriodRange {
  id: number;
  status: 'check_stopped' | 'inconsistent';
  /** Imported before: its plays still count; only its latest check stopped. */
  imported: boolean;
  reason: StopReason | null;
  /** Technical detail, for "Technical details". */
  message: string | null;
  retriesAutomatically: boolean;
  attempts: number;
  httpStatus: number | null;
  lastfmError: number | null;
}

/** A range with no imported plays, between the first period and the last. Never shown as complete. */
export interface MissingPeriod extends PeriodRange {
  state: 'needs_review' | 'retrying_later' | 'importing';
  reason: StopReason | null;
  message: string | null;
}

export interface ImportStatus {
  /** History storage is switched on for this server. */
  enabled: boolean;
  /** The archive as stored, whatever recorded it: shown to every account, with or without Last.fm. */
  stored: { plays: number; firstPlayedAt: string | null; lastPlayedAt: string | null; sources: Partial<Record<'lastfm' | 'spotify' | 'listenbrainz', number>> };
  state: 'not_started' | 'planning' | 'running' | 'paused' | 'needs_review' | 'completed' | 'failed' | 'cancelled';
  complete: boolean;
  /** The import has gone quiet; it restarts automatically. */
  stalled: boolean;
  activity: HistoryActivity;
  /** Below 100 until complete; null until Last.fm's total is known. */
  percent: number | null;
  importedScrobbles: number;
  lastfmPlaycount: number | null;
  historyFrom: string | null;
  cutoffAt: string | null;
  currentPeriod: PeriodRange | null;
  periods: { pending: number; processing: number; committed: number; failed: number; review: number };
  startedAt: string | null;
  finishedAt: string | null;
  lastImportedAt: string | null;
  error: string | null;
  failures: ProblemPeriod[];
  missingPeriods: MissingPeriod[];
  attention: number;
  canStart: boolean;
}

export interface SyncRun {
  kind: 'full' | 'sync' | 'catch_up' | 'reconcile' | 'recheck';
  state: string;
  startedAt: string | null;
  finishedAt: string | null;
  checkedFrom: string | null;
  checkedTo: string | null;
  newScrobbles: number;
  error: string | null;
}

export interface SyncHealth {
  enabled: boolean;
  automatic: boolean;
  importComplete: boolean;
  connectionState: 'not_started' | 'importing' | 'imported' | 'failed' | null;
  syncPaused: boolean;
  activity: HistoryActivity;
  /** An account problem that stopped synchronisation. */
  message: string | null;
  lastSuccessfulSyncAt: string | null;
  lastAttemptedSyncAt: string | null;
  syncedThrough: string | null;
  /** Where coverage from the first period stops being contiguous. */
  coveredThrough: string | null;
  coverage: PeriodRange[];
  missingPeriods: MissingPeriod[];
  activeRun: SyncRun | null;
  lastRun: SyncRun | null;
  newScrobbles: { lastRun: number; last24Hours: number };
  periods: Record<string, number>;
  awaitingRecheck: number;
  problemPeriods: ProblemPeriod[];
  stalePeriods: number;
  reviews: { disputes: number; suspectedRemovals: number; pendingRemovals: number; reappeared: number };
  attention: { reviews: number; periods: number; account: number; total: number };
  nextDue: { reconcile: string | null; catch_up: string | null; sync: string | null };
}

export interface PlayNames {
  artist: string;
  track: string;
  album: string | null;
}

export interface ReviewPlay extends PlayNames {
  id: number;
  seq: number;
}

export interface ReviewHistoryEntry {
  action: string;
  source: string;
  at: string;
}

interface ReviewItemBase {
  id: number;
  /** The version the decision must name; a changed item is refused, not decided blind. */
  version: string;
  playedAt: string;
  history: ReviewHistoryEntry[];
}

export type ReviewItem =
  /** Missing from Last.fm in two independent checks; removing hides it (it can be restored). */
  | (ReviewItemBase & { kind: 'removal'; play: ReviewPlay; removedAt: null; firstMissingAt: string; confirmedMissingAt: string | null })
  /** Removed earlier, but Last.fm returns it again. */
  | (ReviewItemBase & { kind: 'reappeared'; play: ReviewPlay; removedAt: string; firstMissingAt: string; confirmedMissingAt: string | null })
  /** Plays in one second differ on both sides: a correction, or different plays. */
  | (ReviewItemBase & { kind: 'dispute'; stored: ReviewPlay[]; fetched: Array<PlayNames & { index: number }>; firstSeenAt: string; lastSeenAt: string });

export interface ReviewQueue {
  items: ReviewItem[];
  total: number;
  offset: number;
  /** Seen missing once; waiting for a second independent check before anyone can decide. */
  waiting: number;
}

export type ReviewDecisionName = 'approve' | 'dismiss' | 'restore' | 'keep' | 'resolve';

/* ---- Catalogue questions (GET /api/catalogue/reviews; docs/navidrome-plan.md §1.10) ---- */

/** An artist, album or track in Runout's catalogue; `mbid` null for one known only by name. */
export interface CatalogueEntity {
  id: number;
  name: string;
  mbid: string | null;
  /** The artist, for an album or track. */
  artist: string | null;
  /** Your plays linked to it. */
  plays: number;
}

/**
 * Is the entity these names were linked to the same as one identified by MusicBrainz
 * (`possible_match`), or which of several same-named entities is it (`ambiguous`)?
 */
export interface CatalogueReviewItem {
  id: number;
  version: string;
  level: 'artist' | 'album' | 'track';
  kind: 'possible_match' | 'ambiguous';
  reported: { artist: string; track: string; album: string | null; artistMbid: string | null; trackMbid: string | null; albumMbid: string | null };
  /** Your plays with exactly these names. */
  plays: number;
  current: CatalogueEntity | null;
  candidates: CatalogueEntity[];
}

export interface CatalogueReviewQueue {
  /** Whether this server lets catalogue decisions be made (CATALOGUE_DECISIONS_ENABLED). */
  enabled: boolean;
  total: number;
  items: CatalogueReviewItem[];
}

/** approve: the same entity (merge); resolve: only these names belong to the candidate; reject: none of them. */
export type CatalogueDecision = 'approve' | 'resolve' | 'reject';

export interface ReviewDecisionResult {
  result: string;
  /** The item as it is now, or null once it no longer needs review. */
  item: ReviewItem | null;
}

/** One Last.fm sync run as "Sync from Last.fm" shows it. `linked`: Last.fm plays found already stored, by source, and `held` for review. */
export interface LastfmSyncRun {
  id: number;
  kind: 'sync' | 'catch_up' | 'reconcile';
  state: 'planning' | 'running' | 'paused' | 'needs_review' | 'completed' | 'failed' | 'cancelled';
  startedAt: string | null;
  finishedAt: string | null;
  from: string | null;
  to: string | null;
  added: number;
  linked: Partial<Record<'spotify' | 'navidrome' | 'listenbrainz' | 'held', number>>;
  error: string | null;
}

/**
 * "Sync from Last.fm" (docs/spotify-plan.md §5): present only for an account the server switched it on
 * for. `reason` says why it can't start (storage_disabled, not_imported, paused, not_linked, not_allowed, busy).
 */
export interface LastfmSync {
  canStart: boolean;
  reason: string | null;
  syncedThrough: string | null;
  activeRun: LastfmSyncRun | null;
  lastRun: LastfmSyncRun | null;
}

/** GET /api/listening-sources (docs/spotify-plan.md §7). Never contains credentials. */
export interface ListeningSources {
  /** Last.fm: the historical archive. */
  lastfm: { role: 'archive'; connected: boolean; username: string | null; connectEnabled?: boolean; pendingReview?: number; sync?: LastfmSync };
  spotify: SpotifySource;
  listenbrainz: ListenbrainzSource;
  /** Navidrome pushes plays to Runout (docs/navidrome-plan.md §1); absent from older servers. */
  navidrome?: { enabled: boolean; state: string; pendingReview?: number };
}

/** A ListenBrainz account: a verified username, no token kept. Absent from the UI while `enabled` is false. */
export interface ListenbrainzSource {
  enabled: boolean;
  pollSchedule?: string;
  state: 'not_connected' | 'connected' | 'needs_reauth' | 'disconnected';
  account: { id: string; displayName: string } | null;
  connectedAt?: string;
  acknowledgedAt?: string | null;
  disconnectedAt?: string | null;
  paused?: boolean;
  lastPollAt?: string | null;
  lastSuccessAt?: string | null;
  nextPollAt?: string | null;
  lastNewPlayAt?: string | null;
  playsAdded?: number;
  newestPlayAt?: string | null;
  coveredFrom?: string | null;
  lastError?: string | null;
  lastErrorAt?: string | null;
  pendingReview?: number;
  backfill?: { state: 'running' | 'done'; fetched: number; total: number | null; before: string | null; startedAt: string | null; finishedAt: string | null } | null;
  recentPolls?: SpotifyPoll[];
}

export interface SpotifySource {
  /** The server has a Spotify app configured. */
  configured: boolean;
  /** Exact callback to register with Spotify; absent on older servers. */
  redirectUri?: string;
  /** Storing plays from Spotify is switched on on this server. */
  ingestionEnabled: boolean;
  state: 'not_connected' | 'connected' | 'needs_reauth' | 'disconnected';
  account: { id: string; displayName: string } | null;
  /** The recurring schedule, as the server states it ("every 5 minutes"). */
  pollSchedule?: string;
  connectedAt?: string;
  disconnectedAt?: string | null;
  lastError?: string | null;
  lastErrorAt?: string | null;
  paused?: boolean;
  lastPollAt?: string | null;
  lastSuccessAt?: string | null;
  /** When the next poll may run, after a failure or Spotify's Retry-After. */
  nextPollAt?: string | null;
  /** When a poll last recorded a new play. */
  lastNewPlayAt?: string | null;
  playsAdded?: number;
  /** The newest play Spotify reported. */
  newestPlayAt?: string | null;
  coveredFrom?: string | null;
  pendingReview?: number;
  /** Intervals Spotify may no longer be able to return: plays in them may be missing. */
  gaps?: Array<{ from: string; to: string; detectedAt: string }>;
  recentPolls?: SpotifyPoll[];
}

export interface SpotifyPoll {
  startedAt: string;
  trigger: 'schedule' | 'manual' | 'task' | 'backfill';
  outcome: 'ok' | 'rate_limited' | 'quota_exceeded' | 'unauthorized' | 'unavailable' | 'forbidden' | 'needs_reauth' | 'failed' | 'running';
  items: number;
  added: number;
  linked: number;
  held: number;
  error: string | null;
}

/** A play a source reported that might be one already stored (docs/spotify-plan.md §5). */
export type ListeningProvider = 'spotify' | 'listenbrainz' | 'navidrome';

export interface ListeningReviewItem {
  id: number;
  provider: 'lastfm' | ListeningProvider;
  reportedAt: string;
  durationMs: number | null;
  /** `possible_retagged_retry`: the same source, second and length as a play it already reported, but other tags. */
  reason: 'several_same_plays' | 'similar_play' | 'possible_retagged_retry' | string;
  play: { artist: string; track: string; album: string | null };
  candidates: Array<{
    scrobbleId: number; source: 'lastfm' | ListeningProvider; playedAt: string; identity: 'same' | 'similar' | 'none' | 'possible_retry'; present: boolean;
    artist: string; track: string; album: string | null;
  }>;
}

/* ---- Music diary: memories about songs (GET /api/tracks/:key, /api/memories) ---- */

/** A song as the diary addresses it: the Overview's track key, its name and artist, and a cover when one is on file. */
export interface MemorySong {
  id: string;
  name: string;
  artist: { id: string; name: string };
  artworkUrl: string | null;
}

/**
 * One memory, private to its author. `rememberedOn` and `rememberedLabel` say what time the memory
 * is about (either, both or neither); `createdAt` is when it was written, `updatedAt` the last edit.
 */
export interface Memory {
  id: number;
  song: MemorySong;
  body: string;
  rememberedOn: string | null;
  rememberedLabel: string | null;
  createdAt: string;
  updatedAt: string;
}

export interface MemoryInput {
  body: string;
  rememberedOn: string | null;
  rememberedLabel: string | null;
}

/** One song with the signed-in person's own listening and memories. */
export interface SongDetail extends MemorySong {
  plays: { total: number; firstPlayedAt: string | null; lastPlayedAt: string | null; byYear: Array<{ year: number; plays: number }> };
  memories: Memory[];
  /** An operator session: the words are placeholders and nothing can be written. */
  readOnly?: boolean;
}

export interface MemoriesResponse {
  memories: Memory[];
  /** An operator session: the words are placeholders and nothing can be written. */
  readOnly?: boolean;
}
