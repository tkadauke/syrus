require "rails_helper"

RSpec.describe Filters::Chips::Jobs::State do
  let_it_be(:user) { Factories.user }
  let_it_be(:repository) { Factories.repository(user: user) }

  def job_in(state)
    Factories.job_record(user:, repository:, issue_number: repository.jobs.count + 1, state:)
  end

  def apply(value, op: :is, scope: Job.all)
    described_class.new(scope: scope, op: op, value: value, user: user).apply
  end

  def job_selects
    queries = []
    callback = lambda do |_name, _started, _finished, _id, payload|
      sql = payload[:sql].squish
      queries << sql if sql.start_with?("SELECT") && sql.match?(/\bFROM [`"]?jobs\b/i)
    end

    ActiveSupport::Notifications.subscribed(callback, "sql.active_record") { yield }
    queries
  end

  describe "#apply" do
    it "matches every non-closed Job for the composite 'open'" do
      triaging   = job_in("triaging")
      queued     = job_in("queued")
      implemented = job_in("implemented")
      approved   = job_in("approved")
      landing    = job_in("landing")
      closed     = job_in("closed")

      results = apply("open").to_a

      expect(results).to include(triaging, queued, implemented, approved, landing)
      expect(results).not_to include(closed)
    end

    it "matches closed Jobs (which now includes merged via closure_reason) for the composite 'closed'" do
      open_job = job_in("queued")
      closed   = job_in("closed")
      merged_closed = job_in("closed")
      merged_closed.update!(closure_reason: "pr_merged")

      results = apply("closed").to_a

      expect(results).to contain_exactly(closed, merged_closed)
      expect(results).not_to include(open_job)
    end

    it "matches only the specific AASM state for a literal individual-state value" do
      implemented = job_in("implemented")
      approved    = job_in("approved")
      landing     = job_in("landing")

      results = apply("implemented").to_a

      expect(results).to contain_exactly(implemented)
      expect(results).not_to include(approved, landing)
    end

    it "matches only user-facing Jobs for the backlog value" do
      backlogged = Factories.job_record(user: user, repository: repository, kind: "direct", state: "backlog", issue_number: nil)
      infrastructure = Factories.job_record(user: user, repository: repository, kind: "main_grader", state: "backlog", issue_number: nil)

      expect(apply("backlog").to_a).to contain_exactly(backlogged)
      expect(apply("backlog")).not_to include(infrastructure)
    end

    it "matches Jobs in the landing_failed state directly" do
      failed = job_in("landing_failed")
      ok     = job_in("approved")

      results = apply("landing_failed").to_a

      expect(results).to contain_exactly(failed)
      expect(results).not_to include(ok)
    end

    it "negates with is_not for an individual state" do
      implemented = job_in("implemented")
      approved    = job_in("approved")

      results = apply("implemented", op: :is_not).to_a

      expect(results).to include(approved)
      expect(results).not_to include(implemented)
    end

    it "matches the union with is_one_of across individual states" do
      implemented = job_in("implemented")
      approved    = job_in("approved")
      landing     = job_in("landing")

      results = described_class.new(scope: Job.all, op: :is_one_of,
                                     value: %w[implemented approved], user: user).apply.to_a

      expect(results).to contain_exactly(implemented, approved)
      expect(results).not_to include(landing)
    end

    it "uses a scoped subquery instead of plucking matching ids globally" do
      visible = job_in("queued")
      hidden_repository = Factories.repository(user: user)
      Factories.job_record(user:, repository: hidden_repository, issue_number: 1, state: "queued")

      scope = Job.where(repository_id: repository.id)
      count_queries = lambda do |expected|
        queries = job_selects do
          expect(apply("open", scope: scope).to_a).to match_array(expected)
        end
        expect(queries).not_to be_empty
        expect(queries).to all(match(/\brepository_id\b/i))
        expect(queries).to include(match(/\bIN\s*\(SELECT\b.*\brepository_id\b/i))
        queries.size
      end

      one = count_queries.call([ visible ])
      others = Array.new(5) { job_in("queued") }
      expect(count_queries.call([ visible, *others ])).to eq(one)
    end
  end
end
