module SpotifyPlaylistHelpers
  extend ActiveSupport::Concern

  included do
    setup do
      @playlist_config = %i[spotify_playlist_import_enabled spotify_playlist_import_allowed_usernames]
        .index_with { |key| Rails.configuration.x.public_send(key) }
    end
    teardown do
      @playlist_config.each { |key, value| Rails.configuration.x.public_send("#{key}=", value) }
    end
  end

  def enable_playlist_import(*names)
    Rails.configuration.x.spotify_playlist_import_enabled = "true"
    Rails.configuration.x.spotify_playlist_import_allowed_usernames = names
  end

  def connect_spotify(user, scopes: Spotify::Config::SCOPES + SpotifyPlaylists::Access::SCOPES, id: "spotify-user")
    stub_spotify_tokens(scope: scopes.join(" "))
    stub_spotify_me(id: id)
    Spotify::Account.new(client: Spotify::Client.new(pacer: SpotifyStubs::NullPacer.new)).connect!(user: user, code: "code")
  end

  def playlist_listing(id, snapshot: "first", **attributes)
    { id: id, name: id, owner: { id: "spotify-user", display_name: "Owner" }, snapshot_id: snapshot, items: { total: 1 } }.merge(attributes)
  end

  def playlist_track(id, **attributes)
    { item: { id: id, type: "track", name: id, artists: [ { name: "Artist" } ],
              album: { name: "Album" }, duration_ms: 200_000, external_ids: { isrc: "GBAAA0000001" } }.merge(attributes) }
  end

  def stub_playlist_page(path, offset: 0, status: 200, headers: {}, **body)
    query = { "limit" => "50", "offset" => offset.to_s }
    query["additional_types"] = "track,episode" if path.end_with?("/items")
    stub_request(:get, "#{SpotifyStubs::API}#{path}").with(query: query, headers: { "Authorization" => "Bearer access-1" })
      .to_return(status: status, body: body.to_json, headers: headers)
  end

  def with_navidrome(url: nil, user: nil, password: nil)
    settings = { "NAVIDROME_SUBSONIC_URL" => url, "NAVIDROME_SUBSONIC_USER" => user, "NAVIDROME_SUBSONIC_PASSWORD" => password }
    previous = settings.keys.index_with { |key| ENV[key] }
    settings.each { |key, value| ENV[key] = value }
    yield
  ensure
    previous.each { |key, value| ENV[key] = value }
  end
end
