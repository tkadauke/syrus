require "rails_helper"

RSpec.describe LandingGraderPlan do
  it "uses an explicitly resolved branch-health phase for a health workflow" do
    health_plan = plan.with(graders: [ grader("fast", phases: [ "development_health" ]) ])

    effective = described_class.effective(
      health_plan,
      trigger_kind: "main_grader",
      iteration: 1,
      phase: "development_health"
    )

    expect(effective.graders.map(&:name)).to eq([ "fast" ])
    expect(effective.graders.first.metadata).to include("phase" => "development_health")
  end

  describe "main-grading parity" do
    let(:repository) { Factories.repository(user: Factories.user) }
    let(:parity_plan) do
      plan.with(graders: [ grader("landing-check", phases: %w[landing]), grader("ci-only", phases: %w[ci]), grader("both", phases: %w[landing ci]) ])
    end

    it "adds required CI-phase graders to ordinary landing so the exact SHA is proven against them" do
      effective = described_class.effective(parity_plan, trigger_kind: "auto_merge", iteration: 1, repository: repository)

      expect(effective.graders.map(&:name)).to eq(%w[landing-check both ci-only])
      expect(effective.graders.last.metadata).to include("phase" => "ci", "main_grading_parity" => true)
    end

    it "does not widen merge-train landing twice or non-required graders" do
      optional = parity_plan.graders.map { |g| g.name == "ci-only" ? g.with(required: false) : g }
      effective = described_class.effective(parity_plan.with(graders: optional), trigger_kind: "merge_train", iteration: 1, repository: repository)

      expect(effective.graders.map(&:name)).to eq(%w[landing-check both])
    end

    describe "a CI variant that supersedes its full variant" do
      def variant(name, phases:, supersedes: nil, coverage: false)
        metadata = { "filter_capabilities" => { "coverage" => coverage } }
        metadata["supersedes"] = supersedes if supersedes
        grader(name, phases: phases).with(metadata: metadata)
      end

      it "runs only the superset in landing instead of the same suite twice" do
        plan_with_variants = plan.with(graders: [
          variant("rspec", phases: %w[landing]),
          variant("rspec-ci", phases: %w[ci], supersedes: "rspec"),
          grader("lint", phases: %w[landing ci])
        ])

        effective = described_class.effective(plan_with_variants, trigger_kind: "merge_train", iteration: 1, repository: repository)

        expect(effective.graders.map(&:name)).to eq(%w[lint rspec-ci])
      end

      it "keeps the full variant when it alone produces coverage evidence" do
        plan_with_variants = plan.with(graders: [
          variant("rspec", phases: %w[landing], coverage: true),
          variant("rspec-ci", phases: %w[ci], supersedes: "rspec")
        ])

        effective = described_class.effective(plan_with_variants, trigger_kind: "auto_merge", iteration: 1, repository: repository)

        expect(effective.graders.map(&:name)).to eq(%w[rspec rspec-ci])
      end

      it "leaves review and CI plans alone" do
        plan_with_variants = plan.with(graders: [
          variant("rspec", phases: %w[landing review]),
          variant("rspec-ci", phases: %w[ci], supersedes: "rspec")
        ])

        expect(described_class.effective(plan_with_variants, trigger_kind: "initial", iteration: 1, repository: repository).graders.map(&:name)).to eq(%w[rspec])
        expect(described_class.effective(plan_with_variants, trigger_kind: "main_grader", iteration: 1, repository: repository).graders.map(&:name)).to eq(%w[rspec-ci])
      end

      # This repository's own merge trains ran the full RSpec, Vitest and
      # plugin suites twice -- once as the landing variant and again as the
      # CI parity variant that already contains it.
      it "keeps a grader that opted out of landing parity out of landing" do
        plan_with_e2e = plan.with(graders: [ grader("lint", phases: %w[landing ci]),
          grader("e2e", phases: %w[ci]).with(metadata: { "landing_parity" => false }) ])

        expect(described_class.effective(plan_with_e2e, trigger_kind: "merge_train", iteration: 1, repository: repository).graders.map(&:name)).to eq(%w[lint])
        expect(described_class.effective(plan_with_e2e, trigger_kind: "main_grader", iteration: 1, repository: repository).graders.map(&:name)).to eq(%w[lint e2e])
      end

      # Graded through the full target-graph plan, as the fan-out does: a
      # root-only plan has no plugin projects, which is how every plugin
      # suite kept running twice -- nested graders are renamed with their
      # package prefix and `supersedes` was not.
      it "runs each suite once in this repository's merge-train landing" do
        # This assertion exercises the RSpec grader type contributed by the
        # bundled Ruby plugin. Keep that prerequisite local: other examples in
        # a CI shard may legitimately exercise disabling plugin records.
        PluginRecord.find_or_create_by!(name: "ruby").update!(enabled: true)
        Syrus::PluginRegistry.clear_plugin_record_cache!

        full_plan = TargetGraph::GradePlan.for(workspace_path: Rails.root, graph: TargetGraph::Compiler.compile(Rails.root))
        names = described_class.effective(full_plan, trigger_kind: "merge_train", iteration: 1, repository: repository).graders.map(&:name)

        expect(names).to include("plugins-coworkers-rspec-ci")
        expect(names).not_to include("plugins-coworkers-rspec")

        rspec_ci_shards = names.grep(/\Arspec-ci-\d+-of-\d+\z/)
        expect(rspec_ci_shards).not_to be_empty
        expect(names).to include("react-tests-ci")
        expect(names).not_to include("rspec", "rspec-ci", "react-tests", "e2e")
        names.select { |name| name.end_with?("-ci") }.each do |ci_name|
          expect(names).not_to include(ci_name.delete_suffix("-ci")), ci_name
        end
      end
    end

    it "leaves CI, promotion and explicit-phase plans untouched" do
      expect(described_class.effective(parity_plan, trigger_kind: "main_grader", iteration: 1, repository: repository).graders.map(&:name)).to eq(%w[ci-only both])
      expect(described_class.effective(parity_plan, trigger_kind: "auto_merge", iteration: 1, phase: :landing, repository: repository).graders.map(&:name)).to eq(%w[landing-check both])
    end
  end

  def grader(name, phases:)
    RepoGradePlan::Grader.new(
      name: name,
      command: "echo #{name}",
      phases: phases,
      description: nil,
      required: true,
      timeout_minutes: 5,
      when_files_changed: nil,
      junit_output: nil,
      failures: "strict",
      base_retry: nil,
      deps: [],
      metadata: {}
    )
  end

  let(:plan) do
    RepoGradePlan::Result.new(
      graders: [
        grader("review-check", phases: %w[review]),
        grader("minimal-review-check", phases: %w[review_minimal]),
        grader("landing-check", phases: %w[landing]),
        grader("minimal-landing-check", phases: %w[landing_minimal]),
        grader("ci-check", phases: %w[ci]),
        grader("unland-check", phases: %w[unland]),
        grader("promotion-check", phases: %w[promotion])
      ],
      source: ".syrus.yml",
      note: nil,
      max_iterations: 3,
      rerun_only_failed: false
    )
  end

  describe ".phase_for" do
    it "preserves every trigger kind's phase when delivery uses its defaults" do
      repository = Factories.repository
      job = Factories.job_record(repository: repository)

      described_class::CI_TRIGGER_KINDS.each do |trigger_kind|
        expect(described_class.phase_for(trigger_kind: trigger_kind, iteration: 1, repository: repository, job: job)).to eq(:ci)
      end
      described_class::LANDING_TRIGGER_KINDS.each do |trigger_kind|
        expect(described_class.phase_for(trigger_kind: trigger_kind, iteration: 1, repository: repository, job: job)).to eq(:landing)
      end
      described_class::PROMOTION_TRIGGER_KINDS.each do |trigger_kind|
        expect(described_class.phase_for(trigger_kind: trigger_kind, iteration: 1, repository: repository, job: job)).to eq(:promotion)
      end
      described_class::UNLAND_TRIGGER_KINDS.each do |trigger_kind|
        expect(described_class.phase_for(trigger_kind: trigger_kind, iteration: 1, repository: repository, job: job)).to eq(:unland)
      end
      expect(described_class.phase_for(trigger_kind: "initial", iteration: 1, repository: repository, job: job)).to eq(:review)
    end

    it "maps ci_failure, main_grader, and main_branch_repair to :ci" do
      expect(described_class.phase_for(trigger_kind: "ci_failure", iteration: 1)).to eq(:ci)
      expect(described_class.phase_for(trigger_kind: "main_grader", iteration: 1)).to eq(:ci)
      expect(described_class.phase_for(trigger_kind: "main_branch_repair", iteration: 1)).to eq(:ci)
    end

    it "maps auto_merge and merge_train to :landing" do
      expect(described_class.phase_for(trigger_kind: "auto_merge", iteration: 1)).to eq(:landing)
      expect(described_class.phase_for(trigger_kind: "merge_train", iteration: 1)).to eq(:landing)
    end

    it "maps promotion to :promotion" do
      expect(described_class.phase_for(trigger_kind: "promotion", iteration: 1)).to eq(:promotion)
    end

    it "maps hotfix_sync to :promotion (there is no separate built-in hotfix_sync grade phase)" do
      expect(described_class.phase_for(trigger_kind: "hotfix_sync", iteration: 1)).to eq(:promotion)
    end

    it "maps unland to its dedicated phase" do
      expect(described_class.phase_for(trigger_kind: "unland", iteration: 1)).to eq(:unland)
    end

    it "keeps rollback Jobs on unland validation during final landing" do
      original = Factories.job_record(state: "closed", closure_reason: "pr_merged", landed_sha: "abc")
      rollback = Factories.job_record(repository: original.repository, user: original.user, rollback_of: original)

      expect(described_class.phase_for(
        trigger_kind: "auto_merge", iteration: 1, repository: rollback.repository, job: rollback
      )).to eq(:unland)
    end

    it "falls back to :review for everything else" do
      expect(described_class.phase_for(trigger_kind: "initial", iteration: 1)).to eq(:review)
      expect(described_class.phase_for(trigger_kind: "pr_comment", iteration: 1)).to eq(:review)
    end
  end

  describe ".effective" do
    let(:repository) { Factories.repository }
    let(:job) { Factories.job_record(repository: repository) }

    before do
      allow_any_instance_of(RepositoryBareClone).to receive(:read_from_default_branch).and_call_original
      allow_any_instance_of(RepositoryBareClone).to receive(:read_from_default_branch).with(".syrus.yml").and_return(<<~YAML)
        grade:
          - name: minimal
            run: "true"
            phases: [review_minimal, landing_minimal]
        delivery:
          tracks:
            default:
              grade_phases:
                review: review_minimal
                landing: landing_minimal
      YAML
    end

    it "selects the Job track's custom review phase" do
      effective = described_class.effective(
        plan,
        trigger_kind: "initial",
        iteration: 1,
        repository: repository,
        job: job
      )

      expect(effective.graders.map(&:name)).to eq([ "minimal-review-check" ])
    end

    it "selects the Job track's custom landing phase" do
      effective = described_class.effective(
        plan,
        trigger_kind: "auto_merge",
        iteration: 1,
        repository: repository,
        job: job
      )

      expect(effective.graders.map(&:name)).to eq([ "minimal-landing-check" ])
    end

    it "uses the Job track's custom landing phase through the landing-plan helper" do
      effective = described_class.landing(plan, repository: repository, job: job)

      expect(effective.graders.map(&:name)).to eq([ "minimal-landing-check" ])
    end

    it "does not consult delivery policy for promotion or hotfix sync" do
      allow(DeliveryPolicy).to receive(:for).and_call_original
      %w[promotion hotfix_sync].each do |trigger_kind|
        effective = described_class.effective(
          plan,
          trigger_kind: trigger_kind,
          iteration: 1,
          repository: repository,
          job: job
        )

        expect(effective.graders.map(&:name)).to eq([ "promotion-check" ])
      end

      expect(DeliveryPolicy).not_to have_received(:for).with(hash_including(repository: repository, job: job))
    end

    it "selects only graders whose phases include the promotion phase for trigger_kind promotion" do
      effective = described_class.effective(plan, trigger_kind: "promotion", iteration: 1)

      expect(effective.graders.map(&:name)).to eq([ "promotion-check" ])
      expect(effective.graders.first.metadata).to include("phase" => "promotion", "configured_phases" => %w[promotion])
    end

    it "selects the same promotion-phase graders for trigger_kind hotfix_sync" do
      effective = described_class.effective(plan, trigger_kind: "hotfix_sync", iteration: 1)

      expect(effective.graders.map(&:name)).to eq([ "promotion-check" ])
    end

    it "selects only graders whose phases include landing for trigger_kind auto_merge" do
      effective = described_class.effective(plan, trigger_kind: "auto_merge", iteration: 1)

      expect(effective.graders.map(&:name)).to eq([ "landing-check" ])
    end

    it "selects only graders whose phases include unland for trigger_kind unland" do
      effective = described_class.effective(plan, trigger_kind: "unland", iteration: 1)

      expect(effective.graders.map(&:name)).to eq([ "unland-check" ])
      expect(effective.graders.first.metadata).to include("phase" => "unland", "configured_phases" => %w[unland])
    end

    it "selects only graders whose phases include review by default" do
      effective = described_class.effective(plan, trigger_kind: "initial", iteration: 1)

      expect(effective.graders.map(&:name)).to eq([ "review-check" ])
    end
  end
end
