require "test_helper"

# User-level isolation, route by route (docs/voyager-migration.md §4b): two accounts that both hold
# data (plays from two sources, memories on a song they share, a review item, a loved song, a Navidrome
# token) walk every user-scoped GET route. Each sees only its own data; the other's rows, by id, are 404
# on every write; one account's Navidrome token never writes into the other's. A new user-scoped GET
# route fails the coverage test until it is walked here or listed as exempt with a reason.
# Synthetic names only.
class TwoUserRouteWalkTest < ActionDispatch::IntegrationTest
  include HistoryHelpers
  include NavidromeHelpers
  include ActiveJob::TestHelper

  # Every user-scoped GET route, with the parameters it needs. :shared, :own and :other are replaced
  # by track keys below.
  WALK = [
    "/api/connection", "/api/session", "/api/overview", "/api/search?q=Song", "/api/search?q=%{other_marker}",
    "/api/calendar", "/api/plays?period=all", "/api/on-this-day?date=2020-05-01", "/api/genres/rock",
    "/api/loved-tracks", "/api/import", "/api/sync", "/api/reviews", "/api/listening-sources",
    "/api/listening-sources/reviews", "/api/passkeys", "/api/sessions", "/api/memories", "/api/memories?q=marker",
    "/api/tracks/%{shared}", "/api/tracks/%{own}", "/api/tracks/%{other}", "/api/catalogue/reviews"
  ].freeze

  # GET routes that are not a user's data, with the reason.
  EXEMPT = {
    "/api/auth/lastfm" => "starts a sign-in", "/api/auth/lastfm/callback" => "sign-in callback",
    "/api/auth/spotify" => "starts a connection", "/api/auth/spotify/begin" => "starts a connection",
    "/api/auth/spotify/callback" => "connection callback", "/api/auth/link/:token" => "operator link (404 while passkeys are off)"
  }.freeze

  setup do
    @flags = %i[passkeys_enabled].index_with { Rails.configuration.x.public_send(_1) }
    Rails.configuration.x.passkeys_enabled = "true"
    @alice = seed!("Alice", "AliceOnly", at: Time.utc(2020, 5, 1, 20))
    @bob = seed!("Bob", "BobOnly", at: Time.utc(2021, 6, 2, 21))
  end

  teardown { @flags.each { |key, value| Rails.configuration.x.public_send(:"#{key}=", value) } }

  def json = response.parsed_body
  def as(user) = cookies[Authentication::COOKIE_NAME] = user[:token]
  def json_headers = same_origin_headers.merge("Content-Type" => "application/json")

  def song!(user, track, artist, at)
    v = variant(track: track, artist: artist, album: "#{artist} LP")
    Catalogue::Matcher.new.match!(v)
    scrobble(user, at: at, variant: v)
    [ v, "t#{v.reload.track.resolved.id}" ]
  end

  # One account with its own plays, a play of the shared song, a memory on each, a pending review, a
  # loved song, a session, a passkey and a Navidrome token.
  def seed!(name, marker, at:)
    user = User.create!(display_name: name, reporting_timezone: "UTC", features: [ "memories" ])
    _, token = Session.start!(user: user, ip_address: "127.0.0.1", user_agent: "test")
    own_variant, own = song!(user, "#{marker} Song", "#{marker} Band", at)
    _, shared = song!(user, "Shared Song", "Shared Band", at + 1.hour)
    memories = [ own, shared ].map { |key| user.memories.create!(track: Memories::Songs.resolve(key), body: "#{marker} memory marker") }
    source, nav_token = navidrome_source(user, token: true)
    observation = ListeningStorage.writing_for("navidrome") do
      ListeningObservation.create!(user: user, listening_source: source, provider: "navidrome", source_event_id: "#{marker}-review",
                                   reported_at: at + 2.hours, reported_at_raw: (at + 2.hours).to_i.to_s, timestamp_kind: "navidrome_scrobble_time",
                                   name_variant: own_variant, link_state: "pending_review", received_at: Time.current, last_seen_at: Time.current)
    end
    LovedTrack.create!(user: user, name_variant: own_variant, source: "lastfm", loved_at: Time.current)
    passkey = WebauthnCredential.create!(user: user, external_id: "cred-#{marker}", public_key: "pk", nickname: "#{marker} key")
    { user: user, token: token, marker: marker, own: own, shared: shared, memories: memories, observation: observation,
      nav_token: nav_token, passkey: passkey, session: Session.find_by!(user: user) }
  end

  def walk(me, other)
    as me
    WALK.map do |template|
      path = format(template, shared: me[:shared], own: me[:own], other: other[:own], other_marker: other[:marker])
      get path
      [ path, response.status, response.body ]
    end
  end

  test "every user-scoped GET route answers each account with its own data only" do
    [ [ @alice, @bob ], [ @bob, @alice ] ].each do |me, other|
      walk(me, other).each do |path, status, body|
        assert_includes [ 200, 404 ], status, "#{me[:marker]} #{path}"
        assert_not_includes body, "#{other[:marker]} memory", "#{me[:marker]} sees the other's memory at #{path}"
        assert_not_includes body, other[:marker], "#{me[:marker]} sees the other's data at #{path}" unless path.include?(other[:own]) || path.include?("q=#{other[:marker]}")
      end

      get "/api/plays", params: { period: "all" }
      assert_equal 2, json["total"], "#{me[:marker]} counts only its own two plays"
      get "/api/search", params: { q: other[:marker] }
      assert_response :ok
      assert_empty json["tracks"].to_a, "search never finds the other's song"
      get "/api/tracks/#{me[:shared]}"
      assert_equal [ me[:memories].last.id ], json["memories"].map { _1["id"] }, "the shared song shows only my memory"
      assert_equal 1, json.dig("plays", "total")
      get "/api/tracks/#{other[:own]}"
      assert_response :ok # the catalogue is shared; the listening and the memories are not
      assert_equal 0, json.dig("plays", "total")
      assert_empty json["memories"]
      get "/api/memories"
      assert_equal 2, response.body.scan("#{me[:marker]} memory marker").size
      get "/api/listening-sources/reviews"
      assert_equal [ me[:observation].id ], json["items"].map { _1["id"] }
      get "/api/sessions"
      assert_equal 1, json["sessions"].size
      get "/api/passkeys"
      assert_equal [ "#{me[:marker]} key" ], json["passkeys"].map { _1["nickname"] }
    end
  end

  test "the other account's rows, by id, are 404 on every write, and nothing changes" do
    as @bob
    patch "/api/memories/#{@alice[:memories].first.id}", params: { body: "changed" }.to_json, headers: json_headers
    assert_response :not_found
    delete "/api/memories/#{@alice[:memories].first.id}", headers: same_origin_headers
    assert_response :not_found
    post "/api/listening-sources/reviews/#{@alice[:observation].id}/separate", headers: json_headers
    assert_response :not_found
    delete "/api/passkeys/#{@alice[:passkey].id}", headers: same_origin_headers
    assert_response :not_found
    delete "/api/sessions/#{@alice[:session].id}", headers: same_origin_headers
    assert_response :not_found

    assert_equal "AliceOnly memory marker", @alice[:memories].first.reload.body
    assert_equal "pending_review", @alice[:observation].reload.link_state
    assert_nil @alice[:passkey].reload.revoked_at
    assert Session.exists?(@alice[:session].id)
  end

  test "one account's Navidrome token writes only into that account" do
    before = [ Scrobble.where(user: @alice[:user]).count, Scrobble.where(user: @bob[:user]).count ]
    post "/api/listenbrainz/1/submit-listens", params: scrobble_body(Time.utc(2026, 12, 3, 10)),
                                               headers: { "Authorization" => "Token #{@bob[:nav_token]}", "Content-Type" => "application/json" }
    assert_response :ok
    perform_enqueued_jobs
    assert_equal [ before[0], before[1] + 1 ], [ Scrobble.where(user: @alice[:user]).count, Scrobble.where(user: @bob[:user]).count ]
    assert_equal [ @bob[:user].id ], ListenSubmission.pluck(:user_id).uniq
  end

  test "every user-scoped GET route is walked or exempt with a reason" do
    walked = WALK.map { |path| path.split("?").first.sub(/%\{\w+\}/, ":key").sub(%r{/genres/rock\z}, "/genres/:slug") }
    routes = Rails.application.routes.routes.filter_map do |route|
      next unless route.verb.to_s.include?("GET")

      path = route.path.spec.to_s.delete_suffix("(.:format)")
      path if path.start_with?("/api/") && !path.start_with?("/api/listenbrainz/")
    end
    missing = routes.uniq - walked - EXEMPT.keys
    assert_empty missing, "walk these routes with two accounts, or exempt them with a reason"
  end
end
