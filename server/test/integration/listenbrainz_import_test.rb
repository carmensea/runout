require "test_helper"
require "tmpdir"
require "zip"

class ListenbrainzImportTest < ActionDispatch::IntegrationTest
  UPLOAD = "/api/imports/listenbrainz".freeze
  AT = Time.utc(2025, 3, 4, 12, 0, 0)
  ARTIST = "The Paper Orbits".freeze
  TRACK = "Synthetic Horizon".freeze
  ALBUM = "Imaginary Signals".freeze

  setup do
    @config = Rails.configuration.x
    @old_config = @config.listenbrainz_import_enabled, @config.listenbrainz_ingestion_enabled, @config.file_imports_root
    @root = Pathname.new(Dir.mktmpdir("listenbrainz-import-test"))
    @config.file_imports_root = @root.join("imports")
    @config.listenbrainz_import_enabled = "true"
    @config.listenbrainz_ingestion_enabled = "false"
    @user = User.create!(display_name: "Export tester")
    sign_in(@user)
  end

  teardown do
    @config.listenbrainz_import_enabled, @config.listenbrainz_ingestion_enabled, @config.file_imports_root = @old_config
    FileUtils.remove_entry(@root)
  end

  test "a file source and connected source attest the same event in either order" do
    from_file = upload_and_parse(export_zip(username: "unverified-name"))
    file_observation = from_file.attested_observations.sole
    connected = lb_source(@user, "verified-name")
    live = record_live(connected)
    assert_equal :linked, live.outcome
    assert_equal file_observation.scrobble_id, live.observation.scrobble_id
    assert_equal 2, @user.listening_observations.where(provider: "listenbrainz").count
    assert_equal 1, @user.scrobbles.present.count

    other = User.create!(display_name: "Other order")
    connected = lb_source(other, "other-verified")
    first = record_live(connected)
    sign_in(other)
    imported = upload_and_parse(export_zip(username: "not-other", suffix: "other"), user: other)
    assert_equal 1, imported.counts["recorded_linked"]
    assert_equal first.observation.scrobble_id, imported.attested_observations.sole.scrobble_id
    assert_equal 1, other.scrobbles.present.count
  end

  test "a matching username uses the connected source and a later poll preserves the listen" do
    connected = lb_source(@user, "verified-name")
    import = upload_and_parse(export_zip(username: "verified-name"))
    assert_equal connected.id, import.listening_source_id

    result = record_live(connected)
    assert_equal :seen, result.outcome
    assert_nil result.observation.reload.file_import_id
    delete "/api/imports/#{import.id}", headers: same_origin_headers
    assert_response :no_content
    assert_equal 1, @user.scrobbles.present.count
    assert_equal 1, @user.listening_observations.count
  end

  test "an unverified username is isolated in a hidden per-user file source" do
    other = User.create!(display_name: "Other account")
    foreign = lb_source(other, "claimed-name")
    import = upload_and_parse(export_zip(username: "claimed-name"))
    source = import.listening_source
    assert_equal [ "listenbrainz", "file:#{@user.id}", "ListenBrainz export files" ],
                 [ source.provider, source.external_account_id, source.display_name ]
    assert_not_equal foreign.id, source.id

    get "/api/listening-sources"
    assert_equal "not_connected", response.parsed_body.dig("listenbrainz", "state")
    @config.listenbrainz_ingestion_enabled = "true"
    file_poll = ->(job) { job[:job] == ListenbrainzPollSourceJob && job[:args].first == source.id }
    assert_enqueued_with(job: ListenbrainzPollSourceJob, args: [ foreign.id ]) do
      assert_no_enqueued_jobs(only: file_poll) { ListenbrainzPollJob.perform_now }
    end
    assert_empty source.polls
  end

  test "the same archive deduplicates and overlapping archives retain independent attestations" do
    path = export_zip(username: "archive-name")
    first = upload_and_parse(path)
    assert_no_enqueued_jobs(only: ListenbrainzImportJob) { upload(path) }
    assert_equal first.id, response.parsed_body.dig("imports", 0, "id")

    second = upload_and_parse(export_zip(username: "archive-name", listens: [ listen, listen(at: AT + 60, track: "Second Synthetic Track") ], suffix: "overlap"))
    assert_equal [ 2, 1, 1 ], second.counts.values_at("entries", "recorded_created", "seen")
    shared = @user.listening_observations.find_by!(source_event_id: Listenbrainz::Mapping.event(listen).source_event_id)
    assert_equal 2, shared.file_import_attestations.count

    delete "/api/imports/#{first.id}", headers: same_origin_headers
    assert_response :no_content
    assert FileImport.exists?(second.id)
    assert ListeningObservation.exists?(shared.id)
    assert_equal second.id, shared.reload.file_import_id
    assert_equal 2, @user.scrobbles.present.count
  end

  test "a matching Last.fm play links and deletion removes only file-only plays" do
    lastfm = lastfm_play(@user, AT)
    import = upload_and_parse(export_zip(username: "archive-name", listens: [ listen, listen(at: AT + 60, track: "File Only") ]))
    assert_equal [ 1, 1 ], import.counts.values_at("recorded_linked", "recorded_created")
    assert_equal lastfm.id, import.attested_observations.find_by!(source_event_id: Listenbrainz::Mapping.event(listen).source_event_id).scrobble_id
    file_only = import.attested_observations.find_by!(link_state: "created").scrobble

    delete "/api/imports/#{import.id}", headers: same_origin_headers
    assert_response :no_content
    assert Scrobble.exists?(lastfm.id)
    assert_not_nil file_only.reload.removed_at
  end

  test "malformed lines and ignored files are counted without exposing their contents" do
    path = export_zip(username: "archive-name", listens: [ listen ], malformed: true, ignored: true)
    import = upload_and_parse(path)
    assert_equal [ 2, 1, 1, 2 ], import.counts.values_at("entries", "recorded_created", "malformed", "ignored_files")
    assert_equal "done", import.state
    refute File.exist?(FileImports::RawFiles.path(import))
  end

  test "a failed import keeps its raw zip for seven days" do
    upload(export_zip(username: "archive-name"))
    import = @user.file_imports.sole
    path = FileImports::RawFiles.path(import)
    assert File.exist?(path)
    @config.listenbrainz_import_enabled = "false"
    perform_enqueued_jobs(only: ListenbrainzImportJob)
    assert_equal [ "failed", "storage_disabled" ], import.reload.values_at(:state, :error_code)
    assert File.exist?(path)

    travel 7.days + 1.second do
      FileImportsCleanupJob.perform_now
      refute File.exist?(path)
      assert FileImport.exists?(import.id)
    end
  end

  test "the import switch alone controls upload and poller ingestion does not enable it" do
    @config.listenbrainz_import_enabled = "false"
    @config.listenbrainz_ingestion_enabled = "true"
    assert_no_enqueued_jobs(only: ListenbrainzImportJob) { upload(export_zip(username: "archive-name")) }
    assert_equal [ 409, "import_disabled" ], [ response.status, response.parsed_body["error"] ]
    assert_empty FileImport.all
    assert_empty ListeningSource.all

    @config.listenbrainz_import_enabled = "true"
    @config.listenbrainz_ingestion_enabled = "false"
    upload(export_zip(username: "archive-name", suffix: "enabled"))
    assert_response :accepted
  end

  test "cross-origin and operator sessions cannot upload" do
    path = export_zip(username: "archive-name")
    file = Rack::Test::UploadedFile.new(path, "application/zip")
    post UPLOAD, params: { files: [ file ] }
    assert_response :forbidden

    sign_in(@user, operator: true)
    upload(path)
    assert_response :forbidden
    assert_empty FileImport.all
    assert_empty ListeningSource.all
  end

  test "unsafe paths, oversized entries, invalid multipart sets and cross-account access are refused" do
    upload(export_zip(username: "archive-name", entry_name: "../listens/2025/3.jsonl"))
    assert_equal [ 422, "zip_invalid" ], [ response.status, response.parsed_body["error"] ]

    upload(export_zip(username: "archive-name", oversized: true, suffix: "large"))
    assert_equal [ 413, "too_large" ], [ response.status, response.parsed_body["error"] ]

    post UPLOAD, params: { files: [] }, headers: same_origin_headers
    assert_equal [ 422, "invalid_files" ], [ response.status, response.parsed_body["error"] ]

    import = upload_and_parse(export_zip(username: "archive-name", suffix: "private"))
    other = User.create!(display_name: "Isolated account")
    sign_in(other)
    get "/api/imports/#{import.id}"
    assert_response :not_found
    delete "/api/imports/#{import.id}", headers: same_origin_headers
    assert_response :not_found
  end

  private

  def sign_in(user, operator: false)
    _, token = Session.start!(user: user, ip_address: "192.0.2.50", user_agent: "test", operator: operator)
    cookies[Authentication::COOKIE_NAME] = token
  end

  def lb_source(user, name)
    user.listening_sources.create!(provider: "listenbrainz", external_account_id: name, display_name: name, connected_at: Time.current)
  end

  def listen(at: AT, track: TRACK)
    { "inserted_at" => at.to_i + 5, "listened_at" => at.to_f, "recording_msid" => "00000000-0000-0000-0000-000000000001",
      "track_metadata" => { "artist_name" => ARTIST, "track_name" => track, "release_name" => ALBUM,
                            "additional_info" => { "submission_client" => "Web Scrobbler" }, "mbid_mapping" => nil } }
  end

  def record_live(source)
    old = @config.listenbrainz_ingestion_enabled
    @config.listenbrainz_ingestion_enabled = "true"
    Listening::Recorder.new(source).record!(Listenbrainz::Mapping.event(listen))
  ensure
    @config.listenbrainz_ingestion_enabled = old
  end

  def lastfm_play(user, at)
    ListeningStorage.writing_for("listenbrainz_import") do
      variant = NameVariant.for!(artist_name: ARTIST, track_name: TRACK, album_name: ALBUM)
      user.scrobbles.create!(played_at: at, name_variant: variant, source: "lastfm")
    end
  end

  def upload(path)
    file = Rack::Test::UploadedFile.new(path, "application/zip")
    post UPLOAD, params: { files: [ file ] }, headers: same_origin_headers
  end

  def upload_and_parse(path, user: @user)
    assert_enqueued_jobs(1, only: ListenbrainzImportJob) { upload(path) }
    assert_response :accepted
    id = response.parsed_body.dig("imports", 0, "id")
    perform_enqueued_jobs(only: ListenbrainzImportJob)
    user.file_imports.find(id).tap { |import| assert_equal "done", import.state, import.error_code }
  end

  def export_zip(username:, listens: [ listen ], malformed: false, ignored: false, entry_name: "listens/2025/3.jsonl", oversized: false, suffix: "base")
    path = @root.join("export-#{suffix}-#{SecureRandom.hex(3)}.zip")
    Zip::OutputStream.open(path.to_s) do |zip|
      zip.put_next_entry("user.json")
      zip.write(JSON.generate({ user_id: "00000000-0000-0000-0000-000000000099", username: username }))
      zip.put_next_entry(entry_name)
      listens.each { |row| zip.write("#{JSON.generate(row)}\n") }
      zip.write("not-json\n") if malformed
      if oversized
        block = "x" * 1.megabyte
        51.times { zip.write(block) }
      end
      if ignored
        zip.put_next_entry("feedback.jsonl")
        zip.write("{}\n")
        zip.put_next_entry("pinned_recording.jsonl")
        zip.write("{}\n")
      end
    end
    path.to_s
  end
end
