# Be sure to restart your server when you modify this file.

# Configure parameters to be partially matched (e.g. passw matches password) and filtered from the log file.
# Use this to limit dissemination of sensitive information.
# See the ActiveSupport::ParameterFilter documentation for supported notations and behaviors.
Rails.application.config.filter_parameters += [
  :passw, :email, :secret, :token, :_key, :crypt, :salt, :certificate, :otp, :ssn, :cvv, :cvc,
  :sk, :api_sig, :api_key, :session_key, :credentials, :state, :code,
  :access_token, :refresh_token, :credential, :note,
  # Listens submitted to the ListenBrainz-compatible API: what was played stays out of the log.
  :track_metadata, :files,
  # Music diary: a person's own words never reach the log.
  :body, :rememberedLabel, :remembered_label
]
