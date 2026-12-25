module Monitors
  module Investigations
    # The one fix an investigation proposes (DOC-49 section 10 step 5). Each
    # kind validates its own shape when the investigation reports and carries
    # out its own acceptance, so the operator's accept is one polymorphic call.
    # An investigation never makes a fix itself; accepting is what does.
    module Proposals
      class Base
        # The stored proposal, or the refusals, for what the investigation sent.
        def self.parse(_raw, incident:) = raise(NotImplementedError)

        # Carries the proposal out as `actor`. A Result whose value is what to
        # record about it (`filed_job_id`, facts).
        def self.accept(_investigation, _proposal, actor:, rules:) = raise(NotImplementedError)

        # Whether the monitor's `file_automatically` handling may carry this
        # kind out without an accept step.
        def self.files_automatically? = false

        def self.text(raw, key, max:)
          value = raw[key]
          value.is_a?(String) && !value.strip.empty? && value.strip.length <= max ? value.strip : nil
        end
      end

      class FixJob < Base
        KIND = "fix_job".freeze
        TITLE_MAX = 120
        DESCRIPTION_MAX = 20_000

        def self.files_automatically? = true

        def self.parse(raw, incident:)
          title = text(raw, "title", max: TITLE_MAX)
          description = text(raw, "description", max: DESCRIPTION_MAX)
          refusals = []
          refusals << Refusal.new(:proposal_field_invalid, path: [ "proposal", "title" ], field: "title") unless title
          refusals << Refusal.new(:proposal_field_invalid, path: [ "proposal", "description" ], field: "description") unless description
          refusals.empty? ? Result.ok({ "kind" => KIND, "title" => title, "description" => description }) : Result.refused(refusals)
        end

        # Files the drafted description on the repository linked to the target.
        def self.accept(investigation, proposal, actor:, rules:)
          repository = investigation.monitor.target.repository
          return Result.refused(Refusal.new(:target_repository_missing)) unless repository&.user

          created = Syrus::Host::DirectJobCreator.new(user: repository.user).call(
            repository: repository, prompt_text: proposal.fetch("description"), title: proposal.fetch("title")
          )
          return Result.refused(Refusal.new(:fix_job_not_created)) unless created.success?

          Result.ok({ filed_job_id: created.job.id })
        end
      end

      class MonitorChange < Base
        KIND = "monitor_change".freeze

        def self.parse(raw, incident:)
          definition = raw["definition"]
          settings = raw["settings"]
          refusals = []
          refusals << Refusal.new(:proposal_field_invalid, path: [ "proposal", "definition" ], field: "definition") unless definition.nil? || definition.is_a?(Hash)
          refusals << Refusal.new(:proposal_field_invalid, path: [ "proposal", "settings" ], field: "settings") unless settings.nil? || settings.is_a?(Hash)
          reason = text(raw, "reason", max: 2_000)
          refusals << Refusal.new(:proposal_field_invalid, path: [ "proposal", "reason" ], field: "reason") unless reason
          refusals << Refusal.new(:monitor_change_empty, path: [ "proposal" ]) if refusals.empty? && definition.blank? && settings.blank?
          return Result.refused(refusals) if refusals.any?

          Result.ok({ "kind" => KIND, "definition" => definition, "settings" => settings.to_h, "reason" => reason }.compact)
        end

        # Saves the change through the rule service, which holds a change that
        # loosens a check for approval and refuses one that has no dry run.
        def self.accept(investigation, proposal, actor:, rules:)
          result = rules.update_monitor(
            investigation.monitor, definition: proposal["definition"], settings: proposal["settings"].to_h, actor: actor
          )
          return Result.refused(result.refusals) unless result.ok?

          Result.ok({ held_for_approval: result.value.held_for_approval?, version_number: result.value.version&.number })
        end
      end

      class Rollback < Base
        KIND = "rollback".freeze

        def self.parse(raw, incident:)
          deploy_id = raw["deploy_event_id"]
          reason = text(raw, "reason", max: 2_000)
          refusals = []
          deploy = deploy_id.is_a?(Integer) ? DeployEvent.find_by(id: deploy_id, target_id: incident.monitor.target_id) : nil
          refusals << Refusal.new(:rollback_deploy_unknown, path: [ "proposal", "deploy_event_id" ]) unless deploy
          refusals << Refusal.new(:proposal_field_invalid, path: [ "proposal", "reason" ], field: "reason") unless reason
          return Result.refused(refusals) if refusals.any?

          Result.ok({ "kind" => KIND, "deploy_event_id" => deploy.id, "old_revision" => deploy.old_revision, "new_revision" => deploy.new_revision, "reason" => reason })
        end

        # Syrus does not roll back: accepting records the decision and tells
        # the operator, who performs it.
        def self.accept(investigation, _proposal, actor:, rules:)
          Alerts.rollback_accepted(investigation)
          Result.ok({})
        end
      end

      ALL = [ FixJob, MonitorChange, Rollback ].index_by { |kind| kind::KIND }.freeze

      def self.kinds = ALL.keys
      def self.fetch(kind) = ALL[kind.to_s]

      # The stored proposal for what an investigation sent, or the refusals.
      def self.parse(raw, incident:)
        return Result.refused(Refusal.new(:proposal_not_object, path: [ "proposal" ])) unless raw.is_a?(Hash)

        raw = raw.deep_stringify_keys
        handler = fetch(raw["kind"])
        return Result.refused(Refusal.new(:proposal_kind_unknown, path: [ "proposal", "kind" ], kind: raw["kind"].to_s, allowed: kinds)) unless handler

        handler.parse(raw, incident: incident)
      end
    end
  end
end
