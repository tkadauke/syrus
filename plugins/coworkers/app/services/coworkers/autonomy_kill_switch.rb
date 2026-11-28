module Coworkers
  class AutonomyKillSwitch
    def self.call(coworker:, actor:)
      new(coworker:, actor:).call
    end

    def initialize(coworker:, actor:)
      @coworker = coworker
      @actor = actor
    end

    def call
      rules = coworker.permission_rules.rules.where(policy: "allow").select do |rule|
        Coworkers::JobAutonomy::CAPABILITIES.value?(rule.capability.to_s.sub(/@v\d+\z/, ""))
      end
      Syrus::Host::PermissionRules.transaction { rules.each { |rule| rule.revoke!(actor:) } }
      Permissions::CoworkerAudit.record!("coworker_job_autonomy_disabled", owner: actor, coworker:, revoked_rule_ids: rules.map(&:id))
      rules.length
    end

    private

    attr_reader :coworker, :actor
  end
end
