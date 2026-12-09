require "test_helper"
require "tmpdir"
require "zip"

class SpotifyHistoryImportTest < ActionDispatch::IntegrationTest
  UPLOAD = "/api/imports/spotify-history".freeze
  END_AT = Time.utc(2025, 2, 3, 12, 0, 45)
  START_AT = END_AT - 45.seconds
  TRACK = "Paper Observatory".freeze
  ARTIST = "The Imaginary Sextant".freeze
  ALBUM = "Blueprints for the Moon".freeze

  setup do
    @config = Rails.configuration.x
    @old_config = @config.spotify_history_import_enabled, @config.spotify_ingestion_enabled, @config.file_imports_root
    @root = Pathname.new(Dir.mktmpdir("spotify-history-test"))
    @config.file_imports_root = @root.join("imports")
    @config.spotify_history_import_enabled = "true"
    @config.spotify_ingestion_enabled = "true"
    @user = User.create!(display_name: "Archive tester")
    sign_in(@user)
  end

  teardown do
    @config.spotify_history_import_enabled, @config.spotify_ingestion_enabled, @config.file_imports_root = @old_config
    FileUtils.remove_entry(@root)
  end

  test "a history file followed by Spotify API playback yields two observations of one play" do
    import = upload_and_parse
    assert_equal 1, import.counts["recorded_created"]
    from_file = import.observations.sole
    live = live_play

    assert_equal :linked, live.outcome
    assert_equal from_file.scrobble_id, live.observation.scrobble_id
    assert_equal "same_external_event", live.observation.match_evidence["rule"]
    assert_equal 1, @user.scrobbles.present.count
  end

  test "Spotify API playback followed by a history file links within one second" do
    live = live_play(at: END_AT + 0.75)
    import = upload_and_parse
    file = import.observations.sole

    assert_equal 1, import.counts["recorded_linked"]
    assert_equal live.observation.scrobble_id, file.scrobble_id
    assert_equal "same_external_event", file.match_evidence["rule"]
    assert_equal 1, @user.scrobbles.present.count
  end

  test "uploading the same file returns the existing import without queuing it again" do
    import = upload_and_parse
    assert_no_enqueued_jobs(only: SpotifyHistoryImportJob) { upload }
    assert_response :accepted
    assert_equal import.id, response.parsed_body.dig("imports", 0, "id")
    assert_equal 1, @user.file_imports.count
    assert_equal 1, @user.listening_observations.sole.times_seen
  end

  test "overlapping exports count previously reported entries as seen" do
    first = upload_and_parse
    second = upload_and_parse(1)

    assert_equal [ 2, 1, 1 ], second.counts.values_at("entries", "recorded_created", "seen")
    assert_equal first.listening_source_id, second.listening_source_id
    assert_equal first.id, @user.listening_observations.find_by!(provider_track_id: "SyntheticTrack1").file_import_id
    assert_equal second.id, @user.listening_observations.find_by!(provider_track_id: "SyntheticTrack2").file_import_id
    assert_equal 2, @user.scrobbles.present.count
  end

  test "two plausible Last.fm starts leave the file observation pending review" do
    2.times { |index| lastfm_play(@user, START_AT + index * 15.seconds) }
    import = upload_and_parse
    observation = import.observations.sole

    assert_equal 1, import.counts["pending_review"]
    assert_equal "pending_review", observation.link_state
    assert_equal "several_same_plays", observation.match_evidence["reason"]
    assert_nil observation.scrobble_id
    assert_equal 2, @user.scrobbles.present.count
  end

  test "the Last.fm play start matches the export end minus played time" do
    play = lastfm_play(@user, START_AT + 5.seconds)
    import = upload_and_parse
    observation = import.observations.sole

    assert_equal play.id, observation.scrobble_id
    assert_equal "spotify_history_end", observation.timestamp_kind
    assert_equal [ START_AT.iso8601(3) ] * 2, observation.match_evidence["window"]
    assert_equal 1, import.counts["recorded_linked"]
  end

  test "import deletion keeps other attestations and audits file-only removals" do
    import = upload_and_parse(1)
    live = live_play
    only_file = import.observations.find_by!(provider_track_id: "SyntheticTrack2").scrobble

    delete "/api/imports/#{import.id}", headers: same_origin_headers
    assert_response :no_content
    assert_not FileImport.exists?(import.id)
    assert_not ListeningObservation.exists?(provider: "spotify_history")
    assert_equal live.observation.scrobble_id, @user.scrobbles.present.sole.id
    assert_not_nil only_file.reload.removed_at
    audit = @user.review_decisions.sole
    assert_equal [ only_file.id, "removed", import.id ], [ audit.subject_id, audit.action, audit.details["file_import_id"] ]

    reimport = upload_and_parse(1)
    assert_equal [ 1, 1 ], reimport.counts.values_at("recorded_linked", "recorded_created")
    assert_equal 2, @user.scrobbles.present.count
  end

  test "filtered fields stay out of observations and import rows, and raw bytes expire on success" do
    upload
    import = @user.file_imports.sole
    path = SpotifyHistory::RawFiles.path(import)
    assert_equal 0o600, File.stat(path).mode & 0o777
    perform_enqueued_jobs(only: SpotifyHistoryImportJob)

    all_observations = ListeningObservation.all.map(&:attributes)
    serialized = JSON.generate(all_observations + [ import.reload.attributes ])
    %w[192.0.2.41 192.0.2.42 SyntheticPrivacyAgent SyntheticDecryptedAgent XZ SyntheticPrivacyPlatform
       synthetic-private-username 1738584045].each { |value| refute_includes serialized, value }
    assert_equal({ "reason_start" => "trackdone", "reason_end" => "endplay", "shuffle" => false, "skipped" => true, "offline" => true },
                 import.observations.sole.context)
    assert_empty import.observations.sole.later_values.to_h
    refute File.exist?(path)
  end

  test "file filtering counts podcasts, too short, private and malformed entries" do
    import = upload_and_parse(2)
    assert_equal [ 5, 1, 1, 1, 1, 1 ],
                 import.counts.values_at("entries", "recorded_created", "podcast", "too_short", "private_session", "malformed")
    assert_equal 1, @user.scrobbles.present.count
  end

  test "listing, showing, deleting and matching are scoped to the session account" do
    other = User.create!(display_name: "Second tester")
    foreign_play = lastfm_play(other, START_AT)
    import = upload_and_parse
    assert_equal 1, import.counts["recorded_created"]
    assert_not_equal foreign_play.id, import.observations.sole.scrobble_id

    sign_in(other)
    get "/api/imports"
    assert_equal [], response.parsed_body["imports"]
    get "/api/imports/#{import.id}"
    assert_response :not_found
    delete "/api/imports/#{import.id}", headers: same_origin_headers
    assert_response :not_found

    other_import = upload_and_parse(user: other)
    assert_equal foreign_play.id, other_import.observations.sole.scrobble_id
    assert_not_equal import.listening_source_id, other_import.listening_source_id
    assert_equal "file:#{@user.id}", import.listening_source.external_account_id
    assert_equal "file:#{other.id}", other_import.listening_source.external_account_id
    sign_in(@user)
    get "/api/imports/#{import.id}"
    assert_equal import.id, response.parsed_body["id"]
  end

  test "the switch blocks uploads and operator or cross-origin requests are read only" do
    @config.spotify_history_import_enabled = "false"
    assert_no_enqueued_jobs(only: SpotifyHistoryImportJob) { upload }
    assert_equal [ 409, "import_disabled" ], [ response.status, response.parsed_body["error"] ]
    @config.spotify_history_import_enabled = "true"

    post UPLOAD, params: { files: [ fixture_upload(0) ] }
    assert_response :forbidden
    sign_in(@user, operator: true)
    upload
    assert_response :forbidden
    assert_empty FileImport.all
    assert_empty ListeningSource.all
    refute @config.file_imports_root.exist?
  end

  test "the hourly rate limit is per account across uploads" do
    10.times do
      upload
      assert_response :accepted
    end
    upload
    assert_equal [ 429, "rate_limited" ], [ response.status, response.parsed_body["error"] ]

    second = User.create!(display_name: "Another tester")
    sign_in(second)
    upload
    assert_response :accepted
    assert_equal 1, second.file_imports.count
  end

  test "a multipart submission accepts multiple JSON files and lists newest first" do
    assert_enqueued_jobs(2, only: SpotifyHistoryImportJob) { upload_files(fixture_upload(0), fixture_upload(1)) }
    assert_response :accepted
    ids = response.parsed_body["imports"].pluck("id")
    assert_equal 2, ids.size

    get "/api/imports"
    assert_equal ids.reverse, response.parsed_body["imports"].pluck("id")
  end

  test "a valid zip uses only matching JSON basenames and counts the others" do
    path = make_zip("Export/Streaming_History_Audio_0.json", extra: true) { |zip| zip.write(File.binread(fixture(0))) }
    upload_files(Rack::Test::UploadedFile.new(path, "application/zip"))
    assert_response :accepted
    perform_enqueued_jobs(only: SpotifyHistoryImportJob)
    import = @user.file_imports.sole
    assert_equal [ "done", "Streaming_History_Audio_0.json", 1 ], [ import.state, import.original_filename, import.counts["ignored_files"] ]
  end

  test "unsafe zip paths and oversized entries are refused without storing anything" do
    path = make_zip("../Streaming_History_Audio_0.json") { |zip| zip.write("[]") }
    upload_files(Rack::Test::UploadedFile.new(path, "application/zip"))
    assert_equal [ 422, "zip_invalid" ], [ response.status, response.parsed_body["error"] ]

    path = make_zip("Streaming_History_Audio_0.json") do |zip|
      block = " " * 1.megabyte
      51.times { zip.write(block) }
    end
    upload_files(Rack::Test::UploadedFile.new(path, "application/zip"))
    assert_equal [ 413, "too_large" ], [ response.status, response.parsed_body["error"] ]
    assert_empty FileImport.all
    refute @config.file_imports_root.exist?
  end

  test "failed JSON retains raw bytes for seven days and the same upload can retry" do
    filename = @root.join("invalid.json")
    filename.write("[")
    file = -> { Rack::Test::UploadedFile.new(filename.to_s, "application/json") }
    upload_files(file.call)
    perform_enqueued_jobs(only: SpotifyHistoryImportJob)
    import = @user.file_imports.sole
    path = SpotifyHistory::RawFiles.path(import)
    assert_equal [ "failed", "not_json" ], import.values_at(:state, :error_code)
    assert File.exist?(path)

    assert_enqueued_jobs(1, only: SpotifyHistoryImportJob) { upload_files(file.call) }
    assert_equal import.id, response.parsed_body.dig("imports", 0, "id")
    perform_enqueued_jobs(only: SpotifyHistoryImportJob)
    FileImportsCleanupJob.perform_now
    assert File.exist?(path)
    travel 7.days + 1.second do
      FileImportsCleanupJob.perform_now
      refute File.exist?(path)
      assert FileImport.exists?(import.id)
    end
  end

  test "disabling uploads still allows the owner to remove an import" do
    import = upload_and_parse
    @config.spotify_history_import_enabled = "false"

    delete "/api/imports/#{import.id}", headers: same_origin_headers
    assert_response :no_content
    assert_empty @user.scrobbles.present
    assert_equal "removed", @user.review_decisions.sole.action
  end

  test "a parsing import cannot be deleted" do
    upload
    import = @user.file_imports.sole
    import.update!(state: "parsing", started_at: Time.current)
    delete "/api/imports/#{import.id}", headers: same_origin_headers
    assert_equal [ 409, "import_parsing" ], [ response.status, response.parsed_body["error"] ]
    assert FileImport.exists?(import.id)
  end

  private

  def sign_in(user, operator: false)
    _, token = Session.start!(user: user, ip_address: "192.0.2.9", user_agent: "test", operator: operator)
    cookies[Authentication::COOKIE_NAME] = token
  end

  def fixture(index)
    Rails.root.join("test", "fixtures", "files", "spotify_history", "Streaming_History_Audio_#{index}.json").to_s
  end

  def fixture_upload(index) = Rack::Test::UploadedFile.new(fixture(index), "application/json")

  def upload_files(*files)
    post UPLOAD, params: { files: files }, headers: same_origin_headers
  end

  def upload(index = 0) = upload_files(fixture_upload(index))

  def upload_and_parse(index = 0, user: @user)
    assert_enqueued_jobs(1, only: SpotifyHistoryImportJob) { upload(index) }
    assert_response :accepted
    id = response.parsed_body.dig("imports", 0, "id")
    perform_enqueued_jobs(only: SpotifyHistoryImportJob)
    user.file_imports.find(id).tap { |import| assert_equal "done", import.state, import.error_code }
  end

  def live_play(at: END_AT)
    source = @user.listening_sources.create!(provider: "spotify", external_account_id: "synthetic-api", connected_at: Time.current)
    event = Listening::Event.new(provider: "spotify", source_event_id: at.iso8601(3), reported_at: at, reported_at_raw: at.iso8601(3),
                                 timestamp_kind: "spotify_played_at", duration_ms: 250_000, track_name: TRACK, artist_name: ARTIST, album_name: ALBUM,
                                 provider_track_id: "SyntheticTrack1", provider_album_id: nil, provider_artist_ids: [], isrc: nil, context: {})
    Listening::Recorder.new(source).record!(event)
  end

  def lastfm_play(user, at)
    ListeningStorage.writing_for("spotify_history") do
      variant = NameVariant.for!(artist_name: ARTIST, track_name: TRACK, album_name: ALBUM)
      user.scrobbles.create!(played_at: at, name_variant: variant, source: "lastfm")
    end
  end

  def make_zip(name, extra: false)
    path = @root.join("history.zip").to_s
    Zip::OutputStream.open(path) do |zip|
      zip.put_next_entry(name)
      yield zip
      if extra
        zip.put_next_entry("other.json")
        zip.write("[]")
      end
    end
    path
  end
end
