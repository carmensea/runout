module Listening
  # Merges a DeltaExport file into this database: the rollback from Voyager to Railway
  # (docs/voyager-migration.md §7, R2). Both databases descend from the same restore, so the file's
  # decisions are carried as they were made, not decided again: a play keeps its time, source and name
  # variant; an observation keeps its timestamps, evidence, seen count and the play it attests.
  #
  # - Every user is matched by a stable key: the UUID, which a pg_dump restore keeps, cross-checked
  #   against the sign-in identities (provider, uid). A UUID whose identities belong to another user
  #   here is refused. A user missing here is found by identity, or created with the same UUID and its
  #   identities, without credentials (they sign in again).
  # - A source is matched by (provider, account) and must belong to the same user. One missing here
  #   (Navidrome, typically) is created disconnected, with no credentials and no token.
  # - Already here means the same: a play is found through an observation of it, or by user, time,
  #   source and variant among plays written since the export's start; an observation by (source,
  #   event ID). Found rows are never rewritten. Only seen counts move forward, and a report still
  #   waiting for review here takes the decision made there.
  # - Anything that disagrees is a conflict: listed, never forced.
  #
  # All in one transaction, which commits only if the verification that follows the merge passes: every
  # carried event found once, counts equal, and the fingerprint (DeltaFingerprint) computed here equals
  # the exporting database's. A dry run does everything, reports, and rolls back. Repeating adds nothing.
  class DeltaMerge
    class Refused < StandardError; end

    Verification = Data.define(:ok, :expected, :found, :problems)
    Report = Data.define(:tally, :conflicts, :uncarried, :verification, :committed)

    def initialize(path_or_io) = @input = path_or_io

    def run!(confirm_database:, dry_run: false, accept_conflicts: nil)
      records = prepare!(confirm_database)
      missing = records.fetch("header").first.fetch("providers").reject { |p| ListeningStorage.enabled?(p) }
      if missing.any?
        names = missing.map { |p| p == "lastfm" ? "LASTFM_HISTORY_STORAGE_ENABLED" : "#{p.upcase}_INGESTION_ENABLED" }
        raise Refused, "the file holds #{missing.join(", ")} events: run this command with #{names.map { "#{_1}=true" }.join(" ")}"
      end

      @tally = Hash.new(0)
      @conflicts = []
      verification = nil
      committed = false
      ApplicationRecord.transaction do
        merge!(records)
        verification = verify(records)
        accepted = @conflicts.any? && accept_conflicts.to_s == @conflicts.size.to_s
        committed = !dry_run && ((verification.ok && @conflicts.empty?) || accepted)
        raise ActiveRecord::Rollback unless committed
      end
      Report.new(tally: @tally.sort.to_h, conflicts: @conflicts, uncarried: records.fetch("header").first["uncarried"],
                 verification: verification, committed: committed)
    end

    # Read-only: is everything in the file here, the same? For checking again after a merge.
    def verify!(confirm_database:)
      records = prepare!(confirm_database)
      @tally = Hash.new(0)
      @conflicts = []
      @read_only = true
      map_users!(records)
      map_sources!(records)
      verify(records, @conflicts)
    end

    private

    def prepare!(confirm_database)
      database = ApplicationRecord.connection.current_database
      raise Refused, "#{database} is protected: merge into a copy" if ArchiveMerge::PROTECTED_DATABASES.include?(database)
      raise Refused, "CONFIRM_DATABASE must name #{database}" unless confirm_database == database

      records = read!
      header = records.fetch("header").first
      here = DeltaFingerprint.database_identity
      if here && header["database_identity"] == here && header["database"] == database
        raise Refused, "this is the database the file was exported from"
      end

      @since = Time.iso8601(header.fetch("since"))
      records
    end

    def read!
      text = @input.respond_to?(:read) ? @input.read : File.read(@input)
      lines = text.split("\n")
      trailer = JSON.parse(lines.pop.to_s)
      body = Digest::SHA256.new
      lines.each { |line| body << line }
      raise Refused, "the file is truncated or altered" unless trailer["type"] == "end" && trailer["lines"] == lines.size && trailer["sha256"] == body.hexdigest

      records = lines.map { |line| JSON.parse(line) }.group_by { |r| r["type"] }
      raise Refused, "not a delta export (format #{DeltaExport::FORMAT})" unless records.fetch("header", []).first&.dig("format") == DeltaExport::FORMAT

      records["end"] = [ trailer ]
      records
    rescue JSON::ParserError
      raise Refused, "the file is truncated or altered"
    end

    def merge!(records)
      map_users!(records)
      map_sources!(records)
      @users.values.uniq.sort.each do |id|
        ApplicationRecord.connection.execute(ApplicationRecord.sanitize_sql_array([ "SELECT pg_advisory_xact_lock(hashtext(?))", format(Recorder::LOCK, id) ]))
      end
      @plays = {}
      records.fetch("play", []).each { |row| merge_play(row, records) }
      records.fetch("observation", []).each { |row| merge_observation(row) }
      records.fetch("decision", []).each { |row| merge_decision(row) }
      records.fetch("poll", []).each { |row| merge_poll(row) }
      records.fetch("gap", []).each { |row| merge_gap(row) }
      records.fetch("submission", []).each { |row| merge_submission(row) }
      records.fetch("source", []).each { |row| merge_source_state(row) }
    end

    # --- users and sources ---

    def map_users!(records)
      @users = {}
      records.fetch("user", []).each do |row|
        keys = row.fetch("identities").map { |i| [ i["provider"], i["uid"] ] }
        owners = keys.filter_map { |provider, uid| Identity.find_by(provider: provider, uid: uid)&.user_id }.uniq
        if User.exists?(row["id"])
          raise Refused, "user #{row["id"]}: a sign-in identity of theirs belongs to another user here" if (owners - [ row["id"] ]).any?

          @users[row["id"]] = row["id"]
        elsif owners.size > 1
          raise Refused, "user #{row["id"]}: their sign-in identities belong to several users here"
        elsif owners.one?
          @users[row["id"]] = owners.first
          @tally[:users_matched_by_identity] += 1
        elsif @read_only
          @conflicts << "user #{row["id"]}: not here"
        else
          create_user!(row)
        end
      end
    end

    def create_user!(row)
      user = User.create!(id: row["id"], display_name: row["display_name"], reporting_timezone: row["reporting_timezone"], created_at: row["created_at"])
      row.fetch("identities").each do |i|
        user.identities.create!(provider: i["provider"], uid: i["uid"], username: i["username"], profile_url: i["profile_url"],
                                registered_at: i["registered_at"], created_at: i["created_at"])
      end
      @users[row["id"]] = user.id
      @tally[:users_created] += 1
    end

    def user(id) = @users.fetch(id) { raise Refused, "the file refers to user #{id} without carrying them" }

    def map_sources!(records)
      @sources = {}
      records.fetch("source", []).each do |row|
        key = [ row["provider"], row["account"] ]
        source = ListeningSource.find_by(provider: row["provider"], external_account_id: row["account"])
        if source
          raise Refused, "#{row["provider"]} source #{source.id} belongs to another user here" unless source.user_id == user(row["user_id"])
        elsif @read_only
          next @conflicts << "#{row["provider"]} source for user #{row["user_id"]}: not here"
        else
          now = Time.current
          source = ListeningSource.create!(user_id: user(row["user_id"]), provider: row["provider"], external_account_id: row["account"],
                                           display_name: row["display_name"], state: "disconnected", connected_at: row["connected_at"], disconnected_at: now)
          @tally[:sources_created] += 1
        end
        @sources[key] = source
      end
    end

    def source(key) = @sources.fetch([ key["provider"], key["account"] ]) { raise Refused, "the file refers to a source it doesn't carry" }

    # --- finding what is already here (shared by merge and verify) ---

    def target_observation(key)
      source = @sources[[ key["provider"], key["account"] ]] or return
      ListeningObservation.find_by(listening_source_id: source.id, source_event_id: key["source_event_id"])
    end

    def same_play?(scrobble, row)
      scrobble.user_id == @users[row["user_id"]] && scrobble.source == row["source"] &&
        DeltaFingerprint.time(scrobble.played_at) == row["played_at"] && scrobble.name_variant.variant_hash.unpack1("H*") == row["variant_hash"]
    end

    def play_key(row) = row.values_at("user_id", "source", "played_at", "variant_hash", "seq")

    # A play the file carries: through an observation of it already here, or among plays written here
    # since the export's start with the same user, source, time and variant, not taken by another.
    def locate_play(row, records, taken)
      return unless @users[row["user_id"]]

      attesting = records.fetch("observation", []).select { |o| o["play"] && play_key(o["play"]) == play_key(row) }
      attesting.each do |o|
        scrobble = target_observation(o)&.scrobble
        return scrobble if scrobble && same_play?(scrobble, row) && !taken.include?(scrobble.id)
      end
      Scrobble.joins(:name_variant).where(user_id: user(row["user_id"]), source: row["source"], played_at: Time.iso8601(row["played_at"]),
                                          created_at: @since.., name_variants: { variant_hash: [ row["variant_hash"] ].pack("H*") })
              .where.not(id: taken.to_a).order(:seq).first
    end

    # A play written before the export's start: same slot, source and variant as there.
    def older_play(ref)
      return unless @users[ref["user_id"]]

      at = Time.iso8601(ref["played_at"])
      exact = Scrobble.find_by(user_id: user(ref["user_id"]), played_at: at, seq: ref["seq"])
      return exact if exact && same_play?(exact, ref)

      candidates = Scrobble.joins(:name_variant).where(user_id: user(ref["user_id"]), source: ref["source"], played_at: at,
                                                       name_variants: { variant_hash: [ ref["variant_hash"] ].pack("H*") }).limit(2).to_a
      candidates.first if candidates.one?
    end

    def target_play(ref)
      return unless ref

      @plays&.fetch(play_key(ref), nil) || older_play(ref)
    end

    # --- merging ---

    def merge_play(row, records)
      existing = locate_play(row, records, @plays.values.to_set(&:id))
      if existing
        @tally[:plays_present] += 1
        @conflicts << "play #{row["source"]} #{row["played_at"]}: removed #{row["removed_at"] ? "there" : "here"} only" if DeltaFingerprint.time(existing.removed_at) != row["removed_at"]
        return @plays[play_key(row)] = existing
      end

      ListeningStorage.writing_for(row["source"]) do
        variant = variant_for(row["variant"])
        at = Time.iso8601(row["played_at"])
        taken = Scrobble.where(user_id: user(row["user_id"]), played_at: at)
        seq = taken.exists?(seq: row["seq"]) ? taken.maximum(:seq) + 1 : row["seq"]
        @plays[play_key(row)] = Scrobble.create!(user_id: user(row["user_id"]), played_at: at, seq: seq, name_variant: variant, source: row["source"],
                                                 removed_at: row["removed_at"], created_at: row["created_at"])
      end
      @tally[:plays_created] += 1
    end

    def variant_for(fields)
      fields = fields.symbolize_keys
      known = NameVariant.exists?(variant_hash: NameVariant.hash_for(fields.merge(album_name: fields[:album_name] || "")))
      variant = NameVariant.for!(**fields)
      return variant if known # an existing variant and its catalogue links stay as they are

      Catalogue::Matcher.new.match!(variant)
      variant.reload
    end

    def merge_observation(row)
      label = "#{row["provider"]} #{row["source_event_id"]}"
      play = target_play(row["play"])
      return @conflicts << "#{label}: the play it attests isn't here" if row["play"] && !play

      existing = target_observation(row)
      ListeningStorage.writing_for(row["provider"]) do
        if existing then update_observation(existing, row, play, label)
        elsif play && ListeningObservation.exists?(scrobble_id: play.id, provider: row["provider"])
          @conflicts << "#{label}: its play is already attested by another #{row["provider"]} report here"
        else
          create_observation(row, play)
        end
      end
    end

    def create_observation(row, play)
      source = source(row)
      ListeningObservation.create!(
        user_id: user(row["user_id"]), listening_source: source, provider: row["provider"], source_event_id: row["source_event_id"],
        reported_at: row["reported_at"], reported_at_raw: row["reported_at_raw"], timestamp_kind: row["timestamp_kind"],
        duration_ms: row["duration_ms"], name_variant: variant_for(row["variant"]), provider_track_id: row["provider_track_id"],
        provider_album_id: row["provider_album_id"], provider_artist_ids: row["provider_artist_ids"], isrc: row["isrc"], context: row["context"],
        scrobble: play, link_state: row["link_state"], linked_by: row["linked_by"], match_evidence: row["match_evidence"],
        received_at: row["received_at"], last_seen_at: row["last_seen_at"], times_seen: row["times_seen"], later_values: row["later_values"],
        created_at: row["created_at"], updated_at: row["updated_at"]
      )
      @tally[:observations_created] += 1
    end

    def update_observation(existing, row, play, label)
      if existing.link_state == row["link_state"] && existing.scrobble_id == play&.id
        seen = { times_seen: [ existing.times_seen, row["times_seen"] ].max, last_seen_at: [ existing.last_seen_at, Time.iso8601(row["last_seen_at"]) ].max }
        seen[:later_values] = row["later_values"] if existing.later_values.nil? && row["later_values"]
        existing.assign_attributes(seen)
        @tally[existing.changed? ? :observations_seen_again : :observations_present] += 1
        existing.save! if existing.changed?
      elsif existing.link_state == "pending_review" && row["link_state"] != "pending_review"
        if play && ListeningObservation.where.not(id: existing.id).exists?(scrobble_id: play.id, provider: row["provider"])
          return @conflicts << "#{label}: decided there, but its play is already attested by another #{row["provider"]} report here"
        end

        existing.update!(link_state: row["link_state"], linked_by: row["linked_by"], scrobble: play, match_evidence: row["match_evidence"])
        @tally[:reviews_carried] += 1
      else
        @conflicts << "#{label}: #{row["link_state"]} there, #{existing.link_state} here"
      end
    end

    def merge_decision(row)
      observation = target_observation(row["subject"])
      return @conflicts << "decision on #{row["subject"]["source_event_id"]}: its report isn't here" unless observation

      created = Time.iso8601(row["created_at"])
      scope = ReviewDecision.where(subject_type: "ListeningObservation", subject_id: observation.id, action: row["action"], created_at: created)
      return @tally[:decisions_present] += 1 if scope.exists?

      by = row["decided_by_id"] && @users.fetch(row["decided_by_id"], row["decided_by_id"])
      ListeningStorage.writing_for(row["subject"]["provider"]) do
        ReviewDecision.create!(user_id: observation.user_id, subject_type: "ListeningObservation", subject_id: observation.id, action: row["action"],
                               source: row["source"], decided_by_id: (by if User.exists?(by)), details: row["details"], created_at: created)
      end
      @tally[:decisions_created] += 1
    end

    def merge_poll(record)
      source = source(record["source"])
      row = record["row"]
      return @tally[:polls_present] += 1 if source.polls.exists?(started_at: row["started_at"])

      source.polls.create!(row.merge("user_id" => source.user_id))
      @tally[:polls_created] += 1
    end

    def merge_gap(record)
      source = source(record["source"])
      row = record["row"]
      return @tally[:gaps_present] += 1 if source.gaps.exists?(gap_from: row["gap_from"], gap_to: row["gap_to"])

      poll = record["poll_started_at"] && source.polls.find_by(started_at: record["poll_started_at"])
      source.gaps.create!(row.merge("user_id" => source.user_id, "listening_poll_id" => poll&.id))
      @tally[:gaps_created] += 1
    end

    # The raw request bodies Navidrome sent, kept as they are (state included). Railway never receives
    # Navidrome itself; these keep the record complete.
    def merge_submission(record)
      source = source(record["source"])
      row = record["row"]
      return @tally[:submissions_present] += 1 if source.submissions.exists?(received_at: row["received_at"], body: row["body"])

      ListeningStorage.writing_for(source.provider) { source.submissions.create!(row.merge("user_id" => source.user_id)) }
      @tally[:submissions_created] += 1
    end

    def merge_source_state(row)
      source = source(row)
      times = ->(ours, theirs) { [ ours, theirs && Time.iso8601(theirs) ].compact }
      source.update!(covered_from: times.call(source.covered_from, row["covered_from"]).min,
                     high_water_at: times.call(source.high_water_at, row["high_water_at"]).max,
                     last_new_play_at: times.call(source.last_new_play_at, row["last_new_play_at"]).max,
                     plays_added: ListeningObservation.where(listening_source: source, link_state: "created").count)
    end

    # --- verification ---

    # Conflicts the merge listed are reported with the report; here only what is missing or differs.
    def verify(records, problems = [])
      expected = records.fetch("end").first
      problems = problems.dup
      taken = Set.new
      missing = ->(line) { problems << line and nil }
      plays = records.fetch("play", []).filter_map do |row|
        found = locate_play(row, records, taken)
        next missing.("play #{row["source"]} #{row["played_at"]}: not here") unless found

        taken << found.id
        found
      end
      observations = records.fetch("observation", []).filter_map do |row|
        target_observation(row) || missing.("#{row["provider"]} #{row["source_event_id"]}: not here")
      end
      decisions = records.fetch("decision", []).filter_map do |row|
        observation = target_observation(row["subject"])
        decision = observation && ReviewDecision.find_by(subject_type: "ListeningObservation", subject_id: observation.id, action: row["action"],
                                                         created_at: Time.iso8601(row["created_at"]))
        decision ? [ observation, decision ] : missing.("decision on #{row["subject"]["source_event_id"]}: not here")
      end
      found = DeltaFingerprint.from_database(plays: plays, observations: observations, decisions: decisions)
      problems << "counts differ" unless found[:counts] == expected["counts"]
      problems << "fingerprint differs" unless found[:sha256] == expected["fingerprint"]
      Verification.new(ok: problems.empty?, expected: { counts: expected["counts"], fingerprint: expected["fingerprint"] },
                       found: found.transform_keys { _1 == :sha256 ? :fingerprint : _1 }, problems: problems.uniq)
    end
  end
end
