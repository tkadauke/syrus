require "rails_helper"
require_relative "../../support/mysql_diagnostics"

RSpec.describe PendingActions::AdminMysqlKillQuery do
  include MysqlDiagnostics

  let(:admin) { Factories.user(admin: true) }
  let(:chat) { ChatSession.create!(user: admin) }
  let(:row) { { "Id" => 42, "Command" => "Query", "Info" => "SELECT * FROM jobs WHERE id = 1" } }
  let(:pending_action) do
    response = AdminMysql::ChatToolSet.new.handle("admin_mysql_kill_query", { "thread_id" => 42 }, { chat_session: chat })
    chat.pending_actions.find(JSON.parse(response.content.first.fetch(:text)).fetch("pending_action_id"))
  end

  before do
    stub_mysql(processes: [ row ])
    pending_action
  end

  it "kills the captured statement only after an admin confirms" do
    expect(mysql_connection).not_to have_received(:execute).with(/\AKILL /)
    expect(pending_action.confirm!(user: admin)).to be(true)
    expect(mysql_connection).to have_received(:execute).with("KILL QUERY 42")
    expect(pending_action.reload).to be_confirmed
  end

  it "records a failed confirmation when the statement changed" do
    row["Info"] = "SELECT * FROM jobs WHERE id = 2"

    expect { pending_action.confirm!(user: admin) }.to raise_error(ArgumentError) do |error|
      expect(pending_action.reload.execution_error).to include(error.message)
    end
    expect(pending_action).to be_failed
    expect(mysql_connection).not_to have_received(:execute).with(/\AKILL /)
  end

  it "re-checks admin access at confirmation time" do
    admin.update!(global_role: "user")

    expect { pending_action.confirm!(user: admin) }.to raise_error(ArgumentError)
    expect(pending_action.reload).to be_failed
    expect(mysql_connection).not_to have_received(:execute).with(/\AKILL /)
  end
end
