require "rails_helper"

RSpec.describe LandingValidationManifest, :real_landing_validation_gate do
  let_it_be(:user) { Factories.user }
  let_it_be(:repository) { Factories.repository(user: user) }
  let_it_be(:job) { Factories.job_record(user: user, repository: repository, state: "approved", pr_number: 42) }
  let(:sha) { "a" * 40 }

  def target(name, outcome: "passed", required: true, evidence: true, source_sha: sha, command: "c-#{name}", env: "e-#{name}", source: "ran", reason: "grader_passed")
    {
      "name" => name, "target_label" => "//:grade/#{name}", "required" => required,
      "outcome" => outcome, "reason" => reason, "source" => source, "source_sha" => source_sha,
      "command_fingerprint" => command, "environment_fingerprint" => env, "has_evidence" => evidence
    }
  end

  def manifest(targets: [ target("rspec") ], head_sha: sha, **extra)
    { "version" => 1, "head_sha" => head_sha, "tree_sha" => "tree1", "targets" => targets }.merge(extra)
  end

  def store(manifest, trigger_kind: "auto_merge")
    Workflow.create!(job: job, trigger_kind: trigger_kind).tap do |workflow|
      workflow.set_artifact!(described_class::ARTIFACT_KEY, manifest)
    end
  end

  describe ".verify" do
    it "accepts conclusive green required results bound to the SHA (ordinary PR)" do
      verdict = described_class.verify(manifest, expected_sha: sha)
      expect(verdict).to be_ok
      expect(verdict.binding).to eq("exact_head")
    end

    it "blocks when there is no manifest" do
      verdict = described_class.verify(nil, expected_sha: sha)
      expect(verdict.blockers.map(&:code)).to eq([ "manifest_missing" ])
    end

    it "blocks a manifest recorded for another SHA (stale evidence)" do
      verdict = described_class.verify(manifest(head_sha: "b" * 40), expected_sha: sha)
      expect(verdict.blockers.map(&:code)).to include("sha_mismatch")
      expect(verdict.reason).to include("bbbbbbb")
    end

    it "blocks a required target that ran against a different snapshot SHA" do
      verdict = described_class.verify(manifest(targets: [ target("rspec", source_sha: "c" * 40) ]), expected_sha: sha)
      expect(verdict.blockers.map(&:code)).to eq([ "sha_mismatch" ])
    end

    it "blocks inconclusive required results with an actionable reason" do
      verdict = described_class.verify(manifest(targets: [ target("rspec", outcome: "inconclusive", reason: "missing_exit_status") ]), expected_sha: sha)
      expect(verdict.blockers.map(&:code)).to eq([ "required_result_inconclusive" ])
      expect(verdict.reason).to include("missing_exit_status").and include("re-run")
    end

    it "reports infrastructure-exhausted results as infrastructure, not a code verdict" do
      verdict = described_class.verify(manifest(targets: [ target("rspec", outcome: "infrastructure_failed", reason: "worker_died") ]), expected_sha: sha)
      expect(verdict.blockers.map(&:code)).to eq([ "required_result_infrastructure_failed" ])
      expect(verdict.reason).to include("not a code verdict")
    end

    it "blocks a pass without command/environment evidence" do
      verdict = described_class.verify(manifest(targets: [ target("rspec", evidence: false) ]), expected_sha: sha)
      expect(verdict.blockers.map(&:code)).to eq([ "required_evidence_missing" ])
    end

    it "blocks a manifest with no required results" do
      verdict = described_class.verify(manifest(targets: [ target("lint", required: false) ]), expected_sha: sha)
      expect(verdict.blockers.map(&:code)).to eq([ "required_result_missing" ])
    end

    it "accepts a required failure that the collect's adjudication accepted on this SHA" do
      accepted = target("rspec", outcome: "test_failed").merge("accepted_failure" => Adjudicators::KnownFlakyFailure.name)
      expect(described_class.verify(manifest(targets: [ accepted ]), expected_sha: sha)).to be_ok
    end

    it "still blocks an unaccepted required failure" do
      verdict = described_class.verify(manifest(targets: [ target("rspec", outcome: "test_failed") ]), expected_sha: sha)
      expect(verdict.blockers.map(&:code)).to eq([ "required_result_failed" ])
    end

    it "blocks an accepted failure recorded against another SHA" do
      accepted = target("rspec", outcome: "test_failed", source_sha: "c" * 40).merge("accepted_failure" => Adjudicators::KnownFlakyFailure.name)
      verdict = described_class.verify(manifest(targets: [ accepted ]), expected_sha: sha)
      expect(verdict.blockers.map(&:code)).to eq([ "sha_mismatch" ])
    end

    it "ignores non-required failures" do
      verdict = described_class.verify(manifest(targets: [ target("rspec"), target("lint", required: false, outcome: "test_failed") ]), expected_sha: sha)
      expect(verdict).to be_ok
    end

    it "accepts reused target-health evidence that carries fingerprints" do
      verdict = described_class.verify(manifest(targets: [ target("rspec", source: "target_health", reason: "target_health") ]), expected_sha: sha)
      expect(verdict).to be_ok
    end
  end

  describe ".verify for a repository with no graders" do
    def no_graders(targets: [], **extra)
      manifest(targets: targets, "no_graders_configured" => true, **extra)
    end

    it "accepts a no-graders manifest for the landing SHA" do
      expect(described_class.verify(no_graders, expected_sha: sha)).to be_ok
    end

    it "still requires the manifest to be for the landing SHA" do
      verdict = described_class.verify(no_graders(head_sha: "b" * 40), expected_sha: sha)

      expect(verdict).not_to be_ok
      expect(verdict.blockers.map(&:code)).to include("sha_mismatch")
    end

    it "refuses a no-graders manifest that lists grader results" do
      verdict = described_class.verify(no_graders(targets: [ target("rspec", outcome: "test_failed") ]), expected_sha: sha)

      expect(verdict.blockers.map(&:code)).to include("no_graders_manifest_has_targets")
    end

    it "refuses a no-graders manifest carried forward by a clean rebase" do
      verdict = described_class.verify(no_graders("binding" => "clean_rebase_carry_forward"), expected_sha: sha)

      expect(verdict.blockers.map(&:code)).to include("no_graders_not_exact")
    end
  end

  # Conformance with formal/SyrusModel/ValidationGate.lean: for every target
  # shape and both bindings, Ruby accepts exactly when the model's `verify`
  # does (manifest head and snapshot are the landing SHA here, so only the
  # per-target rule decides). The model's theorems -- no advisory-only pass,
  # required results passed with fingerprints, exact-head results from this
  # SHA -- therefore describe this code.
  describe ".verify against the Lean model" do
    outcomes = [
      GraderOutcome::PASSED, GraderOutcome::TEST_FAILED, GraderOutcome::INCONCLUSIVE,
      GraderOutcome::INFRASTRUCTURE_FAILED, GraderOutcome::CANCELLED, nil
    ]
    source_shas = { "this SHA" => :landing, "another SHA" => :other, "no snapshot" => nil }
    bindings = { "exact_head" => nil, "clean_rebase_carry_forward" => "clean_rebase_carry_forward" }

    def model_target_ok(outcome, source, evidence, binding, accepted)
      return false unless outcome == GraderOutcome::PASSED || (outcome == GraderOutcome::TEST_FAILED && accepted)

      sha_ok = binding.nil? && source == :other ? false : true
      sha_ok && evidence
    end

    it "accepts exactly the target shapes the model accepts" do
      disagreements = []
      bindings.each do |binding_name, binding|
        outcomes.each do |outcome|
          source_shas.each do |source_name, source|
            [ true, false ].each do |evidence|
              [ true, false ].each do |required|
                [ true, false ].each do |accepted|
                  source_sha = { landing: sha, other: "c" * 40 }[source]
                  shape = target("rspec", outcome: outcome, required: required, evidence: evidence, source_sha: source_sha)
                  shape["accepted_failure"] = Adjudicators::KnownFlakyFailure.name if accepted
                  targets = required ? [ shape ] : [ shape, target("lint") ]
                  expected = required ? model_target_ok(outcome, source, evidence, binding, accepted) : true
                  verdict = described_class.verify(manifest(targets: targets).merge("binding" => binding).compact, expected_sha: sha)
                  next if verdict.ok? == expected

                  disagreements << "#{binding_name}/#{outcome.inspect}/#{source_name}/evidence=#{evidence}/required=#{required}/accepted=#{accepted}: " \
                                   "ruby=#{verdict.ok?} (#{verdict.blockers.map(&:code).join(", ")}) model=#{expected}"
                end
              end
            end
          end
        end
      end

      expect(disagreements).to be_empty, disagreements.join("\n")
    end

    # The model's no-graders branch: accepted exactly when the manifest lists
    # no targets and is bound to the exact head (`ok_no_graders`).
    it "accepts exactly the no-graders manifests the model accepts" do
      shapes = { "no targets" => [], "a passing target" => [ target("rspec") ], "a failing target" => [ target("rspec", outcome: "test_failed") ] }
      disagreements = []
      bindings.each do |binding_name, binding|
        shapes.each do |shape_name, targets|
          expected = targets.empty? && binding.nil?
          candidate = manifest(targets: targets, "no_graders_configured" => true).merge("binding" => binding).compact
          verdict = described_class.verify(candidate, expected_sha: sha)
          disagreements << "#{binding_name}/#{shape_name}: ruby=#{verdict.ok?} model=#{expected}" unless verdict.ok? == expected
        end
      end

      expect(disagreements).to be_empty, disagreements.join("\n")
    end
  end

  describe ".evidence_for (merge-train integration SHAs and rebases)" do
    it "finds the manifest recorded for the exact integration SHA" do
      store(manifest, trigger_kind: "merge_train")
      expect(described_class.evidence_for(job: job, sha: sha)).to be_ok
    end

    it "blocks after a rebase moved the SHA" do
      store(manifest)
      verdict = described_class.evidence_for(job: job, sha: "d" * 40, tree_sha: "other-tree")
      expect(verdict).not_to be_ok
      expect(verdict.blockers.first.code).to eq("sha_mismatch")
    end

    it "never promotes another SHA's evidence to exact-SHA evidence, even with an identical tree" do
      store(manifest)
      verdict = described_class.evidence_for(job: job, sha: "d" * 40, tree_sha: "tree1")
      expect(verdict).not_to be_ok
      expect(verdict.blockers.first.code).to eq("sha_mismatch")
      expect(verdict.reason).to include("identical").and include("re-run landing validation")
    end

    it "blocks when the job has no manifest at all" do
      expect(described_class.evidence_for(job: job, sha: sha).blockers.first.code).to eq("manifest_missing")
    end

    it "carries the trusted source workflow's manifest onto a rebased SHA" do
      source = store(manifest)
      target_workflow = Workflow.create!(job: job, trigger_kind: "auto_merge")
      described_class.carry_forward_from!(workflow: target_workflow, source_workflow: source, head_sha: "e" * 40, tree_sha: "t2", base_sha: "f" * 40, base_ref: "main")
      expect(described_class.evidence_for(job: job, sha: "e" * 40)).to be_ok
      expect(described_class.carry_forward_from!(workflow: target_workflow, source_workflow: Workflow.create!(job: job, trigger_kind: "initial"), head_sha: "x", tree_sha: nil, base_sha: nil, base_ref: nil)).to be_nil
    end

    it "accepts an explicit clean-rebase carry-forward bound to the new SHA" do
      workflow = store(manifest)
      new_sha = "e" * 40
      described_class.carry_forward!(workflow: workflow, manifest: manifest, head_sha: new_sha, tree_sha: "tree2", base_sha: "f" * 40, base_ref: "main")
      verdict = described_class.evidence_for(job: job, sha: new_sha, tree_sha: "tree2")
      expect(verdict).to be_ok
      expect(verdict.binding).to eq("clean_rebase_carry_forward")
      expect(verdict.manifest["carried_from_sha"]).to eq(sha)
    end
  end

  describe "main-grading contract (CI-phase target set)" do
    def ci_target(name, required: true, affected: true)
      { "name" => name, "target_label" => "//:grade/#{name}", "required" => required, "affected" => affected }
    end

    it "blocks when an affected required CI target has no passing landing result" do
      verdict = described_class.verify(manifest("ci_phase_target_set" => { "targets" => [ ci_target("e2e") ] }), expected_sha: sha)
      expect(verdict.blockers.map(&:code)).to eq([ "ci_phase_target_not_validated" ])
      expect(verdict.reason).to include("e2e")
    end

    it "does not block on unaffected or non-required CI targets (delta stays diagnostic)" do
      set = { "targets" => [ ci_target("a", affected: false), ci_target("b", required: false) ] }
      expect(described_class.verify(manifest("ci_phase_target_set" => set), expected_sha: sha)).to be_ok
    end

    # Regression: a shard failure the collect accepted as inherited from main
    # satisfied the per-target gate but not this contract, and the train was
    # refused as "required by main grading ... has no passing landing result".
    it "accepts a CI target whose landing failure the collect accepted" do
      accepted = target("rspec", outcome: "test_failed").merge("accepted_failure" => Adjudicators::InheritedGraderFailure.name)
      set = { "targets" => [ ci_target("rspec") ] }

      expect(described_class.verify(manifest(targets: [ accepted ], "ci_phase_target_set" => set), expected_sha: sha)).to be_ok
    end

    it "still blocks a CI target whose only landing result is an unaccepted failure" do
      set = { "targets" => [ ci_target("rspec") ] }
      verdict = described_class.verify(manifest(targets: [ target("rspec", outcome: "test_failed") ], "ci_phase_target_set" => set), expected_sha: sha)

      expect(verdict.blockers.map(&:code)).to include("ci_phase_target_not_validated")
    end

    it "accepts a CI target covered by a passing landing result" do
      set = { "targets" => [ ci_target("rspec") ] }
      expect(described_class.verify(manifest("ci_phase_target_set" => set), expected_sha: sha)).to be_ok
    end

    it "fails closed when the CI-phase target set could not be resolved" do
      verdict = described_class.verify(manifest("ci_phase_target_set" => { "unavailable" => "boom", "targets" => [] }), expected_sha: sha)
      expect(verdict.blockers.map(&:code)).to eq([ "ci_phase_target_set_unavailable" ])
    end

    it "requires command and environment fingerprints as evidence, not just an exit code" do
      workflow = Workflow.create!(job: job, trigger_kind: "auto_merge")
      step = workflow.steps.create!(kind: "grader", position: 1, state: "succeeded",
        details: { "name" => "x", "command" => "bin/x", "exit_code" => 0, "required" => true })
      built = described_class.build(
        workflow: workflow, head_sha: sha, tree_sha: "t", base_sha: "b", base_ref: "main", grader_steps: [ step ]
      ).fetch("targets").sole
      expect(built["has_evidence"]).to be(false)
      expect(built["source_sha"]).to be_nil
      expect(built["source_binding"]).to eq("workspace_head")
    end
  end

  describe ".gate" do
    it "records the gate payload with blockers and post-merge delta for diagnostics" do
      ci_set = { "targets" => [ { "name" => "e2e", "target_label" => "//:grade/e2e", "affected" => true } ] }
      workflow = store(manifest("ci_phase_target_set" => ci_set))
      described_class.gate(job: job, sha: sha, workflow: workflow)
      gate = workflow.reload.artifact("landing_parity_gate")
      expect(gate).to include("ok" => true, "sha" => sha)
      expect(gate["post_merge_delta"]).to eq([ { "target_label" => "//:grade/e2e", "name" => "e2e", "reason" => "ci_phase_target_not_validated_pre_merge" } ])
    end
  end

  describe ".compare_with_main" do
    let(:selections) do
      [ { "name" => "rspec", "target_label" => "//:grade/rspec", "affected" => true, "target_fingerprints" => { "command_fingerprint" => "c-rspec", "environment_fingerprint" => "e-rspec" } } ]
    end

    it "attributes selected targets to matching pre-merge evidence" do
      result = described_class.compare_with_main(manifest: manifest, selections: selections, main_sha: "m" * 40)
      expect(result["status"]).to eq("matched")
      expect(result["attributed"].first).to include("target_label" => "//:grade/rspec", "pre_merge_outcome" => "passed")
    end

    it "reports a changed target graph as an explicit delta" do
      selections << { "name" => "new", "target_label" => "//:grade/new", "affected" => true, "target_fingerprints" => {} }
      result = described_class.compare_with_main(manifest: manifest, selections: selections, main_sha: "m")
      expect(result["status"]).to eq("delta")
      expect(result["deltas"]).to eq([ { "target_label" => "//:grade/new", "name" => "new", "reason" => "not_selected_pre_merge" } ])
    end

    it "does not weaken environment parity (cached prepare layers must keep the fingerprint)" do
      selections.first["target_fingerprints"]["environment_fingerprint"] = "e-different"
      result = described_class.compare_with_main(manifest: manifest, selections: selections, main_sha: "m")
      expect(result["deltas"].first["reason"]).to eq("environment_fingerprint_changed")
    end

    it "treats a changed command as a delta" do
      selections.first["target_fingerprints"]["command_fingerprint"] = "c-other"
      expect(described_class.compare_with_main(manifest: manifest, selections: selections, main_sha: "m")["deltas"].first["reason"]).to eq("command_fingerprint_changed")
    end

    it "cannot prove parity from a missing fingerprint" do
      selections.first["target_fingerprints"] = {}
      expect(described_class.compare_with_main(manifest: manifest, selections: selections, main_sha: "m")["status"]).to eq("delta")
    end

    it "makes every selected target a delta when there is no pre-merge manifest" do
      result = described_class.compare_with_main(manifest: nil, selections: selections, main_sha: "m")
      expect(result).to include("status" => "no_manifest")
      expect(result["deltas"].first["reason"]).to eq("no_pre_merge_evidence")
    end

    it "ignores targets main did not select" do
      selections.first["affected"] = false
      expect(described_class.compare_with_main(manifest: manifest, selections: selections, main_sha: "m")["status"]).to eq("matched")
    end

    it "flags a target whose pre-merge result was not green" do
      m = manifest(targets: [ target("rspec", outcome: "inconclusive") ])
      expect(described_class.compare_with_main(manifest: m, selections: selections, main_sha: "m")["deltas"].first["reason"]).to eq("pre_merge_inconclusive")
    end
  end

  describe ".manifest_for_landed_sha / .diagnostics" do
    it "finds the manifest through the Job's landed SHA and exposes diagnostics" do
      workflow = store(manifest)
      job.update_column(:landed_sha, "m" * 40)
      expect(described_class.manifest_for_landed_sha(repository: repository, sha: "m" * 40)).to include("head_sha" => sha)
      diagnostics = described_class.diagnostics(workflow)
      expect(diagnostics["manifest"]["targets"].first).to include("name" => "rspec", "outcome" => "passed")
    end

    it "returns nil diagnostics when nothing was recorded" do
      expect(described_class.diagnostics(Workflow.create!(job: job, trigger_kind: "initial"))).to be_nil
    end
  end

  describe ".build" do
    it "types outcomes from grader steps and reuses carried-forward evidence" do
      workflow = Workflow.create!(job: job, trigger_kind: "auto_merge")
      step = workflow.steps.create!(kind: "grader", position: 1, details: { "name" => "rspec", "required" => true, "target_label" => "//:grade/rspec", "target_fingerprints" => { "command_fingerprint" => "c", "environment_fingerprint" => "e" }, "source_snapshot" => { "source_sha" => sha } }, state: "succeeded")
      built = described_class.build(
        workflow: workflow, head_sha: sha, tree_sha: "t", base_sha: "b", base_ref: "main", grader_steps: [ step ],
        carried_forward: [ { "name" => "lint", "required" => true, "target_fingerprints" => { "command_fingerprint" => "c2", "environment_fingerprint" => "e2" } } ]
      )
      expect(built["targets"].map { |t| [ t["name"], t["outcome"], t["source"], t["has_evidence"] ] }).to eq(
        [ [ "rspec", "passed", "ran", true ], [ "lint", "passed", "carried_forward", true ] ]
      )
      expect(built["source_snapshot"]).to eq("source_sha" => sha)
    end
  end
end
