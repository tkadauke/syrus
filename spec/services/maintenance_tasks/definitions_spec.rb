require "rails_helper"

RSpec.describe "maintenance task definitions" do
  describe MaintenanceTasks::Definitions::BareCloneRemoteScrub do
    let(:definition) { described_class.new }

    it "wraps the bare clone remote scrubber" do
      scrubber_result = RepositoryBareCloneRemoteScrubber::Result.new(
        processed: 3,
        scrubbed: 2,
        removed: 1,
        failed: 0,
        done: true
      )
      scrubber = instance_double(RepositoryBareCloneRemoteScrubber, credentialed_remote_count: 3, scrub_batch: scrubber_result)
      allow(RepositoryBareCloneRemoteScrubber).to receive(:new).and_return(scrubber)

      task = maintenance_task_for(definition)
      result = definition.perform_batch(task)

      expect(result).to have_attributes(done: true, processed: 3, failed: 0)
      expect(result.message).to include("rewrote 2")
      expect(result.message).to include("removed 1")
      expect(task.current_step_key).to eq("clone_configs")
      expect(scrubber).to have_received(:scrub_batch).with(limit: task.batch_size)
    end

    it "reports scrub failures as terminal maintenance task failures" do
      scrubber_result = RepositoryBareCloneRemoteScrubber::Result.new(
        processed: 1,
        scrubbed: 0,
        removed: 0,
        failed: 1,
        done: false
      )
      scrubber = instance_double(RepositoryBareCloneRemoteScrubber, credentialed_remote_count: 1, scrub_batch: scrubber_result)
      allow(RepositoryBareCloneRemoteScrubber).to receive(:new).and_return(scrubber)

      result = definition.perform_batch(maintenance_task_for(definition))

      expect(result).to have_attributes(done: true, processed: 1, failed: 1, level: "warning")
      expect(result.message).to include("failed to update")
    end
  end

  describe MaintenanceTasks::Definitions::GraderFanoutDetailsCompaction do
    let(:definition) { described_class.new }
    let(:workflow) { Factories.job.workflows.last }
    let(:entry) do
      { "name" => "rspec", "target_label" => "//:grade/rspec", "reason" => "changed", "required" => true,
        "capabilities" => { "os" => [ "linux" ] }, "target_fingerprints" => { "metadata" => { "source_file_count" => 10_000 } } }
    end

    it "drops per-target fingerprints from fan-out step details and leaves other steps alone" do
      fanout = workflow.steps.create!(kind: "grader_fanout", position: 10, details: {
        "grader_target_selections" => [ entry ], "target_health_skipped_targets" => [ entry ], "restarted_from_loop_id" => "loop"
      })
      grader = workflow.steps.create!(kind: "grader", position: 11, details: { "target_fingerprints" => { "kept" => true } })
      task = MaintenanceTask.new

      expect(definition.estimate_total_units).to eq(1)
      result = definition.perform_batch(task)

      expect(result).to have_attributes(done: true, processed: 1)
      details = fanout.reload.details
      expect(details["grader_target_selections"]).to eq([ entry.except("target_fingerprints") ])
      expect(details["target_health_skipped_targets"]).to eq([ entry.except("target_fingerprints") ])
      expect(details["restarted_from_loop_id"]).to eq("loop")
      expect(grader.reload.details).to eq("target_fingerprints" => { "kept" => true })
      expect(definition.estimate_total_units).to eq(0)
    end

    it "does not rescan historical step details after the one-off repair succeeded" do
      MaintenanceTask.create!(maintenance_task_for(definition).attributes.merge(
        "task_key" => "completed-grader-fanout-compaction",
        "state" => "succeeded"
      ))
      allow(Step).to receive(:unscoped).and_call_original

      expect(definition).not_to be_pending
      expect(Step).not_to have_received(:unscoped)
    end

    it "checks for matching legacy details without counting them during discovery" do
      candidates = instance_double(ActiveRecord::Relation, exists?: true)
      allow(definition).to receive(:candidates).and_return(candidates)

      expect(definition).to be_pending
      expect(candidates).to have_received(:exists?)
    end
  end

  describe MaintenanceTasks::Definitions::AgentsBackfill do
    let(:definition) { described_class.new }
    let(:user) { Factories.user }
    let(:repository) { Factories.repository(user: user) }

    it "does not recount historical records after the one-off backfill succeeded" do
      MaintenanceTask.create!(maintenance_task_for(definition).attributes.merge(
        "task_key" => "completed-agents-backfill",
        "state" => "succeeded"
      ))
      allow(Run).to receive(:left_outer_joins).and_call_original

      expect(definition).not_to be_pending
      expect(Run).not_to have_received(:left_outer_joins)
    end

    it "bulk creates missing Agent rows for runs" do
      job = Factories.job_with_run(user: user, repository: repository)
      run = job.runs.first
      Agent.where(resumable: run).delete_all
      task = maintenance_task_for(definition)

      result = definition.perform_batch(task)

      expect(result.processed).to eq(1)
      expect(result.message).to include("Run Agent")
      expect(Agent.find_by!(resumable: run)).to be_present
    end

    it "bulk attaches spawned processes to existing run and chat agents" do
      job = Factories.job_with_run(user: user, repository: repository)
      run = job.runs.first
      chat = ChatSession.create!(user: user, repository: repository, chat_provider: "codex")
      run_agent = Agent.find_or_create_for!(run)
      chat_agent = Agent.find_or_create_for!(chat)
      run_process = SpawnedProcess.create!(
        run: run,
        workflow: run.workflow,
        kind: "agent",
        command: "true",
        hostname: "worker-1",
        started_at: Time.current
      )
      chat_process = SpawnedProcess.create!(
        chat_session: chat,
        kind: "chat_prepare",
        command: "true",
        hostname: "worker-1",
        started_at: Time.current
      )
      SpawnedProcess.where(id: [ run_process.id, chat_process.id ]).update_all(agent_id: nil)
      task = maintenance_task_for(definition)

      result = definition.perform_batch(task)

      expect(result.processed).to eq(2)
      expect(result.message).to include("spawned process")
      expect(run_process.reload.agent).to eq(run_agent)
      expect(chat_process.reload.agent).to eq(chat_agent)
    end

    it "does not count orphaned spawned processes as attachable work" do
      SpawnedProcess.create!(
        run_id: 123_456_789,
        kind: "agent",
        command: "true",
        hostname: "worker-1",
        started_at: Time.current
      )

      expect(definition.estimate_total_units).to eq(0)
    end
  end

  describe MaintenanceTasks::Definitions::LandedCommitsBackfill do
    let(:definition) { described_class.new }
    let(:user) { Factories.user }
    let(:repository) { Factories.repository(user: user) }

    it "detects repositories with historical landed jobs missing LandedCommit rows" do
      Factories.job_record(
        user: user,
        repository: repository,
        state: "closed",
        issue_number: 100,
        pr_number: 101,
        landed_sha: "abc123"
      )

      expect(definition.estimate_total_units).to eq(1)
    end

    it "does not treat a matching sha on a different landable as a completed merge-train backfill" do
      epic = Factories.epic(user: user, repository: repository)
      job = Factories.job_record(
        user: user,
        repository: repository,
        state: "closed",
        issue_number: 104,
        pr_number: 105,
        landed_sha: "abc123"
      )
      train = MergeTrain.create!(
        repository: repository,
        epic: epic,
        base_branch: "main",
        integration_branch: "syrus/merge-train-epic-#{epic.id}-1",
        integration_sha: "abc123",
        state: "succeeded"
      )
      MergeTrainMember.create!(merge_train: train, job: job, position: 0)
      LandedCommit.create!(landable: job, sha: "abc123", kind: "implementation", position: 0)

      expect(definition.estimate_total_units).to eq(1)
    end

    it "processes one repository and checkpoints it" do
      Factories.job_record(
        user: user,
        repository: repository,
        state: "closed",
        issue_number: 102,
        pr_number: 103,
        landed_sha: "def456"
      )
      task = maintenance_task_for(definition)
      service_result = Jobs::LandedCommitsBackfill::Result.new(checked: 1, recorded: 1, commits_recorded: 2, skipped: 0, errors: 0)
      service = instance_double(Jobs::LandedCommitsBackfill, call: service_result)

      expect(Jobs::LandedCommitsBackfill).to receive(:new).with(repository: repository).and_return(service)

      result = definition.perform_batch(task)

      expect(result.processed).to eq(1)
      expect(result.failed).to eq(0)
      expect(task.checkpoint["processed_repository_ids"]).to include(repository.id)
    end

    it "records errored repositories as unresolved and fails completion instead of reporting success" do
      Factories.job_record(
        user: user,
        repository: repository,
        state: "closed",
        issue_number: 106,
        pr_number: 107,
        landed_sha: "ghi789"
      )
      task = maintenance_task_for(definition)
      service_result = Jobs::LandedCommitsBackfill::Result.new(
        checked: 1,
        recorded: 0,
        commits_recorded: 0,
        skipped: 0,
        errors: 1,
        failures: [
          {
            "repository_slug" => repository.slug,
            "landable_type" => "Job",
            "landable_id" => 123,
            "landable_slug" => "JOB-123",
            "exception_class" => "Octokit::NotFound",
            "message" => "pull request was deleted"
          }
        ]
      )
      service_retry_result = Jobs::LandedCommitsBackfill::Result.new(checked: 1, recorded: 1, commits_recorded: 1, skipped: 0, errors: 0)
      service = instance_double(Jobs::LandedCommitsBackfill, call: service_result)
      retry_service = instance_double(Jobs::LandedCommitsBackfill, call: service_retry_result)
      allow(Jobs::LandedCommitsBackfill).to receive(:new).with(repository: repository).and_return(service, retry_service)

      result = definition.perform_batch(task)

      expect(result.failed).to eq(1)
      expect(result.level).to eq("warning")
      expect(task.checkpoint["processed_repository_ids"]).to include(repository.id)
      expect(task.checkpoint["unresolved_repositories"]).to contain_exactly(
        hash_including(
          "id" => repository.id,
          "slug" => repository.slug,
          "errors" => 1,
          "failure_details" => [
            hash_including(
              "landable_type" => "Job",
              "landable_id" => 123,
              "landable_slug" => "JOB-123",
              "exception_class" => "Octokit::NotFound",
              "message" => "pull request was deleted"
            )
          ],
          "failure_details_omitted" => 0
        )
      )

      expect { definition.perform_batch(task) }
        .to raise_error(MaintenanceTasks::Definitions::LandedCommitsBackfill::UnresolvedLandingsError, /#{Regexp.escape(repository.slug)}/)
      expect(task.checkpoint["retry_unresolved_repository_ids"]).to eq([ repository.id ])

      retry_result = definition.perform_batch(task)

      expect(retry_result.failed).to eq(0)
      expect(task.checkpoint["retry_unresolved_repository_ids"]).to be_empty
      expect(task.checkpoint["unresolved_repositories"]).to be_empty
    end

    it "bounds unresolved repository failure details in the checkpoint" do
      Factories.job_record(
        user: user,
        repository: repository,
        state: "closed",
        issue_number: 110,
        pr_number: 111,
        landed_sha: "mno345"
      )
      task = maintenance_task_for(definition)
      failures = 30.times.map do |index|
        {
          "repository_slug" => repository.slug,
          "landable_type" => "Job",
          "landable_id" => index + 1,
          "landable_slug" => "JOB-#{index + 1}",
          "exception_class" => "ArgumentError",
          "message" => "x" * 400
        }
      end
      service_result = Jobs::LandedCommitsBackfill::Result.new(
        checked: 30,
        recorded: 0,
        commits_recorded: 0,
        skipped: 0,
        errors: 30,
        failures: failures
      )
      service = instance_double(Jobs::LandedCommitsBackfill, call: service_result)
      allow(Jobs::LandedCommitsBackfill).to receive(:new).with(repository: repository).and_return(service)

      result = definition.perform_batch(task)

      entry = task.checkpoint["unresolved_repositories"].sole
      expect(entry["failure_details"].size).to eq(25)
      expect(entry["failure_details_omitted"]).to eq(5)
      expect(entry["failure_details"].first["message"].length).to be <= 240
      expect(result.metadata["unresolved_repositories"].sole).to include(
        "id" => repository.id,
        "slug" => repository.slug,
        "errors" => 30,
        "failure_details_omitted" => 5
      )
    end

    it "stores irrecoverable historical failures separately without blocking completion" do
      Factories.job_record(
        user: user,
        repository: repository,
        state: "closed",
        issue_number: 112,
        pr_number: 113,
        landed_sha: "pqr678"
      )
      task = maintenance_task_for(definition)
      failures = 30.times.map do |index|
        {
          "repository_slug" => repository.slug,
          "landable_type" => "MergeTrain",
          "landable_id" => index + 1,
          "exception_class" => "Jobs::LandedCommitsBackfill::IrrecoverableHistoryError",
          "message" => "could not match historical merge-train commits #{index}",
          "retryable" => false
        }
      end
      service_result = Jobs::LandedCommitsBackfill::Result.new(
        checked: 30,
        recorded: 0,
        commits_recorded: 0,
        skipped: 0,
        errors: 30,
        failures: failures
      )
      service = instance_double(Jobs::LandedCommitsBackfill, call: service_result)
      allow(Jobs::LandedCommitsBackfill).to receive(:new).with(repository: repository).and_return(service)

      result = definition.perform_batch(task)

      expect(result.failed).to eq(0)
      expect(result.level).to eq("warning")
      expect(result.metadata["irrecoverable_repositories"]).to contain_exactly(
        hash_including("id" => repository.id, "slug" => repository.slug, "errors" => 30, "failure_details_omitted" => 5)
      )
      expect(task.checkpoint["unresolved_repositories"]).to be_blank
      expect(task.checkpoint["irrecoverable_repositories"]).to contain_exactly(
        hash_including(
          "id" => repository.id,
          "slug" => repository.slug,
          "errors" => 30,
          "failure_details" => array_including(
            hash_including("exception_class" => "Jobs::LandedCommitsBackfill::IrrecoverableHistoryError")
          ),
          "failure_details_omitted" => 5
        )
      )

      completion = definition.perform_batch(task)
      task.save!

      expect(completion).to have_attributes(
        done: true,
        failed: 0,
        non_blocking_failures: true,
        clear_failed_units: true
      )
      expect(task.checkpoint["irrecoverable_repositories"]).to be_present
      expect(described_class.new.estimate_total_units).to eq(0)
    end

    it "keeps retryable failures blocking when a repository also has irrecoverable failures" do
      Factories.job_record(
        user: user,
        repository: repository,
        state: "closed",
        issue_number: 114,
        pr_number: 115,
        landed_sha: "stu901"
      )
      task = maintenance_task_for(definition)
      service_result = Jobs::LandedCommitsBackfill::Result.new(
        checked: 2,
        recorded: 0,
        commits_recorded: 0,
        skipped: 0,
        errors: 2,
        failures: [
          {
            "repository_slug" => repository.slug,
            "landable_type" => "Job",
            "landable_id" => 115,
            "landable_slug" => "JOB-115",
            "exception_class" => "Octokit::NotFound",
            "message" => "GitHub lookup failed",
            "retryable" => true
          },
          {
            "repository_slug" => repository.slug,
            "landable_type" => "MergeTrain",
            "landable_id" => 42,
            "exception_class" => "Jobs::LandedCommitsBackfill::IrrecoverableHistoryError",
            "message" => "could not match historical merge-train commits",
            "retryable" => false
          }
        ]
      )
      service = instance_double(Jobs::LandedCommitsBackfill, call: service_result)
      allow(Jobs::LandedCommitsBackfill).to receive(:new).with(repository: repository).and_return(service)

      result = definition.perform_batch(task)

      expect(result.failed).to eq(1)
      expect(result.metadata).to include("unresolved_repositories", "irrecoverable_repositories")
      expect(task.checkpoint["unresolved_repositories"]).to contain_exactly(
        hash_including(
          "id" => repository.id,
          "errors" => 1,
          "failure_details" => [
            hash_including("exception_class" => "Octokit::NotFound")
          ]
        )
      )
      expect(task.checkpoint["irrecoverable_repositories"]).to contain_exactly(
        hash_including(
          "id" => repository.id,
          "errors" => 1,
          "failure_details" => [
            hash_including("exception_class" => "Jobs::LandedCommitsBackfill::IrrecoverableHistoryError")
          ]
        )
      )

      expect { definition.perform_batch(task) }
        .to raise_error(MaintenanceTasks::Definitions::LandedCommitsBackfill::UnresolvedLandingsError, /#{Regexp.escape(repository.slug)}/)
      expect(task.checkpoint["retry_unresolved_repository_ids"]).to eq([ repository.id ])
    end

    it "clears stale unresolved entries when the missing landed commits were repaired externally" do
      job = Factories.job_record(
        user: user,
        repository: repository,
        state: "closed",
        issue_number: 108,
        pr_number: 109,
        landed_sha: "jkl012"
      )
      task = maintenance_task_for(definition)
      service_result = Jobs::LandedCommitsBackfill::Result.new(checked: 1, recorded: 0, commits_recorded: 0, skipped: 0, errors: 1)
      service = instance_double(Jobs::LandedCommitsBackfill, call: service_result)
      allow(Jobs::LandedCommitsBackfill).to receive(:new).with(repository: repository).and_return(service)

      definition.perform_batch(task)
      expect { definition.perform_batch(task) }
        .to raise_error(MaintenanceTasks::Definitions::LandedCommitsBackfill::UnresolvedLandingsError)

      LandedCommit.create!(landable: job, sha: job.landed_sha, kind: "implementation", position: 0)

      result = definition.perform_batch(task)

      expect(result.done).to be(true)
      expect(task.checkpoint["retry_unresolved_repository_ids"]).to be_nil
      expect(task.checkpoint["unresolved_repositories"]).to be_empty
    end
  end

  describe MaintenanceTasks::Definitions::PreemptedExternalPrBackfill do
    let(:definition) { described_class.new }

    it "wraps the one-off external PR repair service" do
      service_result = Jobs::PreemptedExternalPrBackfill::Result.new(checked: 3, reopened: 2, skipped: 1, errors: 0)
      service = instance_double(Jobs::PreemptedExternalPrBackfill, call: service_result)
      allow(Jobs::PreemptedExternalPrBackfill.default_scope).to receive(:count).and_return(3)

      expect(Jobs::PreemptedExternalPrBackfill).to receive(:new).and_return(service)

      result = definition.perform_batch(maintenance_task_for(definition))

      expect(result.done).to be(true)
      expect(result.processed).to eq(3)
      expect(result.message).to include("reopened 2")
    end
  end

  describe MaintenanceTasks::Definitions::StaleInsightBacklogRetirement do
    let(:definition) { described_class.new }

    before do
      result_class = Struct.new(:checked, :retired, :skipped, :errors, keyword_init: true)
      stub_const("AgentInsights::StaleBacklogRetirement", Class.new do
        def self.default_scope = OpenStruct.new(count: 4)
        define_method(:call) { result_class.new(checked: 4, retired: 4, skipped: 0, errors: 0) }
      end)
    end

    it "wraps the plugin cleanup service when Agent Insights is installed" do
      expect(definition.estimate_total_units).to eq(4)

      result = definition.perform_batch(maintenance_task_for(definition))

      expect(result.done).to be(true)
      expect(result.processed).to eq(4)
      expect(result.message).to include("retired 4")
    end

    it "marks retirement errors as non-blocking skipped failures" do
      result_class = Struct.new(:checked, :retired, :skipped, :errors, keyword_init: true)
      stub_const("AgentInsights::StaleBacklogRetirement", Class.new do
        def self.default_scope = OpenStruct.new(count: 2)
        define_method(:call) { result_class.new(checked: 2, retired: 1, skipped: 0, errors: 1) }
      end)

      result = definition.perform_batch(maintenance_task_for(definition))

      expect(result.done).to be(true)
      expect(result.failed).to eq(1)
      expect(result.non_blocking_failures).to be(true)
    end
  end

  describe MaintenanceTasks::Definitions::TestInsightsGraderNameBackfill do
    let(:definition) { described_class.new }

    before do
      result_struct = Struct.new(:done, :processed, :next_after_id, keyword_init: true)
      stub_const("TestInsights::GraderNameBackfill", Class.new do
        # Regression: discovery counted every unfilled case every five minutes.
        define_singleton_method(:pending_count) { |**| raise "discovery must not run the exact full-table count" }
        define_singleton_method(:pending_in_range?) { |after_id: 0, up_to_id: nil| after_id < (up_to_id || 7) }
        define_singleton_method(:max_test_case_id) { 7 }
        define_method(:call) do |after_id: 0, up_to_id: nil, limit:|
          processed = [ limit, (up_to_id || 7) - after_id ].min
          result_struct.new(done: false, processed: processed, next_after_id: after_id + processed)
        end
      end)
    end

    it "wraps the plugin backfill service with a durable upper bound" do
      task = maintenance_task_for(definition)
      result = definition.perform_batch(task)

      expect(result.processed).to eq(7)
      expect(task.checkpoint).to include(
        "after_id" => 7,
        "upper_bound_test_case_id" => 7
      )
    end

    it "estimates remaining work from the primary-key span without counting rows" do
      expect(definition.estimate_total_units).to eq(7)
      expect(definition).to be_pending
      expect(definition.pending_reason).to include("Up to 7")
    end

    it "is not pending once the checkpoint reaches the captured upper bound" do
      task = maintenance_task_for(definition)
      definition.perform_batch(task)
      task.update!(state: "succeeded")

      expect(definition.estimate_total_units).to eq(0)
      expect(definition).not_to be_pending
    end

    it "reports not installed when Test Insights is unavailable" do
      hide_const("TestInsights::GraderNameBackfill")

      result = definition.perform_batch(maintenance_task_for(definition))

      expect(result).to have_attributes(done: true, processed: 0)
      expect(result.message).to include("not installed")
    end
  end

  describe MaintenanceTasks::Definitions::TestInsightsWipRepairFailureBackfill do
    let(:definition) { described_class.new }

    before do
      result_struct = Struct.new(:done, :processed, :next_after_id, keyword_init: true)
      stub_const("TestInsights::WipRepairFailureBackfill", Class.new do
        define_singleton_method(:pending_count) { |after_id: 0, up_to_id: nil| [ (up_to_id || 5) - after_id, 0 ].max }
        define_singleton_method(:max_test_run_id) { 5 }

        define_method(:call) do |after_id: 0, up_to_id: nil, limit:|
          result_struct.new(done: true, processed: 5, next_after_id: after_id + 5)
        end
      end)
    end

    it "wraps the plugin backfill service when Test Insights is installed" do
      expect(definition.estimate_total_units).to eq(5)

      task = maintenance_task_for(definition)
      result = definition.perform_batch(task)

      expect(result.done).to be(true)
      expect(result.processed).to eq(5)
      expect(task.checkpoint["after_id"]).to eq(5)
      expect(task.checkpoint["upper_bound_test_run_id"]).to eq(5)
    end

    it "reports not installed when Test Insights is unavailable" do
      hide_const("TestInsights::WipRepairFailureBackfill")

      result = definition.perform_batch(maintenance_task_for(definition))

      expect(result.done).to be(true)
      expect(result.processed).to eq(0)
      expect(result.message).to include("not installed")
    end
  end

  describe MaintenanceTasks::Definitions::SearchDatabaseRebuild do
    let(:definition) { described_class.new }

    it "prepares the search schema first" do
      task = maintenance_task_for(definition)
      task.checkpoint["rebuild_plan"] = [ { "entity" => "schema", "reason" => "missing_schema" } ]

      expect(SyrusSearchDatabaseTasks).to receive(:prepare!).and_return(true)

      result = definition.perform_batch(task)

      expect(result.processed).to eq(1)
      expect(task.checkpoint["schema_prepared"]).to be(true)
    end

    it "delegates plugin-owned search backfills through the global search source extension point" do
      provider = Class.new do
        class << self
          attr_reader :received_task

          def search_database_rebuild_key = "jobs"
          def search_database_content_version = "2"
          def current_content_version = "1"
          def search_database_tables = []
          def search_database_rebuild_units = 2
          def search_database_integrity_repair_needed? = true

          def search_database_rebuild_batch(task:, reason:)
            @received_task = task
            raise "wrong reason" unless reason == "version_mismatch"
            MaintenanceTasks::Definitions::Base::Result.new(done: false, processed: 2, failed: 0, message: "Indexed 2 job(s).", level: "progress")
          end
        end
      end
      allow(Syrus::PluginRegistry).to receive(:providers_for).with("global_search:source").and_return([ provider ])
      task = maintenance_task_for(definition)
      task.checkpoint.merge!("schema_prepared" => true, "rebuild_plan" => [ { "entity" => "jobs", "current_version" => "1", "target_version" => "2", "reason" => "version_mismatch" } ])

      result = definition.perform_batch(task)

      expect(result.processed).to eq(2)
      expect(provider.received_task).to eq(task)
    end

    it "prepares stale chat content for a targeted reindex" do
      SyrusSearchDatabaseTasks.prepare!
      task = maintenance_task_for(definition)
      task.checkpoint.merge!("schema_prepared" => true, "last_chat_message_id" => 99, "rebuild_plan" => [ { "entity" => "chats", "current_version" => "1", "target_version" => "2", "reason" => "version_mismatch" } ])
      ChatMessageSearchIndex.send(:write_metadata, ChatMessageSearchIndex::CONTENT_VERSION_KEY, "1")

      result = definition.perform_batch(task)

      expect(task.checkpoint).to include("chats_prepared" => true, "last_chat_message_id" => 0, "chats_done" => true)
      expect(ChatMessageSearchIndex.content_version_current?).to be(true)
      expect(result.done).to be(false)
    end

    it "persists a concrete version plan and estimates only selected entities" do
      allow(SyrusSearchDatabaseTasks).to receive(:required_table_sql).and_return({})
      chat_source = Class.new do
        def self.search_database_rebuild_key = "chats"
        def self.search_database_content_version = "2"
        def self.current_content_version = "1"
        def self.search_database_tables = []
        def self.search_database_rebuild_units = 0
        def self.search_database_integrity_repair_needed? = false
        def self.search_database_rebuild_batch(task:, reason:) = nil
      end
      allow(definition).to receive(:versioned_sources).and_return([ chat_source ])
      allow(Syrus::PluginRegistry).to receive(:providers_for).with("global_search:source").and_return([])

      attributes = definition.build_task_attributes(trigger_kind: "detector", trigger_key: definition.key, task_key: "detector:search")

      expect(attributes.dig(:metadata, "rebuild_plan")).to contain_exactly(include("entity" => "chats", "current_version" => "1", "target_version" => "2", "reason" => "version_mismatch"))
      expect(attributes.dig(:metadata, "pending_reason")).to include("chats 1 → 2")
      expect(attributes[:total_units]).to eq(1)
    end

    it "does not execute current entities from a chat-only persisted plan" do
      SyrusSearchDatabaseTasks.prepare!
      task = maintenance_task_for(definition)
      task.checkpoint.merge!("schema_prepared" => true, "rebuild_plan" => [ { "entity" => "chats", "current_version" => "1", "target_version" => "2", "reason" => "version_mismatch" } ])
      ChatMessageSearchIndex.send(:write_metadata, ChatMessageSearchIndex::CONTENT_VERSION_KEY, "1")
      expect(GlobalSearch::JobSearchSource).not_to receive(:search_database_rebuild_batch)
      expect(GlobalSearch::EpicSearchSource).not_to receive(:search_database_rebuild_batch)
      expect(IndexOperationalLogEventsJob).not_to receive(:perform_now)

      definition.perform_batch(task)
    end

    it "does not schedule logs when operational logging is disabled" do
      SyrusSearchDatabaseTasks.prepare!
      allow(OperationalLogging).to receive(:configured_for_instance?).and_return(false)
      allow(SyrusSearchDatabaseTasks).to receive(:required_table_sql).and_return({})
      allow(definition).to receive(:plugin_search_sources).and_return([])
      ChatMessageSearchIndex.send(:write_metadata, ChatMessageSearchIndex::CONTENT_VERSION_KEY, ChatMessageSearchIndex::CONTENT_VERSION)

      plan = definition.send(:rebuild_plan)

      expect(plan.pluck("entity")).not_to include("logs")
    end

    it "revives a persisted plan when the source is still stale" do
      task = maintenance_task_for(definition)
      persisted = [ { "entity" => "chats", "current_version" => "1", "target_version" => "2", "reason" => "version_mismatch" } ]
      task.metadata["rebuild_plan"] = persisted
      allow(definition).to receive(:rebuild_plan).and_return(persisted)

      expect(definition.revival_checkpoint(task)).to eq("rebuild_plan" => persisted)
    end

    it "resumes a chat rebuild after its recorded cursor" do
      SyrusSearchDatabaseTasks.prepare!
      user = Factories.user
      session = ChatSession.create!(repository: Factories.repository(user: user), user: user)
      first = ChatMessage.create!(chat_session: session, content: { "text" => "already visited" }, role: "user")
      second = ChatMessage.create!(chat_session: session, content: { "text" => "resume me" }, role: "user")
      task = maintenance_task_for(definition)
      task.checkpoint.merge!(
        "schema_prepared" => true,
        "chats_prepared" => true,
        "last_chat_message_id" => first.id,
        "rebuild_plan" => [ { "entity" => "chats", "current_version" => "1", "target_version" => "2", "reason" => "version_mismatch" } ]
      )
      ChatMessageSearchIndex.send(:write_metadata, ChatMessageSearchIndex::CONTENT_VERSION_KEY, ChatMessageSearchIndex::CONTENT_VERSION_REINDEXING)

      definition.perform_batch(task)

      expect(task.checkpoint["last_chat_message_id"]).to be >= second.id
      expect(ChatMessageSearchIndex.indexed?(second.id)).to be(true)
      expect(ChatMessageSearchIndex.content_version_current?).to be(true)
    end

    it "finishes chat progress at the last eligible id when excluded messages have higher ids" do
      SyrusSearchDatabaseTasks.prepare!
      user = Factories.user
      repository = Factories.repository(user: user)
      session = ChatSession.create!(repository: repository, user: user)
      eligible = ChatMessage.create!(chat_session: session, content: { "text" => "index this" }, role: "user")
      deleted_session = ChatSession.create!(repository: repository, user: user)
      excluded = ChatMessage.create!(chat_session: deleted_session, content: { "text" => "exclude this" }, role: "user")
      deleted_session.soft_delete_by!(user)
      task = maintenance_task_for(definition)
      task.checkpoint.merge!(
        "schema_prepared" => true,
        "rebuild_plan" => [ { "entity" => "chats", "current_version" => ChatMessageSearchIndex::CONTENT_VERSION, "target_version" => ChatMessageSearchIndex::CONTENT_VERSION, "reason" => "integrity_repair" } ]
      )
      ChatMessageSearchIndex.send(:write_metadata, ChatMessageSearchIndex::CONTENT_VERSION_KEY, ChatMessageSearchIndex::CONTENT_VERSION)

      result = definition.perform_batch(task)

      expect(result.processed).to eq(1)
      expect(task.checkpoint).to include("last_chat_message_id" => eligible.id, "chats_done" => true)
      expect(excluded.id).to be > eligible.id
      expect(ChatMessageSearchIndex.indexed?(eligible.id)).to be(true)
      expect(ChatMessageSearchIndex.indexed?(excluded.id)).to be(false)
      expect(ChatMessageSearchIndex.search_database_integrity_repair_needed?).to be(false)
    end
  end

  def maintenance_task_for(definition)
    MaintenanceTask.new(
      definition_key: definition.key,
      task_key: "spec:#{definition.key}:#{SecureRandom.hex(3)}",
      state: "running",
      recurrence: definition.recurrence,
      category: definition.category,
      title: definition.title,
      summary: definition.summary,
      trigger_kind: "spec",
      trigger_key: definition.key,
      required_role: definition.required_role,
      total_units: definition.estimate_total_units,
      batch_size: definition.batch_size,
      max_parallelism: definition.max_parallelism,
      checkpoint: {},
      metadata: {}
    )
  end
end
