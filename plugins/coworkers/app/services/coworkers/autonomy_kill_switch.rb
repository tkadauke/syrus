module Coworkers
  class AutonomyKillSwitch
    def self.call(coworker:, actor:)
      new(coworker:, actor:).call
    end

    def initialize(coworker:, actor:)
      @coworker = coworker
      @actor = actor
    end

    def self.rules(coworker)
      rules_for(coworker.owner_user, [ coworker.id ])
    end

    def self.candidates(owner)
      grants = Syrus::Host::PermissionRules.where(owner_user: owner, subject_selector_type: "agent", policy: "allow").active
      families = JobAutonomy::CAPABILITIES.values.uniq
      predicate = families.map { "capability LIKE ?" }.join(" OR ")
      grants.where(capability: families).or(grants.where(predicate, *families.map { |name| "#{name}@v%" }))
    end

    def self.rules_for(owner, ids)
      candidates(owner).where(subject_selector_id: ids.map(&:to_s)).order(:id).select do |rule|
        Coworkers::JobAutonomy::CAPABILITIES.value?(rule.capability.to_s.sub(/@v\d+\z/, ""))
      end
    end

    def call
      rules = self.class.rules(coworker)
      Syrus::Host::PermissionRules.transaction { rules.each { |rule| rule.revoke!(actor:) } }
      Permissions::CoworkerAudit.record!("coworker_job_autonomy_disabled", owner: actor, coworker:, revoked_rule_ids: rules.map(&:id))
      rules.length
    end

    private

    attr_reader :coworker, :actor
  end
end
