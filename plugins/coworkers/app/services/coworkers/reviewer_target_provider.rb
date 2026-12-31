class Coworkers::ReviewerTargetProvider
  include Syrus::Host::ReviewerTargetProvider

  def self.target_type = "coworker"

  def self.options(user:, repository: nil)
    eligible_scope(user: user, repository: repository).order(:name, :id).map do |coworker|
      { type: target_type, reference: coworker.id.to_s, display: display(coworker) }
    end
  end

  def self.resolve(reference:, owner:, repository:)
    coworker = eligible_scope(user: owner, repository: repository).find(Integer(reference))
    { type: target_type, reference: coworker.id.to_s, display: display(coworker), record: coworker }
  rescue ArgumentError, TypeError
    raise ActiveRecord::RecordNotFound, "coworker reviewer reference is invalid"
  end

  def self.eligible_scope(user:, repository:)
    scope = Coworkers::Coworker.where(owner_user: user, state: "active")
    return scope if repository.nil?

    # Authority lives in permission rules, not the legacy grant rows.
    eligible_ids = scope.select do |coworker|
      entries = coworker.permission_rules.entries
      allowed = Coworkers::GrantCatalog.allowed_capabilities(entries)
      scopes = entries.to_h { |entry| [ entry[:capability], entry[:scope] ] }
      allowed.include?("code.read") && Array(scopes["code.read"]).map(&:to_i).include?(repository.id)
    end.map(&:id)
    scope.where(id: eligible_ids)
  end

  def self.display(coworker)
    { "name" => coworker.name, "handle" => coworker.handle, "role_summary" => coworker.role_summary.to_s }
  end

  private_class_method :eligible_scope, :display
end
