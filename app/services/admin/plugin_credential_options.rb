module Admin
  # Non-secret credential metadata an operator may pick for a plugin `credential`
  # config entry. Core never reads credential records: the answer comes from
  # whichever enabled plugin provides the ecosystem `list_credentials`
  # capability, and is empty when none does.
  module PluginCredentialOptions
    module_function

    def for(user:, credential_type: nil)
      return [] if user.nil?

      context = Syrus::Plugin::Context::CredentialListContext.new(user: user, credential_type: credential_type.presence&.to_s)
      Array(Syrus::Plugin::Dispatch.call(:ecosystem, :list_credentials, context))
        .flatten
        .select { |option| option.is_a?(Hash) }
        .map { |option| option.symbolize_keys.slice(:id, :name, :credential_type, :scope, :description) }
    end
  end
end
