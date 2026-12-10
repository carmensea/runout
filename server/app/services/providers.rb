module Providers
  module_function

  def for(_user)
    [
      entry("spotify", spotify_reason),
      entry("lastfm", ("not_configured" unless Lastfm::Config.configured?)),
      entry("listenbrainz", disabled_reason("listenbrainz")),
      entry("listenbrainz_import", disabled_reason("listenbrainz_import")),
      entry("navidrome", disabled_reason("navidrome")),
      entry("spotify_history", disabled_reason("spotify_history")),
      entry("scrobbler", disabled_reason("scrobbler"))
    ]
  end

  def spotify_reason
    return "hosted_mode" if Runout.hosted?
    return "not_configured" unless Spotify::Config.configured?

    disabled_reason("spotify")
  end

  def disabled_reason(provider)
    "disabled" unless ListeningStorage.enabled?(provider)
  end

  def entry(id, reason)
    { id: id, available: reason.nil?, reason: reason }
  end
end
