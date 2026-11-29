require "rails_helper"

# Every Problem a step declares must be a real Problem::Kind.
#
# The failure this prevents is specific and has already happened once, in the
# other direction: RunFailureClassifier kept a list of patterns describing the
# messages merge-train steps raise, and the steps' wording drifted away from
# it. Nothing failed -- the patterns simply stopped matching, and seven real
# failure modes silently degraded to `application_error`, which routed a train
# that needed rebuilding into "give up, require operator re-approval".
#
# A declared code is checkable in a way a pattern list is not, so check it.
RSpec.describe "declared step problems" do
  # `fail_with!(:code, ...)` and `problem_code :code`, wherever they appear.
  DECLARATION = /(?:fail_with!\(|problem_code )[:\s]*:([a-z0-9_]+)/
  def handler_sources
    Step::Kind.entries.flat_map do |entry|
      entry.handler_class.ancestors.take_while { |ancestor| ancestor != Object }.flat_map do |ancestor|
        methods = ancestor.public_instance_methods(false) + ancestor.protected_instance_methods(false) +
          ancestor.private_instance_methods(false)
        methods.filter_map { |method| ancestor.instance_method(method).source_location&.first }
      end
    end.uniq
  end

  it "names a code the shared vocabulary knows" do
    unknown = handler_sources.flat_map do |path|
      File.read(path).scan(DECLARATION).flatten.uniq.filter_map do |code|
        "#{Pathname(path).relative_path_from(Rails.root)}: #{code}" unless Problem::Kind.exists?(code)
      end
    end

    expect(unknown).to be_empty,
      "these step failures declare a Problem code that is not in Problem::Kind:\n  #{unknown.join("\n  ")}"
  end

  # FailureProblems declares codes for failures whose structure it parses
  # (dependency installs, git, the GitHub API) with `declare(:code, ...)`.
  it "names only known codes from the structured failure parsers" do
    sources = Dir[Rails.root.join("app/services/failure_problems/**/*.rb")]
    codes = sources.flat_map { |path| File.read(path).scan(/declare\(:([a-z0-9_]+)/).flatten }.uniq

    expect(codes).to include("prepare_install_failed", "prepare_network_transient", "git_transport_transient", "github_api_transient")
    expect(codes.reject { |code| Problem::Kind.exists?(code) }).to be_empty
  end

  it "actually finds declarations, so a rename cannot quietly empty this check" do
    found = handler_sources.flat_map { |path| File.read(path).scan(DECLARATION).flatten }

    expect(found).to include("merge_train_rebuild_required", "merge_train_rebase_conflict", "grader_failure")
    expect(handler_sources).to include(SyrusBrowser::VisualReviewStep.instance_method(:call).source_location.first)
  end
end
