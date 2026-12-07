module Syrus
  module Plugin
    # External authentication protocol adapter. The host owns routes, state,
    # identity linking, users, and browser sessions; providers only construct
    # redirects and return verified identities.
    module SignInProvider
      Identity = Data.define(:provider, :subject, :email, :email_verified, :name, :groups)

      def self.included(base) = base.extend(ClassMethods)

      module ClassMethods
        def provider_key = raise NotImplementedError
        def display_name = raise NotImplementedError
        def available? = raise NotImplementedError
        def authorization_url(redirect_uri:, state:, nonce:, code_challenge:) = raise NotImplementedError
        def authenticate_callback(code:, redirect_uri:, nonce:, code_verifier:) = raise NotImplementedError
      end
    end
  end
end
