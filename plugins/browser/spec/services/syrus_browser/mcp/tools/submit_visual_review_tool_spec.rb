require "rails_helper"

RSpec.describe Mcp::Tools::SubmitVisualReviewTool do
  # submit_visual_review is role-gated to WORKFLOW_VISUAL_REVIEWER, which is
  # assigned when the step.kind is "visual_review". Using initial_run would
  # produce WORKFLOW_IMPLEMENT and trigger the capability guard.
  let(:run) do
    job = Factories.job
    workflow = job.latest_workflow
    step = Step.create!(workflow: workflow, kind: "visual_review", position: 99)
    step.runs.create!(job: job, trigger_kind: workflow.trigger_kind)
  end

  def call(critique: "The banner overlaps the nav on mobile.", verdict: "needs_work", skip_reason: nil)
    described_class.call(critique: critique, verdict: verdict, skip_reason: skip_reason, server_context: { run: run })
  end

  def visual_run_for(job)
    workflow = job.latest_workflow
    step = Step.create!(workflow: workflow, kind: "visual_review", position: 99)
    step.runs.create!(job: job, trigger_kind: workflow.trigger_kind, prompt: "Review /credential_store.")
  end

  def add_visual_screenshot(target_run, path:, title:, status: nil)
    target_run.workflow.set_artifact!("typed_artifacts", [
      {
        "type" => "visual_review_screenshot_run_#{target_run.id}_1",
        "original_type" => "visual_review_screenshot",
        "renderer_type" => "image_diff",
        "run_id" => target_run.id,
        "title" => "Credential Store after change",
        "payload" => {
          "run_id" => target_run.id,
          "image_url" => "/api/v1/app/workflows/#{target_run.workflow.id}/visual_artifact?type=visual_review_screenshot_run_#{target_run.id}_1",
          "content_type" => "image/png",
          "byte_size" => 1234,
          "source" => "current_browser",
          "page" => {
            "url" => "http://127.0.0.1:3000#{path}",
            "path" => path,
            "title" => title,
            "status" => status
          }.compact
        }
      }
    ])
  end

  it "accepts a run_id-only sidecar context" do
    described_class.call(
      critique: "No visual issues found.",
      verdict: "approved",
      server_context: { run_id: run.id }
    )

    expect(run.workflow.reload.artifact("visual_review_iterations")).to eq([
      {
        "iteration" => run.step.iteration,
        "step_id" => run.step_id,
        "run_id" => run.id,
        "critique" => "No visual issues found.",
        "verdict" => "approved",
        "artifacts" => [],
        "blocked_evidence_reason" => "the review approved without capturing any screenshot"
      }
    ])
  end

  it "appends each review to the workflow artifact" do
    run.workflow.set_artifact!("visual_review_iterations", [
      { "iteration" => 1, "critique" => "First pass.", "verdict" => "needs_work" }
    ])

    call(critique: "Second pass is clean.", verdict: "approved")

    expect(run.workflow.reload.artifact("visual_review_iterations")).to eq([
      { "iteration" => 1, "critique" => "First pass.", "verdict" => "needs_work" },
      { "iteration" => run.step.iteration, "step_id" => run.step_id, "run_id" => run.id, "critique" => "Second pass is clean.", "verdict" => "approved", "artifacts" => [],
        "blocked_evidence_reason" => "the review approved without capturing any screenshot" }
    ])
  end

  it "records descriptively named image artifacts from the same run on the review iteration" do
    run.workflow.set_artifact!("typed_artifacts", [
      {
        "type" => "visual_review_mobile_bulk_progress_run_#{run.id}_1",
        "original_type" => "visual_review_mobile_bulk_progress",
        "renderer_type" => "image_diff",
        "run_id" => run.id,
        "title" => "Mobile layout",
        "created_at" => "2026-08-22T12:00:00Z",
        "payload" => {
          "run_id" => run.id,
          "image_url" => "/api/v1/app/workflows/#{run.workflow.id}/visual_artifact?type=visual_review_mobile_bulk_progress_run_#{run.id}_1",
          "content_type" => "image/jpeg",
          "byte_size" => 1234,
          "source" => "current_browser",
          "captured_at" => "2026-10-10T12:00:00.000Z",
          "provider_key" => "cli_tui",
          "target_name" => "Queue console",
          "screen_generation" => 17,
          "checkpoint_label" => "jobs loaded",
          "page" => {
            "path" => "/dashboard",
            "title" => "Dashboard"
          },
          "viewport" => {
            "width" => 1280,
            "height" => 800,
            "device_scale_factor" => 1
          }
        }
      },
      {
        "type" => "visual_review_screenshot_run_999_1",
        "original_type" => "visual_review_screenshot",
        "renderer_type" => "image_diff",
        "run_id" => 999,
        "title" => "Different run",
        "payload" => {
          "run_id" => 999,
          "image_url" => "/api/v1/app/workflows/#{run.workflow.id}/visual_artifact?type=visual_review_screenshot_run_999_1",
          "content_type" => "image/png",
          "byte_size" => 987,
          "source" => "current_browser",
          "captured_at" => "2026-10-10T12:01:00.000Z",
          "page" => { "path" => "/other" },
          "viewport" => { "width" => 390, "height" => 844 }
        }
      }
    ])

    call(verdict: "approved")

    artifact = run.workflow.reload.artifact("visual_review_iterations").last
    expect(artifact["artifacts"]).to eq([
      {
        "type" => "visual_review_mobile_bulk_progress_run_#{run.id}_1",
        "title" => "Mobile layout",
        "image_url" => "/api/v1/app/workflows/#{run.workflow.id}/visual_artifact?type=visual_review_mobile_bulk_progress_run_#{run.id}_1",
        "content_type" => "image/jpeg",
        "byte_size" => 1234,
        "page" => {
          "path" => "/dashboard",
          "title" => "Dashboard"
        },
        "viewport" => {
          "width" => 1280,
          "height" => 800,
          "device_scale_factor" => 1
        },
        "source" => "current_browser",
        "captured_at" => "2026-10-10T12:00:00.000Z",
        "provider_key" => "cli_tui",
        "target_name" => "Queue console",
        "screen_generation" => 17,
        "checkpoint_label" => "jobs loaded",
        "created_at" => "2026-08-22T12:00:00Z"
      }
    ])
    expect(artifact.fetch("artifacts").pluck("title")).not_to include("Different run")
    expect(artifact).to include("step_id" => run.step_id, "run_id" => run.id)
  end

  it "excludes same-run non-image typed artifacts" do
    run.workflow.set_artifact!("typed_artifacts", [
      {
        "type" => "visual_review_notes",
        "title" => "Review notes",
        "renderer_type" => "markdown",
        "run_id" => run.id,
        "payload" => {
          "run_id" => run.id,
          "content_type" => "text/markdown",
          "body" => "No layout issues."
        }
      }
    ])

    call(verdict: "approved")

    expect(run.workflow.reload.artifact("visual_review_iterations").last.fetch("artifacts")).to eq([])
  end

  it "keeps provenance when a non-auth route review approves a sign-in screenshot" do
    credential_job = Factories.job(
      issue_title: "Review the Credential Store route",
      issue_body: "The changed surface is /credential_store."
    )
    credential_run = visual_run_for(credential_job)
    add_visual_screenshot(credential_run, path: "/session/new", title: "Sign in")

    response = described_class.call(
      critique: "Credential Store looks correct.",
      verdict: "approved",
      server_context: { run: credential_run }
    )

    expect(response).not_to be_error
    iteration = credential_run.workflow.reload.artifact("visual_review_iterations").last
    expect(iteration).to include("verdict" => "approved")
    expect(iteration.fetch("artifacts").first).to include(
      "page" => {
        "url" => "http://127.0.0.1:3000/session/new",
        "path" => "/session/new",
        "title" => "Sign in"
      }
    )
  end

  it "allows skipped for an auth blocker on a non-auth intended route" do
    credential_job = Factories.job(
      issue_title: "Review the Credential Store route",
      issue_body: "The changed surface is /credential_store."
    )
    credential_run = visual_run_for(credential_job)
    add_visual_screenshot(credential_run, path: "/session/new", title: "Sign in")

    response = described_class.call(
      critique: "Could not reach /credential_store; the browser was redirected to /session/new.",
      verdict: "skipped",
      skip_reason: "environment_blocked",
      server_context: { run: credential_run }
    )

    expect(response).not_to be_error
    expect(credential_run.workflow.reload.artifact("visual_review_iterations").last).to include(
      "verdict" => "skipped", "skip_reason" => "environment_blocked"
    )
  end

  it "flags a screenshot whose main document returned an error status" do
    chat_job = Factories.job(issue_title: "Review chat", issue_body: "Review /chats/1.")
    chat_run = visual_run_for(chat_job)
    add_visual_screenshot(chat_run, path: "/chats/1", title: "Chat", status: 500)

    described_class.call(critique: "The chat layout looks correct.", verdict: "approved", server_context: { run: chat_run })

    iteration = chat_run.workflow.reload.artifact("visual_review_iterations").last
    expect(iteration["blocked_evidence_reason"]).to include("error wall")
  end

  it "does not treat wall-like words in a title or critique as a wall" do
    chat_job = Factories.job(issue_title: "Review chat", issue_body: "Review /chats/1.")
    chat_run = visual_run_for(chat_job)
    add_visual_screenshot(chat_run, path: "/chats/1", title: "Sign in to continue - page not found", status: 200)

    described_class.call(critique: "Credentials are required nowhere; layout fine.", verdict: "approved", server_context: { run: chat_run })

    expect(chat_run.workflow.reload.artifact("visual_review_iterations").last).not_to have_key("blocked_evidence_reason")
  end

  it "requires a skip_reason when the verdict is skipped" do
    response = call(critique: "Nothing to review.", verdict: "skipped")

    expect(response).to be_error
    expect(response.content.first[:text]).to include("skip_reason")
    expect(run.workflow.reload.artifact("visual_review_iterations")).to be_nil
  end

  it "does not hold automation for a not-UI-relevant skip whose critique mentions a session and a need" do
    call(critique: "No UI changes; a preview session is not needed.", verdict: "skipped", skip_reason: "not_ui_relevant")

    expect(run.workflow.reload.artifact("visual_review_iterations").last).to include("skip_reason" => "not_ui_relevant")
    expect(run.workflow.artifact("visual_review_iterations").last).not_to have_key("blocked_evidence_reason")
  end

  it "flags an environment_blocked skip from the structured reason alone" do
    call(critique: "Could not review.", verdict: "skipped", skip_reason: "environment_blocked")

    expect(run.workflow.reload.artifact("visual_review_iterations").last["blocked_evidence_reason"])
      .to include("preview environment was blocked")
  end

  it "allows approval when the intended surface is itself sign-in" do
    auth_job = Factories.job(
      issue_title: "Polish the sign-in page",
      issue_body: "The changed surface is /session/new."
    )
    auth_run = visual_run_for(auth_job)
    auth_run.update!(prompt: "Review /session/new.")
    add_visual_screenshot(auth_run, path: "/session/new", title: "Sign in")

    response = described_class.call(
      critique: "The sign-in page looks correct.",
      verdict: "approved",
      server_context: { run: auth_run }
    )

    expect(response).not_to be_error
    expect(auth_run.workflow.reload.artifact("visual_review_iterations").last).to include("verdict" => "approved")
  end

  it "allows approval for a login-form job even when the prompt mentions a post-login route" do
    auth_job = Factories.job(
      issue_title: "Polish the login form",
      issue_body: "Improve /session/new; after login the user redirects to /credential_store."
    )
    auth_run = visual_run_for(auth_job)
    auth_run.update!(prompt: "Review the login form at /session/new and confirm it still redirects to /credential_store.")
    add_visual_screenshot(auth_run, path: "/session/new", title: "Sign in")

    response = described_class.call(
      critique: "The login form looks correct.",
      verdict: "approved",
      server_context: { run: auth_run }
    )

    expect(response).not_to be_error
    expect(auth_run.workflow.reload.artifact("visual_review_iterations").last).to include("verdict" => "approved")
  end

  it "accepts the skipped verdict for changes that aren't visually testable" do
    call(critique: "This change is a backend-only refactor with no UI surface.", verdict: "skipped", skip_reason: "not_ui_relevant")

    artifact = run.workflow.reload.artifact("visual_review_iterations").last
    expect(artifact).to include("verdict" => "skipped")
  end

  it "warns when a non-skipped visual review has no screenshot artifacts for the run" do
    response = call(critique: "No visual issues found.", verdict: "approved")

    expect(response).not_to be_error
    expect(response.content.first[:text]).to include("Warning: no image artifacts")
    expect(response.content.first[:text]).to include("capture_current_browser: true")
    expect(run.workflow.reload.artifact("visual_review_iterations").last).to include(
      "verdict" => "approved",
      "artifacts" => []
    )
  end

  it "does not warn when a visual review is skipped without screenshots" do
    response = call(critique: "This change is not visually testable.", verdict: "skipped", skip_reason: "other")

    expect(response).not_to be_error
    expect(response.content.first[:text]).to eq("Saved.")
  end

  it "normalizes binary-tagged UTF-8 and strips whitespace" do
    call(critique: "  Check ● banner.  ".b, verdict: " approved ".b)

    artifact = run.workflow.reload.artifact("visual_review_iterations").last
    expect(artifact).to include("critique" => "Check ● banner.", "verdict" => "approved")
    expect(artifact["critique"].encoding).to eq(Encoding::UTF_8)
  end

  it "rejects empty critique" do
    response = call(critique: " ")

    expect(response).to be_error
    expect(response.content.first[:text]).to include("critique is required")
    expect(run.workflow.reload.artifact("visual_review_iterations")).to be_nil
  end

  it "rejects unsupported verdicts" do
    response = call(verdict: "maybe")

    expect(response).to be_error
    expect(response.content.first[:text]).to include("verdict must be one of")
    expect(run.workflow.reload.artifact("visual_review_iterations")).to be_nil
  end

  it "writes a JobLog audit line" do
    expect { call(verdict: "approved") }.to change { run.job_logs.count }.by(1)
    expect(run.job_logs.last.chunk).to include("[mcp] submit_visual_review received: approved")
  end

  it "exposes the expected tool name and required schema" do
    expect(described_class.tool_name).to eq("submit_visual_review")
    expect(described_class.input_schema_value.to_h[:required]).to match_array(%w[critique verdict])
  end

  it "returns not_authorized when called from an implement-role step" do
    implement_run = Factories.job.initial_run
    response = described_class.call(
      critique: "Looks fine.", verdict: "approved",
      server_context: { run: implement_run }
    )

    expect(response).to be_error
    payload = JSON.parse(response.content.first[:text], symbolize_names: true)
    expect(payload).to eq(error: "not_authorized")
  end

  it "returns not_authorized when called from an adversarial_review-role step" do
    job = Factories.job
    workflow = job.latest_workflow
    step = Step.create!(workflow: workflow, kind: "adversarial_review", position: 98)
    adversarial_run = step.runs.create!(job: job, trigger_kind: workflow.trigger_kind)

    response = described_class.call(
      critique: "Looks fine.", verdict: "approved",
      server_context: { run: adversarial_run }
    )

    expect(response).to be_error
  end
end
