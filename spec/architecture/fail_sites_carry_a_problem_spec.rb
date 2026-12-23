require "rails_helper"

# Every transition to failed for a Workflow, and every Step failed without a
# Run, carries a Problem. The `fail` events backstop an undeclared site with an
# `inferred` Problem, so a failure is never untyped, but the point of the
# carrier is that the site that knows why says so (`structured`).
#
# This enumerates the `workflow.fail!` / `step.fail!` call sites. A new one
# fails here until it is listed with how it declares its Problem; a listed one
# that stops declaring fails too.
RSpec.describe "fail! call sites carry a Problem" do
  DECLARATIONS = /declare_problem|declare_failure_problem/

  # path => number of fail! sites. `declared` sites must declare within the
  # SITE_WINDOW lines above the call; `run_backed` sites fail a Step whose own
  # failed Run is the evidence (Run#fail! cascades to its Step).
  FAIL_SITES = {
    "app/services/run_completion_reconciler.rb" => { count: 1, kind: :declared },
    "app/services/step_dispatcher.rb" => { count: 2, kind: :declared },
    "app/services/work_units/terminal_workflow_sync.rb" => { count: 1, kind: :declared },
    "app/models/workflow.rb" => { count: 2, kind: :declared },
    "app/services/work_engine/repair_executor.rb" => { count: 2, kind: :declared },
    "app/services/steps/state_synchronizer.rb" => { count: 1, kind: :declared },
    "app/jobs/run_job.rb" => { count: 2, kind: :declared },
    "app/services/runs/lifecycle_propagation.rb" => { count: 1, kind: :run_backed }
  }.freeze
  SITE_WINDOW = 14
  SITE = /(?<![\w.])(?:@?workflow|@?step)\.fail!/
  EXEMPT_PREFIXES = %w[app/services/work_engine/simulation/].freeze

  def sites
    Dir[Rails.root.join("{app,lib,plugins}/**/*.rb")].sort.each_with_object({}) do |path, found|
      relative = Pathname(path).relative_path_from(Rails.root).to_s
      next if EXEMPT_PREFIXES.any? { |prefix| relative.start_with?(prefix) }

      lines = File.readlines(path)
      hits = lines.each_index.select { |index| lines[index].match?(SITE) && !lines[index].lstrip.start_with?("#") }
      found[relative] = hits.map { |index| lines[[ 0, index - SITE_WINDOW ].max..index].join } if hits.any?
    end
  end

  it "lists every workflow/step fail! call site" do
    counts = sites.transform_values(&:size)

    expect(counts).to eq(FAIL_SITES.transform_values { |entry| entry.fetch(:count) })
  end

  it "declares a Problem at each declared site" do
    undeclared = sites.flat_map do |path, windows|
      next [] unless FAIL_SITES.dig(path, :kind) == :declared

      windows.each_index.reject { |i| windows[i].match?(DECLARATIONS) }.map { |i| "#{path} (site #{i + 1})" }
    end

    expect(undeclared).to be_empty, "these fail! sites declare no Problem within #{SITE_WINDOW} lines:\n  #{undeclared.join("\n  ")}"
  end

  it "backstops both fail events so no failure is left untyped" do
    expect(Workflow.aasm.events.find { |event| event.name == :fail }.options[:before]).to eq(:ensure_failure_problem)
    expect(Step.aasm.events.find { |event| event.name == :fail }.options[:before]).to eq(:ensure_failure_problem)
  end

  it "declares terminal_descendant_failed_after_success as a workflow problem" do
    expect(Problem::Kind.fetch("terminal_descendant_failed_after_success")).to have_attributes(scope: :workflow)
  end
end
