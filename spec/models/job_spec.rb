require "rails_helper"
require "tmpdir"
require "fileutils"

RSpec.describe Job, :ci_only do
  include ActiveJob::TestHelper

  before do
    clear_enqueued_jobs
  end

  describe "main_grader Epic invariant" do
    let(:owner) { Factories.user }
    let(:repo) { Factories.repository(user: owner) }
    let(:epic) { Factories.epic(user: owner, repository: repo) }

    it "rejects creating a main_grader Job with an Epic" do
      job = repo.jobs.new(user: owner, kind: "main_grader", epic: epic)

      expect(job).not_to be_valid
      expect(job.errors[:base]).to include(Job::MAIN_GRADER_EPIC_ERROR)
    end

    it "rejects assigning an Epic to an existing main_grader Job" do
      job = repo.jobs.create!(user: owner, kind: "main_grader")

      expect { job.update!(epic_id: epic.id) }.to raise_error(ActiveRecord::RecordInvalid) { |error| expect(error.record.errors[:base]).to be_present }
      expect(job.reload.epic_id).to be_nil
    end

    it "classifies ingested issues and excludes infrastructure Jobs" do
      issue = Job.create!(user: owner, repository: repo, issue_number: 5)
      grader = repo.jobs.create!(user: owner, kind: "main_grader")
      grader.update_columns(state: "triaging", triaging_reason: "classifier_pending")

      expect(issue.ingestion_classifiable?).to be(true)
      expect(grader.ingestion_classifiable?).to be(false)
      expect(Job::Kind.classifiable_values).to match_array(
        Job::Kind.entries.select { |entry| entry.classifiable && !entry.infrastructure }.map(&:kind)
      )
    end
  end

  describe "branch name validation" do
    let(:user) { Factories.user }
    let(:repository) { Factories.repository(user: user) }

    it "rejects branch names that Git could interpret as options" do
      job = Job.new(user: user, repository: repository, issue_number: 1, branch_name: "-detach")

      expect(job).not_to be_valid
      expect(job.errors.where(:branch_name, :invalid_branch_name)).to be_present
    end
  end

  describe "#slug" do
    it "returns the canonical Job slug" do
      job = Factories.job_record

      expect(job.slug).to eq("JOB-#{job.id}")
    end

    # Regression: recurring Jobs share one truncated title base, and the
    # numbered suffix had every Job created at the same moment pick the same
    # "next free" slug; all but one failed on the unique index.
    it "gives Jobs created at the same moment distinct stored slugs" do
      title = "Scheduled coworker task: Journaling for 2026-11-16 and onward"
      Factories.job_record(issue_title: title, issue_number: 501)
      # Roll back each insert so both creators see exactly the same occupied base.
      slugs = []
      [ 502, 503 ].each do |number|
        Job.transaction(requires_new: true) do
          slugs << Factories.job_record(issue_title: title, issue_number: number)[:slug]
          raise ActiveRecord::Rollback
        end
      end

      expect(slugs.uniq).to eq(slugs)
      expect(slugs).to all(start_with("scheduled-coworker-task-journaling-for-2026"))
    end

    # Regression: two coworkers' journaling tasks share a name and fire at the
    # same minute, so both Jobs get the same title. Both saw the free base
    # slug before either inserted, and the second insert failed on the unique
    # index every night. A lost insert race now takes a suffixed slug.
    it "takes a suffixed slug when a concurrent create claimed the base after the check" do
      title = "Scheduled coworker task: Journaling for 2026-12-03"
      winner = Factories.job_record(issue_title: title, issue_number: 601)
      base = winner[:slug]
      allow(Job).to receive(:where).and_call_original
      allow(Job).to receive(:where).with(slug: base).and_return(Job.none)

      loser = Factories.job_record(issue_title: title, issue_number: 602)

      expect(loser).to be_persisted
      expect(loser[:slug]).to start_with(base.first(43)).and(satisfy { |slug| slug != base })
    end
  end

  describe "slug insert race detection" do
    it "does not call it the slug race when no Job holds the slug, whatever the violation message says" do
      repo = Factories.repository
      job = repo.jobs.build(user: repo.user, issue_number: 611, issue_title: "No such slug held")
      # Simulate an unrelated unique constraint whose diagnostic mentions slug.
      collision = ActiveRecord::RecordNotUnique.new("duplicate slug")
      allow(Job.connection).to receive(:insert).and_wrap_original do |insert, *args, **kwargs|
        if args[1] == "Job Create" && collision
          error = collision
          collision = nil
          raise error
        end
        insert.call(*args, **kwargs)
      end

      expect { job.save! }.to raise_error(ActiveRecord::RecordNotUnique)
      expect(job).not_to be_persisted
    end

    it "treats a lost insert as the slug race when another Job holds the slug" do
      job = Factories.job_record(issue_title: "Slug race holder", issue_number: 612)
      allow(Job).to receive(:where).and_call_original
      allow(Job).to receive(:where).with(slug: job[:slug]).and_return(Job.none)

      fresh = Factories.job_record(issue_title: job.issue_title, issue_number: 613)

      expect(fresh.reload[:slug]).to be_present
      expect(fresh[:slug]).not_to eq(job[:slug])
      expect(job.reload[:slug]).to eq("slug-race-holder")
    end
  end

  describe "#discussion_chat" do
    it "returns nil when no chat has been attached" do
      job = Factories.job_record

      expect(job.discussion_chat).to be_nil
    end

    it "returns the earliest attached chat session" do
      job = Factories.job_record
      older_chat = ChatSession.create!(user: job.user, repository: job.repository)
      newer_chat = ChatSession.create!(user: job.user, repository: job.repository)
      job.chat_attachments.create!(chat_session: newer_chat)
      job.chat_attachments.create!(chat_session: older_chat, attached_at: 1.hour.ago)

      expect(job.discussion_chat).to eq(older_chat)
    end

    it "skips soft-deleted chat sessions" do
      job = Factories.job_record
      deleted_chat = ChatSession.create!(user: job.user, repository: job.repository)
      active_chat = ChatSession.create!(user: job.user, repository: job.repository)
      job.chat_attachments.create!(chat_session: deleted_chat, attached_at: 1.hour.ago)
      job.chat_attachments.create!(chat_session: active_chat)
      deleted_chat.soft_delete_by!(job.user)

      expect(job.discussion_chat).to eq(active_chat)
    end

    it "is destroyed along with the job" do
      job = Factories.job_record
      chat = ChatSession.create!(user: job.user, repository: job.repository)
      attachment = job.chat_attachments.create!(chat_session: chat)

      job.destroy!

      expect(ChatAttachment.exists?(attachment.id)).to be(false)
      expect(ChatSession.exists?(chat.id)).to be(true)
    end
  end

  describe "owner defaulting on create" do
    it "defaults owner_user to the creating user when none is given" do
      creator = Factories.user
      repo = Factories.repository(user: creator)

      job = Job.create!(user: creator, repository: repo, issue_number: 4242)

      expect(job.owner_user_id).to eq(creator.id)
    end

    it "keeps an explicitly assigned owner_user (e.g. Epic assignment)" do
      creator = Factories.user
      assignee = Factories.user
      repo = Factories.repository(user: creator)

      job = Job.create!(user: creator, repository: repo, issue_number: 4243, owner_user: assignee)

      expect(job.owner_user_id).to eq(assignee.id)
    end

    it "leaves Epic children unowned so ownership can follow the Epic" do
      creator = Factories.user
      repo = Factories.repository(user: creator)
      epic = Factories.epic(user: creator, repository: repo)

      job = Job.create!(user: creator, repository: repo, epic: epic, issue_number: 4244)

      expect(job.owner_user_id).to be_nil
    end
  end

  describe ".effectively_owned_by" do
    it "matches jobs owned by the user and the user's own NULL-owner jobs, not others'" do
      me = Factories.user
      other = Factories.user
      repo = Factories.repository(user: me)
      other_repo = Factories.repository(user: other)

      owned = Factories.job_record(repository: repo, issue_number: 1, owner_user: me)
      legacy_mine = Factories.job_record(repository: repo, issue_number: 2, user: me)
      legacy_mine.update_column(:owner_user_id, nil)
      legacy_theirs = Factories.job_record(repository: other_repo, issue_number: 3, user: other)
      legacy_theirs.update_column(:owner_user_id, nil)

      result = Job.effectively_owned_by(me)

      expect(result).to include(owned, legacy_mine)
      expect(result).not_to include(legacy_theirs)
    end
  end

  describe ".open_threads" do
    it "excludes closed and no-change-needed jobs" do
      backlog = Factories.job_record(state: "backlog", issue_number: 4)
      open_job = Factories.job_record(state: "running", issue_number: 1)
      closed = Factories.job_record(state: "closed", issue_number: 2)
      no_change_needed = Factories.job_record(state: "no_change_needed", issue_number: 3)

      result = described_class.open_threads

      expect(result).to include(backlog)
      expect(result).to include(open_job)
      expect(result).not_to include(closed, no_change_needed)
    end
  end

  describe "#previewable?" do
    it "allows implemented, approved, and landing jobs" do
      expect(Factories.job_record(state: "implemented")).to be_previewable
      expect(Factories.job_record(state: "approved")).to be_previewable
      expect(Factories.job_record(state: "landing")).to be_previewable
    end

    it "rejects jobs before implementation" do
      expect(Factories.job_record(state: "running")).not_to be_previewable
    end

    it "allows a closed job that has landed with a merged commit sha (post-land preview)" do
      expect(Factories.job_record(state: "closed", landed_sha: "abc123")).to be_previewable
    end

    it "rejects a closed job with no merged commit sha" do
      expect(Factories.job_record(state: "closed", landed_sha: nil)).not_to be_previewable
    end
  end

  describe "#deployable?" do
    it "allows implemented, approved, and landing jobs" do
      expect(Factories.job_record(state: "implemented")).to be_deployable
      expect(Factories.job_record(state: "approved")).to be_deployable
      expect(Factories.job_record(state: "landing")).to be_deployable
    end

    it "rejects jobs before implementation" do
      expect(Factories.job_record(state: "running")).not_to be_deployable
    end

    it "allows a closed job that has landed with a merged commit sha (redeploy)" do
      expect(Factories.job_record(state: "closed", landed_sha: "abc123")).to be_deployable
    end

    it "rejects a closed job with no merged commit sha" do
      expect(Factories.job_record(state: "closed", landed_sha: nil)).not_to be_deployable
    end
  end

  describe "#visual_review_runnable?" do
    it "allows implemented and approved jobs with no active run" do
      expect(Factories.job_record(state: "implemented")).to be_visual_review_runnable
      expect(Factories.job_record(state: "approved")).to be_visual_review_runnable
    end

    it "rejects jobs before implementation" do
      expect(Factories.job_record(state: "running")).not_to be_visual_review_runnable
    end

    it "rejects a landing job (unlike previewable?)" do
      expect(Factories.job_record(state: "landing")).not_to be_visual_review_runnable
    end

    it "rejects a job with an active run" do
      job = Factories.job_record(state: "implemented")
      job.runs.create!(trigger_kind: "manual_visual_review", agent_provider: job.agent_provider)

      expect(job.reload).not_to be_visual_review_runnable
    end

    it "rejects a job owned by an active WorkUnit even when no Run is active" do
      job = Factories.job_record(state: "implemented")
      workflow = Workflow.create!(job: job, trigger_kind: "manual_visual_review", state: "queued")
      intent = WorkIntent.create!(
        kind: "manual_visual_review",
        state: "requested",
        repository: job.repository,
        scope_type: "job",
        scope_id: job.id,
        actor: job.user,
        source_type: "spec"
      )
      unit = WorkUnit.create!(
        work_intent: intent,
        kind: "manual_visual_review",
        state: "running",
        repository: job.repository,
        scope_type: "job",
        scope_id: job.id,
        workflow: workflow
      )
      unit.work_unit_members.create!(job: job, role: "primary")

      expect(job.reload).to be_active_runtime_work
      expect(job).not_to be_visual_review_runnable
    end
  end

  describe "#visual_diff_runnable?" do
    it "allows implemented, approved, and landing jobs with no active run" do
      expect(Factories.job_record(state: "implemented")).to be_visual_diff_runnable
      expect(Factories.job_record(state: "approved")).to be_visual_diff_runnable
      expect(Factories.job_record(state: "landing")).to be_visual_diff_runnable
    end

    it "rejects jobs before implementation and closed jobs" do
      expect(Factories.job_record(state: "running")).not_to be_visual_diff_runnable
      expect(Factories.job_record(state: "closed", landed_sha: "abc123")).not_to be_visual_diff_runnable
    end

    it "rejects a job with active runtime work" do
      job = Factories.job_record(state: "approved")
      job.runs.create!(trigger_kind: "visual_diff", agent_provider: job.agent_provider)

      expect(job.reload).not_to be_visual_diff_runnable
    end
  end

  describe "fork base branch (fork -> upstream)" do
    let_it_be(:repo_owner) { Factories.user }
    let(:upstream) { Factories.repository(user: repo_owner, owner: "upstream-org", name: "project", default_branch: "main") }
    let(:fork_repo) do
      Factories.repository(user: repo_owner, owner: "fork-user", name: "project", default_branch: "main", upstream_repository: upstream)
    end

    it "bases a fork Job on the in-instance upstream's default branch" do
      job = Factories.job_record(repository: fork_repo)

      expect(job.base_repository).to eq(upstream)
      expect(job.base_default_branch).to eq("main")
      expect(job.effective_base_branch).to eq("main")
      expect(job.base_on_upstream_default?).to be(true)
    end

    it "does not upstream-base a non-fork Job" do
      plain = Factories.repository(user: repo_owner, owner: "solo", name: "app", default_branch: "main")
      job = Factories.job_record(repository: plain)

      expect(job.base_repository).to eq(plain)
      expect(job.base_on_upstream_default?).to be(false)
    end

    it "does not upstream-base a fork whose upstream is only an external slug (not in-instance)" do
      external = Factories.repository(user: repo_owner, owner: "fork-user", name: "ext", upstream_owner: "someone", upstream_name: "ext")
      job = Factories.job_record(repository: external)

      expect(external.fork?).to be(true)
      expect(external.fork_syncable?).to be(false)
      expect(job.base_on_upstream_default?).to be(false)
    end
  end

  describe "epic title snapshot" do
    it "stores the Epic title when assigned" do
      epic = Factories.epic(title: "Migration train")
      job = Factories.job_record(user: epic.user, repository: epic.repository, epic: epic)

      expect(job.reload.epic_title).to eq("Migration train")
    end

    it "clears the Epic title when removed from an Epic" do
      epic = Factories.epic(title: "Migration train")
      job = Factories.job_record(user: epic.user, repository: epic.repository, epic: epic)

      job.update!(epic: nil)

      expect(job.reload.epic_title).to be_nil
    end
  end

  describe "app events", :app_events do
    it "broadcasts a compact event when created" do
      repo = Factories.repository

      allow(AppUserChannel).to receive(:broadcast_to).and_call_original

      created = Job.create!(user: repo.user, repository: repo, issue_number: 44)

      expect(AppUserChannel).to have_received(:broadcast_to).with(
        repo.user,
        hash_including(
          "type" => "job.updated",
          "resource" => "job",
          "id" => created.id,
          "changed" => include("job.created", "issue_number", "repository_id"),
          "payload" => {
            "fields" => hash_including(
              "state" => "triaging",
              "issue_title" => nil,
              "title_pending" => false
            )
          }
        )
      )
    end

    it "broadcasts changed dashboard-relevant fields when updated" do
      job = Factories.job_record(state: "triaging", issue_title: "Repair the forum")
      job.update_columns(issue_title: "Repair the basilica")

      allow(AppUserChannel).to receive(:broadcast_to).and_call_original

      expect { job.update!(state: "queued") }.to change(job, :entity_revision).by(1)

      expect(AppUserChannel).to have_received(:broadcast_to).with(
        job.user,
        hash_including(
          "type" => "job.updated",
          "resource" => "job",
          "id" => job.id,
          "changed" => include("job.updated", "state"),
          "payload" => {
            "fields" => hash_including(
              "state" => "queued",
              "issue_title" => "Repair the basilica",
              "issue_body" => job.issue_body,
              "entity_revision" => job.entity_revision
            )
          }
        )
      )
    end

    it "refreshes linked chat status when the Job state changes" do
      allow(AppUserChannel).to receive(:broadcast_to)
      job = Factories.job_record(state: "implemented")
      chat_session = ChatSession.create!(user: job.user)
      ChatProposal.create!(
        chat_session: chat_session,
        job: job,
        kind: "job",
        state: "confirmed",
        slug: "linked-proposal",
        title: "Linked proposal",
        body: "Do the thing."
      )

      job.update!(state: "approved")

      expect(AppUserChannel).to have_received(:broadcast_to).with(
        job.user,
        hash_including(
          "type" => "chat.updated",
          "resource" => "chat",
          "id" => chat_session.id,
          "payload" => hash_including("action" => "job_status_changed", "job_id" => job.id, "item" => hash_including("job_id" => job.id))
        )
      ).once
    end

    it "does not refresh linked chat status for Job metadata changes" do
      allow(AppUserChannel).to receive(:broadcast_to)
      job = Factories.job_record(issue_title: "Original title")
      chat_session = ChatSession.create!(user: job.user)
      ChatProposal.create!(
        chat_session: chat_session,
        job: job,
        kind: "job",
        state: "confirmed",
        slug: "linked-proposal",
        title: "Linked proposal",
        body: "Do the thing."
      )

      job.update!(issue_title: "Revised title")

      expect(AppUserChannel).not_to have_received(:broadcast_to).with(
        job.user,
        hash_including(
          "type" => "chat.updated",
          "payload" => hash_including("action" => "job_status_changed", "job_id" => job.id, "item" => hash_including("job_id" => job.id))
        )
      )
    end
  end

  describe "queued chat pending actions" do
    it "promotes matching queued actions when the Job becomes implemented" do
      repo = Factories.repository
      chat = ChatSession.create!(user: repo.user, repository: repo)
      job = Factories.job_record(user: repo.user, repository: repo, state: "running")
      matching = chat.pending_actions.create!(
        action: "submit_chat_feedback",
        state: "queued",
        payload: { "job_id" => job.id, "feedback" => "Please tighten this." }
      )
      other = chat.pending_actions.create!(
        action: "submit_chat_feedback",
        state: "queued",
        payload: { "job_id" => Factories.job_record(user: repo.user, repository: repo, state: "running").id, "feedback" => "Leave this waiting." }
      )
      allow(AppEvents).to receive(:broadcast)

      job.mark_implemented!

      expect(matching.reload).to be_pending
      expect(other.reload).to be_queued
      expect(AppEvents).to have_received(:broadcast).with(
        hash_including(
          user: repo.user,
          resource: "chat",
          id: chat.id,
          changed: [ "pending_action_updated" ],
          payload: hash_including(action: "pending_action_updated", pending_action_id: matching.id, state: "pending")
        )
      )
    end

    it "cancels matching queued actions when the Job closes" do
      repo = Factories.repository
      chat = ChatSession.create!(user: repo.user, repository: repo)
      job = Factories.job_record(user: repo.user, repository: repo, state: "running")
      matching = chat.pending_actions.create!(
        action: "submit_chat_feedback",
        state: "queued",
        payload: { "job_id" => job.id, "feedback" => "Please tighten this." }
      )
      other = chat.pending_actions.create!(
        action: "submit_chat_feedback",
        state: "queued",
        payload: { "job_id" => Factories.job_record(user: repo.user, repository: repo, state: "running").id, "feedback" => "Leave this waiting." }
      )

      job.close!

      expect(matching.reload).to be_cancelled
      expect(other.reload).to be_queued
    end
  end

  describe ".with_latest_workflow_snapshot" do
    it "selects the newest workflow metadata without requiring a workflow row" do
      job_without_workflow = Factories.job_record(issue_number: 1, issue_title: "Survey the forum")
      job_with_workflows = Factories.job_record(repository: job_without_workflow.repository, issue_number: 2, issue_title: "Pave the road")
      older_workflow = Workflow.create!(
        job: job_with_workflows,
        trigger_kind: "initial",
        state: "failed",
        created_at: 2.hours.ago
      )
      latest_workflow = Workflow.create!(
        job: job_with_workflows,
        trigger_kind: "rebase",
        state: "running",
        created_at: 1.hour.ago
      )

      rows = described_class.where(id: [ job_without_workflow.id, job_with_workflows.id ])
                            .with_latest_workflow_snapshot
                            .index_by(&:id)

      expect(rows.fetch(job_without_workflow.id).latest_workflow_id).to be_nil
      expect(rows.fetch(job_without_workflow.id).latest_workflow_state).to eq("queued")
      expect(rows.fetch(job_without_workflow.id).latest_workflow_trigger_kind).to be_nil
      expect(rows.fetch(job_without_workflow.id).latest_workflow_created_at).to be_nil

      row = rows.fetch(job_with_workflows.id)
      expect(row.latest_workflow_id).to eq(latest_workflow.id)
      expect(row.latest_workflow_id).not_to eq(older_workflow.id)
      expect(row.latest_workflow_state).to eq("running")
      expect(row.latest_workflow_trigger_kind).to eq("rebase")
      expect(row.latest_workflow_created_at.to_i).to eq(latest_workflow.created_at.to_i)
    end

    it "prefers the most recently finished workflow over the most recently created one" do
      job = Factories.job_record(issue_number: 1, issue_title: "Resurface the forum")
      # WF-B was created more recently but finished (failed) earlier
      wf_b = Workflow.create!(
        job: job,
        trigger_kind: "retry",
        state: "failed",
        created_at: 1.hour.ago,
        finished_at: 30.minutes.ago
      )
      # WF-A was created earlier but resumed and finished (succeeded) just now
      wf_a = Workflow.create!(
        job: job,
        trigger_kind: "initial",
        state: "succeeded",
        created_at: 2.hours.ago,
        finished_at: 1.minute.ago
      )

      row = described_class.where(id: job.id).with_latest_workflow_snapshot.first

      expect(row.latest_workflow_id).to eq(wf_a.id)
      expect(row.latest_workflow_state).to eq("succeeded")
      expect(row.latest_workflow_trigger_kind).to eq("initial")
    end

    it "ranks an in-progress workflow ahead of a more recently created but finished workflow" do
      job = Factories.job_record(issue_number: 2, issue_title: "Grade the via")
      # WF-B created more recently but already failed
      Workflow.create!(
        job: job,
        trigger_kind: "retry",
        state: "failed",
        created_at: 1.hour.ago,
        finished_at: 45.minutes.ago
      )
      # WF-A created earlier and still running (finished_at is NULL)
      wf_a = Workflow.create!(
        job: job,
        trigger_kind: "initial",
        state: "running",
        created_at: 2.hours.ago,
        finished_at: nil
      )

      row = described_class.where(id: job.id).with_latest_workflow_snapshot.first

      expect(row.latest_workflow_id).to eq(wf_a.id)
      expect(row.latest_workflow_state).to eq("running")
    end
  end

  describe ".latest_workflow_refs_for" do
    it "returns the latest workflow id and state per job across batches, matching the snapshot scope" do
      repository = Factories.job_record(issue_number: 1, issue_title: "Empty").repository
      empty = described_class.find_by!(repository: repository, issue_number: 1)
      job = Factories.job_record(repository: repository, issue_number: 2, issue_title: "Busy")
      Workflow.create!(job: job, trigger_kind: "retry", state: "failed", created_at: 1.hour.ago, finished_at: 30.minutes.ago)
      latest = Workflow.create!(job: job, trigger_kind: "initial", state: "succeeded", created_at: 2.hours.ago, finished_at: 1.minute.ago)

      refs = described_class.latest_workflow_refs_for([ empty.id, job.id, job.id, nil ], batch_size: 1)

      expect(refs.fetch(job.id)).to eq([ latest.id, "succeeded" ])
      expect(refs.fetch(empty.id)).to eq([ nil, nil ])
      snapshot = described_class.where(id: job.id).with_latest_workflow_snapshot.first
      expect(refs.fetch(job.id)).to eq([ snapshot.latest_workflow_id, snapshot.latest_workflow_state ])
    end

    it "returns an empty hash for no ids" do
      expect(described_class.latest_workflow_refs_for([])).to eq({})
    end
  end

  describe "#latest_workflow" do
    it "prefers the most recently finished workflow over the most recently created one" do
      job = Factories.job_record(issue_number: 1, issue_title: "Pave the forum")
      wf_b = Workflow.create!(
        job: job,
        trigger_kind: "retry",
        state: "failed",
        created_at: 1.hour.ago,
        finished_at: 30.minutes.ago
      )
      wf_a = Workflow.create!(
        job: job,
        trigger_kind: "initial",
        state: "succeeded",
        created_at: 2.hours.ago,
        finished_at: 1.minute.ago
      )

      expect(job.reload.latest_workflow).to eq(wf_a)
    end

    it "ranks an in-progress workflow (nil finished_at) ahead of a finished one" do
      job = Factories.job_record(issue_number: 2, issue_title: "Raise the aqueduct")
      Workflow.create!(
        job: job,
        trigger_kind: "retry",
        state: "failed",
        created_at: 1.hour.ago,
        finished_at: 45.minutes.ago
      )
      wf_running = Workflow.create!(
        job: job,
        trigger_kind: "initial",
        state: "running",
        created_at: 2.hours.ago,
        finished_at: nil
      )

      expect(job.reload.latest_workflow).to eq(wf_running)
    end
  end

  describe ".without_active_runtime_work" do
    it "excludes jobs with queued or running workflows" do
      idle = Factories.job_record(issue_number: 1, issue_title: "Ready")
      queued = Factories.job_record(repository: idle.repository, issue_number: 2, issue_title: "Queued workflow")
      running = Factories.job_record(repository: idle.repository, issue_number: 3, issue_title: "Running workflow")
      terminal = Factories.job_record(repository: idle.repository, issue_number: 4, issue_title: "Done workflow")

      attach_work_unit(Workflow.create!(job: queued, trigger_kind: "manual", state: "queued"))
      attach_work_unit(Workflow.create!(job: running, trigger_kind: "manual", state: "running"))
      Workflow.create!(job: terminal, trigger_kind: "manual", state: "succeeded")

      expect(described_class.where(id: [ idle.id, queued.id, running.id, terminal.id ]).without_active_runtime_work).to contain_exactly(
        idle,
        terminal
      )
    end

    it "excludes jobs owned by an active work unit even when their direct workflow is not active" do
      primary = Factories.job_record(issue_number: 21, issue_title: "Primary")
      member = Factories.job_record(repository: primary.repository, issue_number: 22, issue_title: "Member")
      idle = Factories.job_record(repository: primary.repository, issue_number: 23, issue_title: "Ready")
      workflow = Workflow.create!(job: primary, trigger_kind: "merge_train", state: "running")
      intent = WorkIntent.create!(
        kind: "merge_train",
        state: "requested",
        repository: primary.repository,
        scope_type: "job",
        scope_id: primary.id
      )
      unit = WorkUnit.create!(
        work_intent: intent,
        kind: "merge_train",
        state: "running",
        repository: primary.repository,
        scope_type: "job",
        scope_id: primary.id,
        workflow: workflow
      )
      unit.work_unit_members.create!(job: primary, role: "primary")
      unit.work_unit_members.create!(job: member, role: "member")

      expect(described_class.where(id: [ primary.id, member.id, idle.id ]).without_active_runtime_work).to contain_exactly(idle)
    end

    it "includes every job when nothing is active" do
      idle = Factories.job_record(issue_number: 11, issue_title: "Ready")
      terminal = Factories.job_record(repository: idle.repository, issue_number: 12, issue_title: "Done")
      Workflow.create!(job: terminal, trigger_kind: "manual", state: "succeeded")

      expect(described_class.where(id: [ idle.id, terminal.id ]).without_active_runtime_work).to contain_exactly(idle, terminal)
    end

    # The correlated NOT EXISTS survived on its own, but the Inbox preset ORs it
    # with four more subqueries over `jobs`, and there MySQL rewrote it into an
    # anti-join, lost the correlation, and materialized it with a full scan of
    # `workflows` (19,415 rows, 329MB) -- 10.2s cold to count 4 rows.
    it "does not reference workflows as a subquery" do
      sql = described_class.all.without_active_runtime_work.to_sql

      expect(sql).not_to match(/workflows/i)
      expect(sql).not_to match(/NOT EXISTS/i)
    end
  end

  describe "approval eligibility with runtime work" do
    it "keeps an implemented Job approvable for every registered active workflow kind" do
      Workflow::TriggerKind.values.each do |trigger_kind|
        job = Factories.job_record(state: "implemented")
        Run.create!(job: job, trigger_kind: trigger_kind, state: "running", agent_provider: job.agent_provider)

        expect(job.reload).to be_may_approve, "expected #{trigger_kind} Run not to block approval"
        expect(job.can_add_job_approval?(job.user)).to be(true), "expected #{trigger_kind} Run not to block an approval vote"
      end
    end

    it "keeps an implemented Job approvable with queued and running WorkUnits" do
      %w[queued running].each do |state|
        job = Factories.job_record(state: "implemented")
        workflow = Workflow.create!(job: job, trigger_kind: "initial", state: state)
        attach_work_unit(workflow, kind: "initial", state: state)

        expect(job.reload).to be_may_approve
        expect(job.can_add_job_approval?(job.user)).to be(true)
      end
    end
  end

  describe "thread state machine" do
    it "starts as an open thread" do
      job = Factories.job_with_run
      expect(job).to be_open
    end

    it "transitions queued → closed via close!" do
      job = Factories.job_with_run
      expect { job.close! }.to change(job, :state).from("queued").to("closed")
    end

    it "captures finished_at on close" do
      job = Factories.job_with_run
      freeze_time do
        job.close!
        expect(job.finished_at).to eq(Time.current)
      end
    end

    it "resets commits_behind_base to nil on close" do
      job = Factories.job_with_run
      job.update_columns(commits_behind_base: 7)
      job.close!
      expect(job.reload.commits_behind_base).to be_nil
    end

    it "stores closure_reason via close_with_reason!" do
      job = Factories.job_with_run
      job.close_with_reason!("obsolete")
      expect(job).to be_closed
      expect(job.closure_reason).to eq("obsolete")
    end

    it "stores a legacy closure reason under its registered name" do
      job = Factories.job_with_run
      job.close_with_reason!("no_changes")
      expect(job.closure_reason).to eq("not_needed")
    end

    it "closes main_grader jobs instead of leaving them implemented" do
      user = Factories.user
      repository = Factories.repository(user: user)
      job = Job.create!(
        user: user,
        owner_user: user,
        repository: repository,
        kind: "main_grader",
        issue_title: "main_grader:abc123",
        issue_number: nil,
        state: "running"
      )

      freeze_time do
        expect { job.mark_implemented! }
          .to change(job, :state).from("running").to("closed")

        expect(job.closure_reason).to eq(Job::MAIN_GRADER_CLOSURE_REASON)
        expect(job.finished_at).to eq(Time.current)
      end
    end

    it "may_close? is false for an already-closed job" do
      job = Factories.job_with_run
      job.close!
      expect(job.may_close?).to be false
    end

    it "may_reopen? is true only for closed jobs" do
      job = Factories.job_with_run
      expect(job.may_reopen?).to be false
      job.close!
      expect(job.may_reopen?).to be true
    end

    it "reopen! transitions closed → triaging and clears closure_reason + finished_at" do
      job = Factories.job_with_run
      job.close_with_reason!("cancelled")
      expect(job.closure_reason).to eq("cancelled")
      expect(job.finished_at).to be_present

      job.reopen!
      job.save!

      expect(job.state).to eq("triaging")
      expect(job.closure_reason).to be_nil
      expect(job.finished_at).to be_nil
    end

    it "reopen does not un-cancel cancelled Runs" do
      job = Factories.job
      run = job.initial_run
      run.start!; run.save!
      job.cancel_active_runs_and_close!("cancelled")
      expect(run.reload.state).to eq("cancelled")

      job.reopen!
      job.save!
      expect(run.reload.state).to eq("cancelled")  # the cancelled invocation
      # really did stop — reopen
      # is about the thread, not
      # the Run
    end

    # An old workflow with no WorkUnit was invisible to the ownership-based
    # cancel and stayed blocked under the closed Job.
    it "cancels an active workflow that has no WorkUnit when closing the job" do
      job = Factories.job_record(state: "running")
      orphan = job.workflows.create!(trigger_kind: "coding_handoff", state: "blocked", agent_provider: "claude")

      job.cancel_active_runs_and_close!("cancelled")

      expect(job.reload).to be_closed
      expect(orphan.reload.state).to eq("cancelled")
    end

    it "cancels active WorkUnit ownership when closing the job" do
      job = Factories.job_record(state: "running")
      intent = WorkIntent.create!(
        kind: "initial",
        state: "requested",
        repository: job.repository,
        scope_type: "job",
        scope_id: job.id,
        actor: job.user,
        source_type: "spec"
      )
      unit = WorkUnit.create!(
        work_intent: intent,
        kind: "initial",
        state: "running",
        repository: job.repository,
        scope_type: "job",
        scope_id: job.id
      )
      unit.work_unit_members.create!(job: job, role: "primary")

      job.cancel_active_runs_and_close!("cancelled")

      expect(job.reload).to be_closed
      expect(unit.reload).to be_cancelled
      expect(unit.preemption_reason).to eq("operator_cancelled")
      expect(job).not_to be_active_runtime_work
    end

    it "atomically retires a zero-run coding handoff and cannot be revived by its delayed admission callback" do
      job = Factories.job_record(state: "implemented", branch_name: "syrus/direct-zero-run-handoff")
      workflow = WorkUnits::Launcher.instantiate(
        kind: "coding_handoff",
        job: job,
        idempotency_key: "zero-run-coding-handoff"
      )
      unit = workflow.work_unit
      intent = unit.work_intent
      step = workflow.steps.order(:position).first

      expect(workflow.runs).to be_empty
      expect(unit.work_unit_locks.active).to exist

      job.cancel_active_runs_and_close!("cancelled")
      WorkflowPhaseAdmissionJob.perform_now(workflow.id, step.id)

      expect(job.reload).to have_attributes(state: "closed", closure_reason: "cancelled")
      expect(workflow.reload).to be_cancelled
      expect(workflow.runs).to be_empty
      expect(unit.reload).to have_attributes(state: "cancelled", preemption_reason: "operator_cancelled")
      expect(intent.reload).to be_cancelled
      expect(unit.work_unit_locks.active).to be_empty
      expect(job).not_to be_active_runtime_work
    end

    it "rolls runtime cancellation back when closing the Job fails" do
      job = Factories.job_record(state: "running")
      workflow = WorkUnits::Launcher.instantiate(
        kind: "coding_handoff",
        job: job,
        idempotency_key: "atomic-cancellation-rollback"
      )
      unit = workflow.work_unit

      expect { job.cancel_active_runs_and_close!("unknown_closure_reason") }.to raise_error(KeyError)
      expect(job.reload).to be_running
      expect(workflow.reload).to be_queued
      expect(unit.reload).to be_queued
      expect(unit.work_intent.reload).to be_requested
      expect(unit.work_unit_locks.active).to exist
    end

    it "finishes stale job-scoped WorkUnits when the job closes normally" do
      job = Factories.job_record(state: "landing")
      workflow = Workflow.create!(job: job, trigger_kind: "auto_merge", state: "succeeded", finished_at: 1.minute.ago)
      intent = WorkIntent.create!(
        kind: "auto_merge",
        state: "requested",
        repository: job.repository,
        scope_type: "job",
        scope_id: job.id,
        actor: job.user,
        source_type: "spec"
      )
      unit = WorkUnit.create!(
        work_intent: intent,
        kind: "auto_merge",
        state: "running",
        repository: job.repository,
        scope_type: "job",
        scope_id: job.id,
        workflow: workflow
      )
      unit.work_unit_members.create!(job: job, role: "primary")
      lock = unit.work_unit_locks.create!(lock_key: "spec:job-close:#{job.id}")

      job.close_with_reason!("pr_merged")

      expect(unit.reload).to be_succeeded
      expect(lock.reload).not_to be_active
    end

    it "finishes stale member WorkUnits when a member job closes normally" do
      owner = Factories.job_record(state: "landing")
      member = Factories.job_record(user: owner.user, repository: owner.repository, state: "landing")
      workflow = Workflow.create!(
        job: owner,
        trigger_kind: "merge_train",
        state: "succeeded",
        finished_at: 1.minute.ago
      )
      intent = WorkIntent.create!(
        kind: "merge_train",
        state: "requested",
        repository: owner.repository,
        scope_type: "repository",
        scope_id: owner.repository_id,
        actor: owner.user,
        source_type: "spec"
      )
      unit = WorkUnit.create!(
        work_intent: intent,
        kind: "job_bundle",
        state: "running",
        repository: owner.repository,
        scope_type: "repository",
        scope_id: owner.repository_id,
        workflow: workflow
      )
      unit.work_unit_members.create!(job: owner, role: "primary")
      unit.work_unit_members.create!(job: member, role: "member")
      lock = unit.work_unit_locks.create!(lock_key: "job:#{member.id}")

      member.close_with_reason!("pr_merged")

      expect(unit.reload).to be_succeeded
      expect(lock.reload).not_to be_active
    end

    it "preempts stale job-scoped WorkUnits with no Workflow when the job closes normally" do
      job = Factories.job_record(state: "failed")
      intent = WorkIntent.create!(
        kind: "retry",
        state: "requested",
        repository: job.repository,
        scope_type: "job",
        scope_id: job.id,
        actor: job.user,
        source_type: "spec"
      )
      unit = WorkUnit.create!(
        work_intent: intent,
        kind: "retry",
        state: "blocked",
        repository: job.repository,
        scope_type: "job",
        scope_id: job.id,
        blocked_reason: "admission_control"
      )
      unit.work_unit_members.create!(job: job, role: "primary")
      lock = unit.work_unit_locks.create!(lock_key: "spec:job-close-orphan:#{job.id}")

      job.close_with_reason!("cancelled")

      expect(unit.reload).to be_cancelled
      expect(unit.preemption_reason).to eq("job_closed")
      expect(lock.reload).not_to be_active
    end

    it "does not preempt job-scoped WorkUnits whose Workflow is still active while the job is closing" do
      job = Factories.job_record(state: "landing")
      workflow = Workflow.create!(job: job, trigger_kind: "auto_merge", state: "running", started_at: 1.minute.ago)
      intent = WorkIntent.create!(
        kind: "auto_merge",
        state: "requested",
        repository: job.repository,
        scope_type: "job",
        scope_id: job.id,
        actor: job.user,
        source_type: "spec"
      )
      unit = WorkUnit.create!(
        work_intent: intent,
        kind: "auto_merge",
        state: "running",
        repository: job.repository,
        scope_type: "job",
        scope_id: job.id,
        workflow: workflow
      )
      unit.work_unit_members.create!(job: job, role: "primary")

      job.close_with_reason!("pr_merged")

      expect(unit.reload).to be_running
    end

    it "cancels stale job-scoped WorkIntents with only terminal WorkUnits when the job closes normally" do
      job = Factories.job_record(state: "failed")
      workflow = Workflow.create!(
        job: job,
        trigger_kind: "ci_failure",
        state: "failed",
        finished_at: 1.minute.ago
      )
      intent = WorkIntent.create!(
        kind: "ci_failure",
        state: "requested",
        repository: job.repository,
        scope_type: "job",
        scope_id: job.id,
        actor: job.user,
        source_type: "spec"
      )
      unit = WorkUnit.create!(
        work_intent: intent,
        kind: "ci_failure",
        state: "failed",
        repository: job.repository,
        scope_type: "job",
        scope_id: job.id,
        workflow: workflow,
        finished_at: 1.minute.ago
      )
      unit.work_unit_members.create!(job: job, role: "primary")

      job.close_with_reason!("pr_merged")

      expect(intent.reload).to be_cancelled
      expect(intent.cancelled_at).to be_present
      expect(unit.reload).to be_failed
    end

    it "keeps job-scoped WorkIntents requested while they still have active WorkUnits" do
      job = Factories.job_record(state: "landing")
      workflow = Workflow.create!(job: job, trigger_kind: "auto_merge", state: "running", started_at: 1.minute.ago)
      intent = WorkIntent.create!(
        kind: "auto_merge",
        state: "requested",
        repository: job.repository,
        scope_type: "job",
        scope_id: job.id,
        actor: job.user,
        source_type: "spec"
      )
      unit = WorkUnit.create!(
        work_intent: intent,
        kind: "auto_merge",
        state: "running",
        repository: job.repository,
        scope_type: "job",
        scope_id: job.id,
        workflow: workflow
      )
      unit.work_unit_members.create!(job: job, role: "primary")

      job.close_with_reason!("pr_merged")

      expect(intent.reload).to be_requested
      expect(unit.reload).to be_running
    end

    it "cancels WorkUnit-owned active workflows when closing the job" do
      owner = Factories.job_record(state: "running")
      member = Factories.job_record(user: owner.user, repository: owner.repository, state: "running")
      workflow = Workflow.create!(
        job: owner,
        trigger_kind: "merge_train",
        state: "running",
        started_at: 5.minutes.ago
      )
      intent = WorkIntent.create!(
        kind: "merge_train",
        state: "requested",
        repository: owner.repository,
        scope_type: "job",
        scope_id: owner.id,
        actor: owner.user,
        source_type: "spec"
      )
      unit = WorkUnit.create!(
        work_intent: intent,
        kind: "merge_train",
        state: "running",
        repository: owner.repository,
        scope_type: "job",
        scope_id: owner.id,
        workflow: workflow
      )
      unit.work_unit_members.create!(job: owner, role: "primary")
      unit.work_unit_members.create!(job: member, role: "member")

      member.cancel_active_runs_and_close!("cancelled")

      expect(member.reload).to be_closed
      expect(workflow.reload).to be_cancelled
      expect(unit.reload).to be_cancelled
    end

    it "preempts WorkUnit-owned active workflows before manual rebase" do
      owner = Factories.job_record(state: "running")
      member = Factories.job_record(user: owner.user, repository: owner.repository, state: "running")
      workflow = Workflow.create!(
        job: owner,
        trigger_kind: "pr_comment",
        state: "running",
        started_at: 5.minutes.ago
      )
      intent = WorkIntent.create!(
        kind: "pr_comment",
        state: "requested",
        repository: owner.repository,
        scope_type: "job",
        scope_id: owner.id,
        actor: owner.user,
        source_type: "spec"
      )
      unit = WorkUnit.create!(
        work_intent: intent,
        kind: "pr_comment",
        state: "running",
        repository: owner.repository,
        scope_type: "job",
        scope_id: owner.id,
        workflow: workflow
      )
      unit.work_unit_members.create!(job: owner, role: "primary")
      unit.work_unit_members.create!(job: member, role: "member")

      expect(member.cancel_active_workflows_for_rebase!).to eq(true)

      expect(workflow.reload).to be_cancelled
      expect(workflow.artifact("cancelled_reason")).to eq(Workflow::SUPERSEDED_BY_REBASE_REASON)
      expect(unit.reload).to have_attributes(
        state: "cancelled",
        preemption_reason: Workflow::SUPERSEDED_BY_REBASE_REASON
      )
    end

    it "ignores legacy active workflows because WorkUnit ownership is authoritative" do
      job = Factories.job_record(state: "landing")
      Workflow.create!(job: job, trigger_kind: "auto_merge", state: "running")

      expect(job.active_runtime_workflows).to be_empty
    end

    describe "#stop_landing!" do
      it "cancels the active landing workflow and reverts the job to :implemented, clearing approval" do
        job = Factories.job_record(state: "implemented")
        job.approve!(via: "operator")
        job.start_landing!
        job.save!

        workflow = Workflow.create!(
          job: job,
          trigger_kind: "auto_merge",
          state: "running",
          started_at: 5.minutes.ago
        )
        intent = WorkIntent.create!(
          kind: "auto_merge",
          state: "requested",
          repository: job.repository,
          scope_type: "job",
          scope_id: job.id,
          actor: job.user,
          source_type: "spec"
        )
        unit = WorkUnit.create!(
          work_intent: intent,
          kind: "auto_merge",
          state: "running",
          repository: job.repository,
          scope_type: "job",
          scope_id: job.id,
          workflow: workflow
        )
        unit.work_unit_members.create!(job: job, role: "primary")

        job.stop_landing!

        expect(job.reload).to be_implemented
        expect(job.approved_at).to be_nil
        expect(job.approved_via).to be_nil
        expect(workflow.reload).to be_cancelled
        expect(workflow.artifact("cancelled_reason")).to eq("operator_stopped_landing")
        expect(unit.reload).to be_cancelled
      end

      it "does nothing when the job is not landing" do
        job = Factories.job_record(state: "implemented")

        expect { job.stop_landing! }.not_to change { job.reload.state }
      end

      it "falls back to fail_landing! when no active landing workflow is found" do
        job = Factories.job_record(state: "implemented")
        job.approve!(via: "operator")
        job.start_landing!
        job.save!

        job.stop_landing!

        expect(job.reload).to be_implemented
        expect(job.approved_at).to be_nil
      end
    end

    it "ignores auxiliary visual diff workflows when reporting active primary runtime work" do
      job = Factories.job_record(state: "running")
      visual_diff = Workflow.create!(job: job, trigger_kind: "visual_diff", state: "running")
      intent = WorkIntent.create!(kind: "visual_diff", state: "requested", scope_type: "job", scope_id: job.id)
      unit = WorkUnit.create!(
        work_intent: intent,
        kind: "visual_diff",
        state: "running",
        scope_type: "job",
        scope_id: job.id,
        workflow: visual_diff
      )
      unit.work_unit_members.create!(job: job, role: "primary")

      expect(job.active_runtime_workflows).to be_empty
    end

    it "approves an implemented job with approval metadata" do
      job = Factories.job_with_run
      job.update!(state: "implemented")

      freeze_time do
        expect {
          job.approve!(
            via: "operator",
            by_user: job.user,
            evidence: { "note" => "reviewed in Syrus" },
            at: Time.current
          )
        }.to change(job, :state).from("implemented").to("approved")

        expect(job.approved_at).to eq(Time.current)
        expect(job.approved_via).to eq("operator")
        expect(job.approved_by_user).to eq(job.user)
        expect(job.approval_evidence).to eq("note" => "reviewed in Syrus")
      end
    end

    it "moves an approved job into landing and then closed (post :merged removal)" do
      job = Factories.job_with_run
      job.update!(state: "implemented")
      job.approve!(via: "bulk", by_user: job.user)

      expect { job.start_landing! }.to change(job, :state).from("approved").to("landing")
      # :merged was removed (audit finding 2); merge path is now
      # close(closure_reason: "pr_merged") from :landing.
      expect { job.close_with_reason!("pr_merged") }.to change(job, :state).from("landing").to("closed")
      expect(job.finished_at).to be_present
      expect(job.closure_reason).to eq("pr_merged")
    end

    it "unapproves an approved job back to implemented and clears metadata" do
      job = Factories.job_with_run
      job.update!(state: "implemented")
      job.approve!(via: "operator", by_user: job.user, evidence: { "note" => "ship it" })

      expect { job.unapprove! }.to change(job, :state).from("approved").to("implemented")
      expect(job.approved_at).to be_nil
      expect(job.approved_via).to be_nil
      expect(job.approved_by_user).to be_nil
      expect(job.approval_evidence).to eq({})
    end

    it "does not allow unapproving a landing job" do
      job = Factories.job_with_run
      job.update!(state: "implemented")
      job.approve!(via: "operator", by_user: job.user)
      job.start_landing!

      expect(job.may_unapprove?).to be false
      expect { job.unapprove! }.to raise_error(AASM::InvalidTransition)
      expect(job.state).to eq("landing")
    end

    it "enters coding state from implemented via enter_local_mode" do
      job = Factories.job_record(state: "implemented")

      expect { job.enter_local_mode! }.to change(job, :state).from("implemented").to("coding")
    end

    it "exits coding state back to implemented via exit_local_mode" do
      job = Factories.job_record(state: "implemented")
      job.update_columns(state: "coding")

      expect { job.exit_local_mode! }.to change(job, :state).from("coding").to("implemented")
    end

    it "can close a job in coding state" do
      job = Factories.job_record(state: "implemented")
      job.update_columns(state: "coding")

      expect(job.may_close?).to be true
    end

    describe "#record_github_review_approval!" do
      it "creates a JobApproval for the reviewer and approves when policy is satisfied" do
        job = Factories.job_record(state: "implemented")
        submitted = 2.hours.ago

        # Pass the job owner as reviewer; SelfPolicy (default) requires the owner's approval
        expect {
          job.record_github_review_approval!(
            review_url: "https://github.com/acme/widgets/pull/7#pullrequestreview-1",
            approved_at: submitted,
            reviewer_user: job.user
          )
        }.to change { job.job_approvals.count }.by(1)
          .and change { job.reload.state }.from("implemented").to("approved")

        approval = job.job_approvals.find_by(user: job.user)
        expect(approval.approved_at).to be_within(1.second).of(submitted)
        expect(job.approved_via).to eq("github_review")
        expect(job.approval_evidence).to eq("github_review_url" => "https://github.com/acme/widgets/pull/7#pullrequestreview-1")
      end

      it "falls back to the job owner when reviewer_user is nil" do
        job = Factories.job_record(state: "implemented")

        job.record_github_review_approval!(
          review_url: "https://github.com/acme/widgets/pull/7#pullrequestreview-1",
          approved_at: Time.current
        )

        expect(job.job_approvals.find_by(user: job.user)).to be_present
        expect(job.reload.state).to eq("approved")
      end

      it "is idempotent: does not duplicate an existing JobApproval" do
        job = Factories.job_record
        job.update!(state: "implemented")
        job.job_approvals.create!(user: job.user, approved_at: 2.hours.ago)

        expect {
          job.record_github_review_approval!(
            review_url: "https://github.com/acme/widgets/pull/7#pullrequestreview-1",
            approved_at: 1.hour.ago,
            reviewer_user: job.user
          )
        }.not_to change { job.job_approvals.count }

        expect(job.reload.state).to eq("approved")
      end

      it "creates a JobApproval without approving when policy is not yet met" do
        repository = Factories.repository(review_policy: "two_person")
        owner = Factories.user
        job = Factories.job_record(user: owner, repository: repository, owner_user: owner)
        job.update!(state: "implemented")
        non_owner = Factories.user

        result = job.record_github_review_approval!(
          review_url: "https://github.com/acme/widgets/pull/7#pullrequestreview-1",
          approved_at: Time.current,
          reviewer_user: non_owner
        )

        expect(result).to be false
        expect(job.reload.state).to eq("implemented")
        expect(job.job_approvals.find_by(user: non_owner)).to be_present
      end

      it "returns false and does nothing when job cannot transition to approved" do
        job = Factories.job_record
        job.update!(state: "approved")

        expect {
          job.record_github_review_approval!(
            review_url: "https://github.com/acme/widgets/pull/7#pullrequestreview-1",
            approved_at: Time.current
          )
        }.not_to change { job.job_approvals.count }
      end

      it "approves an implemented Job while a chat_feedback workflow is active" do
        job = Factories.job_record(state: "implemented")
        attach_work_unit(Workflow.create!(job: job, trigger_kind: "chat_feedback", state: "running"))

        result = job.record_github_review_approval!(
          review_url: "https://github.com/acme/widgets/pull/7#pullrequestreview-1",
          approved_at: Time.current,
          reviewer_user: job.user
        )

        expect(result).not_to be false
        expect(job.reload.state).to eq("approved")
      end

      it "approves an implemented Job while a pr_comment workflow is queued" do
        job = Factories.job_record(state: "implemented")
        attach_work_unit(Workflow.create!(job: job, trigger_kind: "pr_comment", state: "queued"))

        result = job.record_github_review_approval!(
          review_url: "https://github.com/acme/widgets/pull/7#pullrequestreview-1",
          approved_at: Time.current,
          reviewer_user: job.user
        )

        expect(result).not_to be false
        expect(job.reload.state).to eq("approved")
      end

      it "does not approve a Job whose lifecycle state is still running" do
        job = Factories.job_record(state: "running")
        attach_work_unit(Workflow.create!(job: job, trigger_kind: "ci_failure", state: "running"))

        result = job.record_github_review_approval!(
          review_url: "https://github.com/acme/widgets/pull/7#pullrequestreview-1",
          approved_at: Time.current,
          reviewer_user: job.user
        )

        expect(result).to be false
        expect(job.reload.state).to eq("running")
        expect(job.job_approvals).to be_empty
      end

      it "does not move a running Job to implemented when a feedback workflow declines the approval" do
        job = Factories.job_record(state: "running")
        attach_work_unit(Workflow.create!(job: job, trigger_kind: "chat_feedback", state: "running"))

        job.record_github_review_approval!(
          review_url: "https://github.com/acme/widgets/pull/7#pullrequestreview-1",
          approved_at: Time.current,
          reviewer_user: job.user
        )

        expect(job.reload.state).to eq("running")
      end

      it "still approves under non-approval-blocking work" do
        job = Factories.job_record(state: "implemented")
        attach_work_unit(Workflow.create!(job: job, trigger_kind: "rebase", state: "running"))

        job.record_github_review_approval!(
          review_url: "https://github.com/acme/widgets/pull/7#pullrequestreview-1",
          approved_at: Time.current,
          reviewer_user: job.user
        )

        expect(job.reload.state).to eq("approved")
      end

      it "approves once the active feedback workflow reaches a terminal state" do
        job = Factories.job_record
        job.update!(state: "implemented")
        Workflow.create!(job: job, trigger_kind: "chat_feedback", state: "succeeded")

        result = job.record_github_review_approval!(
          review_url: "https://github.com/acme/widgets/pull/7#pullrequestreview-1",
          approved_at: Time.current,
          reviewer_user: job.user
        )

        expect(result).not_to be false
        expect(job.reload.state).to eq("approved")
      end
    end

    describe "#active_feedback_workflow?" do
      it "is true when a chat_feedback workflow is queued or running" do
        job = Factories.job_record
        attach_work_unit(Workflow.create!(job: job, trigger_kind: "chat_feedback", state: "queued"))

        expect(job.active_feedback_workflow?).to be true
      end

      it "is true when a pr_comment workflow is running" do
        job = Factories.job_record
        attach_work_unit(Workflow.create!(job: job, trigger_kind: "pr_comment", state: "running"))

        expect(job.active_feedback_workflow?).to be true
      end

      it "is true when a feedback work unit owns the job" do
        job = Factories.job_record
        workflow = Workflow.create!(job: job, trigger_kind: "chat_feedback", state: "running")
        intent = WorkIntent.create!(
          kind: "chat_feedback",
          state: "requested",
          repository: job.repository,
          scope_type: "job",
          scope_id: job.id,
          actor: job.user,
          source_type: "spec"
        )
        unit = WorkUnit.create!(
          work_intent: intent,
          kind: "chat_feedback",
          state: "running",
          repository: job.repository,
          scope_type: "job",
          scope_id: job.id,
          workflow: workflow
        )
        unit.work_unit_members.create!(job: job, role: "primary")

        expect(job.active_feedback_workflow?).to be true
      end

      it "is false when the only feedback workflow is terminal" do
        job = Factories.job_record
        Workflow.create!(job: job, trigger_kind: "chat_feedback", state: "failed")

        expect(job.active_feedback_workflow?).to be false
      end

      it "is false when there are no feedback workflows at all" do
        job = Factories.job_with_run

        expect(job.active_feedback_workflow?).to be false
      end
    end

