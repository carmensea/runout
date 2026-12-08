require "test_helper"

# Catalogue questions in the Review tab (docs/navidrome-plan.md §1.10): approve (merge the name-only
# entity into the candidate), resolve (assign just these names), reject (dismiss). Catalogue links
# only, never plays; CATALOGUE_DECISIONS_ENABLED needed; versioned. Synthetic data only.
class CatalogueReviewsApiTest < ActionDispatch::IntegrationTest
  include HistoryHelpers
  include CatalogueHelpers

  MBID = "aaaaaaaa-1111-4111-8111-000000000001".freeze

  setup do
    sign_in_via_lastfm(username: "listener")
    @user = User.sole
    @user.update!(role: "admin")
    with_history do
      @identified = variant(track: "Song", artist: "Band", album: "LP", track_mbid: MBID)
      scrobble(@user, at: Time.utc(2026, 11, 1), variant: @identified)
      Catalogue::Matcher.new.match!(@identified)
      @name_only = variant(track: "Song", artist: "Band", album: "Live LP")
      @sibling = variant(track: "Song", artist: "Band", album: "Compilation")
      scrobble(@user, at: Time.utc(2026, 11, 2), variant: @name_only)
      scrobble(@user, at: Time.utc(2026, 11, 3), variant: @sibling)
      [ @name_only, @sibling ].each { |v| Catalogue::Matcher.new.match!(v) }
    end
    @review = CatalogueReview.open.find_by!(name_variant: @name_only, level: "track", kind: "possible_match")
    Rails.configuration.x.history_import_enabled = "false" # as in production: decisions need their own switch
  end

  def queue = (get("/api/catalogue/reviews") && response.parsed_body)

  def item_for(review) = queue["items"].find { |i| i["id"] == review.id }

  def decide(review, decision, **params)
    version = params.delete(:version) || item_for(review)["version"]
    post "/api/catalogue/reviews/#{review.id}/#{decision}", params: { version: version, **params }, headers: same_origin_headers, as: :json
    response.parsed_body
  end

  test "the queue shows the names as reported, their plays, the current link and each candidate" do
    body = queue
    assert_equal false, body["enabled"]
    item = item_for(@review)
    assert_equal [ "track", "possible_match", 1 ], item.values_at("level", "kind", "plays")
    assert_equal({ "artist" => "Band", "track" => "Song", "album" => "Live LP", "artistMbid" => nil, "trackMbid" => nil, "albumMbid" => nil }, item["reported"])
    assert_equal [ "Song", nil, 2 ], item["current"].values_at("name", "mbid", "plays")
    assert_equal [ [ @identified.reload.track_id, "Song", MBID, "Band", 1 ] ], item["candidates"].map { |c| c.values_at("id", "name", "mbid", "artist", "plays") }
  end

  test "deciding needs the catalogue switch; nothing changes without it" do
    body = decide(@review, "resolve", candidate_id: @identified.reload.track_id)
    assert_response :conflict
    assert_equal "catalogue_decisions_disabled", body["error"]
    assert_equal "open", @review.reload.state
  end

  test "approve merges the name-only track into the candidate, after confirmation; every play stays as it was" do
    before = play_rows
    catalogue_decisions do
      body = decide(@review, "approve", candidate_id: @identified.reload.track_id)
      assert_response :unprocessable_content
      assert_equal "confirmation_required", body["error"]

      body = decide(@review, "approve", candidate_id: @identified.track_id, confirm: true)
      assert_response :ok
      assert_equal "merged", body["result"]
    end
    target = @identified.track
    assert_equal [ target, target ], [ @name_only.reload.track.resolved, @sibling.reload.track.resolved ], "all plays with those names follow"
    assert_equal before, play_rows
    decision = ReviewDecision.find_by!(subject_type: "CatalogueReview", subject_id: @review.id)
    assert_equal [ "catalogue_merged", "web", @user.id ], [ decision.action, decision.source, decision.decided_by_id ]
    assert_nil item_for(@review)
  end

  test "resolve assigns only these names; the other plays with the name keep their link" do
    catalogue_decisions { decide(@review, "resolve", candidate_id: @identified.reload.track_id) }
    assert_response :ok
    assert_equal [ @identified.track, "manual" ], [ @name_only.reload.track, @name_only.track_match ]
    refute_equal @identified.track, @sibling.reload.track.resolved
  end

  test "reject dismisses the question for these candidates" do
    catalogue_decisions { decide(@review, "reject") }
    assert_response :ok
    assert_equal "dismissed", @review.reload.state
    assert_nil item_for(@review)
    Catalogue::Matcher.new.then { |m| with_history { m.match!(@name_only) } }
    refute CatalogueReview.open.exists?(name_variant: @name_only, level: "track"), "a dismissed question doesn't come back"
  end

  test "a stale version, a candidate not offered, or an unknown review changes nothing" do
    catalogue_decisions do
      body = decide(@review, "resolve", candidate_id: @identified.reload.track_id, version: "2000-01-01T00:00:00.000000Z")
      assert_response :conflict
      assert_equal [ "changed", @review.id ], [ body["error"], body.dig("item", "id") ]

      decide(@review, "resolve", candidate_id: @name_only.track_id)
      assert_response :unprocessable_content

      post "/api/catalogue/reviews/999999/reject", params: { version: "x" }, headers: same_origin_headers, as: :json
      assert_response :conflict
    end
    assert_equal "open", @review.reload.state
  end

  test "an operator session for an admin stays read-only" do
    _, token = Session.start!(user: @user, ip_address: "127.0.0.1", user_agent: "operator", operator: true)
    cookies[Authentication::COOKIE_NAME] = token

    catalogue_decisions do
      body = decide(@review, "reject")
      assert_response :forbidden
      assert_equal "operator_session", body["error"]
    end
    assert_equal "open", @review.reload.state
  end

  test "signed-out requests get nothing" do
    delete "/api/session", headers: same_origin_headers
    get "/api/catalogue/reviews"
    assert_response :unauthorized
  end
end
