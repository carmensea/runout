-- Read-only fingerprint of a Runout database (docs/voyager-migration.md §4). Counts, time ranges,
-- ids and hashes only: no name, title, token or memory text is printed. Run this same file against
-- Railway's frozen database and against Voyager's restore before the app starts there, then diff the
-- two outputs: they must be identical, line for line.
\set ON_ERROR_STOP on
\pset footer off
begin transaction isolation level repeatable read read only;
set local time zone 'UTC';

select 'schema_version', max(version) from schema_migrations;

-- Every table's row count, as the backup job counts them.
select format('select %L, count(*) from %I.%I', 'rows ' || schemaname || '.' || tablename, schemaname, tablename)
  from pg_tables where schemaname not in ('pg_catalog', 'information_schema') order by 1 \gexec

-- Every play, by source: count, range, and a hash over identity, time, slot, strings and removal.
select 'plays', source, count(*), min(played_at), max(played_at),
       md5(string_agg(id || '|' || user_id || '|' || played_at || '|' || seq || '|' || name_variant_id || '|' || coalesce(removed_at::text, ''), ',' order by id))
  from scrobbles group by source order by source;
select 'name_variants', count(*), md5(string_agg(id || '|' || encode(variant_hash, 'hex') || '|' || coalesce(artist_id::text, '') || '|' ||
       coalesce(album_id::text, '') || '|' || coalesce(track_id::text, ''), ',' order by id)) from name_variants;
select 'observations', count(*), md5(string_agg(id || '|' || listening_source_id || '|' || source_event_id || '|' || coalesce(scrobble_id::text, '') || '|' ||
       link_state || '|' || times_seen, ',' order by id)) from listening_observations;
select 'catalogue', (select count(*) from artists), (select count(*) from albums), (select count(*) from tracks), (select count(*) from genres),
       (select md5(string_agg(id || '|' || coalesce(mbid, '') || '|' || coalesce(merged_into_id::text, ''), ',' order by id)) from tracks);

-- Accounts, sign-in and connections: ids and states, never credentials (only whether one is stored).
select 'users', id, created_at from users order by id;
select 'identities', id, user_id, provider, md5(uid), credentials is not null, revoked_at from identities order by id;
select 'lastfm_connections', id, user_id, identity_id, history_state from lastfm_connections order by id;
select 'webauthn_credentials', user_id, count(*) from webauthn_credentials group by user_id order by user_id;
select 'sources', id, user_id, provider, state, paused_at is not null, credentials is not null, high_water_at, plays_added
  from listening_sources order by id;

-- Per user, so every account's archive is compared on its own, not only in the totals above.
select 'user_plays', user_id, source, count(*), min(played_at), max(played_at), count(removed_at) from scrobbles group by 1, 2, 3 order by 2, 3;
select 'user_observations', user_id, provider, link_state, count(*), max(received_at) from listening_observations group by 1, 2, 3, 4 order by 2, 3, 4;
select 'user_polls', user_id, count(*), max(started_at) from listening_polls group by 1, 2 order by 2;
select 'user_gaps', user_id, count(*), max(gap_to) from listening_gaps group by 1, 2 order by 2;
select 'user_loved', user_id, count(*), max(loved_at) from loved_tracks group by 1, 2 order by 2;
select 'user_memories', user_id, count(*) from memories group by 1, 2 order by 2;
select 'user_sessions', user_id, count(*) from sessions group by 1, 2 order by 2;

-- What the person wrote or decided.
select 'loved_tracks', count(*), md5(string_agg(id || '|' || name_variant_id || '|' || loved_at || '|' || coalesce(unloved_at::text, ''), ',' order by id)) from loved_tracks;
select 'memories', count(*), md5(string_agg(id || '|' || track_id || '|' || md5(body), ',' order by id)) from memories;
select 'review_decisions', count(*), max(created_at) from review_decisions;
select 'import_runs', count(*), max(created_at) from import_runs;
commit;
