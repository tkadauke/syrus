module AgentMemory
  # What used to be `User has_many :agent_memories, dependent: :destroy`,
  # injected onto the core model at boot.
  #
  # Installed with `always`, not `while_enabled`: disabling this plugin stops agents
  # reading and writing memories, it does not delete them, and they still have
  # to go when their owner does.
  module DataCleanup
    def self.install_into(scope)
      scope.effect("user memories") do
        Syrus::Host::DataCleanup.register("User", "agent_memory.entries") do |user|
          # Enabled providers purge through the durable operation. This local
          # fallback only covers uninstall/disable cleanup, where the provider
          # is intentionally absent from capability dispatch.
          next if Syrus::Host::Memory.purge_operation_recorded?(user:)

          AgentMemory::Entry.for_user(user).find_each(&:destroy!)
        end
      end
    end
  end
end
