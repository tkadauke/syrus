# Be sure to restart your server when you modify this file.

# Configure parameters to be partially matched (e.g. passw matches password) and filtered from the log file.
# Use this to limit dissemination of sensitive information.
# See the ActiveSupport::ParameterFilter documentation for supported notations and behaviors.
Rails.application.config.filter_parameters += [
  # Posts, link URLs, rationale and search queries can contain secrets before controller-level redaction.
  /\A(?:body|target_ref|rationale|query)\z/i,
  :passw, :email, :secret, :token, :_key, :crypt, :salt, :certificate, :otp, :ssn, :cvv, :cvc,
  :navigation_route, :payload, :kubeconfig, :auth_json, :authorization, :code, :mysql_query,
  :credential_id, :connection_id, "draft.sql", "draft.parameters", "settings.prompt_template"
]
