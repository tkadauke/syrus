module SyrusDev
  class PermissionFactoryResetScope::User < PermissionFactoryResetScope
    def self.targets(query)
      rows = Syrus::Host::UserRecord.all.left_joins(:handle_record).order(:email_address)
      columns = %w[users.name users.first_name users.last_name users.email_address users.github_handle handles.handle]
      matching(rows, columns, query.delete_prefix("@").split).map do |user|
        { id: block_given? ? yield(user) : user.id.to_s, label: [ user.display_name, user.email_address ].uniq.join(" · ") }
      end
    end

    def user = @user ||= Syrus::Host::UserRecord.find(id)
    def users = Syrus::Host::UserRecord.where(id: user.id)
    def profile_users = users
    def rules = Syrus::Host::PermissionRule.where(owner_user_id: user.id)
    def leases = Syrus::Host::PermissionLease.where(owner_user_id: user.id)
    def requests = Syrus::Host::ChatPendingActionRecord.where(request_kind: "authorization_request", user_id: user.id)
  end
end
