module HistoryImport
  # The dry run of "Sync from Last.fm" (docs/real-import-runbook.md, "Catching up from Last.fm"): what
  # a sync started now would do, without writing anything. Reads Last.fm (read-only, paced like the
  # import) over the range the sync would check, from the frontier less the lookback to now less the
  # settle margin (Sync.range_for), and decides each play by the commit's own rules:
  #
  # - already_present: the same strings in the same second as a Last.fm play or Last.fm report Runout
  #   already holds (Reconciler's pairing);
  # - linked_spotify / linked_navidrome / linked_<source>: the same play as one another source stored
  #   (Listening::CrossSource, provider `lastfm`); a later play in the run can't take the same play;
  # - held: ambiguous, or a changed Last.fm report: held for a person, counted as no play;
  # - disputed: its second holds Last.fm plays the snapshot no longer has (a reconciliation dispute);
  # - new: a new Last.fm play.
  #
  # Needs no storage switch: nothing is written to the database. Requests are paced in memory
  # (Lastfm::LocalPacer), one per second by default, instead of through the shared pacing row.
  class CatchUpPreview
    Row = Data.define(:played_at, :occurrence, :variant_hash, :artist_name, :track_name, :album_name)
    Variant = Data.define(:artist_name, :track_name, :track_id)
    Result = Data.define(:from, :to, :fetched, :counts, :ineligible)

    def initialize(user:, client: nil, now: Time.current)
      @user = user
      @client = client
      @now = now
    end

    def call
      identity = Identity.find_by!(user_id: @user.id, provider: Identity::LASTFM)
      from, to = Sync.range_for("sync", @user.id, @now)
      counts = Hash.new(0)
      @claimed = Set.new
      fetched = 0
      fetcher = SnapshotFetcher.new(client: client, username: identity.username, session_key: identity.session_key)
      MonthlyWindows.split(from: from, to: to).each do |range|
        rows = fetcher.fetch(range).snapshot.staging_rows.map { |r| Row.new(**r.slice(*Row.members)) }
        fetched += rows.size
        decide_range(range, rows, counts)
      end
      Result.new(from: from, to: to, fetched: fetched, counts: counts.sort.to_h, ineligible: reason)
    end

    private

    # Paced in memory (Lastfm::LocalPacer), so not even the shared pacing slot is written.
    def client
      @client ||= Lastfm::Config.client(**Lastfm::Client::BACKGROUND_OPTIONS,
                                        pacer: Lastfm::LocalPacer.new(interval: ENV.fetch("LASTFM_MIN_REQUEST_INTERVAL", Lastfm::RequestPacer::DEFAULT_INTERVAL).to_f))
    end

    def reason
      reason = HistoryImport.enabled? ? Sync.ineligible_reason(@user) : :storage_disabled
      reason&.to_s
    end

    def play(record) = [ record.artist_name, record.track_name, record.album_name.to_s ]

    def decide_range(range, rows, counts)
      stored = Scrobble.from_lastfm.where(user_id: @user.id).played_between(range.begin, range.end).joins(:name_variant)
                       .pluck(:played_at, :removed_at, "name_variants.artist_name", "name_variants.track_name", "name_variants.album_name")
                       .map { |at, removed, *names| [ at.to_i, removed, names ] }.group_by(&:first)
      observed = LastfmEntries.observed(@user.id, range.begin, range.end).group_by { |o| o.played_at.to_i }
      rows.group_by { |r| r.played_at.to_i }.sort.each do |t, staged|
        # Each stored play's removal time (nil: present), present ones first, by its strings.
        pool = Hash.new { |h, k| h[k] = [] }
        stored.fetch(t, []).sort_by { |_, removed, _| removed ? 1 : 0 }.each { |_, removed, names| pool[names] << removed }
        pool_observed = Hash.new(0).merge(observed.fetch(t, []).map { |o| play(o) }.tally)
        leftover = staged.reject do |row|
          key = play(row)
          if !pool[key].empty? then pool[key].shift
          elsif pool_observed[key].positive? then pool_observed[key] -= 1
          else next false
          end
          true
        end
        counts[:already_present] += staged.size - leftover.size if leftover.size < staged.size
        present_left = pool.values.flatten.count(&:nil?)
        changed = pool_observed.values.sum.positive?
        leftover.each do |row|
          if present_left.positive? then counts[:disputed] += 1
          elsif changed then counts[:held] += 1
          else decide(row, counts)
          end
        end
      end
    end

    def decide(row, counts)
      variant = NameVariant.find_by(variant_hash: row.variant_hash) || Variant.new(artist_name: row.artist_name, track_name: row.track_name, track_id: nil)
      decision = Listening::CrossSource.new(user_id: @user.id, provider: LastfmEntries::PROVIDER, exclude: @claimed)
                                       .decide(LastfmLinker.event_for(row, event_id: "preview"), variant)
      case decision.action
      when :create then counts[:new] += 1
      when :review then counts[:held] += 1
      when :link
        @claimed << decision.scrobble_id
        counts[:"linked_#{Scrobble.where(id: decision.scrobble_id).pick(:source)}"] += 1
      end
    end
  end
end
