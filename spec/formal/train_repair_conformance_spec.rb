require "rails_helper"

RSpec.describe "Failed train repair conformance" do
  cases = FormalConformance.cases("train_repair")
  let_it_be(:user) { Factories.user(github_token: "ghp_test") }
  let_it_be(:repository) { Factories.repository(user:, auto_merge_enabled: true, landing_concurrency: 2) }
  let_it_be(:epic) { Factories.epic(user:, repository:, state: "in_progress") }
  let_it_be(:train) { MergeTrain.create!(repository:, epic:, state: "failed", base_branch: repository.default_branch) }
  let_it_be(:jobs) do
    [ 3, 1, 2 ].index_with do |n|
      job = Factories.job_record(user:, repository:, epic:, issue_number: n, state: "approved",
        branch_name: "member-#{n}", pr_number: n, mergeability_head_sha: "1")
      train.members.create!(job:, position: train.members.count, head_sha: "1", state: "failed")
      job
    end
  end

  def candidate(input)
    Repairs::Train.new(train, eject: (jobs.fetch(2).id if input.fetch("eject")))
  end

  it "checks the recorded order after ejection against current parents and explicit edges" do
    targets = jobs.merge(4 => Factories.job_record(user:, repository:, issue_number: 4))
    cases.each do |input|
      repair = candidate(input)
      expect(repair.assembly.members.map(&:issue_number)).to eq(input.fetch("retained"))
      job = repair.assembly.members.second
      job.parent_job = targets[input["parent"]]
      job.parent_job.closure_reason = "pr_merged" if input.fetch("merged")
      job.dependencies_overridden_at = Time.current if input.fetch("overridden")
      if input["target"] || input.fetch("pending")
        edge = job.dependencies.build(depends_on_job: targets[input["target"]])
        allow(edge).to receive(:dependency_succeeded?).and_return(input.fetch("succeeded"))
      end
      expect(repair.send(:ordered?)).to eq(input.fetch("ordered")), input.inspect
    end
  end

  it "checks live evidence and fetched commits independently" do
    workflow = Workflow.create!(job: jobs.fetch(2), trigger_kind: "merge_train", state: "failed",
      artifacts: { "merge_train_id" => train.id, "rebuilt_from_train_id" => train.id })
    step = Step.create!(workflow:, position: 0, kind: "merge_train_build", state: "failed")
    handler = Steps::MergeTrainBuild.new(Run.create!(step:, job: workflow.job, trigger_kind: "merge_train", state: "failed"))
    git = instance_double(GitRunner)
    handler.instance_variable_set(:@git, git)
    client = instance_double(GithubClient)
    cases.uniq { |i| i.values_at("approved", "recorded", "live", "fetched", "openPR", "mergeable", "eject", "authenticated") }.each do |input|
      allow(GithubClient).to receive(:for) do
        raise GithubCredentialsUnavailable unless input.fetch("authenticated")

        client
      end
      repair = candidate(input)
      member = repair.members.last
      member.head_sha = input["recorded"]&.to_s
      member.job.state = "implemented" unless input.fetch("approved")
      allow(repair).to receive(:conflict_id).and_return(member.job_id)
      allow(client).to receive(:pull_request) do |_, number, bypass_cache:|
        expect(bypass_cache).to be(true)
        subject = number == 2
        Sawyer::Resource.new(Sawyer::Agent.new("https://api.github.com"),
          state: (!subject || input.fetch("openPR")) ? "open" : "closed",
          mergeable: !subject || input.fetch("mergeable"), head: { sha: subject ? input.fetch("live").to_s : "1" })
      end
      if input.fetch("verified")
        expect(repair.verify!(user)).to eq(repair)
      else
        expect { repair.verify!(user) }.to raise_error(PendingActions::PreconditionMoot)
      end
      allow(git).to receive(:run).and_return(input.fetch("fetched").to_s)
      if input.fetch("built")
        expect { handler.send(:record_head!, member) }.not_to raise_error
      else
        expect { handler.send(:record_head!, member) }.to raise_error(Steps::Base::StepFailed)
      end
    end
  end

  cases.uniq { |i| i.values_at("active", "occupied") }.each do |input|
    it "reserves with active=#{input.fetch('active')} and occupied=#{input.fetch('occupied')}" do
      MergeTrain.create!(repository:, priority: "medium", base_branch: "other") if input.fetch("active")
      if input.fetch("occupied")
        attrs = { kind: "merge_train", repository:, scope_type: "epic", scope_id: epic.id }
        intent = WorkIntent.create!(**attrs, state: "requested", actor: user, source_type: "spec")
        unit = WorkUnit.create!(**attrs, work_intent: intent, state: "running")
        unit.work_unit_locks.create!(lock_key: WorkDefinitions.landing_branch_lock_key(repository.id, "other", lane: 2))
      end
      repair = Repairs::Train.new(train)
      WorkUnitLock.serialize_landing!(repository.id)
      if input.fetch("reserved")
        expect { repair.check_reservation! }.not_to raise_error
      else
        expect { repair.check_reservation! }.to raise_error(PendingActions::PreconditionMoot)
      end
    end
  end
end
