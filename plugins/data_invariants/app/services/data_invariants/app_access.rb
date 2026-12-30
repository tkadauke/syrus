module DataInvariants
  class AppAccess
    attr_reader :views, :actions, :context

    def initialize(user)
      @user = user
      @views = ViewPolicy.new(user)
      @context = Syrus::Host::ToolContext.new(surface: user&.admin? ? :admin : :api, role: nil, user: user)
      @actions = ActionPolicy.new(context)
    end

    def available?
      views.allowed?("rules") || views.allowed?("checks") || views.allowed?("violations") || actions.discoverable_actions.excluding("acknowledge").any?
    end

    def targets
      return Target.all if @user.admin?

      Target.where(id: views.rules.select(:target_id)).or(
        Target.where(id: ActionGrant.where(user_id: @user.id, action: ActionGrant::ACTIONS.excluding("acknowledge")).select(:target_id))
      )
    end

    def targets? = @user.admin? || targets.exists?

    def permissions(target)
      return ActionGrant::ACTIONS if @user.admin?

      target.action_grants.where(user_id: @user.id, action: ActionGrant::ACTIONS).pluck(:action)
    end

    def accessible?(path)
      return false unless available?

      resource, id, child, version = path.delete_prefix("/data_invariants").split("/").drop(1)
      return true unless resource
      return false if id && !id.match?(/\A[1-9]\d*\z/)

      scope = { "targets" => -> { targets }, "rules" => -> { views.rules }, "checks" => -> { views.checks },
        "violations" => -> { views.violations } }.fetch(resource).call
      return resource == "targets" ? targets? : views.allowed?(resource) unless id
      return scope.exists?(id: id) unless child

      version.match?(/\A[1-9]\d*\z/) && scope.find_by(id: id)&.versions&.exists?(id: version)
    end
  end
end
