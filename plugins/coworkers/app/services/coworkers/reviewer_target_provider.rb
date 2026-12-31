class Coworkers::ReviewerTargetProvider
  include Syrus::Host::ReviewerTargetProvider

  def self.target_type = "coworker"

  def self.options(user:, repository: nil)
    candidates = Coworkers::Coworker.where(owner_user: user, state: "active").order(:name, :id).to_a
    rules = repository.nil? ? {} : active_rules_by_coworker(user, candidates)
    candidates.select { |coworker| authorized?(coworker, repository, rules[coworker.id]) }.map do |coworker|
      { type: target_type, reference: coworker.id.to_s, display: display(coworker) }
    end
  end

  def self.resolve(reference:, owner:, repository:)
    # One coworker is loaded and checked, so resolving a pinned reviewer does
    # not read every coworker's rules.
    coworker = Coworkers::Coworker.where(owner_user: owner, state: "active").find(Integer(reference))
    raise ActiveRecord::RecordNotFound, "coworker is not authorized for this repository" unless authorized?(coworker, repository, nil)

    { type: target_type, reference: coworker.id.to_s, display: display(coworker), record: coworker }
  rescue ArgumentError, TypeError
    raise ActiveRecord::RecordNotFound, "coworker reviewer reference is invalid"
  end

  # Authority lives in permission rules, not the legacy grant rows.
  def self.authorized?(coworker, repository, preloaded)
    return true if repository.nil?

    permission_rules = Coworkers::PermissionRules.new(coworker, preloaded_rules: preloaded)
    entries = permission_rules.entries
    allowed = Coworkers::GrantCatalog.allowed_capabilities(entries)
    scope = entries.find { |entry| entry[:capability] == "code.read" }&.fetch(:scope, nil)
    allowed.include?("code.read") && Array(scope).map(&:to_i).include?(repository.id)
  end

  def self.active_rules_by_coworker(user, coworkers)
    Syrus::Host::PermissionRules.active
      .where(owner_user: user, subject_selector_type: "agent", subject_selector_id: coworkers.map { |c| c.id.to_s })
      .group_by { |rule| rule.subject_selector_id.to_i }
      .tap { |grouped| coworkers.each { |c| grouped[c.id] ||= [] } }
  end

  def self.display(coworker)
    { "name" => coworker.name, "handle" => coworker.handle, "role_summary" => coworker.role_summary.to_s }
  end

  private_class_method :authorized?, :active_rules_by_coworker, :display
end
