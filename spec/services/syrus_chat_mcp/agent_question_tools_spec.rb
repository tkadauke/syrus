require "rails_helper"

RSpec.describe "workflow question chat tools", :full_chat_access do
  let_it_be(:user) { Factories.user }
  let_it_be(:chat) { ChatSession.create!(user: user) }
  let_it_be(:repository) { Factories.repository(user: user) }
  let_it_be(:run) { Factories.job(user: user, repository: repository).initial_run }
  let!(:question) do
    AgentQuestion.create!(
      run: run,
      questions: [ { "question" => "Which path?", "options" => [ "Fast", "Careful" ], "multiple" => false } ],
      defaults: [ "Careful" ], asked_at: Time.current
    )
  end

  def request_answer(session, answers, reason: "Agreed in chat")
    Mcp::Tools::AnswerAgentQuestionTool.call(
      question_id: question.id, answers: answers, reason: reason, server_context: { chat_session: session }
    )
  end

  it "lists an open question with job state and run/workflow links" do
    listed = Mcp::Tools::ListOpenAgentQuestionsTool.call(server_context: { chat_session: chat })
    entry = JSON.parse(listed.content.first.fetch(:text)).fetch("questions").first

    expect(entry).to include("job_id" => run.job_id, "job_state" => run.job.state, "run_id" => run.id,
                             "job_url" => "/jobs/#{run.job_id}", "run_url" => "/admin/runs/#{run.id}/transcript")
    expect(entry.fetch("questions").first).to include("question" => "Which path?", "default" => "Careful", "multiple" => false)
  end

  it "creates a pending action and does not answer" do
    expect { request_answer(chat, [ "Fast" ]) }.to change { chat.pending_actions.count }.by(1)

    action = chat.pending_actions.last
    expect(action).to have_attributes(action: "answer_agent_question", reason: "Agreed in chat")
    expect(action.payload).to include("question_id" => question.id, "answers" => [ "Fast" ])
    expect(question.reload).to have_attributes(answers: nil, answered_by: nil)
  end

  it "rejects malformed answers, a missing reason and closed questions before creating a card" do
    expect(request_answer(chat, [ "Fast", "Extra" ])).to be_error
    expect(request_answer(chat, [ " " ])).to be_error
    expect(request_answer(chat, [ "Fast" ], reason: " ")).to be_error
    question.withdraw!
    expect(request_answer(chat, [ "Fast" ])).to be_error
    expect(chat.pending_actions.count).to eq(0)
  end

  it "does not expose another user's question" do
    other_chat = ChatSession.create!(user: Factories.user)

    listed = Mcp::Tools::ListOpenAgentQuestionsTool.call(server_context: { chat_session: other_chat })

    expect(listed.content.first.fetch(:text)).not_to include("Which path?")
    expect(request_answer(other_chat, [ "Fast" ])).to be_error
    expect(other_chat.pending_actions.count).to eq(0)
  end

  it "does not allow repository members without write access to request an answer" do
    reader = Factories.user
    writer = Factories.user
    repository.repository_memberships.create!(user: reader, role: "read")
    repository.repository_memberships.create!(user: writer, role: "write")

    expect(request_answer(ChatSession.create!(user: reader), [ "Fast" ])).to be_error
    expect(request_answer(ChatSession.create!(user: writer), [ "Careful" ])).to be_error
    expect(question.reload).to have_attributes(answers: nil, answered_by: nil)
  end

  describe "confirmation" do
    def pending
      request_answer(chat, [ "Fast" ])
      chat.pending_actions.last
    end

    it "answers through AgentQuestions::Answer with the chat_tool source" do
      action = pending

      action.confirm!(user: user)

      expect(action.reload).to be_confirmed
      expect(question.reload).to have_attributes(answers: [ "Fast" ], answered_by: user, answer_source: "chat_tool")
    end

    it "fails clearly when the question was closed before confirmation" do
      action = pending
      question.withdraw!

      expect { action.confirm!(user: user) }.to raise_error(ArgumentError)
      expect(question.reload.answers).to be_nil
    end

    it "leaves the question open when the card is rejected" do
      action = pending

      action.reject!(user: user)

      expect(question.reload).to be_active
    end

    it "describes each question and proposed answer on the card" do
      detail = PendingActions.for("answer_agent_question").new(pending).presentation_detail

      expect(detail).to include("Which path?").and include("Fast")
    end
  end

  it "preloads runs and jobs for a batch instead of querying per question" do
    query_counts = lambda do |*expected_runs|
      counts = Hash.new(0)
      subscriber = lambda do |*, payload|
        table = payload[:sql].to_s[/FROM ["`]?(runs|jobs)\b/i, 1]
        counts[table] += 1 if table && !payload[:cached]
      end
      response = ActiveSupport::Notifications.subscribed(subscriber, "sql.active_record") do
        Mcp::Tools::ListOpenAgentQuestionsTool.call(server_context: { chat_session: chat })
      end
      rows = JSON.parse(response.content.first.fetch(:text)).fetch("questions")
      expect(rows.pluck("run_id")).to match_array(expected_runs.map(&:id))
      counts
    end

    chat
    one = query_counts.call(run)
    second_run = Factories.job(user: user, repository: repository, issue_number: 99).initial_run
    AgentQuestion.create!(
      run: second_run,
      questions: [ { "question" => "Second?", "options" => nil, "multiple" => false } ],
      asked_at: Time.current
    )
    expect(query_counts.call(run, second_run)).to eq(one)
  end
end
