# Synthetic Navidrome submissions, shaped exactly like Navidrome's ListenBrainz client sends them
# (navidrome v0.65.0 adapters/listenbrainz/agent.go formatListen, client.go; its fixtures
# tests/fixtures/listenbrainz.scrobble.request.json and listenbrainz.nowplaying.request.json).
# Names and MBIDs are made up.
module NavidromeHelpers
  extend ActiveSupport::Concern

  ARTIST_MBID = "8f6bd1e4-fbe1-4f50-aa9b-94c450ec0f11".freeze
  OTHER_ARTIST_MBID = "1a2b3c4d-0000-4000-8000-000000000002".freeze
  RECORDING_MBID = "9d2a1c5e-1111-4111-8111-000000000003".freeze
  RELEASE_MBID = "0e4f6a7b-2222-4222-8222-000000000004".freeze
  RELEASE_GROUP_MBID = "3c5d7e9f-3333-4333-8333-000000000005".freeze

  included do
    setup do
      @navidrome_flag = Rails.configuration.x.navidrome_ingestion_enabled
      Rails.configuration.x.navidrome_ingestion_enabled = "true"
    end
    teardown { Rails.configuration.x.navidrome_ingestion_enabled = @navidrome_flag }
  end

  def navidrome_listen(at: nil, artist: "Track Artist", track: "Track Title", album: "Track Album", duration_ms: 142_200,
                       artist_mbids: [ ARTIST_MBID ], recording_mbid: RECORDING_MBID, client: "Navidrome", **extra)
    info = { submission_client: client, submission_client_version: "0.65.0 (abc1234)", tracknumber: 1,
             artist_names: [ artist ], artist_mbids: artist_mbids, recording_mbid: recording_mbid, release_mbid: RELEASE_MBID,
             release_group_mbid: RELEASE_GROUP_MBID, duration_ms: duration_ms }.merge(extra).compact
    listen = { track_metadata: { artist_name: artist, track_name: track, release_name: album, additional_info: info } }
    listen[:listened_at] = at.to_i if at
    listen.deep_stringify_keys
  end

  def navidrome_body(type, *listens) = { listen_type: type, payload: listens }.to_json

  def scrobble_body(at, **options) = navidrome_body("single", navidrome_listen(at: at, **options))

  def now_playing_body(**options) = navidrome_body("playing_now", navidrome_listen(**options))

  def navidrome_source(user, token: false)
    source, issued = Navidrome::Token.issue!(user, display_name: "Runout")
    token ? [ source, issued ] : source
  end
end
