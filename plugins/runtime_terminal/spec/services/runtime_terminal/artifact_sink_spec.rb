require "rails_helper"

RSpec.describe RuntimeTerminal::ArtifactSink do
  let_it_be(:user) { Factories.user }
  let_it_be(:repository) { Factories.repository(user: user) }

  # A capture used to write its own in-memory copy of the session's metadata
  # back whole. Anything recorded since that copy was loaded -- an active
  # runtime operation, a Job cleanup's record -- was erased, and with the
  # operation marker gone a startup could begin over a cleanup still stopping.
  it "keeps metadata recorded after the session was loaded" do
    job = Factories.job(repository: repository, user: user)
    run = job.runs.last
    session = RuntimeSession.create!(
      repository: repository, job: job, workflow: run.workflow, run: run,
      workspace_ref: "/workspace/review", provider_key: "cli_tui",
      display_name: "Terminal review", state: "running",
      metadata: { "visual_review_target" => { "name" => "CLI TUI" } }
    )
    stale = RuntimeSession.find(session.id)
    operation = { "id" => "op-1", "kind" => "job_cleanup", "state" => "active" }
    session.update!(metadata: session.metadata.merge("runtime_operation" => operation))

    capture = described_class.new(stale).capture(bytes: "\x89PNG\r\n\x1a\n".b, title: "Terminal screenshot")

    metadata = session.reload.metadata
    expect(metadata["runtime_operation"]).to eq(operation)
    expect(metadata["latest_frame_artifact_type"]).to eq(capture.id)
    expect(metadata["visual_review_target"]).to eq("name" => "CLI TUI")
  end
end
