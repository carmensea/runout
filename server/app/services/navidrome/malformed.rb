module Navidrome
  # A submission that does not follow the ListenBrainz listen format (docs/navidrome-plan.md §1.2).
  # The message is sent back to the client, so it never contains submitted values.
  class Malformed < StandardError; end
end
