module ListenbrainzImport
  class Error < StandardError
    alias_method :code, :message
  end
end
