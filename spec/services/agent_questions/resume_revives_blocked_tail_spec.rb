require "rails_helper"

# Regression: blocking a Step on a question cancels the queued Steps behind
# it. Answering resumed only the blocked Step, which then succeeded into a
# cancelled tail, and the Workflow failed with nothing left to run.
RSpec.describe "Answering a question that blocked a Step" do
  let_it_be(:user) { Factories.user }
  let_it_be(:run) { Factories.job(user: user).initial_run }
  let(:step) { run.step }
  let(:workflow) { run.workflow }

  def tail(from)
    steps = []
    cursor = from.reload.next_step
    while cursor
      steps << cursor
      cursor = cursor.next_step
    end
    steps
  end

  before do
    run.job.update_columns(state: "running")
    workflow.update_columns(state: "running", started_at: 2.minutes.ago)
    step.update_columns(state: "blocked", started_at: 2.minutes.ago, finished_at: 1.minute.ago)
    run.update_columns(state: "blocked", started_at: 2.minutes.ago, finished_at: 1.minute.ago)
    Steps::LifecyclePropagation.blocked!(step)
  end

  it "queues the Steps the block cancelled again" do
    expect(tail(step)).not_to be_empty
    expect(tail(step)).to all(be_cancelled)
    question = AgentQuestion.create!(
      run: run, questions: [ { "question" => "What next?", "options" => nil, "multiple" => false } ], asked_at: Time.current
    )

    expect(question.answer!(answers: [ "Carry on" ], answered_by: user, source: "web")).to eq(true)

    expect(tail(step)).to all(satisfy("be queued without cancellation details") { |later|
      later.queued? && (later.details.to_h.keys & Step::CANCELLATION_DETAIL_KEYS).empty?
    })
  end
end