describe "running / failed lifecycle (new in this commit)" do
      it "transitions :queued → :running via start_running!" do
        job = Factories.job_record(state: "queued")
        expect { job.start_running!; job.save! }
          .to change { job.reload.state }.from("queued").to("running")
      end

      it "transitions :implemented → :running via start_running! (follow-up workflow)" do
        job = Factories.job_record(state: "implemented")
        expect { job.start_running!; job.save! }
          .to change { job.reload.state }.from("implemented").to("running")
      end

      it "transitions :running → :implemented via mark_implemented!" do
        job = Factories.job_record(state: "running")
        expect { job.mark_implemented!; job.save! }
          .to change { job.reload.state }.from("running").to("implemented")
      end

      it "transitions :running → :failed via mark_failed!" do
        job = Factories.job_record(state: "running")
        expect { job.mark_failed!; job.save! }
          .to change { job.reload.state }.from("running").to("failed")
      end

      it "transitions :failed → :queued via retry_after_failure!" do
        job = Factories.job_record(state: "failed")
        expect { job.retry_after_failure!; job.save! }
          .to change { job.reload.state }.from("failed").to("queued")
      end

      # Regression: a failed Job keeps its approval so a landing-start blocker
      # can restore it, but a retry is a new attempt. The leftover approval
      # rode the retry back to :implemented, where the merge-state poll read
      # it as approval and re-approved the Job without any review behind it.
      it "withdraws a leftover approval when a failed Job is retried" do
        approver = Factories.user
        job = Factories.job_record(state: "failed")
        job.update_columns(approved_at: 1.hour.ago, approved_via: "operator", approved_by_user_id: approver.id,
                           approval_evidence: { "github_review_id" => 12 })

        job.retry_after_failure!
        job.save!

        expect(job.reload).to have_attributes(
          state: "queued", approved_at: nil, approved_via: nil, approved_by_user_id: nil, approval_evidence: {}
        )
        expect(job.approval_withdrawn_at).to be_present
        expect(job).not_to be_approval_recorded
      end

      it "transitions :running → :queued via retry_after_failure! for stale retry recovery" do
        job = Factories.job_record(state: "running")
        expect { job.retry_after_failure!; job.save! }
          .to change { job.reload.state }.from("running").to("queued")
      end

      it "mark_failed! is illegal from anything except :running" do
        %w[triaging queued implemented approved landing closed].each do |state|
          job = Factories.job_record(state: state)
          expect(job.may_mark_failed?).to be(false), "expected may_mark_failed? to be false from :#{state}"
        end
      end

      it "force_fail! transitions open non-failed states to :failed" do
        %w[needs_triage triaging blocked_by_epic queued running implemented coding no_change_needed approved landing].each do |state|
          job = Factories.job_record(state: state)
          expect { job.force_fail!; job.save! }
            .to change { job.reload.state }.from(state).to("failed")
        end
      end

      it "force_fail! is illegal from :failed and :closed" do
        %w[failed closed].each do |state|
          job = Factories.job_record(state: state)
          expect(job.may_force_fail?).to be(false), "expected may_force_fail? to be false from :#{state}"
        end
      end

      it "transitions :running → :no_change_needed via mark_no_change_needed!" do
        job = Factories.job_record(state: "running")
        expect { job.mark_no_change_needed!; job.save! }
          .to change { job.reload.state }.from("running").to("no_change_needed")
      end

      it "mark_no_change_needed! is illegal from anything except :running" do
        %w[triaging queued implemented approved landing failed closed].each do |state|
          job = Factories.job_record(state: state)
          expect(job.may_mark_no_change_needed?).to be(false), "expected may_mark_no_change_needed? to be false from :#{state}"
        end
      end

      it "no_change_needed? returns true only from :no_change_needed" do
        job = Factories.job_record(state: "no_change_needed")
        expect(job.no_change_needed?).to be(true)

        other = Factories.job_record(state: "failed")
        expect(other.no_change_needed?).to be(false)
      end

      it "start_running! is illegal from :triaging / :approved / :landing / :failed / :closed" do
        %w[triaging approved landing failed closed].each do |state|
          job = Factories.job_record(state: state)
          expect(job.may_start_running?).to be(false), "expected may_start_running? to be false from :#{state}"
        end
      end

      it "close! accepts :running and :failed (operator gives up)" do
        running = Factories.job_record(state: "running")
        running.close!; running.save!
        expect(running.reload).to be_closed

        failed = Factories.job_record(state: "failed")
        failed.close!; failed.save!
        expect(failed.reload).to be_closed
      end

      it "close! accepts :no_change_needed (operator acknowledges work was already done)" do
        job = Factories.job_record(state: "no_change_needed")
        expect { job.close!; job.save! }
          .to change { job.reload.state }.from("no_change_needed").to("closed")
      end

      it "no_change_needed job is open? (semi-terminal)" do
        job = Factories.job_record(state: "no_change_needed")
        expect(job.open?).to be(true)
        expect(job.closed?).to be(false)
      end
    end

    it "does not allow approving a closed (merged) job" do
      job = Factories.job_with_run
      job.update!(state: "closed", closure_reason: "pr_merged")

      expect(job.may_approve?).to be false
      expect { job.approve!(via: "operator", by_user: job.user) }.to raise_error(AASM::InvalidTransition)
    end
  end

  describe "auto-create initial Run on commit" do
    it "creates exactly one Run with trigger_kind=initial" do
      job = Factories.job_with_run
      expect(job.runs.size).to eq(1)
      expect(job.runs.first.trigger_kind).to eq("initial")
    end

    it "defaults the job agent provider from the user's current provider" do
      user = Factories.user(agent_provider: "codex", codex_api_key: "sk-test")
      repository = Factories.repository(user: user)

      job = Factories.job_with_run(repository: repository)

      expect(job.agent_provider).to eq("codex")
      expect(job.initial_run.agent_provider).to eq("codex")
    end
  end

  describe "Run helpers" do
    let(:job) { Factories.job_with_run }

    it "current_run is the most recent Run" do
      first = job.initial_run
      later = Run.create!(job: job, trigger_kind: "pr_comment")
      expect(job.current_run).to eq(later)
      expect(job.initial_run).to eq(first)
    end

    it "latest_succeeded_run is the most recent succeeded Run" do
      r1 = job.initial_run
      r1.start!; r1.succeed!; r1.save!
      r2 = Run.create!(job: job, trigger_kind: "pr_comment")
      expect(job.latest_succeeded_run).to eq(r1)
      r2.start!; r2.succeed!; r2.save!
      expect(job.latest_succeeded_run).to eq(r2)
    end

    it "any_active_run? reflects queued/running runs" do
      job
      expect(job.any_active_run?).to be true   # initial run starts queued
      job.initial_run.start!
      job.initial_run.save!
      expect(job.any_active_run?).to be true
      job.initial_run.cancel!
      job.initial_run.save!
      expect(job.any_active_run?).to be false
    end
  end

  describe "#retry_with_agent_providers" do
    let(:user) do
      Factories.user(
        claude_oauth_token: "oat-test",
        codex_auth_mode: "api_key",
        codex_api_key: "sk-test"
      )
    end
    let(:repository) { Factories.repository(user: user) }
    let(:job) { Factories.job_with_run(repository: repository) }

    def finish_latest_workflow(state:, provider: "claude")
      run = job.initial_run
      run.update!(
        state: state,
        started_at: 2.minutes.ago,
        finished_at: 1.minute.ago,
        agent_provider: provider
      )
      job.latest_workflow.update!(
        state: state,
        started_at: 2.minutes.ago,
        finished_at: 1.minute.ago
      )
    end

    def attach_active_work_unit(owner_job:, member_job:)
      workflow = Workflow.create!(job: owner_job, trigger_kind: "merge_train", state: "running")
      intent = WorkIntent.create!(
        kind: "merge_train",
        state: "requested",
        repository: owner_job.repository,
        scope_type: "job",
        scope_id: owner_job.id,
        actor: owner_job.user,
        source_type: "spec"
      )
      unit = WorkUnit.create!(
        work_intent: intent,
        kind: "merge_train",
        state: "running",
        repository: owner_job.repository,
        scope_type: "job",
        scope_id: owner_job.id,
        workflow: workflow
      )
      unit.work_unit_members.create!(job: owner_job, role: "primary")
      unit.work_unit_members.create!(job: member_job, role: "member")
    end

    it "returns configured providers excluding the provider from the latest run" do
      finish_latest_workflow(state: "succeeded", provider: "claude")

      expect(job.reload.retry_with_agent_providers).to eq([ "codex" ])
    end

    it "supports failed workflows" do
      finish_latest_workflow(state: "failed", provider: "codex")

      expect(job.reload.retry_with_agent_providers).to eq([ "claude" ])
    end

    it "returns no providers when only one agent is configured" do
      user.update!(codex_api_key: nil)
      finish_latest_workflow(state: "succeeded", provider: "claude")

      expect(job.reload.retry_with_agent_providers).to be_empty
    end

    it "returns no providers when the latest workflow is not failed or succeeded" do
      finish_latest_workflow(state: "cancelled", provider: "claude")

      expect(job.reload.retry_with_agent_providers).to be_empty
    end

    it "returns no providers while a WorkUnit-owned workflow is active for the Job" do
      finish_latest_workflow(state: "failed", provider: "claude")
      attach_active_work_unit(owner_job: Factories.job_with_run(repository: repository), member_job: job)

      expect(job.reload.retry_with_agent_providers).to be_empty
    end

    it "uses the job's future workflow provider for alternate manual action choices" do
      job.update!(agent_provider: "codex")

      expect(job.alternate_configured_agent_providers).to eq([ "codex" ])
    end
  end

  describe "#record_run_failure!" do
    let(:job) { Factories.job_with_run }

    it "increments failure_count" do
      expect { job.record_run_failure! }.to change { job.reload.failure_count }.from(0).to(1)
    end

    it "does not close the job when below the threshold" do
      AppSetting.current.update!(max_job_failures: 3)
      2.times { job.record_run_failure! }
      expect(job.reload).to be_open
    end

    it "closes the job with too_many_failures when threshold is reached" do
      AppSetting.current.update!(max_job_failures: 3)
      3.times { job.record_run_failure! }
      job.reload
      expect(job).to be_closed
      expect(job.closure_reason).to eq("too_many_failures")
    end

    it "is a no-op on job state when job is already closed" do
      job.close_with_reason!("cancelled")
      expect { job.record_run_failure! }.not_to change { job.reload.state }
    end
  end

  describe "#enforce_workflow_runaway_limits!" do
    it "does not count never-started workflows cancelled for provider rerouting" do
      job = Factories.job_record(state: "running")

      (Job::MAX_TOTAL_WORKFLOWS + 5).times do
        workflow = Workflow.create!(job: job, trigger_kind: "retry", state: "queued")
        WorkUnits::WorkflowCancellation.cancel!(
          workflow,
          reason: "provider_changed",
          cause: { kind: "provider_rerouting", initiator_class: "system", control_path: "spec" }
        )
      end

      expect(job.reload.runaway_protection).to be_nil
      expect(job.runaway_counted_workflows.count).to eq(0)
    end
  end

  describe "#reopen!" do
    it "resets failure_count to 0 on reopen" do
      AppSetting.current.update!(max_job_failures: 3)
      job = Factories.job_with_run
      3.times { job.record_run_failure! }
      expect(job.reload).to be_closed

      job.reopen!
      job.save!

      expect(job.reload.failure_count).to eq(0)
      expect(job).to be_open
    end

    it "records a reopened_at watermark" do
      job = Factories.job_with_run
      job.close_with_reason!("too_many_workflows")

      freeze_time do
        job.reopen!
        job.save!

        expect(job.reload.reopened_at).to eq(Time.current)
      end
    end
  end

  describe "triage lifecycle" do
    let(:user) { Factories.user }
    let(:repository) { Factories.repository(user: user) }

    it "keeps explicitly backlogged direct jobs open without creating workflow work" do
      job = nil

      expect {
        job = Job.create!(
          user: user,
          repository: repository,
          kind: "direct",
          issue_number: nil,
          issue_title: "t",
          issue_body: "hold this for later",
          state: "backlog"
        )
      }.not_to change { Workflow.count }

      expect(job).to be_backlog
      expect(job).to be_open
      expect(job.workflows).to be_empty
      expect(job.runs).to be_empty
    end

    it "releases a backlogged direct job into the normal initial workflow path" do
      job = Job.create!(
        user: user,
        repository: repository,
        kind: "direct",
        issue_number: nil,
        issue_title: "t",
        issue_body: "do a thing",
        state: "backlog"
      )

      expect { job.release_from_backlog! }
        .to change { job.reload.state }.from("backlog").to("queued")
        .and change { job.workflows.count }.by(1)
        .and change { job.runs.count }.by(1)

      expect(job.workflows.first.trigger_kind).to eq("initial")
      expect(job.runs.first.prompt).to include("do a thing")
    end

    it "releases a backlogged job to blocked_by_epic when the parent Epic has not released execution" do
      epic = Factories.epic(user: user, repository: repository, state: "backlog")
      job = Job.create!(user: user, repository: repository, issue_number: 1, epic: epic, state: "backlog")

      expect { job.release_from_backlog! }
        .to change { job.reload.state }.from("backlog").to("blocked_by_epic")
        .and change { job.runs.count }.by(0)
    end

    it "releases a backlogged job through dependency admission without starting a run when dependencies are pending" do
      prerequisite = Factories.job_record(user: user, repository: repository, issue_number: 1, state: "queued")
      job = Job.create!(user: user, repository: repository, issue_number: 2, state: "backlog")
      JobDependency.create!(job: job, depends_on_job: prerequisite, source: "manual")

      expect { job.release_from_backlog! }
        .to change { job.reload.state }.from("backlog").to("queued")
        .and change { job.workflows.count }.by(1)
        .and change { job.runs.count }.by(0)

      workflow = job.workflows.first
      expect(WorkUnits::StartBlock.for(workflow.reload)).to be_blocked_for(StepDispatcher::STACK_BLOCK_REASON)
    end

    it "moves only early pre-PR jobs with no active workflow back to backlog" do
      job = Factories.job_record(user: user, repository: repository, state: "triaging")

      expect { job.move_to_backlog! }
        .to change { job.reload.state }.from("triaging").to("backlog")
    end

    it "rejects moving a job back to backlog once it has produced a PR" do
      job = Factories.job_record(user: user, repository: repository, state: "implemented", pr_number: 123)

      expect(job.may_move_to_backlog?).to be(false)
      expect { expect(job.move_to_backlog!).to be(false) }.not_to change { job.reload.state }
      expect(job.reload).to be_implemented
    end

    it "rejects moving an early job with active workflow work back to backlog" do
      job = Factories.job_record(user: user, repository: repository, state: "queued")
      WorkUnits::Launcher.instantiate(kind: "initial", job: job)

      expect(job.may_move_to_backlog?).to be(false)
      expect { expect(job.move_to_backlog!).to be(false) }.not_to change { job.reload.state }
      expect(job.reload).to be_queued
    end

    it "creates issue jobs in triaging with classifier_pending reason and no run" do
      job = Job.create!(user: user, repository: repository, issue_number: 1)

      expect(job.state).to eq("triaging")
      expect(job.triaging_reason).to eq("classifier_pending")
      expect(job.validity).to eq("valid")
      expect(job.runs).to be_empty
    end

    it "queues a valid triaged issue job and creates its initial run" do
      job = Job.create!(user: user, repository: repository, issue_number: 1)

      expect { job.advance_after_triage! }
        .to change { job.reload.state }.from("triaging").to("queued")
        .and change { job.runs.count }.from(0).to(1)
    end

