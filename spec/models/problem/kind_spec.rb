require "rails_helper"

RSpec.describe Problem::Kind do
  describe "the vocabulary is closed" do
    def emitted_classifications
      classifier_source = Rails.root.join("app/services/run_failure_classifier.rb").read
      repair_executor_source = Rails.root.join("app/services/work_engine/repair_executor.rb").read
      budget_source = Rails.root.join("app/services/manual_agentic_run/budget.rb").read
      step_sources = Step::Kind.entries.flat_map do |entry|
        entry.handler_class.ancestors.take_while { |ancestor| ancestor != Object }.flat_map do |ancestor|
          methods = ancestor.public_instance_methods(false) + ancestor.protected_instance_methods(false) +
            ancestor.private_instance_methods(false)
          methods.filter_map { |method| ancestor.instance_method(method).source_location&.first }
        end
      end.uniq

      classifier_constants = classifier_source.scan(/result\(\s*([A-Z][A-Z0-9_]*)/).flatten.filter_map do |name|
        classifier_source[/\b#{Regexp.escape(name)}\s*=\s*"([a-z_]+)"/, 1]
      end

      classifier_source.scan(/result\(\s*"([a-z_]+)"/).flatten + classifier_constants +
        repair_executor_source.scan(/classification:\s*"([a-z_]+)"/).flatten +
        budget_source.scan(/problem_code:\s*:([a-z0-9_]+)/).flatten +
        step_sources.flat_map { |path| File.read(path).scan(/(?:fail_with!\(|problem_code )[:\s]*:([a-z0-9_]+)/).flatten } +
        # Codes declared at the agent-result boundary rather than by a Step raise.
        step_sources.flat_map { |path| File.read(path).scan(/return "([a-z_]+)" if (?:McpInvocationContext|generic)/).flatten } +
        # Returned as literals by Steps::Base#agent_result_problem_code, and a
        # code no longer emitted that persisted classifications still carry.
        %w[stdin_race_failed run_invocation_ended pr_open_validated_head_lost] +
        Dir[Rails.root.join("app/services/failure_problems{,/**/*}.rb")].flat_map { |path| File.read(path).scan(/declare\(:([a-z0-9_]+)/).flatten } +
        described_class.entries.select { |entry| entry.origin == :workflow }.map(&:code) +
        # Agent outcomes each map to the problem code the step reports.
        Steps::Base::AGENT_RESULT_PROBLEM_CODES.values +
        [ RunFailureClassifier::UNCLASSIFIED, ProviderUsageLimit::CLASSIFICATION, ProviderModelUnsupported::CLASSIFICATION,
          ProviderContentRefusal::CLASSIFICATION ]
    end

    # The registry is only useful if it is exhaustive: an unregistered
    # classification would go back to being a private name nothing checks.
    # Scanned statically rather than asserted at runtime, because the emitters
    # run on the failure path where a new raise would turn a handled failure
    # into a crash.
    it "registers every classification RunFailureClassifier can emit" do
      emitted = emitted_classifications

      expect(emitted.uniq.sort - described_class.values).to eq([])
    end

    it "registers no code the classifier cannot emit" do
      emitted = emitted_classifications

      # Retired: no longer emitted, but already-recorded failures (and the
      # recovery matrix) still carry the code, so it stays registered.
      retired = %w[pr_open_validated_head_lost]

      expect(described_class.values - emitted.uniq - retired).to eq([])
    end

    it "registers every failure code a Step stamps for a Try branch" do
      codes = Rails.root.glob("app/services/steps/**/*.rb").flat_map do |path|
        path.read.scan(/FAILURE_CODE = "([a-z_]+)"/).flatten
      end

      expect(codes).not_to be_empty
      codes.each do |code|
        expect(described_class.resolve(code)).to be_present, "#{code.inspect} resolves to no problem kind"
      end
    end
  end

  describe ".resolve" do
    # The plan's worked example: one event that three planes each had their own
    # name for. This is the relationship that used to be convention.
    it "maps all three planes' names for a diverged branch onto one code" do
      %w[branch_diverged remote_branch_advanced_rebase_conflict branch_diverged_pr_open].each do |name|
        expect(described_class.resolve(name).code).to eq("branch_diverged")
      end
    end

    it "treats a conflicting stack-base rebase as a non-retryable problem handled by a branch" do
      problem = described_class.resolve("stack_base_rebase_conflict")

      expect(problem.code).to eq("stack_base_rebase_conflict")
      expect(problem.retryable).to be(false)
      expect(problem.default_remediation).to eq(:branch)
    end

    it "treats a stack-base replay that fails validation as a non-retryable problem handled by a branch" do
      problem = described_class.resolve("stack_base_validation_failed")

      expect(problem.code).to eq("stack_base_validation_failed")
      expect(problem.retryable).to be(false)
      expect(problem.default_remediation).to eq(:branch)
    end

    it "maps the merge-train step failure code onto the rebuild problem" do
      expect(described_class.resolve("merge_train_base_moved").code).to eq("merge_train_rebuild_required")
    end

    it "maps the repeated-failure circuit issue onto the application error problem" do
      expect(described_class.resolve("repeated_failure_circuit_open").code).to eq("application_error")
    end

    it "keeps GitHub no-commits PR-open failures retryable" do
      problem = described_class.fetch("pr_open_no_commits_between")

      expect(problem.retryable).to be(true)
      expect(problem.default_remediation).to eq(:restart_workflow)
    end

    it "returns nil for a name no plane declares" do
      expect(described_class.resolve("not_a_real_failure")).to be_nil
    end
  end

  describe "entries" do
    it "declares a known scope, remediation, and origin for every core and plugin code" do
      described_class.entries.each do |entry|
        expect(described_class::SCOPES).to include(entry.scope), "#{entry.code} has scope #{entry.scope.inspect}"
        expect(described_class::REMEDIATIONS).to include(entry.default_remediation),
          "#{entry.code} has remediation #{entry.default_remediation.inspect}"
        expect(described_class::ORIGINS).to include(entry.origin), "#{entry.code} has origin #{entry.origin.inspect}"
      end
    end

    it "gives each alias exactly one owner" do
      owners = described_class.entries.flat_map { |entry| entry.aliases.map { |name| [ name, entry.code ] } }
      duplicated = owners.group_by(&:first).select { |_, pairs| pairs.size > 1 }

      expect(duplicated).to eq({})
    end

    it "rejects an unknown scope" do
      expect {
        described_class::Entry.new(code: "x", scope: :galaxy, retryable: false, default_remediation: :fail, origin: :declared_only)
      }.to raise_error(ArgumentError, /unknown problem scope/)
    end

    it "rejects a remediation outside the closed action set" do
      expect {
        described_class::Entry.new(code: "x", scope: :run, retryable: false, default_remediation: :improvise, origin: :declared_only)
      }.to raise_error(ArgumentError, /unknown remediation/)
    end

    it "rejects an origin outside the closed origin set" do
      expect {
        described_class::Entry.new(code: "x", scope: :run, retryable: false, default_remediation: :fail, origin: :guess)
      }.to raise_error(ArgumentError, /unknown problem origin/)
    end
  end
end
