require "rails_helper"

RSpec.describe ChatJobStatusQuery do
  let_it_be(:user) { Factories.user }
  let_it_be(:repository) { Factories.repository(user: user) }
  let_it_be(:session) { ChatSession.create!(repository: repository, user: user) }

  def confirmed_job_proposal(title:, **job_attrs)
    job = Factories.job_record(user: user, repository: repository, **job_attrs)
    proposal = ChatProposal.create!(
      chat_session: session,
      slug: "proposal-#{SecureRandom.hex(4)}",
      title: title,
      body: "Body",
      kind: "job",
      state: "confirmed",
      job: job
    )
    [ proposal, job ]
  end

  def attach_work_unit(workflow, member_jobs:, kind: workflow.trigger_kind, state: "running")
    intent = WorkIntent.create!(
      kind: kind,
      state: "requested",
      repository: repository,
      scope_type: "job",
      scope_id: member_jobs.first.id,
      actor: user,
      source_type: "spec"
    )
    unit = WorkUnit.create!(
      work_intent: intent,
      kind: kind,
      state: state,
      repository: repository,
      scope_type: intent.scope_type,
      scope_id: intent.scope_id,
      workflow: workflow
    )
    member_jobs.each_with_index do |job, index|
      unit.work_unit_members.create!(job: job, role: index.zero? ? "primary" : "member")
    end
    unit
  end

  def items_for(session)
    described_class.call(session).fetch(:items)
  end

  def count_sql
    count = 0
    callback = lambda do |_name, _started, _finished, _id, payload|
      next if payload[:name] == "SCHEMA"
      next if payload[:cached]

      count += 1
    end

    ActiveSupport::Notifications.subscribed(callback, "sql.active_record") { yield }
    count
  end

  describe "#call" do
    it "returns an empty payload when there are no proposals and no direct linked jobs" do
      expect(described_class.call(session)).to eq(pending_proposals: [], items: [])
    end

    it "uses closure evidence even when an old workflow is still running" do
      reasons = %w[pr_merged external_pr_merged cancelled repair_exhausted unknown_reason]
      expected = reasons.to_h do |reason|
        _, job = confirmed_job_proposal(title: reason, state: "running")
        workflow = Workflow.create!(job:, trigger_kind: "initial", state: "running")
        attach_work_unit(workflow, member_jobs: [ job ])
        job.update_columns(state: "closed", closure_reason: reason)
        [ job.id, App::WorkStatus.classify("closed", reason) ]
      end

      items = items_for(session)
      expect(items.pluck(:job_id)).to match_array(expected.keys)
      items.each do |item|
        expect(item[:work_status]).to include(expected.fetch(item[:job_id]))
      end
      expect(items).to all(include(active_workflow: nil, workflow_step: nil))
    end

    it "includes jobs from confirmed proposals" do
      _, job = confirmed_job_proposal(title: "Proposal Job")

      result = items_for(session)

      expect(result.length).to eq(1)
      expect(result.first).to include(kind: "job", job_id: job.id, title: job.title)
    end

    it "includes enabled plugin actions without coupling the query to the plugin" do
      _, job = confirmed_job_proposal(title: "Pipeline Job")

      action = described_class.call(session).dig(:extensions, :actions).sole

      expect(action).to include(repository_id: repository.id, repository_label: repository.slug, label_i18n_key: "sdlc_pipeline:chat_view_pipeline")
      expect(Filters::QueryParam.decode(URI.parse(action.fetch(:path)).query.split("=", 2).last)).to eq(
        "and" => [ { "field" => "associated_chat_id", "op" => "is", "value" => session.id } ]
      )
      expect(job.repository_id).to eq(repository.id)
    end

    it "includes direct jobs linked to the session via linked_chat_id" do
      job = Factories.job_record(
        user: user,
        repository: repository,
        kind: "direct",
        issue_number: nil,
        linked_chat_id: session.id
      )

      result = items_for(session)

      expect(result.length).to eq(1)
      expect(result.first).to include(kind: "job", job_id: job.id)
    end

    it "does not include direct linked jobs from other chat sessions" do
      other_session = ChatSession.create!(repository: repository, user: user)
      Factories.job_record(
        user: user,
        repository: repository,
        kind: "direct",
        issue_number: nil,
        linked_chat_id: other_session.id
      )

      expect(items_for(session)).to be_empty
    end

    it "does not duplicate a job that is both proposal-linked and directly linked" do
      proposal = ChatProposal.create!(
        chat_session: session,
        slug: "dup-#{SecureRandom.hex(4)}",
        title: "Duplicate Job",
        body: "Body",
        kind: "job",
        state: "confirmed"
      )
      job = Factories.job_record(
        user: user,
        repository: repository,
        kind: "direct",
        issue_number: nil,
        linked_chat_id: session.id
      )
      proposal.update!(job: job)

      result = items_for(session)

      expect(result.length).to eq(1)
      expect(result.first[:job_id]).to eq(job.id)
    end

    it "returns both proposal jobs and direct linked jobs together" do
      _, proposal_job = confirmed_job_proposal(title: "Proposal Job")
      direct_job = Factories.job_record(
        user: user,
        repository: repository,
        kind: "direct",
        issue_number: nil,
        linked_chat_id: session.id
      )

      result = items_for(session)

      job_ids = result.map { |r| r[:job_id] }
      expect(job_ids).to contain_exactly(proposal_job.id, direct_job.id)
    end

    it "does not include non-direct jobs linked to the session" do
      Factories.job_record(
        user: user,
        repository: repository,
        kind: "issue",
        linked_chat_id: session.id
      )

      expect(items_for(session)).to be_empty
    end

    it "includes workflow_step for a running direct linked job" do
      job = Factories.job_record(
        user: user,
        repository: repository,
        kind: "direct",
        issue_number: nil,
        linked_chat_id: session.id,
        state: "open"
      )
      workflow = Workflow.create!(
        job: job,
        user: user,
        trigger_kind: "initial",
        agent_provider: "claude",
        state: "running"
      )
      attach_work_unit(workflow, member_jobs: [ job ])
      Step.create!(
        workflow: workflow,
        kind: "implement",
        state: "running",
        position: 1
      )

      result = items_for(session)

      expect(result.first[:workflow_step]).to eq("implement")
      expect(result.first[:active_workflow]).to include(
        id: workflow.id,
        slug: workflow.slug,
        state: "running",
        trigger_kind: "initial",
        step: "implement"
      )
    end

    # Regression: the current-step lookup ordered whole steps rows across an IN
    # list of workflow ids, which MySQL filesorts -- grader output in
    # `details` exhausted the sort buffer and broke chat status broadcasts.
    it "finds each workflow's current step without sorting wide rows" do
      workflows = 2.times.map do |index|
        job = Factories.job_record(user: user, repository: repository, kind: "direct", issue_number: nil,
          linked_chat_id: session.id, state: "open")
        workflow = Workflow.create!(job: job, user: user, trigger_kind: "initial", agent_provider: "claude", state: "running")
        attach_work_unit(workflow, member_jobs: [ job ])
        Step.create!(workflow: workflow, kind: "grader", state: "running", position: 3, details: { "output" => "x" * 1_024 })
        Step.create!(workflow: workflow, kind: index.zero? ? "implement" : "prepare", state: "running", position: 1)
        workflow
      end

      result = nil
      offenders = wide_row_sort_statements { result = items_for(session) }

      expect(offenders).to be_empty
      expect(result.map { |item| item[:workflow_step] }).to contain_exactly("implement", "prepare")
      expect(workflows.size).to eq(2)
    end

    it "includes active queued workflows and suppresses awaiting review blockers" do
      _, job = confirmed_job_proposal(title: "Feedback Job", state: "implemented")
      workflow = Workflow.create!(
        job: job,
        user: user,
        trigger_kind: "chat_feedback",
        agent_provider: "claude",
        state: "queued"
      )
      attach_work_unit(workflow, member_jobs: [ job ], state: "queued")

      result = items_for(session)

      expect(result.first[:workflow_step]).to eq("chat_feedback")
      expect(result.first[:active_workflow]).to include(
        id: workflow.id,
        state: "queued",
        trigger_kind: "chat_feedback",
        step: "chat_feedback"
      )
      expect(result.first[:blocker]).to be_nil
    end

    it "uses WorkUnit membership for active workflow status on member jobs" do
      owner_job = Factories.job_record(user: user, repository: repository, issue_number: 911)
      _, member_job = confirmed_job_proposal(title: "Merge train member", state: "implemented", issue_number: 912)
      workflow = Workflow.create!(
        job: owner_job,
        user: user,
        trigger_kind: "merge_train",
        agent_provider: "codex",
        state: "running"
      )
      Step.create!(
        workflow: workflow,
        kind: "merge_train_build",
        state: "running",
        position: 1
      )
      attach_work_unit(workflow, member_jobs: [ owner_job, member_job ], kind: "merge_train")

      result = items_for(session)

      expect(result.first[:job_id]).to eq(member_job.id)
      expect(result.first[:workflow_step]).to eq("merge_train_build")
      expect(result.first[:active_workflow]).to include(
        id: workflow.id,
        state: "running",
        trigger_kind: "merge_train",
        step: "merge_train_build"
      )
      expect(result.first[:blocker]).to be_nil
    end

    it "preloads workflow state for many jobs without per-job workflow queries" do
      single = nil
      12.times do |index|
        _, job = confirmed_job_proposal(title: "Proposal Job #{index}", state: "running")
        workflow = Workflow.create!(
          job: job,
          user: user,
          trigger_kind: "initial",
          agent_provider: "claude",
          state: "running"
        )
        Step.create!(
          workflow: workflow,
          kind: "implement",
          state: "running",
          position: 1
        )
        attach_work_unit(workflow, member_jobs: [ job ])
        single = count_sql { expect(items_for(session).size).to eq(1) } if index.zero?
      end

      many = count_sql { expect(items_for(session).size).to eq(12) }
      expect(many).to be <= single
    end
  end

  # A Job status broadcast needs one Job's item, and building the pending
  # proposals and plugin extensions for it was thrown away for every reader.
  describe ".items" do
    def proposal_reads
      reads = []
      counter = lambda do |_name, _started, _finished, _id, payload|
        reads << payload[:sql] if payload[:sql].to_s.match?(/FROM [`"]chat_proposals[`"]/i) && !payload[:cached]
      end
      ActiveSupport::Notifications.subscribed(counter, "sql.active_record") { yield }
      reads
    end

    it "returns the Job items #call returns without reading the pending proposals" do
      _, job = confirmed_job_proposal(title: "Proposal Job")
      ChatProposal.create!(chat_session: session, slug: "pending-job", title: "Pending job", body: "Body", kind: "job")

      items = nil
      items_reads = proposal_reads { items = described_class.items(session) }
      call_reads = proposal_reads { described_class.call(session) }

      expect(items).to eq(items_for(session))
      expect(items.sole).to include(kind: "job", job_id: job.id)
      expect(items_reads.size).to be < call_reads.size
    end
  end

  describe "#call pending proposals" do
    def pending_proposals_for(session)
      described_class.call(session).fetch(:pending_proposals)
    end

    it "includes pending Job and Epic proposals for the session" do
      job_proposal = ChatProposal.create!(chat_session: session, slug: "pending-job", title: "Pending job", body: "Body", kind: "job")
      epic_proposal = ChatProposal.create!(chat_session: session, slug: "pending-epic", title: "Pending epic", body: "Body", kind: "epic")

      result = pending_proposals_for(session)

      expect(result.map { |p| p[:id] }).to contain_exactly(job_proposal.id, epic_proposal.id)
      expect(result.map { |p| p[:kind] }).to contain_exactly("job", "epic")
    end

    it "excludes confirmed, rejected, and withdrawn proposals" do
      ChatProposal.create!(chat_session: session, slug: "confirmed", title: "Confirmed", body: "Body", kind: "job", state: "confirmed")
      ChatProposal.create!(chat_session: session, slug: "rejected", title: "Rejected", body: "Body", kind: "job", state: "rejected")
      ChatProposal.create!(chat_session: session, slug: "withdrawn", title: "Withdrawn", body: "Body", kind: "job", state: "withdrawn")

      expect(pending_proposals_for(session)).to be_empty
    end

    it "excludes a github_issue proposal and an Epic's own child proposals" do
      ChatProposal.create!(chat_session: session, slug: "github-issue", title: "Filed issue", body: "Body", kind: "github_issue")
      epic_proposal = ChatProposal.create!(chat_session: session, slug: "parent-epic", title: "Parent epic", body: "Body", kind: "epic")
      ChatProposal.create!(chat_session: session, slug: "child-job", title: "Child job", body: "Body", kind: "job", parent_proposal: epic_proposal)

      result = pending_proposals_for(session)

      expect(result.map { |p| p[:id] }).to eq([ epic_proposal.id ])
    end

    it "does not include pending proposals from a different chat session" do
      other_session = ChatSession.create!(repository: repository, user: user)
      ChatProposal.create!(chat_session: other_session, slug: "other-chat", title: "Other chat's job", body: "Body", kind: "job")

      expect(pending_proposals_for(session)).to be_empty
    end
  end
end
