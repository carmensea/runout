require "test_helper"
require "csv"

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
  include SpotifyPlaylistHelpers

  # Every user-scoped GET route, with placeholders for each account's track keys and record IDs.
  WALK = [
    "/api/connection", "/api/session", "/api/overview", "/api/search?q=Song", "/api/search?q=%{other_marker}",
    "/api/calendar", "/api/plays?period=all", "/api/on-this-day?date=2020-05-01", "/api/genres/rock",
    "/api/loved-tracks", "/api/import", "/api/sync", "/api/reviews", "/api/listening-sources",
    "/api/imports", "/api/imports/%{own_import_id}", "/api/imports/%{other_import_id}",
    "/api/scrobbler-tokens",
    "/api/listening-sources/reviews", "/api/passkeys", "/api/sessions", "/api/memories", "/api/memories?q=marker",
    "/api/artists", "/api/artists/%{own_artist}", "/api/artists/%{other_artist}",
    "/api/tracks", "/api/albums/%{own_album}", "/api/albums/%{other_album}",
    "/api/tracks/%{shared}", "/api/tracks/%{own}", "/api/tracks/%{other}", "/api/catalogue/reviews",
    "/api/spotify_playlists", "/api/spotify_playlists/%{playlist_id}", "/api/spotify_playlists/status",
    "/api/spotify_playlists/missing", "/api/spotify_playlists/missing.csv",
    "/api/admin/accounts", "/api/admin/invitations"
  ].freeze

  # GET routes that are not a user's data, with the reason.
  EXEMPT = {
    "/api/auth/lastfm" => "starts a sign-in", "/api/auth/lastfm/callback" => "sign-in callback",
    "/api/auth/spotify" => "starts a connection", "/api/auth/spotify/begin" => "starts a connection",
    "/api/auth/spotify/callback" => "connection callback", "/api/auth/link/:token" => "operator link (404 while passkeys are off)"
  }.freeze

  setup do
    @flags = %i[passkeys_enabled spotify_history_import_enabled scrobbler_ingestion_enabled].index_with { Rails.configuration.x.public_send(_1) }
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
    { user: user, token: token, marker: marker, own: own, shared: shared, artist: "a#{own_variant.reload.artist.resolved.id}", memories: memories, observation: observation,
      album: "l#{own_variant.album.resolved.id}", nav_token: nav_token, passkey: passkey, session: Session.find_by!(user: user) }
  end

  def walk(me, other)
    as me
    WALK.map do |template|
      path = format(template, shared: me[:shared], own: me[:own], other: other[:own], other_marker: other[:marker],
                              playlist_id: @playlist.id, own_artist: me[:artist], other_artist: other[:artist],
                              own_album: me[:album], other_album: other[:album],
                              own_import_id: me[:file_import].id, other_import_id: other[:file_import].id)
      get path
      [ path, response.status, response.body ]
    end
  end

  test "every user-scoped GET route answers each account with its own data only" do
    enable_playlist_import("alice", "bob")
    Rails.configuration.x.spotify_history_import_enabled = "true"
    Rails.configuration.x.scrobbler_ingestion_enabled = "true"
    [ @alice, @bob ].each do |account|
      user = account[:user]
      username = user.display_name.downcase
      user.create_lastfm_identity!(uid: username, username: username)
      account[:scrobbler_token], account[:raw_scrobbler_token] = ScrobblerToken.issue!(user, "#{account[:marker]} player")
      account[:file_import] = ListeningStorage.writing_for(FileImport::PROVIDER) do
        source = user.listening_sources.create!(provider: FileImport::PROVIDER, external_account_id: "file:#{user.id}", connected_at: Time.current)
        user.file_imports.create!(listening_source: source, provider: FileImport::PROVIDER, state: "done",
                                  original_filename: "#{account[:marker]}.json", byte_size: 2, sha256: Digest::SHA256.hexdigest("[]"))
      end
    end
    user = @alice[:user]
    source = connect_spotify(user)
    @playlist = SpotifyPlaylist.create!(user: user, listening_source: source, spotify_id: "private", name: "AliceOnly Playlist",
                                        position: 0, status: "readable")
    track = SpotifyTrack.create!(user: user, spotify_track_key: "spotify:private", spotify_track_id: "private", name: "AliceOnly Track",
                                 artist_names: [ "Artist" ], library_status: "missing")
    @playlist.entries.create!(spotify_track: track, spotify_track_key: track.spotify_track_key, name: track.name, position: 0)
    run = SpotifyPlaylistImport.create!(user: user)

    [ [ @alice, @bob ], [ @bob, @alice ] ].each do |me, other|
      walk(me, other).each do |path, status, body|
        assert_includes [ 200, 404 ], status, "#{me[:marker]} #{path}"
        assert_not_includes body, "#{other[:marker]} memory", "#{me[:marker]} sees the other's memory at #{path}"
        assert_not_includes body, other[:marker], "#{me[:marker]} sees the other's data at #{path}" unless path.include?(other[:own]) || path.include?("q=#{other[:marker]}")
      end

      get "/api/artists"
      assert_response :ok
      assert_equal 2, json.fetch("total_artists")
      assert_includes json.fetch("artists").pluck("key"), me[:artist]
      assert_not_includes json.fetch("artists").pluck("key"), other[:artist]
      get "/api/artists", params: { q: other[:marker] }
      assert_response :ok
      assert_empty json.fetch("artists")
      get "/api/artists/#{me[:artist]}"
      assert_response :ok
      assert_equal 1, json.dig("header", "totalPlays")
      get "/api/artists/#{other[:artist]}"
      assert_response :not_found

      get "/api/tracks"
      assert_response :ok
      assert_equal 2, json.fetch("total_tracks")
      assert_includes json.fetch("tracks").pluck("key"), me[:own]
      assert_not_includes json.fetch("tracks").pluck("key"), other[:own]
      get "/api/albums/#{me[:album]}"
      assert_response :ok
      assert_equal 1, json.dig("header", "totalPlays")
      get "/api/albums/#{other[:album]}"
      assert_response :not_found

      get "/api/plays", params: { period: "all" }
      assert_equal 2, json["total"], "#{me[:marker]} counts only its own two plays"
      get "/api/search", params: { q: other[:marker] }
      assert_response :ok
      assert_empty json["tracks"].to_a, "search never finds the other's song"
      get "/api/tracks/#{me[:shared]}"
      assert_equal [ me[:memories].last.id ], json["memories"].map { _1["id"] }, "the shared song shows only my memory"
      assert_equal 1, json.dig("plays", "total")
      get "/api/tracks/#{other[:own]}"
      assert_response :not_found
      post "/api/memories", params: { song: other[:own], body: "A song from the other account." }.to_json, headers: json_headers
      assert_response :unprocessable_content
      assert_equal "song_not_identified", json["error"]
      get "/api/memories"
      assert_equal 2, response.body.scan("#{me[:marker]} memory marker").size
      get "/api/listening-sources/reviews"
      assert_equal [ me[:observation].id ], json["items"].map { _1["id"] }
      get "/api/sessions"
      assert_equal 1, json["sessions"].size
      get "/api/passkeys"
      assert_equal [ "#{me[:marker]} key" ], json["passkeys"].map { _1["nickname"] }
      get "/api/imports"
      assert_response :ok
      assert_equal [ me[:file_import].id ], json.fetch("imports").pluck("id")
      get "/api/imports/#{me[:file_import].id}"
      assert_response :ok
      assert_equal me[:file_import].id, json.fetch("id")
      get "/api/imports/#{other[:file_import].id}"
      assert_response :not_found
      get "/api/scrobbler-tokens"
      assert_response :ok
      assert_equal [ me[:scrobbler_token].id ], json.fetch("tokens").pluck("id")
      [ me, other ].each do |account|
        assert_not_includes response.body, account[:raw_scrobbler_token]
        assert_not_includes response.body, account[:scrobbler_token].token_digest
      end

      alice = me == @alice
      get "/api/spotify_playlists"
      assert_response :ok
      assert_equal(alice ? [ @playlist.id ] : [], json.fetch("playlists").pluck("id"))
      get "/api/spotify_playlists/#{@playlist.id}"
      assert_response(alice ? :ok : :not_found)
      assert_equal [ track.name ], json.fetch("entries").pluck("title") if alice
      get "/api/spotify_playlists/missing"
      assert_response :ok
      assert_equal(alice ? [ track.name ] : [], json.fetch("songs").pluck("title"))
      get "/api/spotify_playlists/missing.csv"
      assert_response :ok
      assert_equal "text/csv", response.media_type
      assert_equal(alice ? [ track.name ] : [], CSV.parse(response.body, headers: true)["title"])
      get "/api/spotify_playlists/status"
      assert_response :ok
      if alice
        assert_equal run.id, json.fetch("run").fetch("id")
      else
        assert_nil json.fetch("run")
      end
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

  test "both member accounts are refused admin mutations and signup while signed in" do
    code = Invitations.issue!
    invitation = Invitations.find_active(code)
    [ [ @alice, @bob ], [ @bob, @alice ] ].each do |me, other|
      as me
      path = "/api/admin/accounts/#{other.fetch(:user).id}"
      patch path, params: { role: "admin" }, as: :json, headers: same_origin_headers
      assert_response :not_found
      patch "#{path}/features", params: { feature: "lastfm_sync", enabled: true }, as: :json, headers: same_origin_headers
      assert_response :not_found
      post "/api/admin/invitations", params: {}, as: :json, headers: same_origin_headers
      assert_response :not_found
      delete "/api/admin/invitations/#{invitation.id}", headers: same_origin_headers
      assert_response :not_found
      %w[/api/auth/join/options /api/auth/join /api/auth/link/accept].each do |auth_path|
        post auth_path, params: { code: code }, as: :json, headers: same_origin_headers
        assert_response :conflict
        assert_equal "already_signed_in", json["error"]
      end
    end
    assert invitation.reload.active?
  end

  test "every user-scoped GET route is walked or exempt with a reason" do
    walked = WALK.map do |path|
      path.split("?").first.delete_suffix(".csv").sub(/%\{\w+_id\}/, ":id")
        .sub(/%\{\w+\}/, ":key").sub(%r{/genres/rock\z}, "/genres/:slug")
    end
    routes = Rails.application.routes.routes.filter_map do |route|
      next unless route.verb.to_s.include?("GET")

      path = route.path.spec.to_s.delete_suffix("(.:format)")
      path if path.start_with?("/api/") && !path.start_with?("/api/listenbrainz/")
    end
    missing = routes.uniq - walked - EXEMPT.keys
    assert_empty missing, "walk these routes with two accounts, or exempt them with a reason"
  end
end
