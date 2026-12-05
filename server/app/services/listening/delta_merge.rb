module Listening
  # Merges a DeltaExport file into this database: the rollback from Voyager to Railway
  # (docs/voyager-migration.md §7, R2). Both databases descend from the same restore, so the file's
  # decisions are carried as they were made, not decided again.
  #
  # - Users are matched by UUID (a pg_dump restore keeps them), cross-checked against their sign-in
  #   identities (provider, uid): a UUID whose identity belongs to another user here is refused; a user
  #   whose UUID is missing but whose identity matches is mapped; a user missing altogether is created
  #   with the same UUID and identities, without credentials (they sign in again).
  # - Sources are matched by (provider, account), or by (user, provider) for per-user sources (Last.fm,
  #   Navidrome); they must belong to the same user. A missing one is created without credentials or
  #   token (Last.fm's connected, as Runout creates it; others disconnected).
  # - Plays are found through the file's observations of them first, then by their exact identity: user,
  #   time, slot (`seq`), source and variant. Observations by (source, event ID).
  # - Rows found here are never overwritten with something else. What changed there since the freeze on
  #   a row this database hasn't touched since is carried: a removal, a review decided, later values, a
  #   gap resolved, a submission's processing state. Seen counts only move forward. Anything else that
  #   disagrees is a conflict, listed with its key.
  #
  # One transaction (a savepoint when nested), committed only when verification passes: every record
  # of the file found here, its fingerprint line equal to the file's. Conflicts block the commit unless
  # accepted by the digest of their exact list (`accept_conflicts:`, from the dry run), and then only
  # if every verification difference is one of those conflicts. A dry run does everything, reports, and
  # rolls back. Repeating adds nothing.
  class DeltaMerge
    class Refused < StandardError; end

    Problem = Data.define(:key, :reason) { def to_s = "#{key}: #{reason}" }
    Verification = Data.define(:ok, :expected, :found, :problems)
    Report = Data.define(:tally, :conflicts, :conflict_digest, :uncarried, :verification, :committed, :accepted) do
      # Nothing would be written: a second pass over a merged file.
      def unchanged? = tally.none? { |key, count| count.positive? && !key.to_s.end_with?("_present") }
    end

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
      report = nil
      ApplicationRecord.transaction(requires_new: true) do
        merge!(records)
        verification = verify(records)
        digest = self.class.digest(@conflicts)
        conflict_keys = @conflicts.map(&:key)
        # Accepted: exactly the dry run's list, and everything else verifies, aggregate included, with the
        # conflicting records left out on both sides.
        accepted = @conflicts.any? && accept_conflicts.to_s == digest && verify(records, excluded: conflict_keys).ok
        committed = !dry_run && ((verification.ok && @conflicts.empty?) || accepted)
        report = Report.new(tally: @tally.sort.to_h, conflicts: @conflicts, conflict_digest: (digest if @conflicts.any?),
                            uncarried: records.fetch("header").first["uncarried"], verification: verification, committed: committed, accepted: accepted)
        raise ActiveRecord::Rollback unless committed
      end
      report
    end

    # Checks a merged file again: the merge run once more and rolled back. Verified when it would change
    # nothing, and every record is here and equal, or differs only by the accepted conflicts.
    def verify!(confirm_database:, accept_conflicts: nil)
      report = run!(confirm_database: confirm_database, dry_run: true, accept_conflicts: accept_conflicts)
      ok = report.unchanged? && ((report.verification.ok && report.conflicts.empty?) || report.accepted)
      [ ok, report ]
    end

    def self.digest(conflicts) = Digest::SHA256.hexdigest(conflicts.map(&:to_s).sort.join("\n"))[0, 16]

    private

    def prepare!(confirm_database)
      database = ApplicationRecord.connection.current_database
      raise Refused, "#{database} is protected: merge into a copy" if ArchiveMerge::PROTECTED_DATABASES.include?(database)
      raise Refused, "CONFIRM_DATABASE must name #{database}" unless confirm_database == database

      @records ||= read!
      header = @records.fetch("header").first
      here = DeltaFingerprint.database_identity
      expected_system_id = ENV["CONFIRM_DATABASE_SYSTEM_ID"]
      if expected_system_id &&
          (here != expected_system_id || ApplicationRecord.connection_pool.internal_metadata[:environment] != "production")
        raise Refused, "destination PostgreSQL identity does not match"
      end
      raise Refused, "this is the database the file was exported from" if here && header["database_identity"] == here && header["database"] == database

      @since = Time.iso8601(header.fetch("since"))
      @records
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

    def conflict(key, reason) = @conflicts << Problem.new(key: key, reason: reason)
    def untouched_here?(row) = row.updated_at < @since

    def merge!(records)
      map_users!(records)
      map_sources!(records, create: true)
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
          @tally[:users_matched_by_identity_present] += 1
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

    def map_sources!(records, create:)
      @sources = {}
      records.fetch("source", []).each do |row|
        owner = user(row["user_id"])
        per_user = DeltaFingerprint::PER_USER_SOURCES[row["provider"]]
        source = if per_user then ListeningSource.find_by(provider: row["provider"], user_id: owner)
        else ListeningSource.find_by(provider: row["provider"], external_account_id: row["account"])
        end
        if source
          raise Refused, "#{row["provider"]} source #{source.id} belongs to another user here" unless source.user_id == owner
        elsif create
          lastfm = row["provider"] == "lastfm"
          source = ListeningSource.create!(user_id: owner, provider: row["provider"], external_account_id: per_user ? per_user.(owner) : row["account"],
                                           display_name: row["display_name"], state: lastfm ? "connected" : "disconnected",
                                           connected_at: row["connected_at"], disconnected_at: (Time.current unless lastfm))
          @tally[:sources_created] += 1
        end
        @sources[[ row["provider"], row["account"] ]] = source
      end
    end

    def source(key) = @sources.fetch([ key["provider"], key["account"] ]) { raise Refused, "the file refers to a source it doesn't carry" }

    # --- finding what is already here (shared by merge and verification) ---

    def target_observation(key)
      source = @sources[[ key["provider"], key["account"] ]] or return
      ListeningObservation.find_by(listening_source_id: source.id, source_event_id: key["source_event_id"])
    end

    def play_key(row) = row.values_at("user_id", "source", "played_at", "seq", "variant_hash")
    # Every record's identity in conflicts and problems: its user (UUID in the file) or source account, so
    # one user's accepted conflict can never stand for another's record.
    def play_label(row) = "play user #{row["user_id"]} #{row["source"]} #{row["played_at"]} seq #{row["seq"]}"
    def source_label(key) = "#{key["provider"]}:#{key["account"]}"
    def observation_label(row) = "observation user #{row["user_id"]} #{source_label(row)} #{row["source_event_id"]}"
    def decision_label(row) = "decision #{source_label(row["subject"])} #{row["subject"]["source_event_id"]} #{row["action"]} #{row["created_at"]}"
    def poll_label(record) = "poll #{source_label(record["source"])} #{record["row"]["started_at"]}"
    def gap_label(record) = "gap #{source_label(record["source"])} #{record["row"]["gap_from"]} #{record["row"]["gap_to"]}"
    def submission_label(record) = "submission #{source_label(record["source"])} #{record["row"]["received_at"]}"

    def same_play?(scrobble, row, seq: true)
      scrobble.user_id == @users[row["user_id"]] && scrobble.source == row["source"] && DeltaFingerprint.time(scrobble.played_at) == row["played_at"] &&
        DeltaFingerprint.hex(scrobble.name_variant) == row["variant_hash"] && (!seq || scrobble.seq == row["seq"])
    end

    # Through the file's observations of it first (their play here), then by exact identity, slot included.
    def locate_play(row, records)
      return unless @users[row["user_id"]]

      @attesting ||= records.fetch("observation", []).select { _1["play"] }.group_by { play_key(_1["play"]) }
      @attesting.fetch(play_key(row), []).each do |o|
        scrobble = target_observation(o)&.scrobble
        return scrobble if scrobble && same_play?(scrobble, row, seq: false)
      end
      at_slot(row)
    end

    def at_slot(ref)
      return unless @users[ref["user_id"]]

      scrobble = Scrobble.find_by(user_id: @users[ref["user_id"]], played_at: Time.iso8601(ref["played_at"]), seq: ref["seq"])
      scrobble if scrobble && same_play?(scrobble, ref)
    end

    def target_play(ref) = ref && (@plays[play_key(ref)] || at_slot(ref))

    # --- merging ---

    def merge_play(row, records)
      label = play_label(row)
      existing = locate_play(row, records)
      if existing
        @plays[play_key(row)] = existing
        return conflict(label, "stored here at seq #{existing.seq}; left as it is") if existing.seq != row["seq"]

        theirs = row["removed_at"]
        ours = DeltaFingerprint.time(existing.removed_at)
        if ours == theirs then @tally[:plays_present] += 1
        elsif ours.nil?
          ListeningStorage.writing_for(row["source"]) { existing.update_columns(removed_at: Time.iso8601(theirs)) }
          @tally[:plays_removed_carried] += 1
        else conflict(label, theirs ? "removed at another time here" : "removed here only")
        end
        return
      end

      at = Time.iso8601(row["played_at"])
      # Never stored at another slot: the play stays out, listed, and its reports with it.
      return conflict(label, "slot taken here by another play; not carried") if Scrobble.exists?(user_id: user(row["user_id"]), played_at: at, seq: row["seq"])

      ListeningStorage.writing_for(row["source"]) do
        @plays[play_key(row)] = Scrobble.create!(user_id: user(row["user_id"]), played_at: at, seq: row["seq"], name_variant: variant_for(row["variant"]),
                                                 source: row["source"], removed_at: row["removed_at"], created_at: row["created_at"])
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

    REPORTED = %w[reported_at_raw timestamp_kind duration_ms provider_track_id provider_album_id provider_artist_ids isrc context].freeze

    def merge_observation(row)
      label = observation_label(row)
      play = target_play(row["play"])
      return conflict(label, "the play it attests isn't here") if row["play"] && !play

      existing = target_observation(row)
      ListeningStorage.writing_for(row["provider"]) do
        if existing then update_observation(existing, row, play, label)
        elsif play && ListeningObservation.exists?(scrobble_id: play.id, provider: row["provider"])
          conflict(label, "its play is already attested by another #{row["provider"]} report here")
        else
          create_observation(row, play)
        end
      end
    end

    def create_observation(row, play)
      ListeningObservation.create!(
        user_id: user(row["user_id"]), listening_source: source(row), provider: row["provider"], source_event_id: row["source_event_id"],
        reported_at: row["reported_at"], name_variant: variant_for(row["variant"]), scrobble: play, link_state: row["link_state"], linked_by: row["linked_by"],
        match_evidence: row["match_evidence"], received_at: row["received_at"], last_seen_at: row["last_seen_at"], times_seen: row["times_seen"],
        later_values: row["later_values"], created_at: row["created_at"], updated_at: row["updated_at"], **row.slice(*REPORTED)
      )
      @tally[:observations_created] += 1
    end

    def update_observation(existing, row, play, label)
      fields = row["variant"].symbolize_keys
      same_report = existing.name_variant.variant_hash == NameVariant.hash_for(fields.merge(album_name: fields[:album_name] || "")) &&
                    REPORTED.all? { |field| DeltaFingerprint.canonical(existing.public_send(field)) == DeltaFingerprint.canonical(row[field]) }
      return conflict(label, "reported differently here") unless same_report

      decided_there = existing.link_state == "pending_review" && row["link_state"] != "pending_review"
      if existing.link_state == row["link_state"] && existing.scrobble_id == play&.id &&
         DeltaFingerprint.canonical(existing.match_evidence) == DeltaFingerprint.canonical(row["match_evidence"]) && existing.linked_by == row["linked_by"]
        carry_seen(existing, row, label)
      elsif decided_there && untouched_here?(existing)
        if play && ListeningObservation.where.not(id: existing.id).exists?(scrobble_id: play.id, provider: row["provider"])
          return conflict(label, "decided there, but its play is already attested by another #{row["provider"]} report here")
        end

        existing.update!(link_state: row["link_state"], linked_by: row["linked_by"], scrobble: play, match_evidence: row["match_evidence"],
                         later_values: row["later_values"], times_seen: [ existing.times_seen, row["times_seen"] ].max)
        @tally[:reviews_carried] += 1
      else
        conflict(label, "#{row["link_state"]} there, #{existing.link_state} here")
      end
    end

    # Seen counts move forward; later values changed there are carried if this row is untouched since.
    def carry_seen(existing, row, label)
      existing.assign_attributes(times_seen: [ existing.times_seen, row["times_seen"] ].max,
                                 last_seen_at: [ existing.last_seen_at, Time.iso8601(row["last_seen_at"]) ].max)
      if DeltaFingerprint.canonical(existing.later_values) != DeltaFingerprint.canonical(row["later_values"])
        if untouched_here?(existing) then existing.later_values = row["later_values"]
        else conflict(label, "later values differ, and changed here too")
        end
      end
      if existing.changed?
        existing.save!
        @tally[:observations_updated] += 1
      else
        @tally[:observations_present] += 1
      end
    end

    def target_decision(row, observation)
      observation && ReviewDecision.find_by(subject_type: "ListeningObservation", subject_id: observation.id, action: row["action"],
                                            created_at: Time.iso8601(row["created_at"]))
    end

    def merge_decision(row)
      observation = target_observation(row["subject"])
      return conflict(decision_label(row), "its report isn't here") unless observation
      return @tally[:decisions_present] += 1 if target_decision(row, observation)

      by = row["decided_by_id"] && @users.fetch(row["decided_by_id"], row["decided_by_id"])
      ListeningStorage.writing_for(row["subject"]["provider"]) do
        ReviewDecision.create!(user_id: observation.user_id, subject_type: "ListeningObservation", subject_id: observation.id, action: row["action"],
                               source: row["source"], decided_by_id: (by if User.exists?(by)), details: row["details"], created_at: row["created_at"])
      end
      @tally[:decisions_created] += 1
    end

    def target_poll(record) = source(record["source"]).polls.find_by(started_at: record["row"]["started_at"])
    def target_gap(record) = source(record["source"]).gaps.find_by(gap_from: record["row"]["gap_from"], gap_to: record["row"]["gap_to"])

    def target_submission(record)
      source(record["source"]).submissions.find_by(received_at: record["row"]["received_at"], body: record["row"]["body"])
    end

    def merge_poll(record)
      return @tally[:polls_present] += 1 if target_poll(record)

      source = source(record["source"])
      source.polls.create!(record["row"].merge("user_id" => source.user_id))
      @tally[:polls_created] += 1
    end

    def merge_gap(record)
      row = record["row"]
      if (gap = target_gap(record))
        same = DeltaFingerprint.time(gap.resolved_at) == row["resolved_at"] && gap.resolution == row["resolution"]
        if same then @tally[:gaps_present] += 1
        elsif untouched_here?(gap)
          gap.update!(resolved_at: row["resolved_at"], resolution: row["resolution"])
          @tally[:gaps_resolution_carried] += 1
        else conflict(gap_label(record), "resolved differently here")
        end
        return
      end

      source = source(record["source"])
      poll = record["poll_started_at"] && source.polls.find_by(started_at: record["poll_started_at"])
      source.gaps.create!(row.merge("user_id" => source.user_id, "listening_poll_id" => poll&.id))
      @tally[:gaps_created] += 1
    end

    # The raw request bodies Navidrome sent, with their processing state.
    SUBMISSION_STATE = %w[state attempts next_attempt_at last_error recorded processed_at listens_count].freeze

    def merge_submission(record)
      row = record["row"]
      source = source(record["source"])
      ListeningStorage.writing_for(source.provider) do
        if (submission = target_submission(record))
          # Every state field, retry state included: a submission still pending there may have been retried.
          same = SUBMISSION_STATE.all? { |field| DeltaFingerprint.canonical(comparable(submission.public_send(field))) == DeltaFingerprint.canonical(row[field]) }
          if same then @tally[:submissions_present] += 1
          elsif untouched_here?(submission)
            submission.update!(row.slice(*SUBMISSION_STATE))
            @tally[:submissions_state_carried] += 1
          else conflict(submission_label(record), "#{row["state"]} there, #{submission.state} here, and changed here too")
          end
        else
          source.submissions.create!(row.merge("user_id" => source.user_id))
          @tally[:submissions_created] += 1
        end
      end
    end

    # A stored value as the file holds it (times as UTC ISO 8601 with microseconds).
    def comparable(value) = value.respond_to?(:utc) ? DeltaFingerprint.time(value) : value

    def merge_source_state(row)
      source = source(row)
      times = ->(ours, theirs) { [ ours, theirs && Time.iso8601(theirs) ].compact }
      source.update!(covered_from: times.call(source.covered_from, row["covered_from"]).min,
                     high_water_at: times.call(source.high_water_at, row["high_water_at"]).max,
                     last_new_play_at: times.call(source.last_new_play_at, row["last_new_play_at"]).max,
                     plays_added: ListeningObservation.where(listening_source: source, link_state: "created").count)
    end

    # --- verification ---

    # Every record of the file found here, and its fingerprint line equal to the file's digest; then the
    # counts by type and the aggregate, recomputed from both sides. `excluded`: record identities left out
    # on both sides (accepted conflicts), so they can never stand for anything else.
    def verify(records, excluded: [])
      lines = DeltaFingerprint::Lines.new(DeltaFingerprint.user_keys(@users.values))
      problems = []
      theirs = Hash.new { |h, k| h[k] = [] }
      ours = Hash.new { |h, k| h[k] = [] }
      check = lambda do |type, row, label, found, line|
        next if excluded.include?(label)

        theirs[type] << row["fp"]
        next problems << Problem.new(key: label, reason: "not here") unless found

        digest = DeltaFingerprint.digest(line.call(found))
        ours[type] << digest
        problems << Problem.new(key: label, reason: "differs here") unless digest == row["fp"]
      end

      taken = {}
      records.fetch("play", []).each do |row|
        found = locate_play(row, records)
        found = nil if found && taken[found.id]
        taken[found.id] = true if found
        check.("play", row, play_label(row), found, ->(p) { lines.play(p) })
      end
      records.fetch("observation", []).each do |row|
        check.("observation", row, observation_label(row), target_observation(row), ->(o) { lines.observation(o) })
      end
      records.fetch("decision", []).each do |row|
        observation = target_observation(row["subject"])
        check.("decision", row, decision_label(row), target_decision(row, observation), ->(d) { lines.decision(observation, d) })
      end
      records.fetch("poll", []).each { |r| check.("poll", r, poll_label(r), target_poll(r), ->(p) { lines.poll(p) }) }
      records.fetch("gap", []).each { |r| check.("gap", r, gap_label(r), target_gap(r), ->(g) { lines.gap(g) }) }
      records.fetch("submission", []).each { |r| check.("submission", r, submission_label(r), target_submission(r), ->(s) { lines.submission(s) }) }

      types = %w[play observation decision poll gap submission]
      trailer = records.fetch("end").first
      # The file's own records must add up to its trailer, or it isn't the file that was exported.
      if excluded.empty? && DeltaFingerprint.aggregate(types.index_with { theirs[_1] })[:sha256] != trailer["fingerprint"]
        raise Refused, "the file's records don't match its fingerprint"
      end

      expected = DeltaFingerprint.aggregate(types.index_with { theirs[_1] })
      found = DeltaFingerprint.aggregate(types.index_with { ours[_1] })
      Verification.new(ok: problems.empty? && found == expected,
                       expected: { counts: expected[:counts], fingerprint: expected[:sha256] },
                       found: { counts: found[:counts], fingerprint: found[:sha256] }, problems: problems)
    end
  end
end
