require "test_helper"

class ProvidersTest < ActiveSupport::TestCase
  setup do
    @mode = ENV["RUNOUT_MODE"]
    @spotify_secret = ENV["SPOTIFY_CLIENT_SECRET"]
    @switches = %i[
      spotify_ingestion_enabled listenbrainz_ingestion_enabled listenbrainz_import_enabled
      navidrome_ingestion_enabled spotify_history_import_enabled scrobbler_ingestion_enabled
    ]
    @config = @switches.index_with { |key| Rails.configuration.x.public_send(key) }
    @switches.each { |key| Rails.configuration.x.public_send("#{key}=", "false") }
  end

  teardown do
    ENV["RUNOUT_MODE"] = @mode
    ENV["SPOTIFY_CLIENT_SECRET"] = @spotify_secret
    @config.each { |key, value| Rails.configuration.x.public_send("#{key}=", value) }
  end

  test "the boot check accepts personal and rejects invalid modes and hosted Spotify configuration" do
    assert_equal "personal", Runout.mode({})
    assert_nothing_raised { Runout.validate_mode!({ "SPOTIFY_CLIENT_ID" => "example" }) }
    assert_equal "RUNOUT_MODE must be personal or hosted", assert_raises(ArgumentError) {
      Runout.validate_mode!({ "RUNOUT_MODE" => "unknown" })
    }.message
    hosted = { "RUNOUT_MODE" => "hosted" }
    assert Runout.hosted?(hosted)
    assert_nothing_raised { Runout.validate_mode!(hosted.merge("SPOTIFY_INGESTION_ENABLED" => "false")) }
    {
      "SPOTIFY_CLIENT_ID" => "example", "SPOTIFY_CLIENT_SECRET" => "example",
      "SPOTIFY_INGESTION_ENABLED" => "1", "SPOTIFY_PLAYLIST_IMPORT_ENABLED" => "true"
    }.each do |key, value|
      assert_equal "Spotify's API is not available in hosted mode", assert_raises(ArgumentError) {
        Runout.validate_mode!(hosted.merge(key => value))
      }.message
    end
  end

  def providers
    Providers.for(User.new).to_h { |row| [ row.fetch(:id), row.values_at(:available, :reason) ] }
  end

  test "the personal registry describes credentials and ingestion switches" do
    ENV["RUNOUT_MODE"] = "personal"
    assert_equal({ "spotify" => [ false, "disabled" ], "lastfm" => [ true, nil ],
                   "listenbrainz" => [ false, "disabled" ], "listenbrainz_import" => [ false, "disabled" ], "navidrome" => [ false, "disabled" ],
                   "spotify_history" => [ false, "disabled" ], "scrobbler" => [ false, "disabled" ] }, providers)
    @switches.each { |key| Rails.configuration.x.public_send("#{key}=", "1") }
    assert providers.values.all? { |status| status == [ true, nil ] }

    ENV.delete("SPOTIFY_CLIENT_SECRET")
    allow_lastfm_accounts
    assert_equal [ false, "not_configured" ], providers["spotify"]
    assert_equal [ false, "not_configured" ], providers["lastfm"]
  end

  test "hosted mode reports Spotify as unavailable before other availability checks" do
    ENV["RUNOUT_MODE"] = "hosted"
    Rails.configuration.x.navidrome_ingestion_enabled = "true"
    assert_equal({ "spotify" => [ false, "hosted_mode" ], "lastfm" => [ true, nil ],
                   "listenbrainz" => [ false, "disabled" ], "listenbrainz_import" => [ false, "disabled" ],
                   "navidrome" => [ true, nil ], "spotify_history" => [ false, "disabled" ],
                   "scrobbler" => [ false, "disabled" ] }, providers)
    Rails.configuration.x.spotify_history_import_enabled = "true"
    assert_equal [ true, nil ], providers["spotify_history"]
  end
end
