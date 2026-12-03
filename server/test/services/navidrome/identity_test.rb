require "test_helper"

# Track identity for Navidrome plays while the library is being retagged, enriched with MusicBrainz
# IDs and reorganised (docs/navidrome-plan.md §1.9). Plays are immutable: catalogue links move, rows
# in `scrobbles` never do. Identity comes from names and MBIDs, never from Navidrome ids or paths,
# which Navidrome doesn't send. Synthetic data only; the MBIDs are made up.
class Navidrome::IdentityTest < ActiveSupport::TestCase
  include HistoryHelpers
  include NavidromeHelpers

  NOW = Time.utc(2026, 12, 2, 12, 0, 0)
  AT = NOW - 5.days
  STUDIO = "aaaaaaaa-1111-4111-8111-000000000001".freeze
  LIVE = "aaaaaaaa-1111-4111-8111-000000000002".freeze
  WRONG = "aaaaaaaa-1111-4111-8111-000000000003".freeze

  setup do
    Rails.configuration.x.history_import_enabled = "false"
    @ingest = Navidrome::Ingest.new(now: -> { NOW })
    @user = history_user
    @source = navidrome_source(@user)
  end

  def deliver(body)
    submission = @ingest.accept!(@source, body)
    [ submission, @ingest.process!(submission.id) ]
  end

  def play(at, **options) = deliver(scrobble_body(at, **options))

  # Every column that makes a play what it is.
  def plays = Scrobble.order(:id).pluck(:id, :user_id, :played_at, :seq, :name_variant_id, :source, :removed_at)

  def track_of(scrobble) = scrobble.name_variant.reload.track&.resolved

  # Catalogue decisions and re-matching outside a provider's write are gated on the history switch
  # (Catalogue::Decisions; docs/navidrome-plan.md §1.9 lists this as an open point).
  def deciding
    Rails.configuration.x.history_import_enabled = "true"
    yield
  ensure
    Rails.configuration.x.history_import_enabled = "false"
  end

  test "a retry rebuilt after only the MBIDs were added is the same play: the new IDs are noted, nothing is replaced" do
    play(AT, track: "Song", recording_mbid: nil)
    before = plays
    variant = Scrobble.sole.name_variant

    # The acknowledgement was lost; the library then added the recording MBID.
    submission, outcome = play(AT, track: "Song", recording_mbid: STUDIO)
    assert_equal :processed, outcome
    assert_equal({ "changed" => 1 }, submission.reload.recorded)
    assert_equal before, plays, "the play is untouched"
    o = ListeningObservation.sole
    assert_equal [ 2, variant.id ], [ o.times_seen, o.name_variant_id ]
    assert_equal({ "track_mbid" => STUDIO }, o.later_values, "the names, so the event id, didn't change: the same event outright")
    assert_nil variant.reload.track_mbid, "name variants are immutable"
    assert_equal 2, ListenSubmission.where(state: "processed").count, "both bodies are kept as sent"
  end

  test "a retry with corrected names and the same recording MBID is the same play" do
    play(AT, track: "Song", recording_mbid: STUDIO)
    play(AT, track: "Song (2011 Remaster)", recording_mbid: STUDIO)
    assert_equal 1, Scrobble.count
    assert_equal({ "track_name" => "Song (2011 Remaster)", "matched_on" => "same_second_and_length" }, ListeningObservation.sole.later_values)
  end

  test "different recordings of the same length in the same second are never merged: the second is kept and held for a person" do
    # Two players finishing two different recordings in one second, each exactly 142.2 s long, can't
    # be told from one play retagged between delivery and retry. Nothing is lost or merged silently.
    play(AT, track: "First Song", recording_mbid: STUDIO)
    before = plays
    submission, outcome = play(AT, track: "Second Song", recording_mbid: LIVE)
    assert_equal :processed, outcome
    assert_equal({ "pending_review" => 1 }, submission.reload.recorded)
    assert_equal before, plays, "no play yet, and the first is untouched"
    held = ListeningObservation.pending_review.sole
    first = ListeningObservation.where.not(id: held.id).sole
    assert_equal [ "Second Song", LIVE ], [ held.name_variant.track_name, held.name_variant.track_mbid ], "kept exactly as reported"
    assert_equal "possible_retagged_retry", held.match_evidence["reason"]
    assert_equal [ first.scrobble_id ], held.match_evidence["candidates"].map { |c| c["scrobble_id"] }
    assert_equal 1, first.times_seen
    item = Listening::ReviewQueue.for(@user).sole
    assert_equal [ "navidrome", "possible_retagged_retry", "First Song" ], [ item[:provider], item[:reason], item[:candidates].sole[:track] ]

    # The person says: a separate play.
    assert_equal :kept_separate, Listening::Review.separate!(held, by: @user)
    assert_equal [ [ AT, 0, "First Song" ], [ AT, 1, "Second Song" ] ], Scrobble.order(:seq).map { |s| [ s.played_at, s.seq, s.name_variant.track_name ] }
    assert_equal before, plays.first(1)
    assert_equal "kept_separate", ReviewDecision.find_by!(subject_id: held.id).action
  end

  test "a held possible retry that a person confirms is the same play becomes a duplicate report; the play is unchanged" do
    play(AT, track: "Song", recording_mbid: nil)
    play(AT, track: "Song (Live at the BBC)", recording_mbid: LIVE) # renamed and identified: ambiguous
    before = plays
    held = ListeningObservation.pending_review.sole
    first = ListeningObservation.where.not(id: held.id).sole

    assert_equal :duplicate, Listening::Review.link!(held, first.scrobble_id, by: @user)
    assert_equal [ "duplicate", nil, "person" ], [ held.reload.link_state, held.scrobble_id, held.linked_by ]
    assert_equal 2, first.reload.times_seen
    assert_equal before, plays
    assert_equal({ "earlier_observation_id" => first.id, "scrobble_id" => nil }, ReviewDecision.find_by!(subject_id: held.id).details)
    assert_empty Listening::ReviewQueue.for(@user)

    # Navidrome sends that same retry again: it is that held report, seen again, still no play.
    play(AT, track: "Song (Live at the BBC)", recording_mbid: LIVE)
    assert_equal [ 2, "duplicate" ], [ held.reload.times_seen, held.link_state ]
    assert_equal before, plays
  end

  test "a duplicate decision is only for a possible retry, and only for its candidate" do
    play(AT, track: "Song", recording_mbid: STUDIO)
    play(AT, track: "Other", recording_mbid: LIVE)
    held = ListeningObservation.pending_review.sole
    assert_raises(Listening::Review::Invalid) { Listening::Review.duplicate!(held, held.id + 999, by: @user) }
    assert_equal "pending_review", held.reload.link_state
  end

  test "the same second with a different track length is another play, as from a second player" do
    play(AT, track: "Song", duration_ms: 200_000)
    play(AT, track: "Other", duration_ms: 310_000)
    assert_equal [ [ AT, 0 ], [ AT, 1 ] ], Scrobble.order(:seq).pluck(:played_at, :seq)
  end

  test "the same names and length a second apart stay two plays: only the exact second matches a retry" do
    play(AT)
    play(AT + 1)
    assert_equal 2, Scrobble.count
  end

  test "an exact duplicate submission, sent again by Navidrome, is one play seen twice" do
    body = scrobble_body(AT)
    2.times { deliver(body) }
    assert_equal 1, Scrobble.count
    assert_equal [ 2, nil ], [ ListeningObservation.sole.times_seen, ListeningObservation.sole.later_values ]
  end

  test "enrichment adds a recording MBID later: old plays keep their identity until a decision joins the two tracks" do
    play(AT, track: "Song", recording_mbid: nil, artist_mbids: [])
    play(AT + 1.day, track: "Song", recording_mbid: STUDIO, artist_mbids: [])
    old, new = Scrobble.order(:played_at).to_a
    assert_equal [ "name", "mbid" ], [ old.name_variant.track_match, new.name_variant.track_match ]
    refute_equal track_of(old), track_of(new), "a name-only track never joins an identified one on name alone"
    before = plays

    deciding do
      Catalogue::Matcher.new.match!(old.name_variant)
      review = CatalogueReview.open.find_by!(name_variant_id: old.name_variant_id, level: "track", kind: "possible_match")
      assert_equal [ track_of(new).id ], review.candidate_ids
      Catalogue::Decisions.merge!(track_of(old), track_of(new), by: @user)
    end
    assert_equal track_of(new), track_of(old), "one recording now"
    assert_equal STUDIO, track_of(old).mbid
    assert_equal before, plays, "no play was added, removed, moved or relinked"
  end

  test "a corrected MBID: new plays go to the right recording; old ones move by a decision, never by rewriting plays" do
    play(AT, track: "Song", recording_mbid: WRONG)
    play(AT + 1.day, track: "Song", recording_mbid: STUDIO)
    old, new = Scrobble.order(:played_at).to_a
    assert_equal [ WRONG, STUDIO ], [ track_of(old).mbid, track_of(new).mbid ]
    before = plays

    deliver(scrobble_body(AT + 2.days, track: "Elsewhere", recording_mbid: WRONG)) # another song wrongly tagged the same
    deciding { Catalogue::Decisions.assign!(old.name_variant, :track, track_of(new), by: @user) }
    assert_equal track_of(new), track_of(old)
    assert_equal "manual", old.name_variant.reload.track_match
    assert_equal WRONG, Scrobble.order(:played_at).last.name_variant.track.mbid, "only the decided variant moved"
    assert_equal before, plays.first(2)
  end

  test "live, remixed, demo and alternate recordings stay apart, by MBID and by name" do
    play(AT, track: "Song", recording_mbid: STUDIO)
    play(AT + 1.hour, track: "Song", recording_mbid: LIVE)
    play(AT + 2.hours, track: "Song (Live)", recording_mbid: nil)
    play(AT + 3.hours, track: "Song (Remix)", recording_mbid: nil)
    play(AT + 4.hours, track: "Song (Demo)", recording_mbid: nil)
    play(AT + 5.hours, track: "Song - Alternate Take", recording_mbid: nil)
    tracks = Scrobble.order(:played_at).map { |s| track_of(s) }
    assert_equal 6, tracks.uniq.size
    assert_equal [ STUDIO, LIVE ], tracks.first(2).map(&:mbid)
  end

  test "a Spotify play and a Navidrome play of one recording meet at the catalogue through a review, never by rewriting either" do
    Rails.configuration.x.spotify_ingestion_enabled.tap do |flag|
      Rails.configuration.x.spotify_ingestion_enabled = "true"
      spotify = ListeningSource.create!(user: @user, provider: "spotify", external_account_id: "sp", display_name: "L", connected_at: NOW)
      at = AT - 1.day
      event = Listening::Event.new(provider: "spotify", source_event_id: (at.to_f * 1000).round.to_s, reported_at: at,
                                   reported_at_raw: at.iso8601(3), timestamp_kind: "spotify_played_at", duration_ms: 142_200,
                                   artist_name: "Track Artist", track_name: "Song", album_name: "Track Album",
                                   provider_track_id: "sp1", provider_album_id: "al1", provider_artist_ids: [ "ar1" ], isrc: "GBAAA0000001", context: nil)
      Listening::Recorder.new(spotify, now: -> { NOW }).record!(event)
      play(AT, track: "Song", recording_mbid: STUDIO)
      sp, nd = Scrobble.order(:played_at).to_a
      assert_equal [ "spotify", "navidrome" ], [ sp.source, nd.source ]
      refute_equal track_of(sp), track_of(nd)
      before = plays

      # Spotify's artist is a name-only entity, Navidrome's is identified by MBID: the artist is
      # reviewed first, then the track within it. Two decisions, and no play changes on the way.
      deciding do
        Catalogue::Matcher.new.match!(sp.name_variant)
        artist_review = CatalogueReview.open.find_by!(name_variant_id: sp.name_variant_id, level: "artist", kind: "possible_match")
        assert_equal [ nd.name_variant.artist_id ], artist_review.candidate_ids
        Catalogue::Decisions.merge!(sp.name_variant.artist, nd.name_variant.artist, by: @user)
        assert CatalogueReview.open.exists?(name_variant_id: sp.name_variant_id, level: "track", kind: "possible_match")
        assert_equal before, plays
        Catalogue::Decisions.merge!(track_of(sp), track_of(nd), by: @user)
      end
      assert_equal track_of(nd), track_of(sp)
      assert_equal before, plays
      assert_equal "GBAAA0000001", ListeningObservation.find_by!(provider: "spotify").isrc, "the evidence stays on the observation"
    ensure
      Rails.configuration.x.spotify_ingestion_enabled = flag
    end
  end

  test "what was submitted stays available: the body as sent, the names as sent, and every ID Navidrome gave" do
    submission, = play(AT, artist_mbids: [ ARTIST_MBID, OTHER_ARTIST_MBID ])
    o = ListeningObservation.sole
    assert_equal scrobble_body(AT, artist_mbids: [ ARTIST_MBID, OTHER_ARTIST_MBID ]), submission.reload.body
    info = o.context["additional_info"]
    assert_equal [ [ ARTIST_MBID, OTHER_ARTIST_MBID ], RECORDING_MBID, RELEASE_MBID, RELEASE_GROUP_MBID, 1 ],
                 info.values_at("artist_mbids", "recording_mbid", "release_mbid", "release_group_mbid", "tracknumber")
    assert_nil o.name_variant.artist_mbid, "two credited artists: no single artist MBID on the variant"
    assert_equal [ "Track Artist", "Track Title", "Track Album" ], [ o.name_variant.artist_name, o.name_variant.track_name, o.name_variant.album_name ]
  end
end
