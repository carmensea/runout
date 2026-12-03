require "digest"

module Catalogue
  # Reconciles Runout's catalogue with an identity manifest from the library pipeline
  # (docs/navidrome-plan.md §1.10; the pipeline's RUNOUT-IDENTITY-CONTRACT.md). Each JSON line
  # describes one file whose tags changed: its old names and MBIDs, as Navidrome showed and scrobbled
  # them, and its new ones.
  #
  # For each row, the name variant Navidrome's plays were stored under is found by the *old* exact
  # strings and MBIDs (never by path or Navidrome id). Its track (and, with enough release confidence,
  # its album) link is then assigned to the entity of the *new* MBID, through
  # Catalogue::Decisions.assign!, as a person's decision. Plays and name variants are never changed:
  # only catalogue links move, each recorded in catalogue_manifest_entries so it can be reverted.
  #
  # - `plan` reads and reports; nothing is written. `apply!` writes, and needs catalogue decisions on.
  # - Idempotent: a row already applied, or a link already where the row points, is `already`.
  # - Conflicts are reported, never forced: a variant decided otherwise by a person, a variant whose
  #   plays include other sources', two rows sending one variant to different recordings, a target
  #   that can't be identified, a malformed row.
  # - Rows for one audio file (`audio_sha256`) chain: plays go to that file's latest recording.
  # - Only rows whose confidence reaches `min_confidence` (default high) are applied.
  class Manifest
    CONFIDENCE = %w[none low medium high].freeze
    LEVELS = {
      "track" => { new_mbid: "new_recording_mbid", confidence: "recording_confidence", title: "title" },
      "album" => { new_mbid: "release_mbid", confidence: "release_confidence", title: "album" }
    }.freeze

    Outcome = Data.define(:line, :level, :status, :reason, :variant_id, :plays, :from, :to, :entry_id) do
      def to_h = super.compact
    end
    Report = Data.define(:applied, :outcomes) do
      def counts = outcomes.map { |o| o.status.to_s }.tally
    end

    def initialize(user:, by: user, min_confidence: "high", clock: -> { Time.current })
      raise ArgumentError, "min_confidence must be one of #{CONFIDENCE.join(', ')}" unless CONFIDENCE.include?(min_confidence)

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
      rows = parse(lines)
      final = chain(rows)
      targets = Hash.new { |h, k| h[k] = Set.new }
      prepared = rows.map do |line, row, error|
        next [ line, row, error, nil ] if error

        found = find_variant(row)
        LEVELS.each_key { |level| targets[[ found.id, level ]] << target_mbid(row, level, final) } if found.is_a?(NameVariant)
        [ line, row, nil, found ]
      end
      outcomes = prepared.flat_map do |line, row, error, found|
        next [ outcome(line, nil, :conflict, error) ] if error
        next [ outcome(line, nil, :skipped, found) ] unless found.is_a?(NameVariant)

        variant_outcomes(line, row, found, final, targets, name, apply)
      end
      Report.new(applied: apply, outcomes: outcomes)
    end

    def parse(lines)
      lines.each_with_index.filter_map do |text, index|
        next if text.strip.empty?

        row = JSON.parse(text)
        row.is_a?(Hash) ? [ index + 1, row, nil ] : [ index + 1, nil, "not_an_object" ]
      rescue JSON::ParserError
        [ index + 1, nil, "invalid_json" ]
      end
    end

    # The latest new MBID per audio file, in manifest order: a row's `old` is the previous row's `new`.
    def chain(rows)
      rows.each_with_object({}) do |(_, row, error), final|
        next if error || (key = audio_key(row)).nil?

        LEVELS.each do |level, fields|
          mbid = mbid(row[fields[:new_mbid]])
          final[[ key, level ]] = mbid if mbid
        end
      end
    end

    def audio_key(row) = row["audio_sha256"].presence || row["new_audio_sha256"].presence

    def target_mbid(row, level, final)
      key = audio_key(row)
      (key && final[[ key, level ]]) || mbid(row[LEVELS.dig(level, :new_mbid)])
    end

    # The variant Navidrome stored the plays under: the names it displayed (or the old tags) and the
    # old MBIDs, as Navidrome::Mapping keeps them. A Symbol when there is nothing to reconcile.
    def find_variant(row)
      shown = row["navidrome_display_before"].is_a?(Hash) ? row["navidrome_display_before"] : nil
      old = row["old"].is_a?(Hash) ? row["old"] : {}
      artist = (shown || old)["artist"].presence
      title = (shown || old)["title"].presence
      return :no_old_names unless artist && title

      artist_mbids = Array(row["old_artist_mbids"]).filter_map { |m| mbid(m) }
      fields = { artist_name: artist, track_name: title, album_name: (shown || old)["album"].to_s,
                 artist_mbid: artist_mbids.one? ? artist_mbids.first : nil,
                 track_mbid: mbid(row["old_recording_mbid"]) || mbid(shown&.dig("musicBrainzId")),
                 album_mbid: mbid(row["old_release_mbid"]) }
      variant = NameVariant.find_by(variant_hash: NameVariant.hash_for(fields))
      return :not_in_runout unless variant
      return :not_from_navidrome unless ListeningObservation.exists?(name_variant_id: variant.id, provider: "navidrome")

      variant
    end

    def variant_outcomes(line, row, variant, final, targets, name, apply)
      plays = Scrobble.where(name_variant_id: variant.id, user_id: @user.id).count
      if Scrobble.where(name_variant_id: variant.id).where.not(source: "navidrome").exists?
        return [ outcome(line, nil, :conflict, :shared_with_other_sources, variant, plays) ]
      end

      LEVELS.each_key.map do |level|
        level_outcome(line, row, variant, level, plays, target_mbid(row, level, final), targets[[ variant.id, level ]], name, apply)
      end
    end

    def level_outcome(line, row, variant, level, plays, mbid, all_targets, name, apply)
      variant.reload # an earlier level's decision re-matched it
      model = Matcher::MODELS.fetch(level)
      result = ->(status, reason = nil, to: nil, entry: nil) { outcome(line, level, status, reason, variant, plays, describe(variant.public_send(level)&.resolved), to, entry) }
      return result.(:skipped, :no_new_mbid) unless mbid
      return result.(:skipped, :confidence_below_minimum) if confidence(row, level) < CONFIDENCE.index(@min_confidence)
      return result.(:conflict, :conflicting_rows) if all_targets.size > 1

      key = row_key(row)
      done = CatalogueManifestEntry.applied.find_by(row_key: key, level: level, name_variant_id: variant.id)
      current = variant.public_send(level)&.resolved
      target = model.find_by(mbid: mbid)&.resolved
      return result.(:already, to: describe(target), entry: done&.id) if done || (target && current == target)
      return result.(:conflict, :decided_by_a_person, to: describe(target)) if variant.public_send(:"#{level}_match") == "manual"

      build = target ? nil : build_target(row, variant, level, mbid)
      return result.(:conflict, :target_unknown) unless target || build
      return result.(:would_apply, to: describe(target) || { mbid: mbid, title: build[:title], new: true }) unless apply

      entry = apply_one(row, variant, level, key, target, build, name, line)
      result.(:applied, to: describe(entry.target), entry: entry.id)
    end

    def confidence(row, level)
      CONFIDENCE.index(row[LEVELS.dig(level, :confidence)].to_s.downcase) || 0
    end

    # A new entity for the MBID: titled as the row's new tags, under the artist of the new artist MBID
    # (when one is credited and known) or the variant's own artist.
    def build_target(row, variant, level, mbid)
      title = (row["new"].is_a?(Hash) ? row["new"] : {})[LEVELS.dig(level, :title)].presence
      new_artists = Array(row["artist_mbids"]).filter_map { |m| mbid(m) }
      artist = (new_artists.one? && Artist.find_by(mbid: new_artists.first)&.resolved) || variant.artist&.resolved
      title && artist ? { title: title, artist: artist, mbid: mbid } : nil
    end

    def apply_one(row, variant, level, key, target, build, name, line)
      Decisions.writing do
        entry = nil
        ApplicationRecord.transaction do
          created = target.nil?
          target ||= create_target(level, build)
          entry = CatalogueManifestEntry.create!(
            user: @user, row_key: key, batch: row["batch"], manifest_name: name, line_number: line, row: row, level: level,
            name_variant: variant, previous_id: variant.public_send(Matcher::LINK_COLUMNS.fetch(level)),
            previous_match: variant.public_send(:"#{level}_match"), target_id: target.id, created_target: created,
            applied_at: now, applied_by: @by
          )
          ReviewDecision.record!(entry, :manifest_applied, source: "manifest", by: @by, level: level, name_variant_id: variant.id,
                                                            from_id: entry.previous_id, to_id: target.id, batch: row["batch"])
        end
        Decisions.assign!(variant, level, target, by: @by, clock: now)
        entry
      end
    end

    def create_target(level, build)
      model = Matcher::MODELS.fetch(level)
      attributes = { artist: build[:artist], title: build[:title], mbid: build[:mbid] }
      model.transaction(requires_new: true) { model.create!(attributes) }
    rescue ActiveRecord::RecordNotUnique
      model.find_by!(mbid: build[:mbid]).resolved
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

      { id: record.id, mbid: record.mbid, title: record.respond_to?(:title) ? record.title : record.name }.compact
    end

    def outcome(line, level, status, reason, variant = nil, plays = nil, from = nil, to = nil, entry = nil)
      Outcome.new(line: line, level: level, status: status, reason: reason, variant_id: variant&.id, plays: plays, from: from, to: to, entry_id: entry)
    end
  end
end
