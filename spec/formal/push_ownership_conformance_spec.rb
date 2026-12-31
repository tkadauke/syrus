require "rails_helper"

# The fixture exhausts the facts that select a branch destination: pushing
# context, default/non-default current branch, agreement with recorded
# ownership, whether a Job owns the branch, and the chat's current claim.
# The real job, chat backup, and shared GitRunner guard execute for every case.
RSpec.describe "PushOwnership model conformance" do
  cases = FormalConformance.cases("push_ownership")

  it "covers every combination of the modeled inputs" do
    expect_input_coverage(cases, flags: %w[current_matches_recorded branch_has_job holds_job_claim],
      context: %w[workflow chat], target: %w[default nondefault])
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
        when "rev-parse" then args.last == "HEAD" ? "local" : "remote"
        when "status" then ""
        when "branch" then "#{current}\n"
        when "push"
          pushes << args
          ""
        else ""
        end
      end

      user = Factories.user(github_token: "ghp_test")
      repository = Factories.repository(user:, default_branch:)
      Dir.mktmpdir do |directory|
        path = Pathname(directory).join("checkout")
        FileUtils.mkdir_p(path.join(".git"))
        if context == "workflow"
          workflow = Factories.job_with_run(user:, repository:, branch_name: recorded).workflows.sole
          allow(WorkflowWorkspace).to receive(:path_for).and_call_original
          allow(WorkflowWorkspace).to receive(:path_for).with(workflow).and_return(path)
          allow(GitRunner).to receive(:new).and_return(git)
          PushPendingCommitsJob.perform_now(workflow.id)
        else
          session = ChatSession.create!(user:, repository:, mode: "coding", coding_checkout_branch: recorded)
          if has_job
            Factories.job_record(user:, repository:, branch_name: current, state: claim ? "coding" : "implemented",
              linked_chat_id: (session.id if claim))
          end
          allow(ChatWorkspace).to receive(:repo_path_for).and_call_original
          allow(ChatWorkspace).to receive(:repo_path_for).with(session, repository).and_return(path)
          allow(ChatWorkspace).to receive(:git_value).and_call_original
          allow(ChatWorkspace).to receive(:git_value).with(path, "branch", "--show-current").and_return(current)
          allow(ChatWorkspace).to receive(:uncommitted_changes?).and_call_original
          allow(ChatWorkspace).to receive(:uncommitted_changes?).with(path).and_return(false)
          ChatWorkspace.new(session, git:).reclaim_coding_checkout!(repository)
        end
      rescue GitRunner::BranchOwnershipError
        expect(pushes).to be_empty
      end

      decision = if pushes.empty?
        "refuse"
      elsif pushes.sole.last.include?(":refs/tags/")
        "tag"
      else
        expect(pushes.sole.last).to eq("HEAD:refs/heads/#{current}")
        "branch"
      end
      expect(decision).to eq(example.fetch("decision"))
    end
  end
end
