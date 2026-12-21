require "rails_helper"

RSpec.describe "coworker autonomous approval conformance", :ci_only do
  self.use_transactional_tests = false

  let(:owner) { Factories.user }
  let(:repository) { Factories.repository(user: owner) }
  let(:coworker) do
    Coworkers::Coworker.create!(owner_user: owner, name: "Maya", handle: "maya-formal-approval",
      workspace_repo: repository.remote_url)
  end

  after do
    PermissionRule.where(owner_user_id: owner.id).delete_all if owner&.persisted?
    Job.where(repository_id: repository.id).find_each(&:destroy!) if repository&.persisted?
    ChatSession.where(user_id: owner.id).find_each(&:destroy!) if owner&.persisted?
    coworker.destroy! if coworker&.persisted?
    Handle.where(handle: "maya-formal-approval").delete_all
    repository.destroy! if repository&.persisted?
    complete_memory_offboarding!(owner) if owner&.persisted?
    ActiveRecord::Base.connection_handler.clear_all_connections!
  end

  def grant_approval!
    coworker.permission_rules.update!(
      capability: "coworker.jobs.approve", approval_policy: "auto", scope: repository.id, actor: owner,
      constraints: { "mode" => "enabled", "max_self_approvals_per_day" => 1 }
    )
  end

  def build_job(issue_number)
    job = Factories.job_record(user: owner, repository:, state: "implemented", issue_number:,
      filed_by_coworker_id: coworker.id)
    Workflow.create!(job:, trigger_kind: "initial")
    job
  end

  it "admits at most the budget across concurrent authorizations" do
    grant_approval!
    jobs = [ build_job(8101), build_job(8102) ]
    allow(Syrus::Host::ImmutableReviewHeadBarrier).to receive(:required_reviews_satisfied?).and_return(true)
    decisions = Queue.new

    callers = jobs.map do |job|
      lambda do |barrier|
        barrier.wait(:authorize)
        decision = Coworkers::JobAutonomy.new(Coworkers::Coworker.find(coworker.id)).authorize(
          tool_name: "approve_job", repository: Repository.find(repository.id), job: Job.find(job.id)
        )
        decisions << decision
      end
    end

    run_concurrent_writers(callers)
    results = 2.times.map { decisions.pop }
    expect(results.count(&:allowed?)).to eq(1)
    expect(Permissions::CoworkerAudit.events_for(coworker).count do |event|
      event.action == "coworker_job_autonomy_reserved"
    end).to eq(1)
  end

  it "refuses when HEAD advances between the verdict and approval command" do
    grant_approval!
    job = build_job(8103)
    workflow = job.latest_workflow
    chat = ChatSession.create!(user: owner, repository:, title: "Maya")
    Coworkers::Chat.create!(coworker:, chat_session: chat, role: "main")
    current_head = "reviewed-head"
    reviewed_head_calls = 0
    call_mutex = Mutex.new
    shared_barrier = nil
    allow(Syrus::Host::ImmutableReviewHeadBarrier).to receive(:required_reviews_satisfied?).and_return(true)
    allow(Syrus::Host::ImmutableReviewHeadBarrier).to receive(:reviewed_head_sha) do
      call_number = call_mutex.synchronize { reviewed_head_calls += 1 }
      if call_number == 2
        shared_barrier.wait(:verdict_recorded)
        shared_barrier.wait(:head_advanced)
      end
      current_head
    end
    response = Queue.new

    run_concurrent_writers([
      lambda do |barrier|
        shared_barrier = barrier
        response << Mcp::Tools::ApproveJobTool.call(job_id: job.id,
          server_context: { chat_session: chat, agent_actor: coworker })
      end,
      lambda do |barrier|
        barrier.wait(:verdict_recorded)
        current_head = "new-head"
        barrier.wait(:head_advanced)
      end
    ])

    expect(response.pop).to be_error
    expect(job.reload).to be_implemented
    expect(job.job_approvals).to be_empty
    expect(Permissions::CoworkerAudit.events_for(coworker).last)
      .to have_attributes(action: "coworker_job_autonomy_reservation_released")
  end

  it "refuses when HEAD advances after the tool fence but before the locked approval command" do
    grant_approval!
    job = build_job(8105)
    chat = ChatSession.create!(user: owner, repository:, title: "Maya")
    Coworkers::Chat.create!(coworker:, chat_session: chat, role: "main")
    current_head = "reviewed-head"
    shared_barrier = nil
    real_command = Jobs::ApprovalCommand.method(:call)
    allow(Syrus::Host::ImmutableReviewHeadBarrier).to receive(:required_reviews_satisfied?).and_return(true)
    allow(Syrus::Host::ImmutableReviewHeadBarrier).to receive(:reviewed_head_sha) { current_head }
    allow(Jobs::ApprovalCommand).to receive(:call) do |**arguments|
      shared_barrier.wait(:tool_fence_passed)
      shared_barrier.wait(:head_advanced)
      real_command.call(**arguments)
    end
    response = Queue.new

    run_concurrent_writers([
      lambda do |barrier|
        shared_barrier = barrier
        response << Mcp::Tools::ApproveJobTool.call(job_id: job.id,
          server_context: { chat_session: chat, agent_actor: coworker })
      end,
      lambda do |barrier|
        barrier.wait(:tool_fence_passed)
        current_head = "new-head"
        barrier.wait(:head_advanced)
      end
    ])

    expect(response.pop).to be_error
    expect(job.reload).to be_implemented
    expect(job.job_approvals).to be_empty
  end

  it "applies a stable reviewed HEAD through the real approval command" do
    grant_approval!
    job = build_job(8104)
    chat = ChatSession.create!(user: owner, repository:, title: "Maya")
    Coworkers::Chat.create!(coworker:, chat_session: chat, role: "main")
    allow(Syrus::Host::ImmutableReviewHeadBarrier).to receive(:required_reviews_satisfied?).and_return(true)
    allow(Syrus::Host::ImmutableReviewHeadBarrier).to receive(:reviewed_head_sha).and_return("stable-head")

    response = Mcp::Tools::ApproveJobTool.call(job_id: job.id,
      server_context: { chat_session: chat, agent_actor: coworker })

    expect(response).not_to be_error
    expect(job.reload).to be_approved
    expect(job.job_approvals.where(user: owner)).to exist
  end
end
