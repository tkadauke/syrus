require "rails_helper"

# The fixture exhausts the facts that select a branch destination: pushing
# context, default/non-default current branch, agreement with recorded
# ownership, whether a Job owns the branch, and the chat's current claim.
# The real job, chat backup, and shared GitRunner guard execute for every case.
RSpec.describe "PushOwnership model conformance" do
  cases = FormalConformance.cases("push_ownership")

  it "covers every combination of the modeled inputs" do
    expect(cases.size).to eq(32)
  end

  cases.each do |example|
    context, target, matches, has_job, claim = example.values_at(
      "context", "target", "current_matches_recorded", "branch_has_job", "holds_job_claim"
    )

    it "decides #{context} #{target} matches=#{matches} job=#{has_job} claim=#{claim}" do
      default_branch = "main"
      current = target == "default" ? default_branch : "feature/current"
      recorded = matches ? current : "feature/recorded"
      pushes = []
      git = GitRunner.new
      allow(git).to receive(:run) do |*args, **_kwargs|
        case args.first
        when "status" then ""
        when "branch" then "#{current}\n"
        when "push"
          pushes << args
          ""
        else ""
        end
      end

      decision = if context == "workflow"
        repository = double(default_branch: default_branch)
        allow(repository).to receive(:with_lock).and_yield
        job = double(branch_name: recorded, repository: repository, user: double)
        allow(job).to receive(:with_lock).and_yield
        workflow = double(job: job, artifact: nil)
        allow(workflow).to receive(:set_artifact!)
        allow(Workflow).to receive(:find).and_return(workflow)
        allow(WorkflowWorkspace).to receive(:path_for).and_return(double(exist?: true, to_s: "/workspace"))
        allow(GitRunner).to receive(:new).and_return(git)
        allow(BotIdentity).to receive(:for).and_return(double(git_name: "Syrus", git_email: "syrus@example.com"))
        allow(GithubAuthenticatedGit).to receive(:run).and_yield("https://push.example/repo.git")

        begin
          PushPendingCommitsJob.perform_now(1)
          pushes.any? ? "branch" : "refuse"
        rescue GitRunner::BranchOwnershipError
          "refuse"
        end
      else
        session = double(id: 7, coding_checkout_branch: recorded)
        allow(session).to receive(:with_lock).and_yield
        repository = double(id: 11, default_branch: default_branch)
        allow(repository).to receive(:with_lock).and_yield
        branch_job = if has_job
          double(
            branch_name: current, repository_id: 11,
            linked_chat_id: (claim ? 7 : 8), coding?: claim
          )
        end
        allow(branch_job).to receive(:with_lock).and_yield if branch_job
        workspace = ChatWorkspace.allocate
        workspace.instance_variable_set(:@chat_session, session)
        workspace.instance_variable_set(:@git, git)
        workspace.instance_variable_set(:@env, {})
        allow(ChatWorkspace).to receive(:git_value).and_return(current)
        allow(ChatWorkspace).to receive(:uncommitted_changes?).and_return(false)
        allow(Job).to receive(:find_by).and_return(branch_job)
        allow(workspace).to receive(:authenticated_url).and_return("https://push.example/repo.git")
        allow(workspace).to receive(:backup_default_branch_checkout!)
        allow(workspace).to receive(:remote_wip_tag_exists?).and_return(false)

        begin
          workspace.send(:backup_coding_checkout!, repository, Pathname("/workspace"), recorded)
          target == "default" ? "tag" : (pushes.any? ? "branch" : "refuse")
        rescue GitRunner::BranchOwnershipError
          "refuse"
        end
      end

      expect(decision).to eq(example.fetch("decision"))
    end
  end
end
