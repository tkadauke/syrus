require "rails_helper"

RSpec.describe "BranchTruth publication model conformance" do
  cases = FormalConformance.cases("branch_truth_publication")
  sha = "a" * 40

  def freshness(value)
    { "unknown" => nil, "stale" => false, "fresh" => true }.fetch(value)
  end

  it "exhausts every relation, freshness pair, and modeled push form" do
    freshness = %w[unknown stale fresh]
    expect_input_coverage(cases, local_freshness: freshness, remote_freshness: freshness, push_form: %w[direct configured],
      relation: %w[absent identical fast_forward rewrite remote_ahead equivalent remote_contains_local local_contains_remote diverged unknown])
  end

  cases.each_with_index do |example, index|
    it "matches case #{index}: #{example.slice('relation', 'local_freshness', 'remote_freshness', 'push_form')}" do
      outcome = BranchTruth.outcome_for(
        example.fetch("relation").to_sym,
        local_fresh: freshness(example.fetch("local_freshness")),
        remote_fresh: freshness(example.fetch("remote_freshness"))
      )
      branch = "syrus/formal-#{index}"
      prefix = example.fetch("push_form") == "configured" ? [ "-c", "core.hooksPath=/dev/null" ] : []
      BranchPublication.record_push!([ *prefix, "push", "url", "#{sha}:refs/heads/#{branch}" ], chdir: "/tmp")

      expect(outcome.to_s).to eq(example.fetch("outcome"))
      expect(BranchPublication.published?(branch_name: branch, sha: sha)).to eq(example.fetch("recorded"))
    end
  end
end
