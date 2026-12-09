module Navidrome
  # Listens submitted to Runout's ListenBrainz-compatible API (docs/navidrome-plan.md §1).
  #
  # - accept!: a checked request body is stored verbatim (ListenSubmission) before the client hears
  #   "ok"; a malformed one is stored as `rejected` and the client hears why. "Playing now" updates
  #   the source's now-playing fields only: it is never a play.
  # - process!: a stored submission becomes observations and plays through Listening::Recorder, so
  #   submitted plays get the same name variants, catalogue links, idempotence and cross-source
  #   rules as every other provider. Retrying is safe: a listen already recorded is only seen again.
  # - sweep!: what the job queue missed or what failed is processed again, with backoff.
  class Ingest
    PROVIDER = "navidrome".freeze
    STALE_CLAIM = 15.minutes   # a worker that stopped mid-way
    PENDING_GRACE = 1.minute   # the job enqueued on receipt normally gets there first
    MAX_BACKOFF = 6.hours
    SWEEP_BATCH = 500
    NOW_PLAYING_FALLBACK = 10.minutes # how long a report without a track length is shown
    NOW_PLAYING_SLACK = 30.seconds

    def initialize(now: -> { Time.current })
      @now = now
    end

    # Returns the stored ListenSubmission, or nil for "playing now". Raises Malformed after storing
    # the rejected body.
    def accept!(source, body)
      now = @now.call
      parsed = Payload.parse(body, now: now)
      return now_playing!(source, parsed.listens.first, now) if parsed.listen_type == "playing_now"

      # One transaction: an error after the insert can't leave a stored body behind a 503.
      ListeningStorage.writing_for(source.provider) do
        ApplicationRecord.transaction do
          source.update_columns(last_success_at: now, updated_at: now)
          ListenSubmission.create!(listening_source: source, user_id: source.user_id, listen_type: parsed.listen_type, body: body,
                                   listens_count: parsed.listens.size, received_at: now)
        end
      end
    rescue Malformed => e
      reject!(source, body, e, now)
      raise
    end

    # Processes one stored submission if it can be claimed: pending, or failed and due (any failed
    # or rejected one with `force`). Returns the outcome: :processed, :failed, :rejected, :skipped.
    def process!(submission_id, force: false)
      return :skipped unless claim(submission_id, force)

      submission = ListenSubmission.find(submission_id)
      source = submission.listening_source
      begin
        parsed = Payload.parse(submission.body, now: submission.received_at)
        raise Malformed, "playing_now reports are never stored as plays." if parsed.listen_type == "playing_now"

        events = parsed.listens.map do |listen|
          Mapping.event(listen, submission_id: submission.id, now: submission.received_at, provider: source.provider)
        end
        tally = Listening::Recorder.new(source, now: @now).record_all!(events)
      rescue Malformed => e
        finish!(submission, state: "rejected", last_error: e.message)
        :rejected
      rescue StandardError => e
        fail!(submission, source, e)
        :failed
      else
        finish!(submission, state: "processed", recorded: tally.transform_keys(&:to_s), last_error: nil)
        succeeded!(source, events, tally)
        :processed
      end
    end

    # Submissions due for (another) attempt, queued again. Claims left by a stopped worker are
    # released first. Returns the IDs queued.
    def sweep!(provider: PROVIDER)
      now = @now.call
      submissions = ListenSubmission.where(listening_source: ListeningSource.where(provider: provider))
      submissions.where(state: "processing").where(updated_at: ...now - STALE_CLAIM)
                 .update_all([ "state = 'failed', next_attempt_at = ?, last_error = ?, updated_at = ?", now, "The worker stopped while processing.", now ])
      due = submissions.where(state: "pending", received_at: ...now - PENDING_GRACE)
                       .or(submissions.where(state: "failed", next_attempt_at: ..now))
                       .order(:received_at).limit(SWEEP_BATCH).pluck(:id)
      due.each { |id| NavidromeSubmissionJob.perform_later(id) }
      due
    end

    private

    def claim(id, force)
      scope = ListenSubmission.where(id: id)
      scope = if force
        scope.where(state: %w[pending failed rejected])
      else
        scope.where(state: "pending").or(scope.where(state: "failed", next_attempt_at: ..@now.call))
      end
      scope.update_all([ "state = 'processing', attempts = attempts + 1, updated_at = ?", @now.call ]) == 1
    end

    def finish!(submission, **attributes)
      submission.update!(processed_at: @now.call, next_attempt_at: nil, **attributes)
    end

    def fail!(submission, source, error)
      now = @now.call
      message = "#{error.class}: #{error.message}".truncate(500)
      submission.update!(state: "failed", last_error: message, next_attempt_at: now + backoff(submission.attempts))
      ListeningSource.where(id: source.id)
                     .update_all([ "consecutive_failures = consecutive_failures + 1, last_error = ?, last_error_at = ?, updated_at = ?", message, now, now ])
      Rails.logger.warn("Navidrome::Ingest submission #{submission.id} failed (attempt #{submission.attempts}): #{error.class}")
    end

    # In SQL, so two workers finishing at once both count.
    def succeeded!(source, events, tally)
      now = @now.call
      created = tally.fetch(:created, 0)
      ListeningSource.where(id: source.id).update_all([
        "consecutive_failures = 0, plays_added = plays_added + :created, last_new_play_at = CASE WHEN :created > 0 THEN :now ELSE last_new_play_at END, " \
        "high_water_at = GREATEST(high_water_at, :newest), updated_at = :now",
        { created: created, now: now, newest: events.map(&:reported_at).max }
      ])
    end

    def backoff(attempts) = [ (2**[ attempts, 12 ].min).minutes, MAX_BACKOFF ].min

    def now_playing!(source, listen, now)
      report = Mapping.now_playing(listen)
      shown_for = report["duration_ms"] ? (report["duration_ms"] / 1000.0).seconds + NOW_PLAYING_SLACK : NOW_PLAYING_FALLBACK
      source.update_columns(now_playing: report, now_playing_at: now, now_playing_until: now + [ shown_for, 1.day ].min,
                            last_success_at: now, updated_at: now)
      nil
    end

    # A body that can't be accepted is still kept, as sent (minus NUL bytes, which text can't hold),
    # so it can be inspected and, once the cause is fixed, processed again (navidrome:reprocess).
    def reject!(source, body, error, now)
      text = body.dup.force_encoding(Encoding::UTF_8).scrub.delete("\u0000").byteslice(0, Payload::MAX_BODY_BYTES).scrub
      ListeningStorage.writing_for(source.provider) do
        ListenSubmission.create!(listening_source: source, user_id: source.user_id, listen_type: Payload.listen_type_of(body), body: text,
                                 state: "rejected", last_error: error.message, received_at: now, processed_at: now)
      end
    rescue ActiveRecord::ActiveRecordError, ListeningStorage::DisabledError => e
      Rails.logger.warn("Navidrome::Ingest could not keep a rejected submission: #{e.class}")
    end
  end
end
