require "digest"

module Catalogue
  # Reconciles Runout's catalogue with an identity manifest from the library pipeline
  # (docs/navidrome-plan.md §1.10; the pipeline's RUNOUT-IDENTITY-CONTRACT.md). Each JSON line
  # describes one file whose tags changed: its old names and MBIDs, as Navidrome showed and scrobbled
  # them, and its new ones.
  #
  # The rule: a file's earlier plays go where its new plays will go. For each row, the name variant
  # Navidrome's plays were stored under is found by the *old* exact strings and MBIDs (never by path
  # or Navidrome id). What the file's *new* identity resolves to is worked out by Catalogue::Matcher's
  # own rules (Matcher#resolve), and the variant's artist, album and track links are assigned there
  # through Catalogue::Decisions.assign!, as a person's decision. Per level:
  # - a new MBID (recording, release, or the one credited artist) whose confidence reaches
  #   `min_confidence` (default high): the entity with that MBID;
  # - no MBID, but the same audio and the names Navidrome displays after the retag
  #   (`navidrome_display_after`): the entity those names resolve to ("follow the file"), only when
  #   the old names belonged to this one file (`display_before_file_count` 1).
  # Plays and name variants are never changed: only catalogue links move, each recorded in
  # catalogue_manifest_entries so it can be reverted. A scrobble Navidrome retried after the retag,
  # held as a possible retry (Listening::Recorder), is confirmed as the earlier play when the row
  # proves it is the same file at the same moment; the report itself is kept.
  #
  # - `plan` reads and reports; nothing is written. `apply!` writes, and needs catalogue decisions on.
  # - Idempotent: a row already applied, or a link already where the row points, is `already`.
  # - Conflicts are reported, never forced: a variant decided otherwise by a person, a variant whose
  #   plays include other users' or other sources', old names several files shared, two rows sending one variant to
  #   different places, a target that can't be identified, a malformed row.
  # - Rows for one physical file (`file_uid`) chain: plays go to that file's latest identity. Not by
  #   `audio_sha256`: identical audio can exist as several differently tagged files. The audio hash is
  #   only a consistency check: it must stay the same along a file's rows unless `file_replaced`.
  # - Exact matching needs `navidrome_display_before` (the retag or permanent map). A proposed map has
  #   only raw `old` tags, which may differ from what Navidrome reported; a miss then says so.
  # - An MBID removed by the pipeline doesn't move plays off the identified entity (`mbid_removed`).
  # - A row the pipeline later reversed (a `reversal` row naming its line) isn't applied, and what
  #   was applied for it is reverted.
  class Manifest
    CONFIDENCE = %w[none low medium high].freeze
    # Applied in this order: an artist decision re-matches the variant's album and track under it.
    LEVELS = {
      "artist" => { confidence: %w[artist_confidence recording_confidence], name: "artist" },
      "album" => { old_mbid: "old_release_mbid", new_mbid: "release_mbid", confidence: %w[release_confidence], name: "album" },
      "track" => { old_mbid: "old_recording_mbid", new_mbid: "new_recording_mbid", confidence: %w[recording_confidence], name: "title" }
    }.freeze

    Outcome = Data.define(:line, :level, :status, :reason, :variant_id, :plays, :from, :to, :entry_id) do
      def to_h = super.compact
    end
    Report = Data.define(:applied, :outcomes) do
      def counts = outcomes.map { |o| o.status.to_s }.tally
    end
    # A file's latest identity along its rows: per level [MBID, confidence] (or removed), the names
    # Navidrome displays now, and whether every row kept the audio.
    FileState = Struct.new(:mbids, :removed, :after, :same_audio)

    def initialize(user:, by: user, min_confidence: "high", clock: -> { Time.current })
      @user = user
      @by = by
      @min_confidence = min_confidence
      @clock = clock
    end

    def plan(lines, name: nil) = run(lines, name: name, apply: false)

    def apply!(lines, name: nil)
      raise ListeningStorage::DisabledError, "Catalogue decisions are switched off (CATALOGUE_DECISIONS_ENABLED)" unless Decisions.enabled?

      run(lines, name: name, apply: true)
    end

    # Puts back what entries changed, if nothing changed those links since. Returns outcomes.
    def revert(entries, apply: false)
      raise ListeningStorage::DisabledError, "Catalogue decisions are switched off (CATALOGUE_DECISIONS_ENABLED)" if apply && !Decisions.enabled?

      entries.order(:id).map { |entry| revert_one(entry, apply) }
    end

    private

    def now = @clock.call

    def run(lines, name:, apply:)
      rows, reversed, reversal_outcomes = split_reversals(parse(lines))
      files, inconsistent = chain(rows)
      signatures = Hash.new { |h, k| h[k] = Set.new }
      prepared = rows.map do |line, row, error|
        next [ line, row, error, nil, nil ] if error
        next [ line, row, :audio_mismatch, nil, nil ] if inconsistent.include?(file_key(row))

        state = files[file_key(row)] || state_of([ row ])
        found = find_variant(row)
        if found.is_a?(NameVariant)
          LEVELS.each_key { |level| (sig = signature(state, level)) && signatures[[ found.id, level ]] << sig }
        end
        [ line, row, nil, found, state ]
      end
      outcomes = prepared.flat_map do |line, row, error, found, state|
        next [ outcome(line, nil, :conflict, error) ] if error
        next [ outcome(line, nil, :skipped, found) ] unless found.is_a?(NameVariant)

        variant_outcomes(line, row, found, state, signatures, name, apply)
      end
      outcomes += reversed.flat_map { |line, row| reversed_outcomes(line, row, apply) } + reversal_outcomes
      Report.new(applied: apply, outcomes: outcomes.each_with_index.sort_by { |o, i| [ o.line || 0, i ] }.map(&:first))
    end

    # The pipeline undoes a batch by appending reversal rows (`row_type` "reversal") naming the
    # original line by `reverses_sha256`: the SHA-256 of its exact text. A reversed row is neither
    # applied nor chained, and what Runout applied for it is reverted, if nothing changed it since.
    # Plays recorded while the new tags were live keep the links their names matched. Returns the
    # forward rows, the reversed ones, and outcomes for reversals naming no line in this manifest.
    def split_reversals(parsed)
      reversals = {}
      forward = []
      parsed.each do |line, row, error, sha|
        if error then forward << [ line, row, error, sha ]
        elsif row["row_type"] == "reversal" then reversals[row["reverses_sha256"].to_s.downcase] = line
        elsif row.key?("row_type") then forward << [ line, nil, "unknown_row_type", sha ]
        else forward << [ line, row, nil, sha ]
        end
      end
      reversed, rows = forward.partition { |_, _, error, sha| error.nil? && reversals.key?(sha) }
      found = reversed.to_set { |*, sha| sha }
      orphans = reversals.reject { |sha, _| found.include?(sha) }.map { |_, line| outcome(line, nil, :skipped, :reverses_row_not_in_manifest) }
      [ rows.map { |line, row, error, _| [ line, row, error ] }, reversed.map { |line, row, *| [ line, row ] }, orphans ]
    end

    def reversed_outcomes(line, row, apply)
      entries = CatalogueManifestEntry.where(user: @user, row_key: row_key(row)).order(:id)
      return [ outcome(line, nil, :skipped, :reversed_in_map) ] if entries.none?

      entries.map { |entry| revert_one(entry, apply) }
    end

    def parse(lines)
      lines.each_with_index.filter_map do |text, index|
        next if text.strip.empty?

        sha = Digest::SHA256.hexdigest(text)
        row = JSON.parse(text)
        row.is_a?(Hash) ? [ index + 1, row, nil, sha ] : [ index + 1, nil, "not_an_object", sha ]
      rescue JSON::ParserError
        [ index + 1, nil, "invalid_json", sha ]
      end
    end

    # Each file's latest identity, its rows in manifest order (a row's `old` is the previous row's
    # `new`), and the files whose audio hash changed along their rows without `file_replaced`.
    def chain(rows)
      by_file = rows.reject { |_, _, error| error }.map { |_, row, _| row }.select { |row| file_key(row) }.group_by { |row| file_key(row) }
      inconsistent = by_file.filter_map { |key, file_rows| key unless audio_consistent?(file_rows) }.to_set
      [ by_file.transform_values { |file_rows| state_of(file_rows) }, inconsistent ]
    end

    def audio_consistent?(file_rows)
      audio = nil
      file_rows.all? do |row|
        before = row["old_audio_sha256"].presence || row["audio_sha256"].presence
        ok = audio.nil? || before.nil? || audio == before || Array(row["reasons"]).include?("file_replaced")
        audio = row["new_audio_sha256"].presence || row["audio_sha256"].presence || audio
        ok
      end
    end

    def state_of(file_rows)
      state = FileState.new({}, {}, nil, true)
      file_rows.each do |row|
        LEVELS.each_key do |level|
          new_mbid, old_mbid = new_mbid(row, level), old_mbid(row, level)
          if new_mbid
            state.mbids[level] = [ new_mbid, confidence(row, level) ]
            state.removed.delete(level)
          elsif old_mbid || removed_by_change?(row, level)
            state.mbids.delete(level)
            state.removed[level] = true
          end
        end
        state.after = row["navidrome_display_after"].is_a?(Hash) ? row["navidrome_display_after"] : nil
        state.same_audio &&= same_audio?(row)
      end
      state
    end

    def new_mbid(row, level)
      return sole_mbid(row["artist_mbids"]) if level == "artist"

      mbid(row[LEVELS.dig(level, :new_mbid)])
    end

    def old_mbid(row, level)
      return sole_mbid(row["old_artist_mbids"]) if level == "artist"

      mbid(row[LEVELS.dig(level, :old_mbid)])
    end

    # Runout keys an artist MBID only when exactly one artist is credited (Navidrome::Mapping).
    def sole_mbid(values)
      mbids = Array(values).filter_map { |m| mbid(m) }.uniq
      mbids.one? ? mbids.first : nil
    end

    def removed_by_change?(row, level)
      key = { "artist" => "artist_mbids", "album" => "release_mbid", "track" => "recording_mbid" }.fetch(level)
      row["changes"].is_a?(Hash) && row["changes"][key] == "removed"
    end

    def same_audio?(row)
      return row["same_audio"] if [ true, false ].include?(row["same_audio"])
      return false if Array(row["reasons"]).include?("file_replaced")

      old_audio, new_audio = row["old_audio_sha256"].presence, row["new_audio_sha256"].presence
      old_audio.nil? || new_audio.nil? || old_audio == new_audio
    end

    def file_key(row) = row["file_uid"].presence&.to_s

    # What a level's target depends on, to find rows that send one variant to different places.
    def signature(state, level)
      mbid, = state.mbids[level]
      return [ :mbid, mbid ] if mbid
      return nil unless state.after && state.same_audio

      names = [ state.after["artist"], level == "artist" ? nil : state.after[LEVELS.dig(level, :name)] ].map { |n| CatalogName.normalize(n.to_s) }
      [ :names, *names ]
    end

    # The variant Navidrome stored the plays under: the names it displayed (or the old tags) and the
    # old MBIDs, as Navidrome::Mapping keeps them. A Symbol when there is nothing to reconcile.
    def find_variant(row)
      shown = row["navidrome_display_before"].is_a?(Hash) ? row["navidrome_display_before"] : nil
      old = row["old"].is_a?(Hash) ? row["old"] : {}
      artist = (shown || old)["artist"].presence
      title = (shown || old)["title"].presence
      return :no_old_names unless artist && title

      fields = { artist_name: artist, track_name: title, album_name: (shown || old)["album"].to_s,
                 artist_mbid: sole_mbid(row["old_artist_mbids"]),
                 track_mbid: mbid(row["old_recording_mbid"]) || mbid(shown&.dig("musicBrainzId")),
                 album_mbid: mbid(row["old_release_mbid"]) }
      variant = NameVariant.find_by(variant_hash: NameVariant.hash_for(fields))
      return (shown ? :not_in_runout : :not_in_runout_raw_tags) unless variant
      return :not_from_navidrome unless ListeningObservation.exists?(name_variant_id: variant.id, provider: "navidrome")

      variant
    end

    def variant_outcomes(line, row, variant, state, signatures, name, apply)
      plays = Scrobble.where(name_variant_id: variant.id, user_id: @user.id).count
      variant_plays = Scrobble.where(name_variant_id: variant.id)
      other_users_played = variant_plays.where.not(user_id: @user.id).exists? ||
        ListeningObservation.where(name_variant_id: variant.id).where.not(user_id: @user.id).where.not(scrobble_id: nil).exists?
      if other_users_played
        return [ outcome(line, nil, :conflict, :shared_with_other_users, variant, plays) ]
      end
      if variant_plays.where.not(source: "navidrome").exists?
        return [ outcome(line, nil, :conflict, :shared_with_other_sources, variant, plays) ]
      end
      return [ outcome(line, nil, :conflict, :old_names_shared_by_files, variant, plays) ] if file_count(row).to_i > 1

      plans = level_plans(row, variant, state, create: false)
      outcomes = LEVELS.each_key.map { |level| level_outcome(line, row, variant, level, plays, plans[level], signatures[[ variant.id, level ]]) }
      if apply && outcomes.any? { |o| o.status == :would_apply }
        outcomes = Decisions.writing do
          real = level_plans(row, variant, state, create: true)
          outcomes.map { |o| o.status == :would_apply ? apply_level(line, row, variant, o.level, plays, real[o.level], name) : o }
        end
      end
      outcomes + retry_outcomes(line, row, variant, apply)
    end

    def file_count(row) = row["display_before_file_count"].is_a?(Integer) ? row["display_before_file_count"] : nil

    # Per level, where the file's new plays will go: { target:, by: "mbid" | "names" }, or a status
    # and reason when that level isn't reconciled. Unsaved targets unless `create`.
    def level_plans(row, variant, state, create:)
      mbids = {}
      held = {}
      LEVELS.each_key do |level|
        mbid, level_confidence = state.mbids[level]
        if mbid
          level_confidence >= CONFIDENCE.index(@min_confidence) ? mbids[level] = mbid : held[level] = [ :skipped, :confidence_below_minimum ]
        elsif state.removed[level] then held[level] = [ :skipped, :mbid_removed ]
        elsif state.after.nil? then held[level] = [ :skipped, :no_new_mbid ]
        elsif !state.same_audio then held[level] = [ :skipped, :audio_replaced ]
        end
      end
      results = Matcher.new(clock: @clock).resolve(after_fields(row, variant, state, mbids), create: create)
      LEVELS.each_key.to_h do |level|
        next [ level, { status: held[level][0], reason: held[level][1] } ] if held[level]

        result = results.fetch(level)
        plan = if result.record then { target: result.record, by: mbids[level] ? "mbid" : "names" }
        elsif result.status == "none" then { status: :skipped, reason: :no_album }
        elsif result.status == "ambiguous" then { status: :conflict, reason: :target_ambiguous }
        else { status: :conflict, reason: :target_unknown }
        end
        [ level, plan ]
      end
    end

    # The file's new identity as Navidrome will scrobble it: the names it displays after the retag
    # (else the row's new tags, for naming an entity created by MBID; else the old names), and the
    # MBIDs trusted enough to use.
    def after_fields(row, variant, state, mbids)
      after = state.after || {}
      tags = row["new"].is_a?(Hash) ? row["new"] : {}
      { artist_name: after["artist"].presence || variant.artist_name,
        track_name: after["title"].presence || tags["title"].presence || variant.track_name,
        album_name: state.after ? after["album"].to_s : (tags["album"].presence || variant.album_name.to_s),
        artist_mbid: mbids["artist"], track_mbid: mbids["track"], album_mbid: mbids["album"] }
    end

    def level_outcome(line, row, variant, level, plays, plan, signatures)
      variant.reload # an earlier level's decision re-matched it
      current = variant.public_send(level)&.resolved
      result = ->(status, reason = nil, to: nil, entry: nil) { outcome(line, level, status, reason, variant, plays, describe(current), to, entry) }
      return result.(plan[:status], plan[:reason]) if plan[:status]
      return result.(:conflict, :conflicting_rows) if signatures.size > 1

      target = plan[:target].persisted? ? plan[:target].resolved : plan[:target]
      done = CatalogueManifestEntry.applied.find_by(user: @user, row_key: row_key(row), level: level, name_variant_id: variant.id)
      return result.(:already, to: describe(target), entry: done&.id) if done || (target.persisted? && current == target)
      return result.(:conflict, :decided_by_a_person, to: describe(target)) if variant.public_send(:"#{level}_match") == "manual"
      return result.(:skipped, :file_count_unknown, to: describe(target)) if plan[:by] == "names" && file_count(row) != 1

      result.(:would_apply, to: describe(target))
    end

    def apply_level(line, row, variant, level, plays, plan, name)
      return outcome(line, level, plan[:status], plan[:reason], variant, plays) if plan[:status]

      created = plan[:target].previously_new_record?
      target = plan[:target].resolved
      previous = variant.reload.public_send(level)&.resolved
      entry = nil
      ApplicationRecord.transaction do
        entry = CatalogueManifestEntry.create!(
          user: @user, row_key: row_key(row), batch: row["batch"], manifest_name: name, line_number: line, row: row, level: level,
          name_variant: variant, previous_id: variant.public_send(Matcher::LINK_COLUMNS.fetch(level)),
          previous_match: variant.public_send(:"#{level}_match"), target_id: target.id, created_target: created,
          applied_at: now, applied_by: @by
        )
        ReviewDecision.record!(entry, :manifest_applied, source: "manifest", by: @by, level: level, name_variant_id: variant.id,
                                                          from_id: entry.previous_id, to_id: target.id, batch: row["batch"], rule: plan[:by])
      end
      Decisions.assign!(variant, level, target, by: @by, clock: now)
      outcome(line, level, :applied, nil, variant, plays, describe(previous), describe(target), entry.id)
    end

    # Scrobbles Navidrome retried after this file's retag (Listening::Recorder held them as possible
    # retries): the held report carries the new names and the earlier one, at the same second and
    # length, the old names this row found. Same file, same audio, same moment: the same play. The held
    # report is kept, marked duplicate; nothing else changes. Needs Navidrome storage to be writable.
    def retry_outcomes(line, row, variant, apply)
      before, after = row.values_at("navidrome_display_before", "navidrome_display_after")
      return [] unless before.is_a?(Hash) && after.is_a?(Hash) && same_audio?(row)

      cutoff = begin
        Time.iso8601(row["phase1_completed_at"].to_s)
      rescue ArgumentError
        nil
      end
      held = ListeningObservation.where(user_id: @user.id, provider: "navidrome", link_state: "pending_review")
                                 .where("match_evidence->>'reason' = 'possible_retagged_retry'").includes(:name_variant).order(:id)
      held.filter_map do |o|
        earlier = ListeningObservation.find_by(id: o.match_evidence.dig("earlier", "observation_id"))
        next unless earlier&.scrobble_id && earlier.name_variant_id == variant.id && same_names?(o.name_variant, after)
        next if cutoff && o.reported_at > cutoff

        status, reason = if !apply then [ :would_confirm_retry, nil ]
        elsif !ListeningStorage.enabled?("navidrome") then [ :skipped, :navidrome_storage_off ]
        else
          Listening::Review.duplicate!(o, earlier.scrobble_id, by: @by, source: "manifest", row_key: row_key(row), batch: row["batch"])
          [ :confirmed_retry, nil ]
        end
        outcome(line, "play", status, reason, o.name_variant, nil, { observation_id: earlier.id, scrobble_id: earlier.scrobble_id }, { observation_id: o.id })
      end
    end

    def same_names?(variant, shown)
      [ variant.artist_name, variant.track_name, variant.album_name.to_s ] == [ shown["artist"], shown["title"], shown["album"].to_s ]
    end

    def confidence(row, level)
      value = LEVELS.dig(level, :confidence).lazy.map { |key| row[key].presence }.find(&:itself)
      CONFIDENCE.index(value.to_s.downcase) || 0
    end

    def revert_one(entry, apply)
      variant = entry.name_variant
      base = ->(status, reason = nil) { outcome(entry.line_number, entry.level, status, reason, variant, nil, describe(entry.target), describe(entry.previous), entry.id) }
      return base.(:already) if entry.state == "reverted"

      current = variant.public_send(entry.level)&.resolved
      unless variant.public_send(:"#{entry.level}_match") == "manual" && current && current == entry.target&.resolved
        return base.(:conflict, :changed_since)
      end
      return base.(:would_revert) unless apply

      Decisions.writing do
        ApplicationRecord.transaction do
          v = NameVariant.lock.find(variant.id)
          v.update!(Matcher::LINK_COLUMNS.fetch(entry.level) => entry.previous_id, "#{entry.level}_match": entry.previous_match, matched_at: now)
          entry.update!(state: "reverted", reverted_at: now, reverted_by: @by)
          ReviewDecision.record!(entry, :manifest_reverted, source: "manifest", by: @by, level: entry.level, name_variant_id: variant.id,
                                                             from_id: entry.target_id, to_id: entry.previous_id)
        end
        Matcher.new(clock: @clock).match!(variant) unless entry.previous_match == "manual"
      end
      base.(:reverted)
    end

    def row_key(row) = Digest::SHA256.hexdigest(JSON.generate(deep_sort(row)))

    def deep_sort(value)
      case value
      when Hash then value.keys.sort.to_h { |k| [ k, deep_sort(value[k]) ] }
      when Array then value.map { |v| deep_sort(v) }
      else value
      end
    end

    def mbid(value) = value.is_a?(String) && value.strip.match?(Matcher::MBID) ? value.strip.downcase : nil

    def describe(record)
      return nil unless record

      { id: record.id, mbid: record.mbid, title: record.respond_to?(:title) ? record.title : record.name,
        new: record.persisted? ? nil : true }.compact
    end

    def outcome(line, level, status, reason, variant = nil, plays = nil, from = nil, to = nil, entry = nil)
      Outcome.new(line: line, level: level, status: status, reason: reason, variant_id: variant&.id, plays: plays, from: from, to: to, entry_id: entry)
    end
  end
end
