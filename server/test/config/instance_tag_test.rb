require "test_helper"

# The cutover's public check (docs/voyager-migration.md §2.5, step P) tells Voyager's answers from
# Railway's by a per-run tag that only Voyager's app is started with.
class InstanceTagTest < ActiveSupport::TestCase
  APP = ->(_env) { [ 403, Rack::Headers.new.merge("content-type" => "text/plain"), [ "Blocked" ] ] }

  test "adds the tag to every response, refusals included, when set" do
    _, headers, = Runout::InstanceTag.new(APP, "nonce-123").call({})

    assert_equal "nonce-123", headers["x-runout-instance"]
  end

  test "adds nothing when unset or blank" do
    [ nil, "", "  " ].each do |tag|
      _, headers, = Runout::InstanceTag.new(APP, tag.to_s).call({})
      assert_nil headers["x-runout-instance"]
    end
  end

  test "wraps the whole stack, host authorization included" do
    assert_equal Runout::InstanceTag, Rails.application.middleware.first.klass
  end
end
