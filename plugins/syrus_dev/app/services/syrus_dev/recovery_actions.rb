module SyrusDev
  class RecoveryActions
    KEY = "recovery"

    def self.discover(context)
      SyrusDev.enabled? && context.user.admin? ? { "reset_permission_factory" => true } : {}
    end

    def self.lookup(*) = []
  end
end
