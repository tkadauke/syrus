require "rails_helper"

RSpec.describe Skills::ExplainFailingCi do
  let_it_be(:user) { Factories.user(github_token: "ghp_test") }
  let_it_be(:repository) { Factories.repository(user: user, owner: "acme", name: "widgets") }

  describe ".definition" do
    it "declares a required job_id parameter" do
      definition = described_class.definition

      expect(definition).to be_a(Skills::Definition)
      expect(definition.name).to eq("explain-failing-ci")
      expect(definition.description).to match(/read-only/i)
      expect(definition.parameters.map(&:key).tally.values).to all(eq(1))

      job_id = definition.parameters.index_by(&:key).fetch("job_id")
      expect(job_id.type).to eq("integer")
      expect(job_id.required).to eq(true)
    end

    it "renders the {{job_id}} placeholder for Skills::Renderer to substitute" do
      expect(described_class.definition.instructions).to include("{{job_id}}")
    end

    it "instructs the agent to explain rather than fix, and to make no changes" do
      instructions = described_class.definition.instructions

      expect(instructions).to match(/read-only report/i)
      expect(instructions).to match(/do not attempt a fix/i)
      expect(instructions).to match(/do not commit anything/i)
    end

    it "does not report a pre-fetch digest without args and a repository" do
      expect(described_class.definition.instructions).not_to include("Automated pre-fetch results")
    end
  end

  describe ".definition(args:, repository:)" do
    def definition_for(job_id)
      described_class.definition(args: { "job_id" => job_id }, repository: repository)
    end

    it "does not report a pre-fetch digest without a repository" do
      instructions = described_class.definition(args: { "job_id" => 1 }).instructions

      expect(instructions).not_to include("Automated pre-fetch results")
    end

    it "reports that the target Job was not found when job_id doesn't resolve in this repository" do
      instructions = definition_for(999_999).instructions

      expect(instructions).to include("Automated pre-fetch results")
      expect(instructions).to match(/Job id 999999 was not found in this repository/)
    end

    it "does not leak a Job that belongs to a different repository" do
      other_repository = Factories.repository(user: user, owner: "acme", name: "other")
      other_job = Factories.job_record(user: user, repository: other_repository, pr_number: 5)

      instructions = definition_for(other_job.id).instructions

      expect(instructions).to match(/was not found in this repository/)
    end

    it "reports that the target Job has no pull request when it has none" do
      job = Factories.job_record(user: user, repository: repository, pr_number: nil)

      instructions = definition_for(job.id).instructions

      expect(instructions).to match(/has no associated pull request to check/)
    end

    context "with a Job that has a pull request" do
      let_it_be(:job) { Factories.job_record(user: user, repository: repository, state: "implemented", pr_number: 7) }
      let(:sha) { "abc1234567890000000000000000000000000000" }

      before do
        stub_request(:get, "https://api.github.com/repos/acme/widgets/pulls/7")
          .to_return_json(body: { head: { sha: }, base: { sha: "base123" } })
      end

      def check_runs_request
        stub_request(:get, %r{\Ahttps://api\.github\.com/repos/acme/widgets/commits/#{sha}/check-runs(?:\?.*)?\z})
      end

      it "reports checks are still pending when GitHub reports no completed failures yet" do
        check_runs_request.to_return_json(body: { check_runs: [ { name: "rspec", status: "in_progress" } ] })

        instructions = definition_for(job.id).instructions

        expect(instructions).to match(/still running/i)
      end

      it "includes the failing check digest when a check has genuinely failed" do
        check_runs_request.to_return_json(body: {
          check_runs: [
            { name: "rspec", status: "completed", conclusion: "failure",
              output: { summary: "1 example, 1 failure" }, html_url: "https://github.com/acme/widgets/runs/1" }
          ]
        })

        instructions = definition_for(job.id).instructions

        expect(instructions).to match(/CI is failing for PR #7/)
        expect(instructions).to include("## rspec — failure")
        expect(instructions).to include("1 example, 1 failure")
      end

      it "reports a fetch failure instead of raising when GitHub errors out" do
        request = check_runs_request.to_return(status: 404)

        instructions = definition_for(job.id).instructions

        expect(request).to have_been_requested.at_least_once
        expect(instructions).to match(/could not fetch ci status/i)
      end
    end
  end
end
