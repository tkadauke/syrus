require "rails_helper"

RSpec.describe ScheduledTasks::Fire do
  let(:user) { Factories.user(github_token: "ghp_x") }
  let(:repository) { Factories.repository(user: user, owner: "acme", name: "widgets") }
  let(:task) do
    ScheduledTasks::Task.create!(
      user: user, repository: repository,
      name: "Weekly tests", prompt: "Write missing tests.",
      kind: "cron", cron_expression: "0 9 * * 1", pr_pileup_policy: "skip"
    )
  end

  def make_open_pr_job(pr_number: 99)
    occurrence = task.occurrences.create!(due_at: 2.hours.ago)
    task.jobs.create!(
      user: user, repository: repository,
      kind: "cron", scheduled_task_id: task.id,
      scheduled_task_occurrence_id: occurrence.id,
      issue_number: nil, pr_number: pr_number
    )
  end

  describe "#call" do
    context "with a registered target handler" do
      let(:handler_class) do
        Class.new(ScheduledTasks::FireHandlers::Base) do
          def fire!(now:)
            Job.create!(
              user: task.user,
              repository: task.repository,
              kind: "direct",
              scheduled_task_id: task.id,
              origin: "scheduled_tasks",
              origin_id: task.id.to_s,
              issue_title: "Custom scheduled work",
              issue_body: "Fired at #{now.iso8601}",
              issue_number: nil,
              **occurrence_job_attributes
            )
          end
        end
      end

      it "fires the target through its handler without applying PR-oriented behaviors" do
        task.update!(auto_approve_mode: "if_graders_pass")
        make_open_pr_job
        teardown = ScheduledTasks::FireHandlers.register(target: :test, handler: handler_class) do |candidate|
          candidate.id == task.id
        end

        result = described_class.new(task).call

        expect(result).to be_fired
        expect(result.job.kind).to eq("direct")
        expect(ScheduledTasks::FireHandlers.behavior_applicable?(task, :pr_pileup_policy)).to be(false)
        expect(ScheduledTasks::FireHandlers.behavior_applicable?(task, :pr_based_auto_approval)).to be(false)
        expect(ScheduledTasks::JobOrigin.auto_approve_mode(origin_id: task.id)).to be_nil
      ensure
        teardown&.call
      end

      it "removes the handler when its plugin effect is torn down" do
        teardown = ScheduledTasks::FireHandlers.register(target: :test, handler: handler_class) do |candidate|
          candidate.id == task.id
        end
        expect(ScheduledTasks::FireHandlers.for(task)).to be_a(handler_class)

        teardown.call

        expect(ScheduledTasks::FireHandlers.for(task)).to be_a(ScheduledTasks::FireHandlers::Default)
        expect(ScheduledTasks::FireHandlers.behavior_applicable?(task, :pr_pileup_policy)).to be(true)
      ensure
        teardown&.call
      end

      it "requires the handler to link its Job for failure accounting" do
        unlinked_handler = Class.new(handler_class) do
          def fire!(now:)
            super.tap { |job| job.update_column(:scheduled_task_id, nil) }
          end
        end
        teardown = ScheduledTasks::FireHandlers.register(target: :test, handler: unlinked_handler) do |candidate|
          candidate.id == task.id
        end

        expect { described_class.new(task).call }
          .to raise_error(ArgumentError, /linked to its task and occurrence/)
      ensure
        teardown&.call
      end
    end

    it "spawns a cron Job with an explicit initial Run carrying the rendered prompt" do
      result = described_class.new(task).call

      expect(result).to be_fired
      expect(result.job).to be_present
      expect(result.job.kind).to eq("cron")
      expect([ result.job.origin, result.job.origin_id ]).to eq([ "scheduled_tasks", task.id.to_s ])
      expect(result.job.issue_number).to be_nil

      run = result.job.runs.first
      expect(run.trigger_kind).to eq("initial")
      expect(run.prompt).to include("scheduled maintenance task")
      expect(run.prompt).to include("Write missing tests")
      expect(run.workflow.work_unit).to be_present
    end

    it "stores only the operator's interpolated prompt in issue_body, not the full scaffolded render" do
      result = described_class.new(task).call

      expect(result.job.issue_body).to eq("Write missing tests.")
      expect(result.job.issue_body).not_to include("scheduled maintenance task")
      expect(result.job.issue_body).not_to include("Standing instruction context")
      expect(result.job.issue_body).not_to include("submit_summary")

      run = result.job.runs.first
      expect(run.prompt).to include("scheduled maintenance task")
      expect(run.prompt).to include("Standing instruction context")
      expect(run.prompt).to include("submit_summary")
    end

    it "keeps Depends-on text in the rendered prompt without parsing dependencies" do
      Job.create!(user: user, repository: repository, issue_number: 42)
      task.update!(prompt: "Write missing tests.\nDepends-on: #42")

      result = described_class.new(task).call

      expect(result.job.issue_body).to include("Depends-on: #42")
      expect(result.job.dependencies).to be_empty
      expect(result.job.runs.first.prompt).to include("Depends-on: #42")
    end

    it "stamps last_fired_at on the task" do
      freeze_time do
        described_class.new(task).call
        expect(task.reload.last_fired_at).to eq(Time.current)
      end
    end

    it "auto-pauses without creating a Job when the task owner loses repository write access" do
      repository
      collaborator = Factories.user(email_address: "demoted@example.com", global_role: "user")
      membership = repository.repository_memberships.create!(user: collaborator, role: "write")
      demoted_task = ScheduledTasks::Task.create!(
        user: collaborator, repository: repository,
        name: "Weekly tests", prompt: "Write missing tests.",
        kind: "cron", cron_expression: "0 9 * * 1", pr_pileup_policy: "skip"
      )
      membership.update!(role: "read")

      expect {
        result = described_class.new(demoted_task).call
        expect(result).not_to be_fired
        expect(result.reason).to eq("repository_write_access_required")
      }.not_to change { Job.count }

      expect(demoted_task.reload).to be_auto_paused
    end

    it "does not spawn a second Job in the same hourly fire window" do
      now = Time.utc(2026, 5, 4, 9, 10, 0)
      first_copy = ScheduledTasks::Task.find(task.id)
      second_copy = ScheduledTasks::Task.find(task.id)

      expect {
        described_class.new(first_copy, now: now).call
        result = described_class.new(second_copy, now: now + 20.minutes).call
        expect(result).not_to be_fired
        expect(result.reason).to eq("already_fired_window")
      }.to change { Job.count }.by(1)
    end

    it "returns the canonical Job when the same occurrence is retried" do
      now = Time.utc(2026, 5, 4, 9, 10, 0)

      first = described_class.new(task, now: now).call
      retry_result = described_class.new(task.reload, now: now + 20.minutes).call

      expect(retry_result).not_to be_fired
      expect(retry_result.reason).to eq("already_fired_window")
      expect(retry_result.job).to eq(first.job)
      expect(task.occurrences.where(due_at: now.beginning_of_hour).count).to eq(1)
    end

    it "reclaims the locked schedule window when the schedule changes after the first claim" do
      first_fire_at = 1.hour.ago.change(usec: 0)
      current_fire_at = first_fire_at + 30.minutes
      one_shot = ScheduledTasks::Task.create!(
        user: user, repository: repository, name: "Moving target", prompt: "Work",
        kind: "one_shot", fire_at: 1.hour.from_now, pr_pileup_policy: "skip"
      )
      one_shot.update_column(:fire_at, first_fire_at)
      service = described_class.new(one_shot, now: Time.current, require_due: true)
      original_claim = service.method(:claim_occurrence)
      claims = 0
      allow(service).to receive(:claim_occurrence) do |window_start|
        original_claim.call(window_start).tap do
          claims += 1
          one_shot.update_column(:fire_at, current_fire_at) if claims == 1
        end
      end

      result = service.call

      expect(result).to be_fired
      expect(claims).to eq(2)
      expect(one_shot.occurrences.order(:due_at).pluck(:due_at)).to eq([ first_fire_at, current_fire_at ])
      expect(one_shot.occurrences.find_by!(due_at: first_fire_at)).to have_attributes(job_id: nil, completed_at: nil)
      expect(result.job.scheduled_task_occurrence_id).to eq(one_shot.occurrences.find_by!(due_at: current_fire_at).id)
    end

    it "bounds recovery when the schedule keeps changing between claim and lock" do
      fire_at = 1.hour.ago.change(usec: 0)
      one_shot = ScheduledTasks::Task.create!(
        user: user, repository: repository, name: "Unstable target", prompt: "Work",
        kind: "one_shot", fire_at: 1.hour.from_now, pr_pileup_policy: "skip"
      )
      one_shot.update_column(:fire_at, fire_at)
      service = described_class.new(one_shot, now: Time.current, require_due: true)
      original_claim = service.method(:claim_occurrence)
      allow(service).to receive(:claim_occurrence) do |window_start|
        original_claim.call(window_start).tap do
          one_shot.update_column(:fire_at, one_shot.fire_at + 1.minute)
        end
      end

      expect { service.call }
        .to raise_error(ScheduledTasks::Fire::OccurrenceJobConflict, /changed its occurrence window repeatedly/)
      expect(one_shot.jobs).to be_empty
      expect(one_shot.occurrences.count).to eq(ScheduledTasks::Fire::MAX_SCHEDULE_RECLAIMS)
    end

    it "converges a uniqueness conflict only to a Job owned by the same occurrence" do
      now = Time.utc(2026, 5, 4, 9, 10, 0)
      occurrence = task.occurrences.create!(due_at: now.beginning_of_hour)
      canonical = Job.create!(
        user: user, repository: repository, kind: "cron", scheduled_task_id: task.id,
        scheduled_task_occurrence_id: occurrence.id, origin: "scheduled_tasks", origin_id: task.id.to_s,
        issue_title: "Previously committed scheduled work", issue_body: "work", issue_number: nil
      )

      result = described_class.new(task, now: now).call

      expect(result).not_to be_fired
      expect(result).to have_attributes(job: canonical, reason: "already_fired_window")
      expect(occurrence.reload).to have_attributes(job_id: canonical.id, completed_at: be_present)
      expect(task.reload.last_fired_at).to eq(now)
    end

    it "raises an actionable error instead of aliasing an unrelated uniqueness conflict" do
      handler = Class.new(ScheduledTasks::FireHandlers::Base) do
        def fire!(now:) = raise(ActiveRecord::RecordNotUnique, "unrelated slug")
      end
      teardown = ScheduledTasks::FireHandlers.register(target: :test, handler: handler) { |candidate| candidate.id == task.id }

      expect { described_class.new(task).call }
        .to raise_error(ScheduledTasks::Fire::OccurrenceJobConflict, /no Job owned by that occurrence exists/)
      expect(task.jobs).to be_empty
      expect(task.occurrences.sole).to have_attributes(completed_at: nil, job_id: nil)
    ensure
      teardown&.call
    end

    it "turns an actual unrelated slug index collision into an actionable occurrence conflict" do
      existing = Job.create!(
        user: user, repository: repository, kind: "direct",
        issue_title: "Scheduled task: Weekly tests", issue_body: "unrelated", issue_number: nil
      )
      collision_attributes = existing.attributes.except("id").merge(
        "scheduled_task_id" => task.id,
        "scheduled_task_occurrence_id" => nil,
        "created_at" => Time.current,
        "updated_at" => Time.current
      )
      handler = Class.new(ScheduledTasks::FireHandlers::Base) do
        define_method(:fire!) do |now:|
          Job.insert_all!([ collision_attributes.merge("issue_body" => now.iso8601) ])
        end
      end
      teardown = ScheduledTasks::FireHandlers.register(target: :collision, handler:) { |candidate| candidate.id == task.id }

      expect { described_class.new(task).call }
        .to raise_error(ScheduledTasks::Fire::OccurrenceJobConflict, /no Job owned by that occurrence exists/)
      expect(task.jobs).to be_empty
      expect(Job.find(existing.id).scheduled_task_id).to be_nil
    ensure
      teardown&.call
    end

    it "keeps identical human titles distinct across schedules and supports unusual title text" do
      names = [ "Same human title", "Same human title", "日次の確認 🧪", "x" * 200 ]
      tasks = names.map do |name|
        ScheduledTasks::Task.create!(
          user: user, repository: repository, name: name, prompt: "Work",
          kind: "cron", cron_expression: "0 9 * * 1", pr_pileup_policy: "pile"
        )
      end

      jobs = tasks.map { |scheduled_task| described_class.new(scheduled_task).call.job }

      expect(jobs.first(2).map(&:issue_title).uniq).to eq([ "Scheduled task: Same human title" ])
      expect(jobs.map(&:scheduled_task_id)).to eq(tasks.map(&:id))
      expect(jobs.map(&:scheduled_task_occurrence_id)).to contain_exactly(*tasks.map { |item| item.occurrences.sole.id })
      expect(jobs.map(&:slug).compact.uniq.length).to eq(jobs.count)
    end

    it "preserves occurrence attribution when a handler creates an empty human title" do
      handler = Class.new(ScheduledTasks::FireHandlers::Base) do
        def fire!(now:)
          Job.create!(
            user: task.user, repository: task.repository, kind: "direct",
            scheduled_task_id: task.id, origin: "scheduled_tasks", origin_id: task.id.to_s,
            issue_title: "", issue_body: now.iso8601, issue_number: nil,
            **occurrence_job_attributes
          )
        end
      end
      teardown = ScheduledTasks::FireHandlers.register(target: :empty_title, handler:) do |candidate|
        candidate.id == task.id
      end

      result = described_class.new(task).call

      expect(result).to be_fired
      expect(result.job).to have_attributes(issue_title: "", slug: "JOB-#{result.job.id}",
                                            scheduled_task_occurrence_id: task.occurrences.sole.id)
    ensure
      teardown&.call
    end

    it "keeps distinct due timestamps as distinct occurrences" do
      hourly_task = ScheduledTasks::Task.create!(
        user: user, repository: repository,
        name: "Hourly work", prompt: "Work hourly.",
        kind: "cron", cron_expression: "0 * * * *", pr_pileup_policy: "pile"
      )
      first_due = (Time.current + 1.hour).beginning_of_hour
      second_due = first_due + 1.hour

      expect {
        described_class.new(hourly_task, now: first_due, require_due: true).call
        described_class.new(hourly_task.reload, now: second_due, require_due: true).call
      }.to change { Job.where(scheduled_task_id: hourly_task.id).count }.by(2)

      expect(hourly_task.occurrences.order(:due_at).pluck(:due_at)).to eq([ first_due, second_due ])
      expect(hourly_task.reload.last_fired_at).to eq(second_due)
    end

    it "can retry after a failure before Job creation" do
      calls = 0
      handler = Class.new(ScheduledTasks::FireHandlers::Base) do
        define_method(:fire!) do |now:|
          calls += 1
          raise "before create" if calls == 1

          Job.create!(
            user: task.user, repository: task.repository, kind: "direct",
            scheduled_task_id: task.id, origin: "scheduled_tasks", origin_id: task.id.to_s,
            issue_title: "Retryable scheduled work", issue_body: now.iso8601, issue_number: nil,
            **occurrence_job_attributes
          )
        end
      end
      teardown = ScheduledTasks::FireHandlers.register(target: :test, handler: handler) { |candidate| candidate.id == task.id }

      expect { described_class.new(task).call }.to raise_error("before create")
      expect { described_class.new(task.reload).call }.to change { Job.where(scheduled_task_id: task.id).count }.by(1)
      expect(task.occurrences.count).to eq(1)
      expect(task.occurrences.first).to be_completed_at
    ensure
      teardown&.call
    end

    it "rolls back the Job and can retry after a failure before schedule advancement" do
      original_record_fire = task.method(:record_fire!)
      calls = 0
      allow(task).to receive(:record_fire!) do |**args|
        calls += 1
        raise "after create" if calls == 1

        original_record_fire.call(**args)
      end

      expect { described_class.new(task).call }.to raise_error("after create")
      expect(Job.where(scheduled_task_id: task.id)).to be_empty
      expect(task.occurrences.sole).to have_attributes(completed_at: nil, job_id: nil)

      expect { described_class.new(task).call }.to change { Job.where(scheduled_task_id: task.id).count }.by(1)
      expect(task.reload.last_fired_at).to be_present
      expect(task.occurrences.sole.job).to eq(task.jobs.sole)
      expect(task.jobs.sole.scheduled_task_occurrence_id).to eq(task.occurrences.sole.id)
    end

    it "rolls back schedule advancement and the Job when receipt persistence fails" do
      calls = 0
      allow_any_instance_of(ScheduledTasks::Occurrence).to receive(:complete!) do |occurrence, **attributes|
        calls += 1
        raise "receipt unavailable" if calls == 1

        occurrence.update!(job_id: attributes.fetch(:job)&.id, completed_at: attributes.fetch(:at), failed_at: nil)
      end

      expect { described_class.new(task).call }.to raise_error("receipt unavailable")
      expect(task.jobs).to be_empty
      expect(task.reload.last_fired_at).to be_nil
      expect(task.occurrences.sole).to have_attributes(job_id: nil, completed_at: nil)

      expect { described_class.new(task).call }.to change { task.jobs.count }.by(1)
      expect(task.reload.last_fired_at).to be_present
      expect(task.occurrences.sole.job).to eq(task.jobs.sole)
    end

    it "uses the same window guard for poll and manual fires" do
      task.update!(cron_expression: "5 9 * * 1", minute_offset: 49)
      now = Time.utc(2026, 5, 4, 9, 5, 0)

      poll_result = described_class.new(task, now: now, require_due: true).call
      manual_result = described_class.new(task, now: now + 10.minutes).call

      expect(poll_result).to be_fired
      expect(manual_result).not_to be_fired
      expect(manual_result.reason).to eq("already_fired_window")
    end

    context "skip policy" do
      it "does not spawn a Job when a prior PR is still open" do
        make_open_pr_job
        expect { described_class.new(task).call }.not_to change { Job.count }
      end

      it "still stamps last_fired_at so the next due-check baselines from this tick" do
        make_open_pr_job
        freeze_time do
          described_class.new(task).call
          expect(task.reload.last_fired_at).to eq(Time.current)
        end
      end

      it "returns a skipped result with reason 'prior_pr_open'" do
        make_open_pr_job
        result = described_class.new(task).call
        expect(result).not_to be_fired
        expect(result.reason).to eq("prior_pr_open")
      end
    end

    context "pile policy" do
      it "spawns a new Job even when a prior PR is still open" do
        task.update!(pr_pileup_policy: "pile")
        make_open_pr_job
        expect { described_class.new(task).call }.to change { Job.count }.by(1)
      end
    end

    context "replace policy" do
      it "closes prior open-PR Jobs before spawning the new one" do
        task.update!(pr_pileup_policy: "replace")
        old = make_open_pr_job
        allow_any_instance_of(GithubClient).to receive(:close_pull_request).and_return(nil)

        described_class.new(task).call

        expect(old.reload.state).to eq("closed")
        expect(old.closure_reason).to eq("replaced_by_scheduled_task")
      end

      it "tolerates GitHub close errors and still spawns the new Job" do
        task.update!(pr_pileup_policy: "replace")
        make_open_pr_job
        allow_any_instance_of(GithubClient).to receive(:close_pull_request).and_raise(StandardError, "boom")

        expect { described_class.new(task).call }.to change { Job.count }.by(1)
      end

      it "does not close an adopted external PR that the task did not fire" do
        task.update!(pr_pileup_policy: "replace")
        old = task.jobs.create!(
          user: user, repository: repository,
          kind: "external_pr", state: "implemented",
          scheduled_task_id: task.id, external_pr_number: 123
        )
        client = instance_double(GithubClient)
        allow(GithubClient).to receive(:for).with(repository: repository, user: user).and_return(client)
        expect(client).not_to receive(:close_pull_request)

        expect { described_class.new(task).call }.to change { Job.count }.by(1)

        expect(old.reload.state).not_to eq("closed")
      end

      it "does not close a Job re-pointed from another task's occurrence" do
        task.update!(pr_pileup_policy: "replace")
        other_task = task.dup
        other_task.name = "Other schedule"
        other_task.save!
        occurrence = other_task.occurrences.create!(due_at: 2.hours.ago)
        adopted = other_task.jobs.create!(
          user: user, repository: repository, kind: "cron",
          scheduled_task_occurrence_id: occurrence.id, issue_number: nil, pr_number: 124
        )
        adopted.update_column(:scheduled_task_id, task.id)
        client = instance_double(GithubClient)
        allow(GithubClient).to receive(:for).with(repository: repository, user: user).and_return(client)
        expect(client).not_to receive(:close_pull_request)

        described_class.new(task).call

        expect(adopted.reload.state).not_to eq("closed")
      end
    end

    context "skill tasks" do
      # Override the outer github_token-carrying user so Skills.for resolves
      # "investigate" as a built-in without a repo-local GitHub lookup.
      let(:user) { Factories.user }
      let(:task) do
        ScheduledTasks::Task.create!(
          user: user, repository: repository,
          name: "Investigate weekly", prompt: nil,
          skill_name: "investigate", skill_args: { "question" => "What changed recently?" },
          kind: "cron", cron_expression: "0 9 * * 1", pr_pileup_policy: "skip"
        )
      end

      it "spawns a cron Job carrying skill_name/skill_args and dispatches a Workflows::Skill" do
        result = described_class.new(task).call

        expect(result).to be_fired
        job = result.job
        expect(job.kind).to eq("cron")
        expect([ job.origin, job.origin_id ]).to eq([ "scheduled_tasks", task.id.to_s ])
        expect(job.skill_name).to eq("investigate")
        expect(job.skill_args).to eq({ "question" => "What changed recently?" })

        workflow = job.workflows.last
        expect(workflow.trigger_kind).to eq("skill")
        expect(workflow.work_unit).to be_present
        expect(workflow.artifact("skill_name")).to eq("investigate")
        expect(workflow.artifact("skill_args")).to eq({ "question" => "What changed recently?" })
      end

      it "leaves the initial Run's prompt unset so Steps::RunSkill renders it on its own turn" do
        result = described_class.new(task).call

        run = result.job.runs.first
        expect(run.prompt).to be_blank
      end

      it "renders a preview issue_body via Skills::Renderer" do
        result = described_class.new(task).call

        expect(result.job.issue_body).to include("What changed recently?")
      end

      it "still honors pr_pileup_policy for skill tasks" do
        occurrence = task.occurrences.create!(due_at: 2.hours.ago)
        task.jobs.create!(
          user: user, repository: repository,
          kind: "cron", scheduled_task_id: task.id,
          scheduled_task_occurrence_id: occurrence.id,
          issue_number: nil, pr_number: 99
        )

        expect { described_class.new(task).call }.not_to change { Job.count }
      end
    end

    context "one_shot tasks" do
      let(:task) do
        ScheduledTasks::Task.create!(
          user: user, repository: repository,
          name: "One-time bump", prompt: "Bump deps.",
          kind: "one_shot", fire_at: 1.minute.from_now, pr_pileup_policy: "skip"
        )
      end

      it "transitions to fired after spawning the Job" do
        described_class.new(task).call
        expect(task.reload).to be_fired
      end
    end
  end
end