it "auto-creates and starts a workflow for direct jobs on advance_after_triage" do
      job = Job.create!(user: user, repository: repository, kind: "direct",
                        issue_number: nil, issue_title: "t", issue_body: "do a thing")

      expect { job.advance_after_triage! }
        .to change { job.reload.state }.from("triaging").to("queued")
        .and change { job.workflows.count }.by(1)
        .and change { job.runs.count }.by(1)

      expect(job.workflows.first.trigger_kind).to eq("initial")
      expect(job.workflows.first.work_unit).to be_present
      expect(job.runs.first.prompt).to include("do a thing")
    end

    it "renders Prompts::DirectJob for direct jobs' initial run prompt" do
      job = Job.create!(user: user, repository: repository, kind: "direct",
                        issue_number: nil, issue_title: "t", issue_body: "specific body")
      job.advance_after_triage!

      expect(job.runs.first.prompt).to eq(Prompts::DirectJob.new(prompt: "specific body").to_s)
    end

    it "includes Epic context in direct child jobs' initial run prompt" do
      epic = Factories.epic(
        user: user,
        repository: repository,
        title: "Syrus CLI and test planning",
        description: "The Epic combines a Rails workflow track with a Go CLI track.",
        state: "in_progress"
      )
      job = Job.create!(user: user, repository: repository, epic: epic, kind: "direct",
                        issue_number: nil, issue_title: "t", issue_body: "Build the Go checkout command.")

      job.advance_after_triage!

      prompt = job.runs.first.prompt
      expect(prompt).to include("Build the Go checkout command.")
      expect(prompt).to include("#{epic.slug}: Syrus CLI and test planning")
      expect(prompt).to include("Do not implement the entire Epic")
      expect(prompt).to include("Implement only the Job described above")
    end

    it "does not create a workflow for cron jobs (those are seeded by PollScheduledTasksJob)" do
      task = ScheduledTasks::Task.create!(
        user: user, repository: repository, kind: "one_shot",
        name: "smoke test", fire_at: 1.hour.from_now, prompt: "do the thing"
      )
      job = Job.create!(user: user, repository: repository, kind: "cron",
                        scheduled_task_id: task.id)

      expect { job.advance_after_triage! }
        .to change { job.reload.state }.from("triaging").to("queued")
        .and change { job.workflows.count }.by(0)
        .and change { job.runs.count }.by(0)
    end

    it "keeps duplicate jobs out of the queue" do
      job = Job.create!(user: user, repository: repository, issue_number: 1)
      job.update!(
        validity: "duplicate",
        invalidation_reason: "Human PR already covers this.",
        invalidation_evidence: [ "https://github.com/acme/widgets/pull/12" ]
      )

      expect(job.may_advance_after_triage?).to be false
      expect { job.advance_after_triage! }.not_to change { job.reload.state }
      expect(job.runs).to be_empty
    end

    it "lets an operator mark a closed invalid job valid and queue it" do
      job = Job.create!(user: user, repository: repository, issue_number: 1)
      job.update!(
        state: "closed",
        closure_reason: "duplicate",
        finished_at: Time.current,
        validity: "duplicate",
        invalidation_reason: "Already covered.",
        invalidation_evidence: [ "https://github.com/acme/widgets/issues/2" ]
      )

      expect { job.mark_valid_and_queue! }
        .to change { job.reload.state }.from("closed").to("queued")
        .and change { job.runs.count }.from(0).to(1)

      expect(job.closure_reason).to be_nil
      expect(job.finished_at).to be_nil
      expect(job.validity).to eq("valid")
    end

    it "records a StateTransition audit row for the closed to triaging recovery" do
      job = Job.create!(user: user, repository: repository, issue_number: 1)
      job.update!(
        state: "closed",
        closure_reason: "duplicate",
        finished_at: Time.current,
        validity: "duplicate",
        invalidation_reason: "Already covered.",
        invalidation_evidence: [ "https://github.com/acme/widgets/issues/2" ]
      )

      expect { job.mark_valid_and_queue! }
        .to change { StateTransition.where(subject: job, from_state: "closed", to_state: "triaging").count }.from(0).to(1)

      transition = StateTransition.where(subject: job, from_state: "closed", to_state: "triaging").last
      expect(transition.event_name).to eq("reopen")
    end

    it "blocks on backlog epics and queues when the epic enters in_progress" do
      epic = Factories.epic(user: user, repository: repository, state: "backlog")
      job = Job.create!(user: user, repository: repository, issue_number: 1, epic: epic)

      expect { job.advance_after_triage! }
        .to change { job.reload.state }.from("triaging").to("blocked_by_epic")
      expect(job.runs).to be_empty

      expect { epic.in_progress! }
        .to change { job.reload.state }.from("blocked_by_epic").to("queued")
        .and change { job.runs.count }.from(0).to(1)
    end

    it "keeps jobs blocked when the parent in_progress epic has unsatisfied EpicDependency records" do
      blocker = Factories.epic(user: user, repository: repository, state: "in_progress")
      epic = Factories.epic(user: user, repository: repository, state: "in_progress")
      EpicDependency.create!(epic: epic, depends_on_epic: blocker)
      job = Factories.job_record(user: user, repository: repository, epic: epic, issue_number: 10, state: "blocked_by_epic")

      expect(job.blocked_by_epic_before_execution?).to be true
      expect(job.may_advance_after_triage?).to be false
    end
  end

  describe "scopes" do
    let(:user) { Factories.user }
    let(:repository) { Factories.repository(user: user) }

    describe ".with_pr" do
      it "includes jobs with a pr_number" do
        job = Job.create!(user: user, repository: repository, issue_number: 1, pr_number: 42)
        expect(Job.with_pr).to include(job)
      end

      it "includes jobs with an external_pr_number" do
        job = Job.create!(user: user, repository: repository, issue_number: 1,
                          state: "closed", closure_reason: "preempted",
                          external_pr_number: 7, finished_at: Time.current)
        expect(Job.with_pr).to include(job)
      end

      it "excludes jobs with neither pr_number nor external_pr_number" do
        job = Job.create!(user: user, repository: repository, issue_number: 1)
        expect(Job.with_pr).not_to include(job)
      end
    end

    describe ".without_pr" do
      it "includes jobs with no pr_number and no external_pr_number" do
        job = Job.create!(user: user, repository: repository, issue_number: 1)
        expect(Job.without_pr).to include(job)
      end

      it "excludes jobs with a pr_number" do
        job = Job.create!(user: user, repository: repository, issue_number: 1, pr_number: 42)
        expect(Job.without_pr).not_to include(job)
      end

      it "excludes jobs with an external_pr_number" do
        job = Job.create!(user: user, repository: repository, issue_number: 1,
                          state: "closed", closure_reason: "preempted",
                          external_pr_number: 7, finished_at: Time.current)
        expect(Job.without_pr).not_to include(job)
      end
    end

    describe ".search" do
      it "matches on issue_title text" do
        job = Job.create!(user: user, repository: repository, issue_number: 1, issue_title: "Fix the flaky deploy spec")
        expect(Job.search("flaky deploy").pluck(:id)).to eq([ job.id ])
      end

      it "matches on issue_body text" do
        job = Job.create!(user: user, repository: repository, issue_number: 2, issue_body: "The Kubernetes worker pods keep restarting.")
        expect(Job.search("Kubernetes worker").pluck(:id)).to include(job.id)
      end

      it "matches on branch_name text" do
        job = Job.create!(user: user, repository: repository, issue_number: 3, branch_name: "syrus/widget-repair")
        expect(Job.search("widget-repair").pluck(:id)).to include(job.id)
      end

      it "matches on issue_number" do
        job = Job.create!(user: user, repository: repository, issue_number: 90210)
        expect(Job.search("90210").pluck(:id)).to include(job.id)
      end

      it "matches on pr_number" do
        job = Job.create!(user: user, repository: repository, issue_number: 4, pr_number: 77007)
        expect(Job.search("77007").pluck(:id)).to include(job.id)
      end

      it "deliberately excludes pr_title: Job has no such column to search" do
        expect(Job.column_names).not_to include("pr_title")
        expect(Job::SEARCH_TEXT_COLUMNS + Job::SEARCH_NUMBER_COLUMNS).not_to include("pr_title")
      end


      it "returns no matches for an unrelated query" do
        Job.create!(user: user, repository: repository, issue_number: 5, issue_title: "Unrelated title")
        expect(Job.search("nonexistent-term-xyz")).to be_empty
      end

      it "returns every record for a blank query" do
        job = Job.create!(user: user, repository: repository, issue_number: 6)
        expect(Job.search("").pluck(:id)).to include(job.id)
      end

      it "returns every record for a nil query" do
        job = Job.create!(user: user, repository: repository, issue_number: 7)
        expect(Job.search(nil).pluck(:id)).to include(job.id)
      end
    end
  end

  describe "direct kind" do
    let(:user) { Factories.user }
    let(:repository) { Factories.repository(user: user) }

    it "direct? returns true for direct jobs" do
      job = Job.new(kind: "direct")
      expect(job.direct?).to be true
      expect(job.issue?).to be false
      expect(job.cron?).to be false
    end

    it "is valid with no issue_number and no scheduled_task_id" do
      job = Job.new(user: user, repository: repository, kind: "direct", issue_number: nil)
      expect(job).to be_valid
    end

    it "is invalid when issue_number is present" do
      job = Job.new(user: user, repository: repository, kind: "direct", issue_number: 5)
      expect(job).not_to be_valid
      expect(job.errors.where(:issue_number, :blank_for_issueless_kind, kind: job.kind)).to be_present
    end

    it "does NOT auto-spawn an initial Run on create (prompt must be pre-rendered by caller)" do
      job = Job.create!(user: user, repository: repository, kind: "direct")
      expect(job.runs).to be_empty
    end

    it "synthetic_issue returns issue_title/issue_body" do
      job = Job.new(kind: "direct", issue_title: "My task", issue_body: "Do the thing.")
      si = job.synthetic_issue
      expect(si.title).to eq("My task")
      expect(si.body).to eq("Do the thing.")
    end

    it "synthetic_issue handles nil issue_title/issue_body gracefully" do
      job = Job.new(kind: "direct", issue_title: nil, issue_body: nil)
      si = job.synthetic_issue
      expect(si.title).to eq("")
      expect(si.body).to eq("")
    end
  end

  describe "cron kind" do
    let(:user) { Factories.user }
    let(:repository) { Factories.repository(user: user) }
    let(:task) do
      ScheduledTasks::Task.create!(
        user: user, repository: repository,
        name: "Weekly maintenance", prompt: "Survey the repo.",
        kind: "cron", cron_expression: "0 9 * * 1"
      )
    end

    it "synthetic_issue uses the parent ScheduledTasks::Task's prompt for a freeform cron Job" do
      job = Job.create!(user: user, repository: repository, kind: "cron", scheduled_task_id: task.id, issue_number: nil)
      si = job.synthetic_issue
      expect(si.body).to eq("Survey the repo.")
    end

    it "synthetic_issue uses the Job's own issue_body (not the blank scheduled_task prompt) for a skill-based cron Job" do
      task.update!(prompt: nil, skill_name: "investigate", skill_args: { "question" => "What changed?" })
      job = Job.create!(
        user: user, repository: repository, kind: "cron", scheduled_task_id: task.id, issue_number: nil,
        skill_name: "investigate", skill_args: { "question" => "What changed?" },
        issue_body: "Skill: investigate\n\nWhat changed?"
      )

      si = job.synthetic_issue
      expect(si.body).to eq("Skill: investigate\n\nWhat changed?")
    end
  end

  describe "deploy job kind" do
    let(:user) { Factories.user }
    let(:repository) { Factories.repository(user: user) }

    def build_deploy_job(**attrs)
      Job.new({
        user: user,
        repository: repository,
        kind: "deploy",
        issue_title: "deploy:abc123",
        issue_number: nil
      }.merge(attrs))
    end

    it "#deploy_job? is true only for kind=deploy" do
      expect(build_deploy_job).to be_deploy_job
      expect(Factories.job_record(repository: repository, kind: "issue")).not_to be_deploy_job
    end

    it "rejects an issue_number on a deploy Job" do
      job = build_deploy_job(issue_number: 42)

      expect(job).not_to be_valid
      expect(job.errors.where(:issue_number, :blank_for_issueless_kind, kind: job.kind)).to be_present
    end

    it "is a valid Job kind" do
      expect(build_deploy_job).to be_valid
    end
  end

  describe "external_pr kind" do
    let(:user) { Factories.user }
    let(:repository) { Factories.repository(user: user) }

    def build_external_pr_job(**attrs)
      Job.new({
        user: user,
        repository: repository,
        kind: "external_pr",
        external_pr_number: 77,
        state: "implemented"
      }.merge(attrs))
    end

    it "external_pr? returns true only for external_pr jobs" do
      job = Job.new(kind: "external_pr")
      expect(job.external_pr?).to be true
      expect(job.issue?).to be false
      expect(job.direct?).to be false
      expect(job.cron?).to be false
    end

    it "is valid with external_pr_number set and state implemented" do
      job = build_external_pr_job
      expect(job).to be_valid
    end

    it "is invalid when issue_number is present" do
      job = build_external_pr_job(issue_number: 5)
      expect(job).not_to be_valid
      expect(job.errors.where(:issue_number, :blank_for_issueless_kind, kind: job.kind)).to be_present
    end

    it "is invalid when external_pr_number is blank" do
      job = build_external_pr_job(external_pr_number: nil)
      expect(job).not_to be_valid
      expect(job.errors[:external_pr_number]).to be_present
    end

    it "is invalid when created with state other than implemented" do
      job = build_external_pr_job(state: "triaging")
      expect(job).not_to be_valid
      expect(job.errors.where(:state, :external_pr_must_be_implemented)).to be_present
    end

    it "can be approved from implemented state" do
      job = build_external_pr_job
      job.save!
      expect(job.may_approve?).to be true
    end

    it "provides synthetic issue context for prompts" do
      job = build_external_pr_job(issue_title: "Review contributor fix", issue_body: "Validate the external PR.")

      issue = job.synthetic_issue

      expect(issue.title).to eq("Review contributor fix")
      expect(issue.body).to eq("Validate the external PR.")
    end

    it "falls back to the external PR number in synthetic issue titles" do
      job = build_external_pr_job(issue_title: nil)

      expect(job.synthetic_issue.title).to eq("External PR #77")
    end

    it "enforces uniqueness of external_pr_number per repository" do
      build_external_pr_job.save!
      duplicate = build_external_pr_job
      expect(duplicate).not_to be_valid
      expect(duplicate.errors[:external_pr_number]).to be_present
    end

    it "allows the same external_pr_number in different repositories" do
      other_repo = Factories.repository(user: user)
      build_external_pr_job.save!
      other = build_external_pr_job(repository: other_repo)
      expect(other).to be_valid
    end

    it "does not enforce uniqueness on update after initial create" do
      job = build_external_pr_job
      job.save!
      expect { job.update!(external_pr_author: "octocat") }.not_to raise_error
    end
  end

  describe "#external_pr_ingest_blocked?" do
    let(:user) { Factories.user }
    let(:repository) { Factories.repository(user: user) }

    def build_external_pr_job(**attrs)
      Job.create!({
        user: user,
        repository: repository,
        kind: "external_pr",
        external_pr_number: 77,
        state: "implemented"
      }.merge(attrs))
    end

    it "is false for non-external_pr jobs" do
      job = Factories.job_record(user: user, repository: repository)
      expect(job.external_pr_ingest_blocked?).to be false
    end

    it "is false for an external_pr job with no ingest workflow yet" do
      job = build_external_pr_job
      expect(job.external_pr_ingest_blocked?).to be false
    end

    it "is true when the latest external_pr_ingest workflow failed" do
      job = build_external_pr_job
      Workflow.create!(job: job, trigger_kind: "external_pr_ingest", state: "failed")

      expect(job.external_pr_ingest_blocked?).to be true
    end

    it "is false when the latest external_pr_ingest workflow succeeded" do
      job = build_external_pr_job
      Workflow.create!(job: job, trigger_kind: "external_pr_ingest", state: "succeeded")

      expect(job.external_pr_ingest_blocked?).to be false
    end

    it "clears once a fresh ingest workflow has been dispatched after a failure" do
      job = build_external_pr_job
      Workflow.create!(job: job, trigger_kind: "external_pr_ingest", state: "failed", created_at: 1.hour.ago)
      Workflow.create!(job: job, trigger_kind: "external_pr_ingest", state: "queued", created_at: Time.current)

      expect(job.external_pr_ingest_blocked?).to be false
    end

    it "ignores unrelated workflows dispatched after the failed ingest" do
      job = build_external_pr_job
      Workflow.create!(job: job, trigger_kind: "external_pr_ingest", state: "failed", created_at: 1.hour.ago)
      Workflow.create!(job: job, trigger_kind: "rebase", state: "succeeded", created_at: Time.current)

      expect(job.external_pr_ingest_blocked?).to be true
    end
  end

  describe "priority" do
    let(:user) { Factories.user }
    let(:repository) { Factories.repository(user: user) }

    it "defaults to 'medium'" do
      job = Job.create!(user: user, repository: repository, issue_number: 1)
      expect(job.priority).to eq("medium")
    end

    it "accepts urgent, high, medium, and low" do
      %w[urgent high medium low].each do |p|
        job = Job.new(user: user, repository: repository, issue_number: 1, priority: p)
        expect(job).to be_valid, "expected #{p} to be valid"
      end
    end

    it "rejects unknown priority values" do
      job = Job.new(user: user, repository: repository, issue_number: 1, priority: "critical")
      expect(job).not_to be_valid
      expect(job.errors[:priority]).to be_present
    end

    describe "#solid_queue_priority" do
      it "maps urgent to a lower integer than high" do
        urgent_job = Job.new(priority: "urgent")
        high_job = Job.new(priority: "high")
        expect(urgent_job.solid_queue_priority).to be < high_job.solid_queue_priority
      end

      it "maps high to a lower integer than medium" do
        high_job = Job.new(priority: "high")
        medium_job = Job.new(priority: "medium")
        expect(high_job.solid_queue_priority).to be < medium_job.solid_queue_priority
      end

      it "maps medium to a lower integer than low" do
        medium_job = Job.new(priority: "medium")
        low_job = Job.new(priority: "low")
        expect(medium_job.solid_queue_priority).to be < low_job.solid_queue_priority
      end
    end
  end

  describe "#approval_satisfied?" do
    let(:owner) { Factories.user }
    let(:other) { Factories.user }

    context "review_policy: self" do
      it "returns false when no approvals exist" do
        repo = Factories.repository(user: owner, review_policy: "self")
        job = Factories.job_record(user: owner, owner_user: owner, repository: repo, state: "implemented")
        expect(job.approval_satisfied?).to be false
      end

      it "returns true when owner has approved" do
        repo = Factories.repository(user: owner, review_policy: "self")
        job = Factories.job_record(user: owner, owner_user: owner, repository: repo, state: "implemented")
        JobApproval.create!(job: job, user: owner)
        expect(job.approval_satisfied?).to be true
      end

      it "does not count approvals recorded before approval was withdrawn" do
        repo = Factories.repository(user: owner, review_policy: "self")
        job = Factories.job_record(
          user: owner,
          owner_user: owner,
          repository: repo,
          state: "implemented",
          approval_withdrawn_at: Time.current
        )
        JobApproval.create!(job: job, user: owner, approved_at: 1.minute.ago)

        expect(job.approval_satisfied?).to be false
      end

      it "returns false when only a non-owner has approved" do
        repo = Factories.repository(user: owner, review_policy: "self")
        job = Factories.job_record(user: owner, owner_user: owner, repository: repo, state: "implemented")
        JobApproval.create!(job: job, user: other)
        expect(job.approval_satisfied?).to be false
      end
    end

    context "review_policy: two_person" do
      it "returns false when only the owner has approved" do
        repo = Factories.repository(user: owner, review_policy: "two_person")
        job = Factories.job_record(user: owner, owner_user: owner, repository: repo, state: "implemented")
        JobApproval.create!(job: job, user: owner)
        expect(job.approval_satisfied?).to be false
      end

      it "returns false when only a non-owner has approved" do
        repo = Factories.repository(user: owner, review_policy: "two_person")
        job = Factories.job_record(user: owner, owner_user: owner, repository: repo, state: "implemented")
        JobApproval.create!(job: job, user: other)
        expect(job.approval_satisfied?).to be false
      end

      it "returns true when owner and one other user have approved" do
        repo = Factories.repository(user: owner, review_policy: "two_person")
        job = Factories.job_record(user: owner, owner_user: owner, repository: repo, state: "implemented")
        JobApproval.create!(job: job, user: owner)
        JobApproval.create!(job: job, user: other)
        expect(job.approval_satisfied?).to be true
      end
    end

    context "review_policy: final_say" do
      it "collapses to self when owner is a final approver" do
        repo = Factories.repository(user: owner, review_policy: "final_say")
        RepositoryFinalApprover.create!(repository: repo, user: owner)
        job = Factories.job_record(user: owner, owner_user: owner, repository: repo, state: "implemented")
        expect(job.approval_satisfied?).to be false
        JobApproval.create!(job: job, user: owner)
        expect(job.approval_satisfied?).to be true
      end

      it "requires owner approval and a final approver when owner is not a final approver" do
        final_approver = Factories.user
        repo = Factories.repository(user: owner, review_policy: "final_say")
        RepositoryFinalApprover.create!(repository: repo, user: final_approver)
        job = Factories.job_record(user: owner, owner_user: owner, repository: repo, state: "implemented")

        JobApproval.create!(job: job, user: owner)
        expect(job.approval_satisfied?).to be false

        JobApproval.create!(job: job, user: final_approver)
        expect(job.approval_satisfied?).to be true
      end

      it "returns false when only a non-final-approver has approved alongside the owner" do
        repo = Factories.repository(user: owner, review_policy: "final_say")
        RepositoryFinalApprover.create!(repository: repo, user: other)
        job = Factories.job_record(user: owner, owner_user: owner, repository: repo, state: "implemented")
        random_user = Factories.user
        JobApproval.create!(job: job, user: owner)
        JobApproval.create!(job: job, user: random_user)
        expect(job.approval_satisfied?).to be false
      end
    end
  end

  describe "#can_add_job_approval?" do
    let(:owner) { Factories.user }
    let(:creator) { Factories.user }
    let(:other) { Factories.user }

    it "allows the owner to approve even when they are also the creator" do
      repo = Factories.repository(user: owner)
      job = Factories.job_record(user: owner, owner_user: owner, repository: repo, state: "implemented")
      expect(job.can_add_job_approval?(owner)).to be true
    end

    it "allows the creator to approve when owner_user_id is nil" do
      repo = Factories.repository(user: owner)
      job = Factories.job_record(user: owner, repository: repo, state: "implemented")
      job.update_column(:owner_user_id, nil)
      expect(job.can_add_job_approval?(owner)).to be true
    end

    it "blocks the creator when they are not the owner" do
      repo = Factories.repository(user: owner)
      job = Factories.job_record(user: creator, owner_user: owner, repository: repo, state: "implemented")
      expect(job.can_add_job_approval?(creator)).to be false
    end

    it "allows a non-creator non-owner to approve" do
      repo = Factories.repository(user: owner)
      job = Factories.job_record(user: creator, owner_user: owner, repository: repo, state: "implemented")
      expect(job.can_add_job_approval?(other)).to be true
    end

    it "returns false when job is not implemented" do
      repo = Factories.repository(user: owner)
      job = Factories.job_record(user: owner, owner_user: owner, repository: repo, state: "queued")
      expect(job.can_add_job_approval?(owner)).to be false
    end
  end

  describe "dependencies" do
    let(:user) { Factories.user }
    let(:repository) { Factories.repository(user: user, owner: "acme", name: "widgets") }

    it "seeds parsed dependencies from issue_body when a matching Job exists" do
      prerequisite = Job.create!(user: user, repository: repository, issue_number: 42)

      job = Job.create!(
        user: user,
        repository: repository,
        issue_number: 43,
        issue_body: "Depends-on: #42"
      )

      expect(job.dependencies.first.depends_on_job).to eq(prerequisite)
      expect(job.dependencies.first.source).to eq("parsed")
    end

    it "resolves cross-repo parsed dependencies" do
      other_repo = Factories.repository(user: user, owner: "tkadauke", name: "raytracer")
      prerequisite = Job.create!(user: user, repository: other_repo, issue_number: 102)

      job = Job.create!(
        user: user,
        repository: repository,
        issue_number: 43,
        issue_body: "Depends-on: tkadauke/raytracer#102"
      )

      expect(job.dependencies.first.depends_on_job).to eq(prerequisite)
    end

    it "records pending dependencies when the referenced Job does not exist yet" do
      job = Job.create!(
        user: user,
        repository: repository,
        issue_number: 43,
        issue_body: "Depends-on: #999"
      )

      expect(job.dependencies.size).to eq(1)
      pending = job.dependencies.first
      expect(pending).to be_pending
      expect(pending.unresolved_owner).to eq("acme")
      expect(pending.unresolved_repo).to eq("widgets")
      expect(pending.unresolved_number).to eq(999)
      expect(pending.depends_on_job_id).to be_nil
    end

    it "does not seed parsed dependencies for direct jobs" do
      Job.create!(
        user: user,
        repository: repository,
        kind: "direct",
        issue_number: nil,
        issue_body: "Depends-on: #123"
      )

      expect(JobDependency.count).to eq(0)
    end

    it "does not seed parsed dependencies for cron jobs" do
      task = ScheduledTasks::Task.create!(
        user: user,
        repository: repository,
        name: "Hourly maintenance",
        prompt: "Audit the repository.",
        kind: "cron",
        cron_expression: "0 * * * *"
      )

      Job.create!(
        user: user,
        repository: repository,
        kind: "cron",
        scheduled_task_id: task.id,
        issue_number: nil,
        issue_body: "Depends-on: #123"
      )

      expect(JobDependency.count).to eq(0)
    end

    it "treats pending dependencies as unsatisfied" do
      job = Job.create!(
        user: user,
        repository: repository,
        issue_number: 43,
        issue_body: "Depends-on: #999"
      )

      expect(job).not_to be_dependencies_satisfied
      expect(job.unsatisfied_dependencies.size).to eq(1)
      expect(job.unsatisfied_dependencies.first).to be_pending
    end

    it "treats an unclosed dependency as unsatisfied without an override" do
      prerequisite = Factories.job_record(user: user, repository: repository, issue_number: 42, state: "approved", approved_at: Time.current)
      job = Factories.job_record(user: user, repository: repository, issue_number: 43)
      job.dependencies.create!(depends_on_job: prerequisite, source: "manual")

      expect(job.unsatisfied_dependencies).to contain_exactly(job.dependencies.first)
    end

    it "clears unsatisfied_dependencies once dependencies_overridden_at is set, even though the dependency job hasn't closed" do
      prerequisite = Factories.job_record(user: user, repository: repository, issue_number: 42, state: "approved", approved_at: Time.current)
      job = Factories.job_record(user: user, repository: repository, issue_number: 43)
      job.dependencies.create!(depends_on_job: prerequisite, source: "manual")

      job.update!(dependencies_overridden_at: Time.current)

      expect(job.unsatisfied_dependencies).to be_empty
    end

    it "reports an unsatisfied dependency when the Epic has not released jobs for execution" do
      epic = Factories.epic(user: user, repository: repository, state: "ready")
      job = Factories.job_record(user: user, repository: repository, epic: epic, issue_number: 43)

      expect(job.dependencies).to be_empty
      expect(job).not_to be_dependencies_satisfied
      expect(job.unsatisfied_dependencies).to contain_exactly(
        have_attributes(
          id: "epic-release:#{epic.id}",
          source: "epic_release",
          pending?: false,
          dependency_succeeded?: false,
          depends_on_epic: epic
        )
      )
    end

    it "treats cancelled dependencies as failed for execution" do
      prerequisite = Factories.job_record(
        user: user,
        repository: repository,
        issue_number: 42,
        state: "closed",
        closure_reason: "cancelled"
      )
      job = Factories.job_record(user: user, repository: repository, issue_number: 43)
      job.dependencies.create!(depends_on_job: prerequisite, source: "manual")

      expect(job).not_to be_dependencies_satisfied_for_execution
      expect(job).to be_dependencies_failed_for_execution
      expect(job.failed_dependencies_for_execution.map(&:depends_on_job)).to contain_exactly(prerequisite)
    end

    it "does not treat failed dependencies as failed for execution after an operator override" do
      prerequisite = Factories.job_record(
        user: user,
        repository: repository,
        issue_number: 42,
        state: "closed",
        closure_reason: "cancelled"
      )
      job = Factories.job_record(user: user, repository: repository, issue_number: 43)
      job.dependencies.create!(depends_on_job: prerequisite, source: "manual")

      job.force_run_dependencies!(user: user)

      expect(job.reload).to be_dependencies_satisfied_for_execution
      expect(job).not_to be_dependencies_failed_for_execution
      expect(job.failed_dependencies_for_execution).to be_empty
    end

    it "treats pending dependencies on done Epic issues as satisfied" do
      Epic.create!(
        user: user,
        repository: repository,
        title: "Finished prerequisite",
        github_issue_url: "https://github.com/#{repository.owner}/#{repository.name}/issues/999",
        state: "done",
        done_at: Time.current
      )
      job = Job.create!(
        user: user,
        repository: repository,
        issue_number: 43,
        issue_body: "Depends-on: #999"
      )

      expect(job.dependencies.first).to be_pending
      expect(job).to be_dependencies_satisfied
      expect(job.unsatisfied_dependencies).to be_empty
      expect(job).to be_stack_ready_for_execution
    end

    it "keeps pending dependencies on unfinished Epic issues unsatisfied" do
      Epic.create!(
        user: user,
        repository: repository,
        title: "Unfinished prerequisite",
        github_issue_url: "https://github.com/#{repository.owner}/#{repository.name}/issues/999",
        state: "in_progress"
      )
      job = Job.create!(
        user: user,
        repository: repository,
        issue_number: 43,
        issue_body: "Depends-on: #999"
      )

      expect(job.dependencies.first).to be_pending
      expect(job).not_to be_dependencies_satisfied
      expect(job.unsatisfied_dependencies.size).to eq(1)
      expect(job).not_to be_stack_ready_for_execution
    end

    it "promotes pending dependencies to resolved when the target Job is later created" do
      dependent = Job.create!(
        user: user,
        repository: repository,
        issue_number: 43,
        issue_body: "Depends-on: #42"
      )
      expect(dependent.dependencies.first).to be_pending

      target = Job.create!(user: user, repository: repository, issue_number: 42)

      dependent.reload
      resolved = dependent.dependencies.first
      expect(resolved).to be_resolved
      expect(resolved.depends_on_job).to eq(target)
      expect(resolved.unresolved_owner).to be_nil
    end

    it "promotes pending cross-repo dependencies when the target Job lands" do
      other_repo = Factories.repository(user: user, owner: "tkadauke", name: "raytracer")
      dependent = Job.create!(
        user: user,
        repository: repository,
        issue_number: 43,
        issue_body: "Depends-on: tkadauke/raytracer#102"
      )
      expect(dependent.dependencies.first).to be_pending

      target = Job.create!(user: user, repository: other_repo, issue_number: 102)

      dependent.reload
      expect(dependent.dependencies.first.depends_on_job).to eq(target)
    end

    it "handles reverse-order bulk ingest where later-numbered issues are seen first" do
      # Reproduces the 2026-05-13 bug: GitHub's API often returns issues
      # newest-first. If issue #100 with `Depends-on: #99` is ingested
      # before #99, the parser used to silently drop the dep. With
      # deferred resolution, #100's dep is pending; when #99 lands, the
      # pending row is promoted.
      late = Job.create!(user: user, repository: repository, issue_number: 100,
                         issue_body: "Depends-on: #99")
      expect(late.dependencies.first).to be_pending
      expect(late).not_to be_dependencies_satisfied

      early = Job.create!(user: user, repository: repository, issue_number: 99)

      late.reload
      expect(late.dependencies.first.depends_on_job).to eq(early)
      expect(late).not_to be_dependencies_satisfied  # still unsatisfied because target is open
      early.close_with_reason!("pr_merged")
      expect(late.reload).to be_dependencies_satisfied
    end

    it "is unsatisfied until every dependency has a successful closure reason" do
      prerequisite = Job.create!(user: user, repository: repository, issue_number: 42)
      job = Job.create!(user: user, repository: repository, issue_number: 43, issue_body: "Depends-on: #42")

      expect(job).not_to be_dependencies_satisfied

      prerequisite.close_with_reason!("pr_merged")
      expect(job.reload).to be_dependencies_satisfied
    end

    it "treats no_changes as a successful dependency closure" do
      prerequisite = Job.create!(user: user, repository: repository, issue_number: 42)
      job = Job.create!(user: user, repository: repository, issue_number: 43, issue_body: "Depends-on: #42")

      prerequisite.close_with_reason!("no_changes")

      expect(job.reload).to be_dependencies_satisfied
      expect(job).to be_stack_ready_for_execution
      expect(job.parent_job).to be_nil
    end

    it "starts blocked dependent workflows when a prerequisite closes with no_changes" do
      prerequisite = Job.create!(user: user, repository: repository, issue_number: 42)
      dependent = Job.create!(user: user, repository: repository, issue_number: 43, issue_body: "Depends-on: #42")
      dependent.update!(state: "queued")
      workflow = WorkUnits::Launcher.instantiate(kind: "initial", job: dependent)

      expect { prerequisite.close_with_reason!("no_changes") }
        .to change { workflow.first_step.runs.count }.from(0).to(1)
    end

    it "treats an approved same-epic dependency as satisfied for execution" do
      epic = Factories.epic(user: user, repository: repository, state: "in_progress")
      prerequisite = Factories.job_record(user: user, repository: repository, epic: epic, issue_number: 42, state: "approved")
      job = Job.create!(user: user, repository: repository, epic: epic, issue_number: 43, issue_body: "Depends-on: #42")

      expect(job.reload).to be_dependencies_satisfied
    end

    it "can start on an approved same-epic dependency and stacks on its branch" do
      epic = Factories.epic(user: user, repository: repository, state: "in_progress")
      prerequisite = Factories.job_record(
        user: user, repository: repository, epic: epic, issue_number: 42, state: "approved",
        branch_name: "syrus/issue-42", pr_number: 7
      )
      prerequisite.runs.create!(trigger_kind: "initial", agent_provider: prerequisite.agent_provider, head_sha: "a" * 40)
      job = Job.create!(user: user, repository: repository, epic: epic, issue_number: 43, issue_body: "Depends-on: #42")

      expect(job.reload).to be_dependencies_satisfied
      expect(job).to be_stack_ready_for_execution
      expect(job.reload.parent_job).to eq(prerequisite)
    end

    it "blocks when multiple same-epic dependencies are approved but not yet merged" do
      epic = Factories.epic(user: user, repository: repository, state: "in_progress")
      dep_a = Factories.job_record(
        user: user, repository: repository, epic: epic, issue_number: 41, state: "approved",
        branch_name: "syrus/issue-41", pr_number: 6
      )
      dep_a.runs.create!(trigger_kind: "initial", agent_provider: dep_a.agent_provider, head_sha: "a" * 40)
      dep_b = Factories.job_record(
        user: user, repository: repository, epic: epic, issue_number: 42, state: "approved",
        branch_name: "syrus/issue-42", pr_number: 7
      )
      dep_b.runs.create!(trigger_kind: "initial", agent_provider: dep_b.agent_provider, head_sha: "b" * 40)
      # JobDependency now rejects a second same-Epic upstream edge (fan-in)
      # on create, in every instance mode, so multi-parent structure like
      # this can no longer be seeded fresh via a "Depends-on:" issue body
      # with two lines. Simulate the second edge as pre-existing structure
      # (as it would be on an Epic the DAG-capable stack resolver already
      # serves) to exercise the downstream execution-readiness behavior.
      job = Job.create!(
        user: user, repository: repository, epic: epic, issue_number: 43,
        issue_body: "Depends-on: #41"
      )
      Factories.legacy_job_dependency(job: job, depends_on_job: dep_b, source: "parsed")

      expect(job.reload).to be_dependencies_satisfied
      expect(job).not_to be_stack_ready_for_execution
    end

    it "collapses redundant transitive same-epic dependencies to the most-downstream parent" do
      epic = Factories.epic(user: user, repository: repository, state: "in_progress")
      root = Factories.job_record(
        user: user, repository: repository, epic: epic, issue_number: 41, state: "approved",
        branch_name: "syrus/issue-41", pr_number: 6
      )
      root.runs.create!(trigger_kind: "initial", agent_provider: root.agent_provider, head_sha: "a" * 40)
      middle = Factories.job_record(
        user: user, repository: repository, epic: epic, issue_number: 42, state: "approved",
        branch_name: "syrus/issue-42", pr_number: 7
      )
      middle.runs.create!(trigger_kind: "initial", agent_provider: middle.agent_provider, head_sha: "b" * 40)
      JobDependency.create!(job: middle, depends_on_job: root, source: "manual")
      leaf = Factories.job_record(
        user: user, repository: repository, epic: epic, issue_number: 43, state: "approved"
      )
      root_dependency = Factories.legacy_job_dependency(job: leaf, depends_on_job: root)
      middle_dependency = Factories.legacy_job_dependency(job: leaf, depends_on_job: middle)

      expect(leaf.reload).to be_dependencies_satisfied
      expect(leaf).to be_stack_ready_for_execution
      expect(leaf.reload.parent_job).to eq(middle)
      expect(leaf.effective_base_branch).to eq("syrus/issue-42")
      expect(JobDependency.where(id: [ root_dependency.id, middle_dependency.id ]).count).to eq(2)
    end

    it "can start on a single open dependency by making it the stack parent" do
      prerequisite = Job.create!(user: user, repository: repository, issue_number: 42)
      prerequisite.update!(branch_name: "syrus/issue-42-#{prerequisite.id}", pr_number: 7)
      prerequisite.runs.create!(trigger_kind: "initial", agent_provider: prerequisite.agent_provider, head_sha: "a" * 40)
      job = Job.create!(user: user, repository: repository, issue_number: 43, issue_body: "Depends-on: #42")

      expect(job).not_to be_dependencies_satisfied
      expect(job).to be_stack_ready_for_execution
      expect(job.reload.parent_job).to eq(prerequisite)
    end

    it "starts a dependent queued workflow when the parent reaches implemented with an open PR" do
      prerequisite = Job.create!(user: user, repository: repository, issue_number: 42)
      prerequisite.advance_after_triage!
      job = Job.create!(user: user, repository: repository, issue_number: 43, issue_body: "Depends-on: #42")
      job.advance_after_triage!
      first_step = job.reload.latest_workflow.first_step

      expect(job).to be_queued
      expect(first_step.runs.count).to eq(0)

      prerequisite.update!(branch_name: "syrus/issue-42-#{prerequisite.id}", pr_number: 7)
      prerequisite.runs.create!(trigger_kind: "initial", agent_provider: prerequisite.agent_provider, head_sha: "a" * 40)

      expect {
        prerequisite.mark_implemented!
        prerequisite.save!
      }.to change { first_step.runs.reload.count }.by(1)
      expect(job.reload.parent_job).to eq(prerequisite)
    end

    it "starts a dependent queued workflow when a same-Epic dependency is approved, stacking on its branch" do
      epic = Factories.epic(user: user, repository: repository, state: "in_progress")
      prerequisite = Job.create!(user: user, repository: repository, epic: epic, issue_number: 42)
      prerequisite.advance_after_triage!
      job = Job.create!(user: user, repository: repository, epic: epic, issue_number: 43, issue_body: "Depends-on: #42")
      job.advance_after_triage!
      first_step = job.reload.latest_workflow.first_step

      expect(job).to be_queued
      expect(first_step.runs.count).to eq(0)

      prerequisite.update!(branch_name: "syrus/issue-42-#{prerequisite.id}", pr_number: 7)
      prerequisite.runs.update_all(head_sha: "a" * 40)
      prerequisite.latest_workflow.update_columns(state: "succeeded", finished_at: Time.current)
      prerequisite.latest_workflow.work_unit.mark_terminal!("succeeded")
      prerequisite.update_columns(state: "implemented")

      expect {
        prerequisite.approve!(via: "github_review")
        prerequisite.save!
      }.to change { first_step.runs.reload.count }.by(1)
      expect(job.reload.parent_job).to eq(prerequisite)
    end

    it "eagerly starts a linear same-Epic stack as each parent is implemented" do
      epic = Factories.epic(user: user, repository: repository, state: "in_progress")
      first = Job.create!(user: user, repository: repository, epic: epic, issue_number: 41)
      first.advance_after_triage!
      second = Job.create!(user: user, repository: repository, epic: epic, issue_number: 42, issue_body: "Depends-on: #41")
      second.advance_after_triage!
      third = Job.create!(user: user, repository: repository, epic: epic, issue_number: 43, issue_body: "Depends-on: #42")
      third.advance_after_triage!
      second_first_step = second.reload.latest_workflow.first_step
      third_first_step = third.reload.latest_workflow.first_step

      expect(second).to be_queued
      expect(third).to be_queued
      expect(second_first_step.runs.count).to eq(0)
      expect(third_first_step.runs.count).to eq(0)

      first.update!(branch_name: "syrus/issue-41-#{first.id}", pr_number: 6)
      first.runs.update_all(head_sha: "a" * 40)
      first.latest_workflow.update_columns(state: "succeeded", finished_at: Time.current)
      first.latest_workflow.work_unit.mark_terminal!("succeeded")

      expect {
        first.mark_implemented!
        first.save!
      }.to change { second_first_step.runs.reload.count }.by(1)
      expect(second.reload.parent_job).to eq(first)
      expect(second).not_to be_dependencies_satisfied

      second.update!(branch_name: "syrus/issue-42-#{second.id}", pr_number: 7)
      second.runs.update_all(head_sha: "b" * 40)
      second.latest_workflow.update_columns(state: "succeeded", finished_at: Time.current)
      second.latest_workflow.work_unit.mark_terminal!("succeeded")

      expect {
        second.mark_implemented!
        second.save!
      }.to change { third_first_step.runs.reload.count }.by(1)
      expect(third.reload.parent_job).to eq(second)
      expect(third).not_to be_dependencies_satisfied
    end

    it "seeds a same-Epic chain from bare-number dependency lines even when children ingest out of order" do
      epic = Factories.epic(
        user: user,
        repository: repository,
        state: "in_progress",
        github_issue_url: "https://github.com/acme/widgets/issues/4391"
      )
      second = Job.create!(
        user: user,
        repository: repository,
        epic: epic,
        issue_number: 4399,
        issue_body: "epic: 4391\n\ndepends on: 4398"
      )
      third = Job.create!(
        user: user,
        repository: repository,
        epic: epic,
        issue_number: 4400,
        issue_body: "epic: 4391\n\ndepends on: 4399"
      )
      first = Job.create!(
        user: user,
        repository: repository,
        epic: epic,
        issue_number: 4398,
        issue_body: "epic: 4391"
      )

      expect(second.reload.depends_on_jobs).to contain_exactly(first)
      expect(third.reload.depends_on_jobs).to contain_exactly(second)
      expect(second).not_to be_stack_ready_for_execution
      expect(third).not_to be_stack_ready_for_execution
    end

    it "keeps same-Epic children with a fan-in JobDependency graph blocked until stack readiness is unambiguous" do
      epic = Factories.epic(
        user: user,
        repository: repository,
        state: "in_progress"
      )
      first = Factories.job_record(
        user: user, repository: repository, epic: epic, issue_number: 41,
        state: "implemented", branch_name: "syrus/issue-41", pr_number: 6
      )
      first.runs.create!(trigger_kind: "initial", agent_provider: first.agent_provider, head_sha: "a" * 40)
      second = Factories.job_record(
        user: user, repository: repository, epic: epic, issue_number: 42,
        state: "implemented", branch_name: "syrus/issue-42", pr_number: 7
      )
      second.runs.create!(trigger_kind: "initial", agent_provider: second.agent_provider, head_sha: "b" * 40)
      # JobDependency now rejects a second same-Epic upstream edge (fan-in)
      # on create, in every instance mode, so multi-parent structure like
      # this can no longer be seeded fresh via a "Depends-on:" issue body
      # with two lines. Simulate the second edge as pre-existing structure
      # (as it would be on an Epic the DAG-capable stack resolver already
      # serves) to exercise the downstream execution-readiness behavior.
      child = Job.create!(
        user: user,
        repository: repository,
        epic: epic,
        issue_number: 43,
        issue_body: "Depends-on: #41"
      )
      Factories.legacy_job_dependency(job: child, depends_on_job: second, source: "parsed")
      child.advance_after_triage!
      first_step = child.reload.latest_workflow.first_step

      expect(child).to be_dependencies_satisfied_for_execution
      expect(child).not_to be_dependencies_satisfied
      expect(child).not_to be_stack_ready_for_execution
      expect(first_step.runs.count).to eq(0)

      first.close_with_reason!("pr_merged")

      expect(child.reload).to be_stack_ready_for_execution
      expect(child.parent_job).to eq(second)
    end

    it "waits on multiple unmerged dependencies until only one remains as parent" do
      first = Job.create!(user: user, repository: repository, issue_number: 41)
      second = Job.create!(user: user, repository: repository, issue_number: 42)
      second.update!(branch_name: "syrus/issue-42-#{second.id}", pr_number: 8)
      second.runs.create!(trigger_kind: "initial", agent_provider: second.agent_provider, head_sha: "b" * 40)
      job = Job.create!(user: user, repository: repository, issue_number: 43, issue_body: "Depends-on: #41\nDepends-on: #42")

      expect(job).not_to be_stack_ready_for_execution

      first.close_with_reason!("pr_merged")

      expect(job.reload).to be_stack_ready_for_execution
      expect(job.parent_job).to eq(second)
    end

    it "waits when the only remaining dependency closed without merging" do
      prerequisite = Job.create!(user: user, repository: repository, issue_number: 42)
      job = Job.create!(user: user, repository: repository, issue_number: 43, issue_body: "Depends-on: #42")

      prerequisite.close_with_reason!("pr_closed")

      expect(job.reload).not_to be_stack_ready_for_execution
      expect(job.parent_job).to be_nil
    end

    it "forces main when stack_base is main" do
      prerequisite = Job.create!(user: user, repository: repository, issue_number: 42)
      job = Job.create!(
        user: user,
        repository: repository,
        issue_number: 43,
        issue_body: "Depends-on: #42",
        stack_base: "main"
      )

      expect(job).to be_stack_ready_for_execution
      expect(job.reload.parent_job).to be_nil
      expect(job).not_to be_dependencies_satisfied
    end

    it "allows same-epic dependencies to stack even when stack_base is main" do
      epic = Factories.epic(user: user, repository: repository)
      prerequisite = Job.create!(user: user, repository: repository, epic: epic, issue_number: 42)
      prerequisite.update!(branch_name: "syrus/issue-42-#{prerequisite.id}", pr_number: 7)
      prerequisite.runs.create!(trigger_kind: "initial", agent_provider: prerequisite.agent_provider, head_sha: "a" * 40)
      job = Job.create!(
        user: user,
        repository: repository,
        epic: epic,
        issue_number: 43,
        issue_body: "Depends-on: #42",
        stack_base: "main"
      )

      expect(job).to be_stack_ready_for_execution
      expect(job.reload.parent_job).to eq(prerequisite)
    end

    it "releases blocked_by_epic and starts the workflow when a same-epic dep resolves after the epic is already in_progress" do
      epic = Factories.epic(user: user, repository: repository, state: "ready")
      prerequisite = Factories.job_record(
        user: user, repository: repository, epic: epic, issue_number: 42,
        state: "implemented", branch_name: "syrus/issue-42", pr_number: 7
      )
      job = Factories.job_record(user: user, repository: repository, epic: epic, issue_number: 43, state: "blocked_by_epic")
      workflow = WorkUnits::Launcher.instantiate(kind: "initial", job: job)
      JobDependency.create!(job: job, depends_on_job: prerequisite, source: "manual")
      epic.update_columns(state: "in_progress")

      expect(job).to be_blocked_by_epic
      expect(workflow.first_step.runs).to be_empty

      expect {
        prerequisite.approve!(via: "operator")
        prerequisite.save!
      }.to change { job.reload.state }.from("blocked_by_epic").to("queued")
        .and change { workflow.first_step.runs.reload.count }.by(1)
    end

    it "does not start legacy queued workflows while rechecking dependencies" do
      prerequisite = Factories.job_record(
        user: user,
        repository: repository,
        issue_number: 42,
        state: "implemented",
        branch_name: "syrus/issue-42",
        pr_number: 7
      )
      job = Factories.job_record(user: user, repository: repository, issue_number: 43, state: "queued")
      workflow = Workflows::Initial.instantiate(job: job)
      JobDependency.create!(job: job, depends_on_job: prerequisite, source: "manual")

      expect {
        job.recheck_queued_workflow_start_blocks!
      }.not_to change { workflow.first_step.runs.reload.count }
    end

    it "does not release blocked_by_epic when epic is in_progress but job-level dep is still unsatisfied" do
      epic = Factories.epic(user: user, repository: repository, state: "in_progress")
      prerequisite = Factories.job_record(user: user, repository: repository, issue_number: 42, state: "queued")
      job = Factories.job_record(user: user, repository: repository, epic: epic, issue_number: 43, state: "blocked_by_epic")
      JobDependency.create!(job: job, depends_on_job: prerequisite, source: "manual")

      job.start_pending_workflows_if_dependencies_satisfied!

      expect(job.reload).to be_blocked_by_epic
    end
  end

  describe "#effective_base_branch" do
    let(:user) { Factories.user }
    let(:repository) { Factories.repository(user: user, default_branch: "main") }

    it "returns an open dependency's PR branch when the dependency has not merged" do
      parent = Factories.job_record(
        user: user,
        repository: repository,
        issue_number: 41,
        state: "queued",
        branch_name: "syrus/issue-41",
        pr_number: 41
      )
      child = Factories.job_record(user: user, repository: repository, issue_number: 42, state: "queued")
      JobDependency.create!(job: child, depends_on_job: parent, source: "manual", created_by_user: user)

      expect(child.effective_base_branch).to eq("syrus/issue-41")
    end

    it "returns the default branch after the dependency merges" do
      parent = Factories.job_record(
        user: user,
        repository: repository,
        issue_number: 41,
        state: "closed",
        closure_reason: "pr_merged",
        branch_name: "syrus/issue-41",
        pr_number: 41
      )
      child = Factories.job_record(user: user, repository: repository, issue_number: 42, state: "queued")
      JobDependency.create!(job: child, depends_on_job: parent, source: "manual", created_by_user: user)

      expect(child.effective_base_branch).to eq("main")
    end

    it "returns the default branch for a closed non-PR dependency" do
      parent = Factories.job_record(
        user: user,
        repository: repository,
        issue_number: 41,
        state: "closed",
        closure_reason: "duplicate"
      )
      child = Factories.job_record(user: user, repository: repository, issue_number: 42, state: "queued")
      JobDependency.create!(job: child, depends_on_job: parent, source: "manual", created_by_user: user)

      expect(child.effective_base_branch).to eq("main")
    end

    it "returns a same-epic dependency branch when stack_base is main" do
      epic = Factories.epic(user: user, repository: repository)
      parent = Factories.job_record(
        user: user,
        repository: repository,
        epic: epic,
        issue_number: 41,
        state: "implemented",
        branch_name: "syrus/issue-41",
        pr_number: 41
      )
      child = Factories.job_record(
        user: user,
        repository: repository,
        epic: epic,
        issue_number: 42,
        state: "queued",
        stack_base: "main"
      )
      JobDependency.create!(job: child, depends_on_job: parent, source: "manual", created_by_user: user)

      expect(child.effective_base_branch).to eq("syrus/issue-41")
    end

    it "returns target_branch when set, bypassing stack/dependency resolution entirely" do
      parent = Factories.job_record(
        user: user,
        repository: repository,
        issue_number: 41,
        state: "queued",
        branch_name: "syrus/issue-41",
        pr_number: 41
      )
      child = Factories.job_record(
        user: user,
        repository: repository,
        issue_number: 42,
        state: "queued",
        stack_base: "main",
        target_branch: "release/4.2"
      )
      JobDependency.create!(job: child, depends_on_job: parent, source: "manual", created_by_user: user)

      expect(child.effective_base_branch).to eq("release/4.2")
    end

    it "ignores a blank target_branch and falls through to normal resolution" do
      job = Factories.job_record(user: user, repository: repository, issue_number: 43, state: "queued", target_branch: "")

      expect(job.effective_base_branch).to eq("main")
    end

    context "with a repository-configured delivery track" do
      around do |example|
        @data_root = Pathname.new(Dir.mktmpdir("syrus-data"))
        previous_root = ENV["SYRUS_DATA_ROOT"]
        ENV["SYRUS_DATA_ROOT"] = @data_root.to_s
        example.run
        ENV["SYRUS_DATA_ROOT"] = previous_root
        FileUtils.rm_rf(@data_root)
      end

      before do
        work_dir = Dir.mktmpdir("syrus-work")
        system("git", "init", "-q", "-b", "main", work_dir, exception: true)
        system("git", "-C", work_dir, "config", "user.email", "test@example.com", exception: true)
        system("git", "-C", work_dir, "config", "user.name", "Test", exception: true)
        File.write(File.join(work_dir, ".syrus.yml"), <<~YAML)
          delivery:
            tracks:
              default:
                branch: develop
              hotfix:
                branch: release
        YAML
        system("git", "-C", work_dir, "add", ".", exception: true)
        system("git", "-C", work_dir, "commit", "-q", "-m", "init", exception: true)

        clone_path = RepositoryBareClone.path_for(repository)
        FileUtils.mkdir_p(clone_path.dirname)
        system("git", "clone", "-q", "--bare", work_dir, clone_path.to_s, exception: true)
        system("git", "--git-dir", clone_path.to_s, "remote", "set-url", "origin", repository.remote_url, exception: true)
        FileUtils.rm_rf(work_dir)
      end

      it "resolves to the delivery track's configured branch when no override or open stack/dependency applies" do
        job = Factories.job_record(user: user, repository: repository, issue_number: 43, state: "queued", delivery_track: "hotfix")

        expect(job.effective_base_branch).to eq("release")
      end

      it "resolves to the default track's configured branch when delivery_track is unset" do
        job = Factories.job_record(user: user, repository: repository, issue_number: 44, state: "queued")

        expect(job.effective_base_branch).to eq("develop")
      end

      it "still lets an explicit target_branch short-circuit delivery-track resolution" do
        job = Factories.job_record(user: user, repository: repository, issue_number: 45, state: "queued", delivery_track: "hotfix", target_branch: "release/4.2")

        expect(job.effective_base_branch).to eq("release/4.2")
      end

      it "still prefers an open dependency's PR branch over delivery-track resolution" do
        parent = Factories.job_record(
          user: user,
          repository: repository,
          issue_number: 46,
          state: "queued",
          branch_name: "syrus/issue-46",
          pr_number: 46
        )
        child = Factories.job_record(user: user, repository: repository, issue_number: 47, state: "queued", delivery_track: "hotfix")
        JobDependency.create!(job: child, depends_on_job: parent, source: "manual", created_by_user: user)

        expect(child.effective_base_branch).to eq("syrus/issue-46")
      end
    end
  end

  describe "#effective_target_repository" do
    let(:user) { Factories.user }
    let(:repository) { Factories.repository(user: user) }

    it "returns the repository when target_repository_id is nil" do
      job = Job.create!(user: user, repository: repository, issue_number: 1)
      expect(job.effective_target_repository).to eq(repository)
    end

    it "returns the target_repository when one is set" do
      upstream = Factories.repository(user: user)
      fork = Factories.repository(user: user, upstream_repository: upstream)
      epic = Epic.create!(user: user, repository: upstream, title: "Cross-fork epic")
      job = Job.create!(user: user, repository: fork, epic: epic, issue_number: 5)
      expect(job.effective_target_repository).to eq(upstream)
    end
  end

  describe "#effective_pr_repository" do
    let(:user) { Factories.user }
    let(:repository) { Factories.repository(user: user) }

    it "returns the repository when pr_repository_id is nil" do
      job = Job.create!(user: user, repository: repository, issue_number: 1)
      expect(job.effective_pr_repository).to eq(repository)
    end

    it "returns pr_repository when one is set" do
      upstream = Factories.repository(user: user)
      job = Job.create!(user: user, repository: repository, issue_number: 6, pr_repository: upstream)
      expect(job.effective_pr_repository).to eq(upstream)
    end
  end

  describe "target_repository_id auto-population" do
    let(:user) { Factories.user }

    it "leaves target_repository_id nil for a job on a non-fork repository without an epic" do
      repo = Factories.repository(user: user)
      job = Job.create!(user: user, repository: repo, issue_number: 1)
      expect(job.target_repository_id).to be_nil
    end

    it "leaves target_repository_id nil for a job on the canonical repo directly under its own epic" do
      repo = Factories.repository(user: user)
      epic = Epic.create!(user: user, repository: repo, title: "Same-repo epic")
      job = Job.create!(user: user, repository: repo, epic: epic, issue_number: 2)
      expect(job.target_repository_id).to be_nil
    end

    it "sets target_repository_id to the upstream when the job repo is a fork whose upstream is the epic repo" do
      upstream = Factories.repository(user: user)
      fork = Factories.repository(user: user, upstream_repository: upstream)
      epic = Epic.create!(user: user, repository: upstream, title: "Cross-fork epic")
      job = Job.create!(user: user, repository: fork, epic: epic, issue_number: 3)
      expect(job.target_repository_id).to eq(upstream.id)
    end

    it "leaves target_repository_id nil when the fork's upstream differs from the epic's repository" do
      unrelated_upstream = Factories.repository(user: user)
      fork = Factories.repository(user: user, upstream_repository: unrelated_upstream)
      epic_repo = Factories.repository(user: user)
      epic = Epic.create!(user: user, repository: epic_repo, title: "Different upstream epic")
      job = Job.new(user: user, repository: fork, epic: epic, issue_number: 4)
      job.valid?
      expect(job.target_repository_id).to be_nil
    end

    context "when the fork repository has upstream-export configured (Story 8/9 bypass)" do
      around do |example|
        @data_root = Pathname.new(Dir.mktmpdir("syrus-data"))
        previous_root = ENV["SYRUS_DATA_ROOT"]
        ENV["SYRUS_DATA_ROOT"] = @data_root.to_s
        example.run
        ENV["SYRUS_DATA_ROOT"] = previous_root
        FileUtils.rm_rf(@data_root)
      end

      def write_bare_clone_with_upstream_export(repository)
        work_dir = Dir.mktmpdir("syrus-work")
        system("git", "init", "-q", "-b", "main", work_dir, exception: true)
        system("git", "-C", work_dir, "config", "user.email", "test@example.com", exception: true)
        system("git", "-C", work_dir, "config", "user.name", "Test", exception: true)
        File.write(File.join(work_dir, ".syrus.yml"), <<~YAML)
          delivery:
            upstream_export:
              enabled: true
        YAML
        system("git", "-C", work_dir, "add", ".", exception: true)
        system("git", "-C", work_dir, "commit", "-q", "-m", "init", exception: true)

        clone_path = RepositoryBareClone.path_for(repository)
        FileUtils.mkdir_p(clone_path.dirname)
        system("git", "clone", "-q", "--bare", work_dir, clone_path.to_s, exception: true)
        system("git", "--git-dir", clone_path.to_s, "remote", "set-url", "origin", repository.remote_url, exception: true)
      ensure
        FileUtils.rm_rf(work_dir) if work_dir
      end

      it "does not auto-populate target_repository_id, leaving new Jobs on the upstream-export path instead of fork-review mode" do
        upstream = Factories.repository(user: user)
        fork = Factories.repository(user: user, upstream_repository: upstream)
        write_bare_clone_with_upstream_export(fork)
        epic = Epic.create!(user: user, repository: upstream, title: "Upstream-export epic")

        job = Job.create!(user: user, repository: fork, epic: epic, issue_number: 7)

        expect(job.target_repository_id).to be_nil
        expect(job.in_fork_review_mode?).to be(false)
      end

      it "still sets target_repository_id (fork-review mode) for a sibling repository without upstream-export configured — existing fork-review Jobs are unaffected" do
        upstream = Factories.repository(user: user)
        fork = Factories.repository(user: user, upstream_repository: upstream)
        epic = Epic.create!(user: user, repository: upstream, title: "Legacy fork-review epic")

        job = Job.create!(user: user, repository: fork, epic: epic, issue_number: 8)

        expect(job.target_repository_id).to eq(upstream.id)
        expect(job.in_fork_review_mode?).to be(true)
      end
    end
  end

  describe "#dispatch_upstream_export_after_approval" do
    let(:user) { Factories.user }
    let(:repository) { Factories.repository(user: user) }

    it "enqueues UpstreamExportDispatchJob when the job transitions into approved" do
      job = Factories.job_record(user: user, repository: repository)
      job.update!(state: "implemented")

      expect {
        job.approve!(via: "operator", by_user: user)
      }.to have_enqueued_job(UpstreamExportDispatchJob).with(job.id)
    end

    it "does not enqueue UpstreamExportDispatchJob for unrelated state transitions" do
      job = Factories.job_record(user: user, repository: repository)

      expect {
        job.update!(state: "implemented")
      }.not_to have_enqueued_job(UpstreamExportDispatchJob)
    end
  end

  describe "epic_belongs_to_same_user_and_repository validation" do
    let(:user) { Factories.user }

    it "is valid when the epic is on the same repository" do
      repo = Factories.repository(user: user)
      epic = Epic.create!(user: user, repository: repo, title: "Same-repo epic")
      job = Job.new(user: user, repository: repo, epic: epic, issue_number: 7)
      expect(job).to be_valid
    end

    it "is valid when the epic is on the upstream of the job's fork repository" do
      upstream = Factories.repository(user: user)
      fork = Factories.repository(user: user, upstream_repository: upstream)
      epic = Epic.create!(user: user, repository: upstream, title: "Upstream epic")
      job = Job.new(user: user, repository: fork, epic: epic, issue_number: 8)
      expect(job).to be_valid
    end

    it "is invalid when the epic is on an unrelated repository" do
      repo = Factories.repository(user: user)
      other_repo = Factories.repository(user: user)
      epic = Epic.create!(user: user, repository: other_repo, title: "Unrelated epic")
      job = Job.new(user: user, repository: repo, epic: epic, issue_number: 9)
      expect(job).not_to be_valid
      expect(job.errors.where(:epic, :same_repository_or_upstream_required)).to be_present
    end
  end

  describe "externally implemented issue Jobs" do
    let(:user) { Factories.user }
    let(:repository) { Factories.repository(user: user) }

    it "does NOT auto-spawn an initial Run when the Job is born implemented" do
      preempted = Job.create!(
        user: user, repository: repository, issue_number: 99,
        state: "implemented", external_pr_number: 7
      )
      expect(preempted.runs).to be_empty
      expect(preempted).to be_implemented
      expect(preempted.closure_reason).to be_nil
      expect(preempted.external_pr_number).to eq(7)
    end

    it "marks an existing Job implemented and clears terminal/review metadata" do
      job = Factories.job_record(
        user: user,
        repository: repository,
        issue_number: 99,
        state: "closed",
        closure_reason: "preempted",
        external_pr_number: 7,
        finished_at: Time.current,
        approved_at: Time.current,
        approved_via: "github_review",
        approval_evidence: { "review" => "old" }
      )

      job.mark_externally_implemented!(7)

      expect(job).to be_implemented
      expect(job.closure_reason).to be_nil
      expect(job.finished_at).to be_nil
      expect(job.approved_at).to be_nil
      expect(job.approved_via).to be_nil
      expect(job.approval_evidence).to eq({})
    end

    it "does not auto-spawn a Run before triage advances" do
      ordinary = Job.create!(user: user, repository: repository, issue_number: 100)
      expect(ordinary).to be_triaging
      expect(ordinary.runs).to be_empty
    end
  end

  describe "epic_belongs_to_same_user_and_repository" do
    let(:user) { Factories.user }
    let(:repository) { Factories.repository(user: user) }

    it "allows a job on a fork to be associated with an epic on the upstream repo" do
      upstream = Factories.repository(user: user, owner: "upstream", name: "lib")
      fork = Factories.repository(user: user, owner: "acme", name: "lib-fork", upstream_repository: upstream)
      epic = Factories.epic(user: user, repository: upstream)

      job = Factories.job_record(user: user, repository: fork, epic: epic, issue_number: 55)
      expect(job.errors[:epic]).to be_empty
    end

    it "rejects a job whose repository is unrelated to the epic's repository" do
      other_repo = Factories.repository(user: user, owner: "acme", name: "other")
      epic = Factories.epic(user: user, repository: repository)

      job = Job.new(user: user, owner_user: user, repository: other_repo, epic: epic, issue_number: 56, kind: "issue")
      job.valid?
      expect(job.errors.where(:epic, :same_repository_or_upstream_required)).to be_present
    end
  end

  describe "epic_children_share_one_effective_owner validation" do
    let(:user) { Factories.user }
    let(:other_user) { Factories.user }
    let(:repository) { Factories.repository(user: user) }

    it "is valid when the epic has no existing open children yet" do
      epic = Factories.epic(user: user, repository: repository)
      job = Job.new(user: user, owner_user: other_user, repository: repository, epic: epic, issue_number: 60, kind: "issue")

      expect(job).to be_valid
    end

    it "is valid when the incoming job's effective owner matches existing open children" do
      epic = Factories.epic(user: user, repository: repository)
      Factories.job_record(user: user, repository: repository, epic: epic, owner_user: user, state: "queued")
      job = Job.new(user: user, owner_user: user, repository: repository, epic: epic, issue_number: 61, kind: "issue")

      expect(job).to be_valid
    end

    it "rejects assigning a job with a different effective owner into a populated epic" do
      epic = Factories.epic(user: user, repository: repository)
      existing = Factories.job_record(user: user, repository: repository, epic: epic, owner_user: user, state: "queued")

      job = Job.new(user: user, owner_user: other_user, repository: repository, epic: epic, issue_number: 62, kind: "issue")

      expect(job).not_to be_valid
      expect(job.errors.where(:epic, :different_owner_open_child, job: existing.slug)).to be_present
    end

    it "ignores closed children when checking for owner conflicts" do
      epic = Factories.epic(user: user, repository: repository)
      Factories.job_record(user: user, repository: repository, epic: epic, owner_user: user, state: "closed")

      job = Job.new(user: user, owner_user: other_user, repository: repository, epic: epic, issue_number: 63, kind: "issue")

      expect(job).to be_valid
    end

    it "falls back to the creating user when owner_user_id is unset for either side" do
      epic = Factories.epic(user: user, repository: repository)
      Factories.job_record(user: user, repository: repository, epic: epic, owner_user_id: nil, state: "queued")

      job = Job.new(user: other_user, repository: repository, epic: epic, issue_number: 64, kind: "issue")

      expect(job).not_to be_valid
      expect(job.errors.where(:epic, :different_owner_open_child)).to be_present
    end

    it "does not re-check unrelated updates on an existing epic child" do
      epic = Factories.epic(user: user, repository: repository)
      job = Factories.job_record(user: user, repository: repository, epic: epic, owner_user: user, state: "queued")
      Factories.job_record(user: user, repository: repository, owner_user_id: nil, state: "queued").update_column(:epic_id, epic.id)

      expect { job.update!(issue_title: "renamed") }.not_to raise_error
    end

    it "does not block the existing owner-correction cascade" do
      epic = Factories.epic(user: user, repository: repository)
      Factories.job_record(user: user, repository: repository, epic: epic, owner_user: user, state: "queued")
      mismatched = Factories.job_record(user: user, repository: repository, owner_user: other_user, state: "queued")
      mismatched.update_column(:epic_id, epic.id)

      expect { epic.reassign_child_jobs_to_owner!(user) }.not_to raise_error
      expect(epic.jobs.reload).to include(mismatched)
      expect(epic.jobs).to all(have_attributes(owner_user_id: user.id))
    end
  end

  describe "Coding Mode lock" do
    let(:user) { Factories.user }
    let(:repository) { Factories.repository(user: user) }
    let(:chat_session) { ChatSession.create!(user: user, chat_provider: "claude") }

    before do
      allow(User).to receive(:chat_providers).and_return(%w[claude])
    end

    def enable_coding_mode!(enabled: true)
      feature = Feature.find_or_create_by!(slug: "coding_mode") do |record|
        record.category = "Labs"
        record.name = "Coding Mode"
      end
      feature.update!(enabled: enabled)
    end

    describe "#locked_by_coding_mode?" do
      it "returns false when linked_chat_id is nil" do
        job = Factories.job_record(user: user, repository: repository, state: "queued")
        expect(job.locked_by_coding_mode?).to be(false)
      end

      it "returns true when linked_chat_id is set" do
        job = Factories.job_record(user: user, repository: repository, state: "queued")
        job.update!(linked_chat_id: chat_session.id)
        expect(job.locked_by_coding_mode?).to be(true)
      end
    end

    describe "#lock_for_coding_mode!" do
      it "transitions a queued job to coding state and sets linked_chat_id" do
        enable_coding_mode!
        job = Factories.job_record(user: user, repository: repository, state: "queued")

        result = job.lock_for_coding_mode!(chat_session)

        expect(result).to be(true)
        expect(job.reload).to be_coding
        expect(job.linked_chat_id).to eq(chat_session.id)
      end

      it "transitions an implemented job to coding state" do
        enable_coding_mode!
        job = Factories.job_record(user: user, repository: repository, state: "implemented")

        result = job.lock_for_coding_mode!(chat_session)

        expect(result).to be(true)
        expect(job.reload).to be_coding
      end

      it "unapproves an approved job before entering coding state" do
        enable_coding_mode!
        job = Factories.job_record(user: user, repository: repository, state: "approved", approved_at: Time.current)

        result = job.lock_for_coding_mode!(chat_session)

        expect(result).to be(true)
        expect(job.reload).to be_coding
        expect(job.approved_at).to be_nil
      end

      it "keeps approval unchanged when unapproval succeeds but the coding claim is rejected" do
        enable_coding_mode!
        approved_at = Time.current
        user.update!(github_token: "ghp_test")
        repository.update!(approval_propagates_to_github: true)
        review = "https://api.github.com/repos/#{repository.slug}/pulls/17/reviews/42/dismissals"
        stub_request(:put, review).to_return(status: 200, body: "{}")
        evidence = { "note" => "ship it", "github_review_id" => 42 }
        job = Factories.job_record(user: user, repository: repository, state: "approved", approved_at: approved_at,
                                   approved_via: "operator", approved_by_user: user, pr_number: 17,
                                   approval_evidence: evidence)
        allow(job).to receive(:may_claim_for_coding?).and_return(false)

        result = job.lock_for_coding_mode!(chat_session)

        expect(WebMock).not_to have_requested(:put, review)

        expect(result).to be(false)
        expect(job.reload).to be_approved
        expect(job.linked_chat_id).to be_nil
        expect(job.approved_at).to be_within(1.second).of(approved_at)
        expect(job.approved_via).to eq("operator")
        expect(job.approved_by_user).to eq(user)
        expect(job.approval_evidence).to eq(evidence)
      end

      it "returns false and does not change state when feature flag is off" do
        enable_coding_mode!(enabled: false)
        job = Factories.job_record(user: user, repository: repository, state: "queued")

        result = job.lock_for_coding_mode!(chat_session)

        expect(result).to be(false)
        expect(job.reload).to be_queued
        expect(job.linked_chat_id).to be_nil
      end

      it "returns false when already locked by a chat session" do
        enable_coding_mode!
        other_chat = ChatSession.create!(user: user, chat_provider: "claude")
        job = Factories.job_record(user: user, repository: repository, state: "queued")
        job.update!(linked_chat_id: other_chat.id)
        job.update!(state: "coding")

        result = job.lock_for_coding_mode!(chat_session)

        expect(result).to be(false)
        expect(job.reload.linked_chat_id).to eq(other_chat.id)
      end

      it "returns false when the chat already has an active coding job" do
        enable_coding_mode!
        active_job = Factories.job_record(user: user, repository: repository, state: "implemented")
        active_job.update!(linked_chat_id: chat_session.id, state: "coding")
        job = Factories.job_record(user: user, repository: repository, state: "implemented")

        result = job.lock_for_coding_mode!(chat_session)

        expect(result).to be(false)
        expect(job.reload).to be_implemented
      end

      it "returns false when the chat already has a different coding checkout" do
        enable_coding_mode!
        chat_session.update!(coding_checkout_branch: "syrus/other-job")
        job = Factories.job_record(user: user, repository: repository, state: "implemented",
                                   branch_name: "syrus/target-job")

        result = job.lock_for_coding_mode!(chat_session)

        expect(result).to be(false)
        expect(job.reload).to be_implemented
      end

      it "returns false for an incompatible state (e.g. running)" do
        enable_coding_mode!
        job = Factories.job_record(user: user, repository: repository, state: "running")

        result = job.lock_for_coding_mode!(chat_session)

        expect(result).to be(false)
        expect(job.reload).to be_running
      end
    end

    describe "#cancel_new_coding_job!" do
      it "clears linked_chat_id and closes the job" do
        job = Factories.job_record(user: user, repository: repository, state: "coding",
                                   linked_chat_id: chat_session.id)

        result = job.cancel_new_coding_job!

        expect(result).not_to be(false)
        expect(job.reload).to be_closed
        expect(job.linked_chat_id).to be_nil
        expect(job.closure_reason).to eq("cancelled")
      end

      it "accepts a custom closure reason" do
        job = Factories.job_record(user: user, repository: repository, state: "coding",
                                   linked_chat_id: chat_session.id)

        job.cancel_new_coding_job!(reason: "obsolete")

        expect(job.reload.closure_reason).to eq("obsolete")
      end

      it "returns false when job is not in coding state" do
        job = Factories.job_record(user: user, repository: repository, state: "queued")

        expect(job.cancel_new_coding_job!).to be(false)
        expect(job.reload).to be_queued
      end
    end

    describe "#start_coding_handoff!" do
      it "releases the coding lock and fires a coding_handoff workflow" do
        enable_coding_mode!
        job = Factories.job_record(user: user, repository: repository, state: "coding",
                                   linked_chat_id: chat_session.id)

        workflow = job.start_coding_handoff!

        expect(workflow).to be_a(Workflow)
        expect(workflow.trigger_kind).to eq("coding_handoff")
        expect(job.reload).not_to be_coding
        expect(job.linked_chat_id).to be_nil
        expect(workflow.artifact("coding_handoff_chat_id")).to eq(chat_session.id)
        expect(workflow.work_unit).to be_present
      end

      it "returns false when job is not in coding state" do
        enable_coding_mode!
        job = Factories.job_record(user: user, repository: repository, state: "implemented")

        expect(job.start_coding_handoff!).to be(false)
      end

      it "returns false when coding_mode feature is disabled" do
        enable_coding_mode!(enabled: false)
        job = Factories.job_record(user: user, repository: repository, state: "coding",
                                   linked_chat_id: chat_session.id)

        expect(job.start_coding_handoff!).to be(false)
        expect(job.reload).to be_coding
      end

      it "copies linked_chat_id into workflow artifacts and clears it" do
        enable_coding_mode!
        job = Factories.job_record(user: user, repository: repository, state: "coding",
                                   linked_chat_id: chat_session.id)

        workflow = job.start_coding_handoff!

        expect(job.reload.linked_chat_id).to be_nil
        expect(workflow.artifact("coding_handoff_chat_id")).to eq(chat_session.id)
      end

      it "returns false without clearing linked_chat_id or launching a workflow when release is not allowed" do
        enable_coding_mode!
        job = Factories.job_record(user: user, repository: repository, state: "coding",
                                   linked_chat_id: chat_session.id)
        allow(job).to receive(:may_release_from_coding?).and_return(false)

        result = nil
        expect {
          result = job.start_coding_handoff!
        }.not_to change { job.workflows.where(trigger_kind: "coding_handoff").count }

        expect(result).to be(false)
        expect(job.reload).to be_coding
        expect(job.linked_chat_id).to eq(chat_session.id)
      end
    end

    describe "#release_coding_mode_takeover!" do
      it "clears linked_chat_id and returns the job to implemented" do
        job = Factories.job_record(user: user, repository: repository, state: "coding",
                                   linked_chat_id: chat_session.id)

        result = job.release_coding_mode_takeover!

        expect(result).to be(true)
        expect(job.reload).to be_implemented
        expect(job.linked_chat_id).to be_nil
      end

      it "drains queued workflows after releasing the lock" do
        enable_coding_mode!
        job = Factories.job_record(user: user, repository: repository, state: "coding",
                                   linked_chat_id: chat_session.id)
        workflow = WorkUnits::Launcher.instantiate(kind: "pr_comment", job: job)
        step = workflow.first_step

        job.release_coding_mode_takeover!

        expect(step.runs.reload.count).to eq(1)
      end

      it "returns false when job is not in coding state" do
        job = Factories.job_record(user: user, repository: repository, state: "implemented")

        expect(job.release_coding_mode_takeover!).to be(false)
        expect(job.reload).to be_implemented
      end
    end

    describe "#complete_coding_handoff!" do
      it "returns the job to implemented while keeping linked_chat_id" do
        job = Factories.job_record(user: user, repository: repository, state: "coding",
                                   linked_chat_id: chat_session.id)

        result = job.complete_coding_handoff!

        expect(result).to be(true)
        expect(job.reload).to be_implemented
        expect(job.linked_chat_id).to eq(chat_session.id)
      end

      it "cancels held initial workflows" do
        job = Factories.job_record(user: user, repository: repository, state: "coding",
                                   linked_chat_id: chat_session.id)
        initial_workflow = Workflow.create!(job: job, trigger_kind: "initial")
        attach_work_unit(initial_workflow, kind: "initial", state: "queued")
        Step.create!(workflow: initial_workflow, kind: "implement", position: 0)

        job.complete_coding_handoff!

        expect(initial_workflow.reload).to be_cancelled
      end

      it "ignores unowned held initial workflow rows" do
        job = Factories.job_record(user: user, repository: repository, state: "coding",
                                   linked_chat_id: chat_session.id)
        initial_workflow = Workflow.create!(job: job, trigger_kind: "initial")
        Step.create!(workflow: initial_workflow, kind: "implement", position: 0)

        job.complete_coding_handoff!

        expect(initial_workflow.reload).to be_queued
      end

      it "does not cancel non-initial workflows" do
        job = Factories.job_record(user: user, repository: repository, state: "coding",
                                   linked_chat_id: chat_session.id)
        pr_comment_workflow = Workflow.create!(job: job, trigger_kind: "pr_comment")
        Step.create!(workflow: pr_comment_workflow, kind: "respond", position: 0)

        job.complete_coding_handoff!

        expect(pr_comment_workflow.reload).to be_queued
      end

      it "returns false when job is not in coding state" do
        job = Factories.job_record(user: user, repository: repository, state: "implemented")

        expect(job.complete_coding_handoff!).to be(false)
        expect(job.reload).to be_implemented
      end
    end
  end

  describe "urgent job closed callback" do
    let(:repository) { Factories.repository }
    let(:user) { repository.user }

    it "enqueues UrgentJobClosedJob when an urgent job closes" do
      job = Factories.job_record(user: user, repository: repository, priority: "urgent", state: "queued")
      clear_enqueued_jobs
      expect {
        job.close!
      }.to have_enqueued_job(UrgentJobClosedJob).with(job.repository_id)
    end

    it "does not enqueue UrgentJobClosedJob when a non-urgent job closes" do
      job = Factories.job_record(user: user, repository: repository, priority: "medium", state: "queued")
      clear_enqueued_jobs
      expect {
        job.close!
      }.not_to have_enqueued_job(UrgentJobClosedJob)
    end
  end

  describe "landing queue wake on urgent promotion" do
    let(:repository) { Factories.repository }
    let(:user) { repository.user }

    %w[approved landing].each do |state|
      it "wakes the landing queue when a #{state} Job becomes urgent" do
        job = Factories.job_record(user: user, repository: repository, priority: "medium", state: state)
        clear_enqueued_jobs

        expect {
          job.update!(priority: "urgent")
        }.to have_enqueued_job(LandingQueueProcessorJob)
      end
    end

    it "does not wake the landing queue for an urgent queued Job" do
      job = Factories.job_record(user: user, repository: repository, priority: "medium", state: "queued")
      clear_enqueued_jobs

      expect {
        job.update!(priority: "urgent")
      }.not_to have_enqueued_job(LandingQueueProcessorJob)
    end
  end

  describe "default_owner_user" do
    let(:owner) { Factories.user }
    let(:repo)  { Factories.repository(user: owner) }

    context "when the job belongs to an already-claimed epic" do
      it "inherits owner_user_id from the epic" do
        epic = Factories.epic(user: owner, repository: repo, owner_user: owner)
        job = owner.jobs.create!(repository: repo, epic: epic, kind: "direct", issue_title: "Task")
        expect(job.owner_user_id).to eq(owner.id)
      end
    end

    context "when the job belongs to an unclaimed epic" do
      it "leaves owner_user_id nil so the epic claim cascade can set it later" do
        epic = Factories.epic(user: owner, repository: repo)
        expect(epic.owner_user_id).to be_nil
        job = owner.jobs.create!(repository: repo, epic: epic, kind: "direct", issue_title: "Task")
        expect(job.owner_user_id).to be_nil
      end
    end

    context "when the job has no epic" do
      it "defaults owner_user_id to the creating user" do
        job = owner.jobs.create!(repository: repo, kind: "direct", issue_title: "Fix")
        expect(job.owner_user_id).to eq(owner.id)
      end
    end
  end

  describe "#bot_authored_pull_request? / default_credential_mode" do
    let(:owner) { Factories.user(github_token: nil) }
    let(:installation) { Factories.installation(user: owner, account_login: "acme") }
    let(:repo) { Factories.repository(user: owner, owner: "acme", installation: installation) }

    around do |example|
      AppSetting.current.update!(github_app_id: 123, github_app_slug: "tkadauke-syrus")
      example.run
    end

    context "when the App is active and the owner has no connected PAT" do
      it "is bot-authored with credential_mode app" do
        job = owner.jobs.create!(repository: repo, kind: "direct", issue_title: "Fix")

        expect(job.bot_authored_pull_request?).to be true
        expect(job.credential_mode).to eq("app")
      end
    end

    context "when the App is active and the owner has a connected PAT" do
      it "prefers the owner's PAT with credential_mode pat" do
        owner.update!(github_token: "ghp_test")
        job = owner.jobs.create!(repository: repo, kind: "direct", issue_title: "Fix")

        expect(job.bot_authored_pull_request?).to be false
        expect(job.credential_mode).to eq("pat")
      end
    end

    context "when the Job is infrastructure-kind" do
      it "stays bot-authored even when the owner has a connected PAT" do
        owner.update!(github_token: "ghp_test")
        job = repo.jobs.create!(user: owner, kind: "main_grader")

        expect(job.bot_authored_pull_request?).to be true
        expect(job.credential_mode).to eq("app")
      end
    end

    context "when the Job has a system_kind" do
      it "stays bot-authored even when the owner has a connected PAT" do
        owner.update!(github_token: "ghp_test")
        job = repo.jobs.create!(
          user: owner,
          kind: "direct",
          system_kind: Job::SYSTEM_KIND_MAIN_BRANCH_REPAIR,
          issue_title: "Fix broken main branch"
        )

        expect(job.bot_authored_pull_request?).to be true
        expect(job.credential_mode).to eq("app")
      end
    end

    context "when the App has no active installation" do
      it "falls back to pat regardless of the owner's PAT status" do
        installation.update!(removed_at: Time.current)
        job = owner.jobs.create!(repository: repo, kind: "direct", issue_title: "Fix")

        expect(job.bot_authored_pull_request?).to be false
        expect(job.credential_mode).to eq("pat")
      end
    end

    context "when the Job is infrastructure-kind and the App has no active installation" do
      it "still prefers the bot but reports credential_mode pat since no bot credential is usable" do
        owner.update!(github_token: "ghp_test")
        installation.update!(removed_at: Time.current)
        job = repo.jobs.create!(user: owner, kind: "main_grader")

        expect(job.bot_authored_pull_request?).to be true
        expect(job.credential_mode).to eq("pat")
      end
    end

    context "when the Job has a system_kind and the App has no active installation" do
      it "still prefers the bot but reports credential_mode pat since no bot credential is usable" do
        owner.update!(github_token: "ghp_test")
        installation.update!(removed_at: Time.current)
        job = repo.jobs.create!(
          user: owner,
          kind: "direct",
          system_kind: Job::SYSTEM_KIND_MAIN_BRANCH_REPAIR,
          issue_title: "Fix broken main branch"
        )

        expect(job.bot_authored_pull_request?).to be true
        expect(job.credential_mode).to eq("pat")
      end
    end
  end
end

RSpec.describe Job, "rollback provenance" do
  it "links a rollback in both directions and recognizes successful unlanding" do
    original = Factories.job_record(state: "closed", closure_reason: "pr_merged", landed_sha: "original")
    rollback = Factories.job_record(
      repository: original.repository, user: original.user, rollback_of: original,
      state: "closed", closure_reason: "pr_merged", landed_sha: "rollback"
    )

    expect(rollback).to be_rollback
    expect(original.unlanded_by).to eq(rollback)
    expect(original.rollback_jobs).to contain_exactly(rollback)
  end
end
