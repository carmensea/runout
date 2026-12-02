require "test_helper"

# What a Navidrome listen becomes (docs/navidrome-plan.md §1.3), and which submissions are refused.
# Synthetic payloads in Navidrome's exact shape; no database writes.
class Navidrome::MappingTest < ActiveSupport::TestCase
  include NavidromeHelpers

  NOW = Time.utc(2026, 12, 2, 12, 0, 0)
  AT = Time.utc(2026, 12, 2, 11, 30, 5)

  def event(listen = navidrome_listen(at: AT), **options) = Navidrome::Mapping.event(listen, now: NOW, **options)

  test "everything Navidrome sends is kept: names, UTC time, track length, MBIDs for the variant, the rest in the context" do
    e = event(submission_id: 42)
    assert_equal "navidrome", e.provider
    assert_equal [ "Track Artist", "Track Title", "Track Album" ], [ e.artist_name, e.track_name, e.album_name ]
    assert_equal AT, e.reported_at
    assert e.reported_at.utc?
    assert_equal AT.to_i.to_s, e.reported_at_raw
    assert_equal "navidrome_scrobble_time", e.timestamp_kind
    assert_equal 142_200, e.duration_ms, "the track's length as sent, not a time listened"
    assert_equal({ artist_mbid: ARTIST_MBID, track_mbid: RECORDING_MBID, album_mbid: RELEASE_MBID }, e.mbids)
    assert_nil e.provider_track_id
    assert_equal [], e.provider_artist_ids
    info = e.context["additional_info"]
    assert_equal [ "Navidrome", 1, RELEASE_GROUP_MBID, [ "Track Artist" ] ],
                 info.values_at("submission_client", "tracknumber", "release_group_mbid", "artist_names")
    assert_equal 42, e.context["listen_submission_id"]
  end

  test "the event id is the second and the names: a retry keeps it, a repeat or another track gets its own" do
    first = event.source_event_id
    assert_equal first, event.source_event_id, "the same play submitted again"
    assert_equal first, event(navidrome_listen(at: AT, duration_ms: 1)).source_event_id, "other metadata doesn't change the play"
    refute_equal first, event(navidrome_listen(at: AT + 200)).source_event_id, "a repeat later is another play"
    refute_equal first, event(navidrome_listen(at: AT, track: "Other")).source_event_id, "another track in the same second"
    assert first.start_with?("#{AT.to_i}:")
  end

  test "nothing is invented: no album stays empty, no length stays nil, no MBIDs stay nil" do
    listen = navidrome_listen(at: AT, album: nil, duration_ms: nil, artist_mbids: nil, recording_mbid: nil)
    listen["track_metadata"].delete("release_name")
    listen["track_metadata"]["additional_info"].delete("release_mbid")
    e = event(listen)
    assert_equal "", e.album_name
    assert_nil e.duration_ms
    assert_nil e.mbids
  end

  test "a listen without additional_info is still a play" do
    listen = { "listened_at" => AT.to_i, "track_metadata" => { "artist_name" => "A", "track_name" => "T" } }
    e = event(listen)
    assert_equal [ "A", "T", "", nil ], [ e.artist_name, e.track_name, e.album_name, e.duration_ms ]
    assert_equal "listenbrainz_listened_at", e.timestamp_kind, "an unnamed client: meaning unknown"
  end

  test "the artist MBID is used only when the track credits exactly one artist; malformed MBIDs never are" do
    assert_nil event(navidrome_listen(at: AT, artist_mbids: [ ARTIST_MBID, OTHER_ARTIST_MBID ])).mbids[:artist_mbid]
    mbids = event(navidrome_listen(at: AT, artist_mbids: [ "mbz-789" ], recording_mbid: "mbz-123")).mbids
    assert_equal({ album_mbid: RELEASE_MBID }, mbids, "Navidrome's own test fixture uses placeholders like these")
    assert_equal ARTIST_MBID, event(navidrome_listen(at: AT, artist_mbids: [ ARTIST_MBID.upcase ])).mbids[:artist_mbid]
  end

  test "another client using the token keeps ListenBrainz's rules for its timestamp" do
    assert_equal "listen_started_at", event(navidrome_listen(at: AT, client: "Web Scrobbler")).timestamp_kind
    assert_equal "listenbrainz_listened_at", event(navidrome_listen(at: AT, client: "Something")).timestamp_kind
  end

  test "a length in seconds is converted; nonsense lengths are dropped" do
    assert_equal 200_500, event(navidrome_listen(at: AT, duration_ms: nil, duration: 200.5)).duration_ms
    assert_nil event(navidrome_listen(at: AT, duration_ms: 0)).duration_ms
    assert_nil event(navidrome_listen(at: AT, duration_ms: -5)).duration_ms
    assert_nil event(navidrome_listen(at: AT, duration_ms: 10**12)).duration_ms
  end

  test "listens that can't be plays are refused with a reason that quotes nothing submitted" do
    bad = {
      "no time" => navidrome_listen,
      "time as text" => navidrome_listen.merge("listened_at" => "yesterday"),
      "too old" => navidrome_listen(at: Time.utc(2001, 1, 1)),
      "future" => navidrome_listen(at: NOW + 2.hours),
      "no artist" => navidrome_listen(at: AT, artist: " "),
      "no title" => navidrome_listen(at: AT, track: nil),
      "number title" => navidrome_listen(at: AT).tap { |l| l["track_metadata"]["track_name"] = 5 },
      "NUL" => navidrome_listen(at: AT, track: "a\u0000b"),
      "no metadata" => { "listened_at" => AT.to_i },
      "not an object" => [ 1, 2 ]
    }
    bad.each do |label, listen|
      error = assert_raises(Navidrome::Malformed, label) { event(listen) }
      refute_includes error.message, "Track", label
    end
    assert_equal AT, event(navidrome_listen.merge("listened_at" => AT.to_i.to_s)).reported_at, "digits as a string are accepted"
    assert event(navidrome_listen(at: NOW + 30.minutes)), "a clock a little ahead is tolerated"
  end

  test "a playing-now report keeps what identifies the track and its length, and needs no time" do
    report = Navidrome::Mapping.now_playing(navidrome_listen)
    assert_equal({ "artist_name" => "Track Artist", "track_name" => "Track Title", "release_name" => "Track Album", "duration_ms" => 142_200,
                   "submission_client" => "Navidrome", "recording_mbid" => RECORDING_MBID, "release_mbid" => RELEASE_MBID }, report)
    assert_raises(Navidrome::Malformed) { Navidrome::Mapping.now_playing(navidrome_listen(track: "")) }
  end

  test "request bodies follow ListenBrainz's rules" do
    ok = Navidrome::Payload.parse(scrobble_body(AT), now: NOW)
    assert_equal [ "single", 1 ], [ ok.listen_type, ok.listens.size ]
    assert_equal "playing_now", Navidrome::Payload.parse(now_playing_body, now: NOW).listen_type
    assert_equal 3, Navidrome::Payload.parse(navidrome_body("import", *3.times.map { |i| navidrome_listen(at: AT + i) }), now: NOW).listens.size

    {
      "not JSON" => "{",
      "not an object" => "[]",
      "invalid UTF-8" => "{\"listen_type\":\"single\",\"x\":\"\xFF\"}".b,
      "unknown type" => navidrome_body("now", navidrome_listen(at: AT)),
      "empty payload" => navidrome_body("single"),
      "two singles" => navidrome_body("single", navidrome_listen(at: AT), navidrome_listen(at: AT + 1)),
      "single without time" => navidrome_body("single", navidrome_listen),
      "one bad listen in an import" => navidrome_body("import", navidrome_listen(at: AT), navidrome_listen),
      "too many" => navidrome_body("import", *Array.new(1001) { navidrome_listen(at: AT) }),
      "a listen too large" => navidrome_body("single", navidrome_listen(at: AT, comment: "x" * 11_000))
    }.each do |label, body|
      assert_raises(Navidrome::Malformed, label) { Navidrome::Payload.parse(body, now: NOW) }
    end
    error = assert_raises(Navidrome::Malformed) { Navidrome::Payload.parse(navidrome_body("import", navidrome_listen(at: AT), navidrome_listen), now: NOW) }
    assert_match(/\AListen 1: /, error.message)
  end
end
