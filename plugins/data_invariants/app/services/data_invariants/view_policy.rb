module DataInvariants
  # Shared resource boundary for the app and MCP. An invocation approval
  # never expands the operator's underlying access to a rule.
  class ViewPolicy
    def initialize(user)
      @user = user
    end

    def allowed?(resource)
      return false unless DataInvariants.enabled? && @user&.persisted? && ViewGrant::RESOURCES.include?(resource)

      @user.admin? || grants(resource).exists?
    end

    def rules = accessible_rules("rules")
    def checks = Check.where(rule_id: accessible_rules("checks"))
    def violations = Violation.where(rule_id: accessible_rules("violations"))

    def job_links
      return JobLink.none unless allowed?("job_links")

      episodes = Violation.where(rule_id: accessible_rules("job_links"))
      JobLink.where(violation_id: episodes, job_id: Syrus::Host::Jobs.visible_to(@user).reselect(:id))
    end

    private

    def grants(resource) = ViewGrant.where(user_id: @user.id, resource: resource)

    def accessible_rules(resource)
      return Rule.none unless allowed?(resource)
      return Rule.all if @user.admin?

      Rule.where(id: grants(resource).select(:rule_id))
    end
  end
end
