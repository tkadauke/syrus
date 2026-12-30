require "rails_helper"

# Where coverage sits in the chain: once, after the review and grade loops,
# present only for a repository that configures `coverage:`, absent (without an
# error) when the plugin is disabled.
RSpec.describe "Coverage workflow composition" do
  let(:user) { Factories.user(github_token: "ghp_test") }
  let(:repository) { Factories.repository(user: user, owner: "acme", name: "widgets") }
  let(:job) { Factories.job_record(user: user, repository: repository, state: "open") }
  let(:coverage_yml) { "" }

  before do
    yaml = <<~YAML
      formatters:
        - command: bin/format
          files: ["**/*.rb"]
      generated:
        - command: bin/generate
          sources: ["**/*.rb"]
          generates: ["schema.json"]
      grade:
        - name: tests
          run: bin/rspec
      #{coverage_yml}
    YAML
    stub_repository_content(repository, files: { ".syrus.yml" => yaml })
  end

  def kinds(workflow_class, for_job: job)
    workflow_class.instantiate(job: for_job).steps.order(:position).pluck(:kind)
  end

  context "when the repository configures coverage" do
    let(:coverage_yml) { "coverage:\n  sources: [{ artifact: coverage/lcov.info, format: lcov }]" }

    it "places the analysis after the grade loop and before dependency_audit, and the comment after pr_open" do
      chain = kinds(Workflows::Initial)
      expect(chain.count("coverage_analyze")).to eq(1)
      expect(chain.count("coverage_pr_comment")).to eq(1)
      expect(chain.index("coverage_analyze")).to be_between(chain.index("grader_collect"), chain.index("dependency_audit")).exclusive
      expect(chain.index("coverage_pr_comment")).to be > chain.index("pr_open")
    end

    it "keeps the analysis out of the grade loop on every chain that builds one" do
      [ Workflows::Initial, Workflows::Retry, Workflows::PrFeedback, Workflows::ChatFeedback ].each do |workflow_class|
        steps = workflow_class.steps_for(job)
        looped = steps.select { |node| node.respond_to?(:steps) }.flat_map { |node| Array(node.steps).flatten.map(&:to_s) }

        expect(looped).not_to include("coverage_analyze", "coverage_pr_comment")
        expect(steps.flatten.map(&:to_s)).to include("coverage_analyze")
      end
    end

    it "gives feedback workflows the analysis before the push and the comment after it" do
      pr_job = Factories.job_record(user: user, repository: repository, state: "implemented", pr_number: 7)

      pr_comment = kinds(Workflows::PrFeedback, for_job: pr_job)

      expect(pr_comment.index("coverage_analyze")).to be < pr_comment.index("summarize_amend")
      expect(pr_comment.index("coverage_pr_comment")).to be > pr_comment.index("push")
    end

    it "persists the contribution in the chain template so an in-flight workflow keeps its shape" do
      workflow = Workflows::Initial.instantiate(job: job)

      template = workflow.reload.chain_template.filter_map { |node| node["kind"] }
      expect(template).to include("coverage_analyze", "coverage_pr_comment")
    end
  end

  context "when the repository does not configure coverage" do
    it "adds neither step" do
      expect(kinds(Workflows::Initial)).not_to include("coverage_analyze", "coverage_pr_comment")
    end
  end

  context "when the plugin is disabled" do
    let(:coverage_yml) { "coverage:\n  on_miss: panic" }

    before do
      PluginRecord.find_or_create_by!(name: "syrus_coverage").update!(enabled: false)
      Syrus::PluginRegistry.clear_plugin_record_cache!
    end

    after do
      PluginRecord.find_by(name: "syrus_coverage")&.update!(enabled: true)
      Syrus::PluginRegistry.clear_plugin_record_cache!
    end

    it "builds the chain without the steps and without raising, even for a configured repository" do
      chain = kinds(Workflows::Initial)
      expect(chain).to include("prepare", "implement", "format", "generate", "grader_fanout", "grader_collect",
        "dependency_audit", "summarize", "test_plan", "pr_open")
      expect(chain).not_to include("coverage_analyze", "coverage_pr_comment")
    end
  end
end
