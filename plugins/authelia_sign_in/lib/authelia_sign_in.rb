module AutheliaSignIn
  extend Syrus::Host::PluginApi

  syrus_plugin "authelia_sign_in" do
    requires_syrus nil
    experimental false
    display_name "Authelia sign-in"
    description "Lets existing Syrus users sign in through an Authelia OpenID Connect provider."
    homepage "https://www.authelia.com/integration/openid-connect/introduction/"
    author "Thomas Kadauke"
    category "connectivity"
    icon_url "/plugin-icons/authelia_sign_in.svg"
    default_enabled true
    disableable true
    provides sign_in_provider: "AutheliaSignIn::Provider"
  end
end
