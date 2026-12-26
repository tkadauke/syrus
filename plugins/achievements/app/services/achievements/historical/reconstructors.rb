module Achievements
  module Historical
    # One reconstructor per founding definition. Each applies the exact
    # criteria of its live evaluator to retained records and returns the single
    # qualifying record, never "any record after the threshold". When the
    # retained records cannot prove an attribution it returns a Skip instead of
    # guessing.
    module Reconstructors
      class Base
        def self.key = @key
        def self.key!(value) = @key = value

        def call(context) = raise(NotImplementedError)

        private

        def subject(kind, id) = Subject.new(kind:, id:)

        def claim(context_key, user_id: nil, subject:, evidence:, at:)
          Claim.new(definition_key: context_key, user_id:, subject:, evidence:, qualified_at: at)
        end

        def single(claim_or_nil, seeds: [], skips: [], marks: [])
          Result.new(claims: Array(claim_or_nil), seeds:, skips:, marks:)
        end

        def skip(reason, detail = {}) = Skip.new(definition_key: self.class.key, reason:, detail:)
      end

      class Genesis < Base
        key! "honor.genesis"
        def call(_context)
          job = ::Job.order(:created_at, :id).first
          return Result.empty unless job

          single(claim(self.class.key, subject: subject(:job, job.id), at: job.created_at,
            evidence: { "event" => "job.created", "kind" => job.kind.to_s }))
        end
      end

      class ExactJobNumber < Base
        def call(_context)
          job = ::Job.find_by(id: self.class::NUMBER)
          return Result.empty unless job

          single(claim(self.class.key, subject: subject(:job, job.id), at: job.created_at,
            evidence: { "event" => "job.created", "kind" => job.kind.to_s }))
        end
      end
      class Centuria < ExactJobNumber; key! "honor.centuria"; NUMBER = 100; end
      class Mille < ExactJobNumber; key! "honor.mille"; NUMBER = 1_000; end
      class DecemMilia < ExactJobNumber; key! "honor.decem_milia"; NUMBER = 10_000; end

      class ResMagnae < Base
        key! "honor.res_magnae"
        THRESHOLD = 100
        def call(_context)
          epics = ::Epic.order(:created_at, :id).limit(THRESHOLD).pluck(:id, :created_at, :origin)
          return Result.empty if epics.empty?

          seed = Seed.new(key: "epics_created", owner_key: "instance",
            event_keys: epics.map { |id, *| "epic.created:#{id}" }, threshold: THRESHOLD)
          return single(nil, seeds: [ seed ]) if epics.size < THRESHOLD

          id, at, origin = epics.last
          single(claim(self.class.key, subject: subject(:epic, id), at:, evidence: { "event" => "epic.created", "origin" => origin.to_s }),
            seeds: [ seed ])
        end
      end

      class OmnibusHoris < Base
        key! "honor.omnibus_horis"
        def call(context)
          zone = Rails.configuration.x.server_time_zone.name
          hours = {}
          qualifying = nil
          context.landed_closed_jobs.each do |job|
            hour = job.closed_at.in_time_zone(zone).hour
            next if hours.key?(hour)

            hours[hour] = job
            if hours.size == 24
              qualifying = job
              break
            end
          end
          seed = Seed.new(key: "landing_hours", owner_key: "instance", event_keys: hours.keys.map(&:to_s), threshold: 24)
          return single(nil, seeds: [ seed ]) if hours.empty? || qualifying.nil?

          single(claim(self.class.key, subject: subject(:job, qualifying.id), at: qualifying.closed_at,
            evidence: { "event" => "job.closed", "closure_reason" => qualifying.closure_reason.to_s, "kind" => qualifying.kind.to_s }),
            seeds: [ seed ])
        end
      end

      class SineManu < Base
        key! "honor.sine_manu"
        def call(context)
          job = context.successful_closed_jobs.find { |candidate| candidate.kind.to_s == "cron" }
          return Result.empty unless job

          single(claim(self.class.key, subject: subject(:job, job.id), at: job.closed_at,
            evidence: { "event" => "job.closed", "closure_reason" => job.closure_reason.to_s, "kind" => "cron" }))
        end
      end

      class NullaPetitio < Base
        key! "honor.nulla_petitio"
        def call(context)
          job = context.successful_closed_jobs.find { |candidate| candidate.pr_number.blank? && candidate.external_pr_number.blank? }
          return Result.empty unless job

          single(claim(self.class.key, subject: subject(:job, job.id), at: job.closed_at,
            evidence: { "event" => "job.closed", "closure_reason" => job.closure_reason.to_s, "kind" => job.kind.to_s }))
        end
      end

      class SociiAdmissi < Base
        key! "honor.socii_admissi"
        # Plugin records keep no enablement timestamp, so the Honor is proven
        # but its original time is not: it is stamped with the time Syrus
        # recognized it, and the evidence says so.
        def call(_context)
          return Result.empty unless external_plugin_ever_enabled?

          single(claim(self.class.key, subject: subject(:installation, 1), at: nil,
            evidence: { "event" => "plugin.enabled", "timestamp" => "materialized" }))
        end

        private

        def external_plugin_ever_enabled?
          names = ::PluginRecord.where(ever_enabled: true).pluck(:name)
          Syrus::PluginRegistry.all_plugins.any? { |manifest| manifest.external && names.include?(manifest.name) }
        end
      end

      class EpicWithChildren < Base
        THRESHOLD = 10

        private

        # Done epics with at least ten Jobs, oldest completion first. `clean`
        # additionally requires that no child Job has a failed Workflow.
        def qualifying_epics(clean:, origin: nil)
          scope = ::Epic.where(state: "done")
          scope = scope.where(origin:) if origin
          rows = scope.pluck(:id, :user_id, :done_at, :created_at)
          return [] if rows.empty?

          ids = rows.map(&:first)
          counts = ::Job.where(epic_id: ids).group(:epic_id).count
          failed = clean ? ::Workflow.joins(:job).where(state: "failed", jobs: { epic_id: ids }).distinct.pluck("jobs.epic_id").to_set : Set.new
          rows.select { |id, *| counts[id].to_i >= THRESHOLD && !failed.include?(id) }
            .sort_by { |id, _user, done_at, created_at| [ done_at || created_at || Time.at(0), id ] }
            .map { |id, user_id, done_at, _created| { id:, user_id:, done_at: } }
        end
      end

      class SineMacula < EpicWithChildren
        key! "honor.sine_macula"
        def call(_context)
          epic = qualifying_epics(clean: true).first
          return Result.empty unless epic

          single(claim(self.class.key, subject: subject(:epic, epic[:id]), at: epic[:done_at], evidence: { "event" => "epic.upserted", "state" => "done" }))
        end
      end

      class Architectus < EpicWithChildren
        key! "honor.architectus"
        def call(context)
          first_per_user = qualifying_epics(clean: false, origin: EventAdapters::EpicUpserted::CREDITED_ORIGIN)
            .select { |epic| context.credit?(epic[:user_id]) }.uniq { |epic| epic[:user_id] }
          claims = first_per_user.map do |epic|
            claim(self.class.key, user_id: epic[:user_id], subject: subject(:epic, epic[:id]), at: epic[:done_at],
              evidence: { "event" => "epic.upserted", "state" => "done" })
          end
          Result.new(claims:, seeds: [], skips: [], marks: [])
        end
      end

      class Initium < Base
        key! "honor.initium"
        def call(context)
          claims = context.successful_closed_jobs
            .select { |job| job.kind.to_s == "direct" && job.origin.to_s == EventAdapters::JobClosed::CREDITED_ORIGIN && context.credit?(job.user_id) }
            .uniq(&:user_id).map do |job|
              claim(self.class.key, user_id: job.user_id, subject: subject(:job, job.id), at: job.closed_at,
                evidence: { "event" => "job.closed", "closure_reason" => job.closure_reason.to_s, "kind" => "direct" })
            end
          Result.new(claims:, seeds: [], skips: [], marks: [])
        end
      end

      # The author of feedback is recorded only by the live job.feedback_created
      # event; the Workflow, Job, and chat records keep the Job owner, not the
      # person who wrote the feedback, so the author cannot be proven.
      class CaveatInventum < Base
        key! "honor.caveat_inventum"
        def call(context)
          candidates = ::Workflow.where(trigger_kind: ::Workflow::TriggerKind.feedback_values, state: "succeeded",
            job_id: context.successful_closed_jobs.map(&:id)).count
          return Result.empty if candidates.zero?

          Result.new(claims: [], seeds: [], marks: [],
            skips: [ skip("feedback_author_not_retained", { "candidate_feedback_workflows" => candidates }) ])
        end
      end

      # Only an operator-sourced reopen of a Job that had closed unsuccessfully,
      # with the actor recorded on the transition, proves a recovery. Retry
      # requesters are never stored, so retries cannot be credited.
      class PostFataResurgo < Base
        key! "honor.post_fata_resurgo"
        def call(context)
          reopens = ::StateTransition.where(subject_type: "Job", event_name: "reopen", source: "operator").where.not(user_id: nil)
            .order(:created_at, :id).to_a
          skips = []
          claims = {}
          marks = []
          closings = ::StateTransition.where(subject_type: "Job", to_state: "closed", subject_id: reopens.map(&:subject_id).uniq)
            .order(:created_at, :id).to_a.group_by(&:subject_id)
          reopens.each do |reopen|
            next unless context.credit?(reopen.user_id)
            next unless failed_before?(reopen, closings[reopen.subject_id] || [])

            owner = "user:#{reopen.user_id}"
            marks << [ "reopened_job", owner, reopen.subject_id.to_s ]
            landing = context.closed_job_index[reopen.subject_id]
            next unless landing && landing.closed_at > reopen.created_at

            existing = claims[reopen.user_id]
            next if existing && existing.qualified_at <= landing.closed_at

            claims[reopen.user_id] = claim(self.class.key, user_id: reopen.user_id, subject: subject(:job, landing.id), at: landing.closed_at,
              evidence: { "event" => "job.closed", "closure_reason" => landing.closure_reason.to_s, "kind" => landing.kind.to_s })
          end
          skips << skip("retry_requester_not_retained", {}) if claims.empty? && ::Workflow.where(trigger_kind: "retry", state: "succeeded").exists?
          Result.new(claims: claims.values, seeds: [], skips:, marks:)
        end

        private

        def failed_before?(reopen, closings)
          closing = closings.select { |row| row.created_at <= reopen.created_at }.last
          reason = closing&.metadata.to_h["closure_reason"]
          reason.present? && !::Job::SUCCESSFUL_CLOSURE_REASONS.include?(::Job::ClosureReason.normalize(reason))
        end
      end

      class Ianitor < Base
        key! "honor.ianitor"
        THRESHOLD = 100
        def call(context)
          approvals = ::JobApproval.pluck(:job_id, :user_id, :approved_at).group_by(&:first)
          marks = approvals.flat_map { |job_id, rows| rows.map { |_, user_id, _| [ "approval", "user:#{user_id}", job_id.to_s ] } }
          # A Job approved by more than one person has no single credited owner,
          # exactly as in live evaluation.
          sole = approvals.select { |_, rows| rows.map { |row| row[1] }.uniq.one? }
          per_owner = Hash.new { |hash, key| hash[key] = [] }
          context.successful_closed_jobs.each do |job|
            rows = sole[job.id]
            next unless rows

            _, user_id, approved_at = rows.first
            next unless context.credit?(user_id) && job.closed_at >= approved_at

            per_owner[user_id] << job
          end
          claims = []
          seeds = []
          per_owner.each do |user_id, jobs|
            seeds << Seed.new(key: "approved_landings", owner_key: "user:#{user_id}", event_keys: jobs.first(THRESHOLD).map { |job| job.id.to_s }, threshold: THRESHOLD)
            next if jobs.size < THRESHOLD

            job = jobs[THRESHOLD - 1]
            claims << claim(self.class.key, user_id:, subject: subject(:job, job.id), at: job.closed_at,
              evidence: { "event" => "job.closed", "closure_reason" => job.closure_reason.to_s, "kind" => job.kind.to_s })
          end
          Result.new(claims:, seeds:, skips: [], marks:)
        end
      end

      class ImperiumAutomatum < Base
        key! "honor.imperium_automatum"
        THRESHOLD = 100

        # Read through a plugin-local view of the scheduled-tasks table: this
        # plugin never references another plugin's classes.
        class TaskRow < ApplicationRecord
          self.table_name = "scheduled_tasks"
          self.inheritance_column = nil
        end

        def call(context)
          return Result.empty unless TaskRow.table_exists?

          owners = TaskRow.where(kind: "cron", system_key: nil).pluck(:id, :user_id).to_h
          marks = owners.select { |_, user_id| context.credit?(user_id) }.map { |id, user_id| [ "recurring_task", "user:#{user_id}", id.to_s ] }
          per_owner = Hash.new { |hash, key| hash[key] = [] }
          context.successful_closed_jobs.each do |job|
            user_id = owners[job.scheduled_task_id]
            per_owner[user_id] << job if user_id && context.credit?(user_id)
          end
          claims = []
          seeds = []
          per_owner.each do |user_id, jobs|
            seeds << Seed.new(key: "recurring_successes", owner_key: "user:#{user_id}", event_keys: jobs.first(THRESHOLD).map { |job| job.id.to_s }, threshold: THRESHOLD)
            next if jobs.size < THRESHOLD

            job = jobs[THRESHOLD - 1]
            claims << claim(self.class.key, user_id:, subject: subject(:job, job.id), at: job.closed_at,
              evidence: { "event" => "job.closed", "closure_reason" => job.closure_reason.to_s, "kind" => job.kind.to_s })
          end
          Result.new(claims:, seeds:, skips: [], marks:)
        end
      end

      ALL = [ Genesis, Centuria, Mille, DecemMilia, ResMagnae, OmnibusHoris, SineManu, NullaPetitio, SociiAdmissi,
              SineMacula, Initium, CaveatInventum, Architectus, PostFataResurgo, Ianitor, ImperiumAutomatum ].freeze

      def self.for(key) = ALL.find { |klass| klass.key == key }&.new
    end
  end
end
