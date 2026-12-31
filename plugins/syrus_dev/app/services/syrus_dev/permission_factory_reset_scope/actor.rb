module SyrusDev
  class PermissionFactoryResetScope::Actor < PermissionFactoryResetScope
    def self.targets(query)
      agents = Syrus::Host::PluginRegistry.providers_for("syrus_dev:permission_reset_actors").flat_map do |provider|
        Syrus::Host::PerformanceLogging.plugin_call(extension_point: "syrus_dev:permission_reset_actors", provider:, operation: :permission_reset_actors) do
          provider.permission_reset_actors(query:, limit: TARGET_LIMIT)
        end
      end
      humans = PermissionFactoryResetScope::User.targets(query) { |user| user.to_global_id.to_s }
      (agents + humans).first(TARGET_LIMIT)
    end

    def actor = @actor ||= GlobalID::Locator.locate(id) || raise(ActiveRecord::RecordNotFound)

    def users
      owner_id = actor.try(:owner_user_id) || actor.try(:user_id) || actor.id
      Syrus::Host::UserRecord.where(id: owner_id)
    end

    def rules
      Syrus::Host::PermissionRule.where(owner_user_id: users.select(:id), subject_selector_type: "agent", subject_selector_id: actor.id.to_s)
    end

    def leases
      Syrus::Host::PermissionLease.where(owner_user_id: users.select(:id), subject_selector_type: "agent", subject_selector_id: actor.id.to_s)
    end

    def requests = Syrus::Host::ChatPendingActionRecord.where(request_kind: "authorization_request", subject: actor)
  end
end
