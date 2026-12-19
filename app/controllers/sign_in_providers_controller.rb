class SignInProvidersController < ApplicationController
  allow_unauthenticated_access only: %i[start callback]

  def start
    provider = available_provider!
    resume_session if params[:sudo] == "1"
    verifier = SecureRandom.urlsafe_base64(64, false)
    state = SecureRandom.urlsafe_base64(32, false)
    nonce = SecureRandom.urlsafe_base64(32, false)
    sudo_mode = params[:sudo] == "1" && Current.user.present?
    session[:sign_in_provider] = {
      "key" => provider.provider_key, "state" => state, "nonce" => nonce, "verifier" => verifier,
      "sudo_user_id" => (Current.user.id if sudo_mode)
    }
    location = SignInProviders.invoke(provider, :authorization_url, nil) {
      provider.authorization_url(redirect_uri: callback_url(provider.provider_key), state:, nonce:, code_challenge: pkce_challenge(verifier))
    }
    return redirect_failure(:authentication_failed) unless location

    redirect_to location, allow_other_host: true
  end

  def callback
    provider = available_provider!
    attempt = session.delete(:sign_in_provider) || {}
    return redirect_failure(:invalid_state) unless attempt["key"] == provider.provider_key &&
      ActiveSupport::SecurityUtils.secure_compare(attempt["state"].to_s, params[:state].to_s)

    identity = SignInProviders.invoke(provider, :authenticate_callback, nil) do
      provider.authenticate_callback(code: params.require(:code), redirect_uri: callback_url(provider.provider_key), nonce: attempt["nonce"], code_verifier: attempt["verifier"])
    end
    return redirect_failure(:authentication_failed) unless identity

    result = SignInIdentityResolver.resolve(identity)
    return redirect_failure(result.error) unless result.user

    if attempt["sudo_user_id"]
      resume_session
      return redirect_failure(:identity_mismatch) unless Current.user&.id == attempt["sudo_user_id"] && result.user.id == attempt["sudo_user_id"]

      confirm_identity
      return redirect_to(account_profile_path, status: :see_other)
    end

    start_new_session_for(result.user)
    redirect_to after_authentication_url
  rescue ActionController::ParameterMissing
    redirect_failure(:authentication_failed)
  end

  private

  def available_provider!
    SignInProviders.find(params[:provider]) || raise(ActionController::RoutingError, "Not Found")
  end

  def callback_url(key) = sign_in_provider_callback_url(provider: key)
  def pkce_challenge(verifier) = Base64.urlsafe_encode64(Digest::SHA256.digest(verifier), padding: false)
  def redirect_failure(code) = redirect_to(new_session_path(auth_error: code), status: :see_other)
end
