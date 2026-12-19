require "rails_helper"

RSpec.describe ReviewEvidence::ArtifactUpdate do
  FakeArtifacts = Data.define(:workflow) do
    def reset = workflow.reload_artifacts!
  end

  class FakeWorkflow
    attr_reader :workflow_artifact_values

    def initialize(entries)
      @persisted = entries
      @cached = entries
      @lock = Mutex.new
      @workflow_artifact_values = FakeArtifacts.new(self)
    end

    def with_lock(&) = @lock.synchronize(&)
    def artifact(_key) = @cached.deep_dup
    def reload_artifacts! = @cached = @persisted.deep_dup
    def set_artifact!(_key, entries) = @persisted = entries.deep_dup
    def persisted = @persisted.deep_dup
  end

  writer_mutations = {
    "a skipped review" => ->(entries) { entries << { "run_id" => 3, "verdict" => "skipped" } },
    "a panel aggregate" => ->(entries) { entries << { "aggregate" => true, "verdict" => "needs_work" } },
    "a dispatcher stamp" => lambda { |entries|
      entries[0] = entries.fetch(0).merge("reviewed_head_sha" => "a" * 40)
    },
    "a dispatcher outcome override" => lambda { |entries|
      entries[0] = entries.fetch(0).merge("effective_verdict" => "approved", "outcome_override_id" => 7)
    }
  }

  writer_mutations.each do |writer, mutation|
    it "preserves a concurrently submitted vote while applying #{writer}" do
      workflow = FakeWorkflow.new([{ "run_id" => 1, "verdict" => "approved" }])
      vote_read = Queue.new
      release_vote = Queue.new

      submission = Thread.new do
        described_class.call!(workflow:, artifact_key: "review_iterations") do |entries|
          vote_read << true
          release_vote.pop
          entries << { "run_id" => 2, "verdict" => "needs_work" }
        end
      end
      vote_read.pop
      writer_thread = Thread.new do
        described_class.call!(workflow:, artifact_key: "review_iterations", &mutation)
      end
      release_vote << true
      [submission, writer_thread].each(&:join)

      expect(workflow.persisted).to include(include("run_id" => 2, "verdict" => "needs_work"))
      expect(workflow.persisted.length).to be >= 2
    end
  end
end
