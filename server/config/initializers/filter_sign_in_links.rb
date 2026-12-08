module FilterSignInLinks
  def filtered_path
    return "/api/auth/link/[FILTERED]" if path.match?(%r{\A/api/auth/link/(?!accept\z)[^/]+})

    super
  end
end

ActionDispatch::Request.prepend(FilterSignInLinks)
Rails.application.config.filter_redirect << %r{/welcome/accept\?}
