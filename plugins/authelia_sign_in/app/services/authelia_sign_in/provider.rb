module AutheliaSignIn
  class Provider
    include Syrus::Host::SignInProvider

    SCOPES = %w[openid profile email groups].freeze

    class << self
      def provider_key = "authelia"
      def display_name = "Authelia"
      def available? = issuer.present? && client_id.present? && client_secret.present?

      def authorization_url(redirect_uri:, state:, nonce:, code_challenge:)
        client(redirect_uri).authorization_uri(
          scope: SCOPES, state:, nonce:, code_challenge:, code_challenge_method: "S256"
        ).to_s
      end

      def authenticate_callback(code:, redirect_uri:, nonce:, code_verifier:)
        configuration = discovery
        oidc_client = client(redirect_uri, configuration:)
        oidc_client.authorization_code = code
        token = oidc_client.access_token!(:basic, code_verifier:)
        claims = OpenIDConnect::ResponseObject::IdToken.decode(token.id_token, configuration)
        claims.verify!(issuer:, client_id:, nonce:)
        attributes = claims.raw_attributes.with_indifferent_access
        Syrus::Host::SignInProvider::Identity.new(
          provider: provider_key, subject: claims.sub, email: attributes[:email],
          email_verified: ActiveModel::Type::Boolean.new.cast(attributes[:email_verified]),
          name: attributes[:name] || attributes[:preferred_username], groups: Array(attributes[:groups])
        )
      end

      private

      def issuer = ENV["OIDC_ISSUER"].to_s.delete_suffix("/")
      def client_id = ENV["OIDC_CLIENT_ID"].to_s
      def client_secret = ENV["OIDC_CLIENT_SECRET"].to_s
      def discovery = OpenIDConnect::Discovery::Provider::Config.discover!(issuer)

      def client(redirect_uri, configuration: discovery)
        OpenIDConnect::Client.new(
          identifier: client_id, secret: client_secret, redirect_uri:,
          authorization_endpoint: configuration.authorization_endpoint,
          token_endpoint: configuration.token_endpoint,
          userinfo_endpoint: configuration.userinfo_endpoint
        )
      end
    end
  end
end
