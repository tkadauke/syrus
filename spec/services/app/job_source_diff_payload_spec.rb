require "rails_helper"

RSpec.describe App::JobSourceDiffPayload do
  let_it_be(:user) { Factories.user(github_token: "ghp_test_token") }
  let_it_be(:repo) { Factories.repository(user: user, owner: "acme", name: "widgets", default_branch: "main") }
  let(:job) { Factories.job_with_run(repository: repo, branch_name: "syrus/issue-42") }

  # Simulates the branch's tip commit changing between two payload builds:
  # `base_ref` resolves to a stable revision throughout, but `head_ref` is
  # re-pointed at a fresh one (as a real push would) with its own history --
  # RepositoryContent re-stubs a ref to a new revision on every call, so
  # identical `commits` across two calls reuse the same revision id, and
  # different `commits` mint a new one.
  def stub_branch_history(base_ref:, head_ref:, commits:, merge_base_sha:)
    base_id = ensure_fake_ref(repo, base_ref)
    head_revision = stub_repository_content(repo, ref: head_ref, files: { "__history_marker__" => commits.first&.fetch(:sha).to_s })
    FakeRepositoryContentProvider.histories[[ base_id, head_revision.id ]] = {
      history: RepositoryContent::CommitHistory.new(
        commits: commits.map { |c| RepositoryContent::Commit.new(sha: c[:sha], message: c[:message], authored_at: c[:date]) },
        merge_base_id: merge_base_sha
      ),
      truncated: false
    }
  end

  it "returns branch refs and changed files" do
    stub_repository_history(repo, base: "main", head: "syrus/issue-42",
      commits: [ { sha: "deadbeef12345678", message: "Change source browser", date: "2026-05-01T12:00:00Z" } ],
      merge_base_sha: "aabbccdd1234567")
    stub_repository_diff(repo, base: "aabbccdd1234567", head: "deadbeef12345678",
        files: [
          { path: "app/models/user.rb", status: "modified", additions: 4, deletions: 1, patch: "@@ -1 +1 @@\n-old\n+new" }
        ],
        truncated: false
      )

    payload = described_class.build(job: job, user: user)
    resolved_base = ensure_fake_ref(repo, "aabbccdd1234567")
    resolved_head = ensure_fake_ref(repo, "deadbeef12345678")

    expect(payload).to include(
      job_id: job.id,
      base_ref: "aabbccdd1234567",
      head_ref: "deadbeef12345678",
      base_sha: resolved_base,
      head_sha: resolved_head,
      merge_base_sha: "aabbccdd1234567",
      default_ref: "main",
      truncated: false,
      diff_error: nil
    )
    expect(payload[:branch_commits]).to contain_exactly(include(
      sha: "deadbeef12345678",
      short_sha: "deadbee",
      message: "Change source browser",
      date: "2026-05-01T12:00:00Z"
    ))
    expect(payload[:files]).to contain_exactly(
      path: "app/models/user.rb",
      status: "modified",
      additions: 4,
      deletions: 1,
      patch_bytes: 21,
      is_image: false
    )
    expect(payload[:review_annotations]).to eq(
      annotations: {},
      ranges: {},
      panels: [],
      sidebar_panels: [],
      actions: [],
      counts: [],
      sidebar_counts: []
    )
    expect(payload[:version]).to include(
      version_index: 1,
      base_sha: resolved_base,
      head_sha: resolved_head,
      label: "All changes",
      reason: "source_diff",
      metadata: { "range_kind" => "all_changes" }
    )
    expect(job.diff_review_versions.last.files_snapshot).to contain_exactly(
      "path" => "app/models/user.rb",
      "status" => "modified",
      "additions" => 4,
      "deletions" => 1,
      "patch" => "@@ -1 +1 @@\n-old\n+new"
    )
  end

  it "serializes generated file classification and stores it in the review version snapshot" do
    stub_repository_content(repo, ref: "main", files: {
      ".syrus.yml" => <<~YAML
        generated:
          - command: bin/generate-schema
            generates:
              - app/generated/**
      YAML
    })
    stub_repository_history(repo, base: "main", head: "syrus/issue-42",
      commits: [ { sha: "deadbeef12345678", message: "Generate client", date: "2026-05-01T12:00:00Z" } ],
      merge_base_sha: "aabbccdd1234567")
    stub_repository_diff(repo, base: "aabbccdd1234567", head: "deadbeef12345678",
      files: [
        { path: "app/generated/client.ts", status: "modified", additions: 20, deletions: 2, patch: "@@ -1 +1 @@\n-old\n+new" }
      ],
      truncated: false)

    payload = described_class.build(job: job, user: user)

    expect(payload[:files]).to contain_exactly(include(
      path: "app/generated/client.ts",
      generated: true,
      generated_reason: "configured generated output",
      generated_source: ".syrus.yml"
    ))
    expect(job.diff_review_versions.last.files_snapshot).to contain_exactly(include(
      "path" => "app/generated/client.ts",
      "generated" => true,
      "generated_reason" => "configured generated output",
      "generated_source" => ".syrus.yml"
    ))
  end

  it "marks package lock diffs as lockfiles in live source review payloads" do
    stub_repository_history(repo, base: "main", head: "syrus/issue-42",
      commits: [ { sha: "deadbeef12345678", message: "Update dependencies", date: "2026-05-01T12:00:00Z" } ],
      merge_base_sha: "aabbccdd1234567")
    stub_repository_diff(repo, base: "aabbccdd1234567", head: "deadbeef12345678",
      files: [
        { path: "package-lock.json", status: "modified", additions: 1200, deletions: 800, patch: "@@ -1 +1 @@\n-old\n+new" }
      ],
      truncated: false)

    payload = described_class.build(job: job, user: user)

    expect(payload[:files]).to contain_exactly(include(
      path: "package-lock.json",
      generated: true,
      generated_reason: "lockfile"
    ))
  end

  it "includes filtered coverage annotations for the active source diff version" do
    workflow = Workflow.create!(job: job, user: user, trigger_kind: "initial", agent_provider: "claude", state: "succeeded")
    workflow.set_artifact!("coverage", {
      "diff_annotations" => {
        "app/models/user.rb" => {
          "1" => "covered",
          "2" => "unknown",
          "not-a-line" => "uncovered"
        },
        "app/models/other.rb" => {
          "1" => "uncovered"
        }
      },
      "files" => { "app/models/user.rb" => { "lines_pct" => 100.0 } },
      "summary" => { "lines_pct" => 100.0 }
    })
    stub_repository_history(repo, base: "main", head: "syrus/issue-42",
      commits: [ { sha: "deadbeef12345678", message: "Change source browser", date: "2026-05-01T12:00:00Z" } ],
      merge_base_sha: "aabbccdd1234567")
    stub_repository_diff(repo, base: "aabbccdd1234567", head: "deadbeef12345678",
      files: [
        { path: "app/models/user.rb", status: "modified", additions: 4, deletions: 1, patch: "@@ -1 +1 @@\n-old\n+new" }
      ],
      truncated: false)

    payload = described_class.build(job: job, user: user)

    expect(payload[:coverage_annotations]).to eq(
      "app/models/user.rb" => { "1" => "covered" }
    )
  end

  it "does not attach unrelated workflow coverage to explicit ranges without version provenance" do
    workflow = Workflow.create!(job: job, user: user, trigger_kind: "initial", agent_provider: "claude", state: "succeeded")
    workflow.set_artifact!("coverage", {
      "diff_annotations" => {
        "app/models/widget.rb" => { "1" => "uncovered" }
      }
    })
    stub_repository_history(repo, base: "main", head: "syrus/issue-42", commits: [], merge_base_sha: "aabbccdd1234567")
    stub_repository_diff(repo, base: "old-base", head: "old-head", files: [
      { path: "app/models/widget.rb", status: "modified", additions: 1, deletions: 0, patch: "@@ -1 +1 @@\n+new" }
    ], truncated: false)

    payload = described_class.build(job: job, user: user, params: { base: "old-base", head: "old-head" })

    expect(payload[:coverage_annotations]).to eq({})
  end

  it "normalizes enabled plugin diff review annotation contributions" do
    provider = Class.new do
      include Syrus::Plugin::DiffReviewAnnotationProvider

      def self.review_annotations(job:, user:, version:, base_sha:, head_sha:, files:)
        {
          annotations: {
            "app/models/user.rb" => {
              "1" => [
                { id: "note-1", title: "Interesting range", body: "Review this branch.", tone: "warning" }
              ]
            }
          },
          ranges: {
            "app/models/user.rb" => [
              { id: "range-1", side: "old", start_line: 1, end_line: 2, title: "Deleted range" },
              { id: "range-2", side: "new", line: "3", title: "One line shorthand" }
            ]
          },
          panels: [ { id: "panel-1", title: "Review notes", body: "1 note" } ],
          sidebar_panels: [ { id: "sidebar-panel-1", diff_review_version_id: version.id, title: "All review notes" } ],
          actions: [ { id: "action-1", label: "Acknowledge", href: "/ack" } ],
          counts: [ { id: "open", label: "Open", value: 1 } ],
          sidebar_counts: [ { id: "all_open", label: "Review Notes", value: 2 } ]
        }
      end
    end
    register_contributions(name: "annotation_provider", version: "1.0.0", contributes: { diff_review_annotation_provider: provider })

    stub_repository_history(repo, base: "main", head: "syrus/issue-42",
      commits: [ { sha: "deadbeef12345678", message: "Change source browser", date: "2026-05-01T12:00:00Z" } ],
      merge_base_sha: "aabbccdd1234567")
    stub_repository_diff(repo, base: "aabbccdd1234567", head: "deadbeef12345678",
      files: [
        { path: "app/models/user.rb", status: "modified", additions: 4, deletions: 1, patch: "@@ -1 +1 @@\n-old\n+new" }
      ],
      truncated: false)

    payload = described_class.build(job: job, user: user)

    expect(payload.dig(:review_annotations, :annotations, "app/models/user.rb", "1")).to contain_exactly(
      "id" => "note-1",
      "title" => "Interesting range",
      "body" => "Review this branch.",
      "tone" => "warning"
    )
    expect(payload.dig(:review_annotations, :ranges, "app/models/user.rb")).to contain_exactly(
      { "id" => "range-1", "side" => "old", "start_line" => 1, "end_line" => 2, "title" => "Deleted range" },
      { "id" => "range-2", "side" => "new", "line" => "3", "title" => "One line shorthand", "start_line" => 3, "end_line" => 3 }
    )
    expect(payload.dig(:review_annotations, :panels)).to contain_exactly("id" => "panel-1", "title" => "Review notes", "body" => "1 note")
    expect(payload.dig(:review_annotations, :sidebar_panels)).to contain_exactly(
      "id" => "sidebar-panel-1",
      "diff_review_version_id" => payload.dig(:version, :id),
      "title" => "All review notes"
    )
    expect(payload.dig(:review_annotations, :actions)).to contain_exactly("id" => "action-1", "label" => "Acknowledge", "href" => "/ack")
    expect(payload.dig(:review_annotations, :counts)).to contain_exactly("id" => "open", "label" => "Open", "value" => 1)
    expect(payload.dig(:review_annotations, :sidebar_counts)).to contain_exactly("id" => "all_open", "label" => "Review Notes", "value" => 2)
  ensure
    Syrus::PluginRegistry.restore(Syrus::PluginRegistry.boot_snapshot) if Syrus::PluginRegistry.boot_snapshot
  end

  # GitHub lists at most 300 files per comparison. The viewer always showed
  # that partial list with a banner; the content contract refuses to pass it
  # off as complete, so the payload opts into the partial answer explicitly.
  it "still shows a truncated comparison, flagged, and uses the UI's status names" do
    stub_repository_history(repo, base: "main", head: "syrus/issue-42",
      commits: [ { sha: "head1234", message: "m", date: Time.current } ], merge_base_sha: "base1234")
    stub_repository_diff(repo, base: "base1234", head: "head1234", truncated: true, files: [
      { path: "gone.rb", status: "removed", additions: 0, deletions: 3, patch: "@@ -1,3 +0,0 @@" }
    ])

    payload = described_class.build(job: job, user: user)

    expect(payload[:truncated]).to be(true)
    expect(payload[:diff_error]).to be_nil
    expect(payload[:files]).to contain_exactly(include(path: "gone.rb", status: "removed", deletions: 3))
  end

  it "populates diff_error when GitHub fails" do
    stub_repository_content_failure(repo, RepositoryContent::Unavailable.new("GitHub unavailable"))

    payload = described_class.build(job: job, user: user)

    expect(payload[:files]).to eq([])
    expect(payload[:truncated]).to eq(false)
    expect(payload[:diff_error]).to eq("GitHub unavailable")
  end

  it "flags patch-less image files by extension and leaves other patch-less files unflagged" do
    stub_repository_history(repo, base: "main", head: "syrus/issue-42",
      commits: [ { sha: "deadbeef12345678", message: "Add screenshot", date: "2026-05-01T12:00:00Z" } ],
      merge_base_sha: "aabbccdd1234567")
    stub_repository_diff(repo, base: "aabbccdd1234567", head: "deadbeef12345678",
        files: [
          { path: "app/assets/images/logo.png", status: "modified", additions: 0, deletions: 0, patch: nil },
          { path: "app/assets/images/UPPER.PNG", status: "added", additions: 0, deletions: 0, patch: nil },
          { path: "vendor/some.bin", status: "modified", additions: 0, deletions: 0, patch: nil },
          { path: "app/models/user.rb", status: "modified", additions: 1, deletions: 1, patch: "@@ -1 +1 @@\n-old\n+new" }
        ],
        truncated: false
      )

    payload = described_class.build(job: job, user: user)

    expect(payload[:files]).to contain_exactly(
      { path: "app/assets/images/logo.png", status: "modified", additions: 0, deletions: 0, is_image: true },
      { path: "app/assets/images/UPPER.PNG", status: "added", additions: 0, deletions: 0, is_image: true },
      { path: "vendor/some.bin", status: "modified", additions: 0, deletions: 0, is_image: false },
      { path: "app/models/user.rb", status: "modified", additions: 1, deletions: 1, patch_bytes: 21, is_image: false }
    )
  end

  it "does not flag an image-extension file as binary when GitHub did return a patch" do
    stub_repository_history(repo, base: "main", head: "syrus/issue-42", commits: [], merge_base_sha: "aabbccdd1234567")
    stub_repository_diff(repo, base: "old-base", head: "old-head",
        files: [
          { path: "app/assets/images/diagram.svg", status: "modified", additions: 3, deletions: 1, patch: "@@ -1 +1 @@\n-old\n+new" }
        ],
        truncated: false
      )

    payload = described_class.build(job: job, user: user, params: { base: "old-base", head: "old-head" })

    expect(payload[:files]).to contain_exactly(
      path: "app/assets/images/diagram.svg",
      status: "modified",
      additions: 3,
      deletions: 1,
      patch_bytes: 21,
      is_image: false
    )
  end

  it "diffs a stacked Epic child Job against its parent Job's branch, not the repository default branch" do
    epic = Factories.epic(repository: repo, user: user)
    parent_job = Factories.job_with_run(repository: repo, user: user, epic: epic, branch_name: "syrus/job-41", pr_number: 41)
    child_job = Factories.job_with_run(repository: repo, user: user, epic: epic, parent_job: parent_job, branch_name: "syrus/job-42")

    stub_repository_history(repo, base: "syrus/job-41", head: "syrus/job-42",
      commits: [ { sha: "cafef00d12345678", message: "Only this Job's change", date: "2026-05-02T12:00:00Z" } ],
      merge_base_sha: "11223344aabbccd")
    stub_repository_diff(repo, base: "11223344aabbccd", head: "cafef00d12345678",
        files: [
          { path: "app/models/widget.rb", status: "modified", additions: 2, deletions: 0, patch: "@@ -1 +1,2 @@\n+new" }
        ],
        truncated: false
      )

    payload = described_class.build(job: child_job, user: user)

    expect(payload).to include(
      base_ref: "11223344aabbccd",
      head_ref: "cafef00d12345678",
      merge_base_sha: "11223344aabbccd",
      diff_error: nil
    )
    expect(payload[:files]).to contain_exactly(
      path: "app/models/widget.rb",
      status: "modified",
      additions: 2,
      deletions: 0,
      patch_bytes: 18,
      is_image: false
    )
  end

  it "defaults base and head to the default branch when the job has no branch" do
    job.update!(branch_name: nil)
    stub_repository_diff(repo, base: "main", head: "main", files: [], truncated: false)

    payload = described_class.build(job: job, user: user)

    expect(payload[:base_ref]).to eq("main")
    expect(payload[:head_ref]).to eq("main")
    expect(payload[:branch_commits]).to eq([])
    expect(payload[:files]).to eq([])
    expect(payload[:diff_error]).to be_nil
    expect(FakeRepositoryContentProvider.calls.map(&:first)).not_to include(:history)
  end

  it "persists explicit base/head comparisons so selected diff comments can bind to that version" do
    stub_repository_history(repo, base: "main", head: "syrus/issue-42", commits: [], merge_base_sha: "aabbccdd1234567")
    stub_repository_diff(repo, base: "old-base", head: "old-head", files: [
        { path: "app/models/widget.rb", status: "modified", additions: 1, deletions: 0, patch: "@@ -1 +1,2 @@\n+new" }
      ], truncated: false)

    payload = described_class.build(job: job, user: user, params: { base: "old-base", head: "old-head" })
    resolved_base = ensure_fake_ref(repo, "old-base")
    resolved_head = ensure_fake_ref(repo, "old-head")

    expect(payload[:version]).to include(
      version_index: 1,
      base_sha: resolved_base,
      head_sha: resolved_head,
      reason: "source_diff_selection"
    )
    expect(job.diff_review_versions.last.files_snapshot).to contain_exactly(
      "path" => "app/models/widget.rb",
      "status" => "modified",
      "additions" => 1,
      "deletions" => 0,
      "patch" => "@@ -1 +1,2 @@\n+new"
    )
  end

  it "reuses an existing version for an explicit SHA pair" do
    stub_repository_history(repo, base: "main", head: "syrus/issue-42", commits: [], merge_base_sha: "aabbccdd1234567")
    stub_repository_diff(repo, base: "old-base", head: "old-head", files: [], truncated: false)
    existing = DiffReviewVersions::Creator.call(
      job: job,
      base_sha: ensure_fake_ref(repo, "old-base"),
      head_sha: ensure_fake_ref(repo, "old-head"),
      files: [],
      label: "Earlier review",
      reason: "initial"
    )
    payload = described_class.build(job: job, user: user, params: { base: "old-base", head: "old-head" })

    expect(payload.dig(:version, :id)).to eq(existing.id)
    expect(job.diff_review_versions.count).to eq(1)
  end

  it "reuses the same explicit SHA pair across repeated source diff payload fetches" do
    stub_repository_history(repo, base: "main", head: "syrus/issue-42", commits: [], merge_base_sha: "aabbccdd1234567")
    stub_repository_diff(repo, base: "old-base", head: "old-head", files: [
        { path: "app/models/widget.rb", status: "modified", additions: 1, deletions: 0, patch: "@@ -1 +1,2 @@\n+new" }
      ], truncated: false)

    first_payload = described_class.build(job: job, user: user, params: { base: "old-base", head: "old-head" })
    second_payload = described_class.build(job: job, user: user, params: { base: "old-base", head: "old-head" })

    expect(second_payload.dig(:version, :id)).to eq(first_payload.dig(:version, :id))
    expect(job.diff_review_versions.pluck(:base_sha, :head_sha)).to eq([ [ ensure_fake_ref(repo, "old-base"), ensure_fake_ref(repo, "old-head") ] ])
  end

  it "defaults to the full branch range when the latest implement repair step changed fewer files" do
    workflow = Workflow.create!(job: job, user: user, trigger_kind: "initial", agent_provider: "claude", state: "succeeded")
    step = Step.create!(workflow: workflow, kind: "implement", position: 1, state: "succeeded")
    initial_run = Run.create!(job: job, step: step, trigger_kind: "initial", state: "succeeded",
                              base_sha: "branch-base", head_sha: "initial-head")
    repair_run = Run.create!(job: job, step: step, trigger_kind: "initial", state: "succeeded",
                             base_sha: "initial-head", head_sha: "branch-head")
    initial_version = DiffReviewVersions::Creator.call(
      job: job,
      workflow: workflow,
      run: initial_run,
      base_sha: "branch-base",
      head_sha: "initial-head",
      base_ref: "syrus/parent",
      head_ref: "syrus/issue-42",
      files: [
        { path: "app/services/step_dispatcher.rb", status: "modified", additions: 2, deletions: 0, patch: "@@ -1 +1,2 @@\n+backend" },
        { path: "plugins/design_docs/app/frontend/components/DesignDocsSurface.tsx", status: "modified", additions: 10, deletions: 0, patch: "@@ -1 +1,2 @@\n+ui" }
      ],
      reason: "initial"
    )
    repair_step = DiffReviewVersions::Creator.call(
      job: job,
      workflow: workflow,
      run: repair_run,
      base_sha: "initial-head",
      head_sha: "branch-head",
      base_ref: "syrus/parent",
      head_ref: "syrus/issue-42",
      files: [
        { path: "db/migrate/20260910113000_add_reusable_input_index_to_target_health_records.rb", status: "added", additions: 6, deletions: 0, patch: "@@ -0,0 +1,6 @@\n+class AddReusableInputIndex" }
      ],
      reason: "initial"
    )
    expect(repair_step.version_index).to be > initial_version.version_index

    stub_repository_history(repo, base: "main", head: "syrus/issue-42",
      commits: [
        { sha: "branch-head", message: "Current branch", date: "2026-05-02T12:00:00Z" },
        { sha: "initial-head", message: "Initial implementation", date: "2026-05-01T12:00:00Z" }
      ], merge_base_sha: "branch-base")
    stub_repository_diff(repo, base: "branch-base", head: "branch-head", files: [
        { path: "plugins/design_docs/app/frontend/components/DesignDocsSurface.tsx", status: "modified", additions: 10, deletions: 0, patch: "@@ -1 +1,2 @@\n+ui" },
        { path: "app/services/step_dispatcher.rb", status: "modified", additions: 2, deletions: 0, patch: "@@ -1 +1,2 @@\n+backend" },
        { path: "db/migrate/20260910113000_add_reusable_input_index_to_target_health_records.rb", status: "added", additions: 6, deletions: 0, patch: "@@ -0,0 +1,6 @@\n+class AddReusableInputIndex" }
      ], truncated: false)

    payload = described_class.build(job: job, user: user)
    resolved_base = ensure_fake_ref(repo, "branch-base")
    resolved_head = ensure_fake_ref(repo, "branch-head")

    expect(payload[:version]).to include(
      label: "All changes",
      reason: "source_diff",
      base_sha: resolved_base,
      head_sha: resolved_head,
      metadata: { "range_kind" => "all_changes" }
    )
    expect(payload[:files]).to contain_exactly(
      {
        path: "plugins/design_docs/app/frontend/components/DesignDocsSurface.tsx",
        status: "modified",
        additions: 10,
        deletions: 0,
        patch_bytes: 17,
        is_image: false
      },
      {
        path: "db/migrate/20260910113000_add_reusable_input_index_to_target_health_records.rb",
        status: "added",
        additions: 6,
        deletions: 0,
        patch_bytes: 44,
        is_image: false
      },
      path: "app/services/step_dispatcher.rb",
      status: "modified",
      additions: 2,
      deletions: 0,
      patch_bytes: 22,
      is_image: false
    )
  end

  it "uses the latest stored review version instead of diffing old base to main when the branch has no commits ahead" do
    workflow = Workflow.create!(job: job, user: user, trigger_kind: "initial", agent_provider: "claude", state: "succeeded")
    step = Step.create!(workflow: workflow, kind: "implement", position: 1, state: "succeeded")
    run = Run.create!(job: job, step: step, trigger_kind: "initial", state: "succeeded",
                      base_sha: "branch-base", head_sha: "implemented-head")
    version = DiffReviewVersions::Creator.call(
      job: job,
      workflow: workflow,
      run: run,
      base_sha: "branch-base",
      head_sha: "implemented-head",
      base_ref: "main",
      head_ref: "syrus/issue-42",
      files: [
        { path: "app/models/implemented.rb", status: "modified", additions: 2, deletions: 0, patch: "@@ -1 +1,2 @@\n+implemented" }
      ],
      reason: "initial"
    )
    stub_repository_history(repo, base: "main", head: "syrus/issue-42", commits: [], merge_base_sha: "old-main-base")
    forbid_repository_changes!
    allow(Rails.logger).to receive(:warn).and_call_original

    payload = described_class.build(job: job, user: user)

    expect(Rails.logger).to have_received(:warn).with(a_string_including(job.slug, "no commits")).at_least(:once)

    expect(payload).to include(
      base_ref: "main",
      head_ref: "syrus/issue-42",
      merge_base_sha: "old-main-base",
      diff_error: nil
    )
    expect(payload.dig(:version, :id)).to eq(version.id)
    expect(payload[:step_diff_fallback]).to be(true)
    expect(payload[:files]).to contain_exactly(
      path: "app/models/implemented.rb",
      status: "modified",
      additions: 2,
      deletions: 0,
      patch_bytes: 26,
      is_image: false
    )
    expect(job.diff_review_versions.count).to eq(1)
  end

  it "falls back to a stored review version when GitHub cannot compare the current branch" do
    workflow = Workflow.create!(job: job, user: user, trigger_kind: "initial", agent_provider: "claude", state: "succeeded")
    step = Step.create!(workflow: workflow, kind: "implement", position: 1, state: "succeeded")
    run = Run.create!(job: job, step: step, trigger_kind: "initial", state: "succeeded",
                      base_sha: "branch-base", head_sha: "implemented-head")
    step_version = DiffReviewVersions::Creator.call(
      job: job,
      workflow: workflow,
      run: run,
      base_sha: "branch-base",
      head_sha: "implemented-head",
      base_ref: "main",
      head_ref: "syrus/issue-42",
      files: [
        { path: "app/models/implemented.rb", status: "modified", additions: 2, deletions: 0, patch: "@@ -1 +1,2 @@\n+implemented" }
      ],
      reason: "initial"
    )
    version = DiffReviewVersions::Creator.call(
      job: job,
      workflow: workflow,
      run: run,
      base_sha: "branch-base",
      head_sha: "implemented-head",
      base_ref: "main",
      head_ref: "syrus/issue-42",
      files: [
        { path: "app/models/implemented.rb", status: "modified", additions: 2, deletions: 0, patch: "@@ -1 +1,2 @@\n+implemented" }
      ],
      label: "All changes",
      reason: "source_diff",
      metadata: { "range_kind" => "all_changes" },
      source_key: "all_changes"
    )
    expect(version).not_to eq(step_version)
    stub_repository_content_failure(repo, RepositoryContent::Unavailable.new("GitHub unavailable"))
    forbid_repository_changes!
    allow(Rails.logger).to receive(:warn).and_call_original

    payload = described_class.build(job: job, user: user)

    expect(Rails.logger).to have_received(:warn).with(a_string_including(job.slug, RepositoryContent::Unavailable.name, "GitHub unavailable")).at_least(:once)

    expect(payload[:diff_error]).to be_nil
    expect(payload.dig(:version, :id)).to eq(version.id)
    expect(payload[:step_diff_fallback]).to be(false)
    expect(payload[:files]).to contain_exactly(
      path: "app/models/implemented.rb",
      status: "modified",
      additions: 2,
      deletions: 0,
      patch_bytes: 26,
      is_image: false
    )
  end

  it "opens a closed merged Job from its final stored review snapshot without resolving the deleted branch" do
    job.update_columns(state: "closed", closure_reason: "pr_merged", finished_at: Time.current)
    version = DiffReviewVersion.create!(
      job: job,
      version_index: DiffReviewVersion.next_index_for(job),
      base_sha: "branch-base",
      head_sha: "merged-head",
      base_ref: "main",
      head_ref: "syrus/issue-42",
      source_key: DiffReviewVersions::FinalSnapshot::FINAL_SOURCE_KEY,
      label: "All changes",
      reason: "source_diff",
      files_snapshot: [
        { "path" => "app/models/merged.rb", "status" => "modified", "additions" => 3, "deletions" => 1, "patch" => "@@ -1 +1,3 @@\n+merged" }
      ],
      metadata: { "range_kind" => "all_changes", "final_snapshot" => true }
    )
    stub_repository_content_failure(repo, RepositoryContent::UnknownRevision.new("unknown ref syrus/issue-42"))
    # Creating the Job and its initial Workflow reads the repository too;
    # only calls made while building the payload are under test.
    FakeRepositoryContentProvider.calls.clear

    payload = described_class.build(job: job, user: user)

    expect(payload[:diff_error]).to be_nil
    expect(payload.dig(:version, :id)).to eq(version.id)
    expect(payload).to include(
      base_ref: "main",
      head_ref: "syrus/issue-42",
      base_sha: "branch-base",
      head_sha: "merged-head"
    )
    expect(payload[:files]).to contain_exactly(
      path: "app/models/merged.rb",
      status: "modified",
      additions: 3,
      deletions: 1,
        patch_bytes: 21,
      is_image: false
    )
    operations = FakeRepositoryContentProvider.calls.map(&:first)
    expect(FakeRepositoryContentProvider.calls).not_to include([ :resolve, "syrus/issue-42" ])
    expect(operations).not_to include(:history, :changes)
  end

  it "does not create an All changes version with main as the head when an ahead branch has no stored review version" do
    stub_repository_history(repo, base: "main", head: "syrus/issue-42", commits: [], merge_base_sha: "old-main-base")
    forbid_repository_changes!

    payload = described_class.build(job: job, user: user)

    expect(payload).to include(
      base_ref: "old-main-base",
      head_ref: "old-main-base",
      merge_base_sha: "old-main-base",
      files: [],
      version: nil
    )
    expect(job.diff_review_versions).to be_empty
  end

  it "creates a new All changes version instead of repairing a legacy empty version in place" do
    legacy = DiffReviewVersion.create!(
      job: job,
      version_index: 1,
      base_sha: "main",
      head_sha: "main",
      source_key: "workflow:none:run:none",
      label: "All changes",
      reason: "source_diff",
      files_snapshot: [],
      metadata: { "range_kind" => "all_changes" }
    )
    stub_repository_history(repo, base: "main", head: "syrus/issue-42",
      commits: [ { sha: "branch-head", message: "Current branch", date: "2026-05-02T12:00:00Z" } ], merge_base_sha: "branch-base")
    stub_repository_diff(repo, base: "branch-base", head: "branch-head", files: [
        { path: "app/models/implemented.rb", status: "modified", additions: 2, deletions: 0, patch: "@@ -1 +1,2 @@\n+implemented" }
      ], truncated: false)

    payload = described_class.build(job: job, user: user)

    expect(payload.dig(:version, :id)).not_to eq(legacy.id)
    expect(payload[:files].map { |file| file[:path] }).to eq([ "app/models/implemented.rb" ])
    expect(legacy.reload).to have_attributes(base_sha: "main", head_sha: "main", files_snapshot: [])

    new_version = job.diff_review_versions.find(payload.dig(:version, :id))
    expect(new_version).to have_attributes(
      base_sha: ensure_fake_ref(repo, "branch-base"),
      head_sha: ensure_fake_ref(repo, "branch-head"),
      base_ref: "main",
      head_ref: "syrus/issue-42",
      label: "All changes",
      reason: "source_diff"
    )
    expect(new_version.files_snapshot.map { |file| file["path"] }).to eq([ "app/models/implemented.rb" ])
    expect(DiffReviewVersion.default_for_review(job)).to eq(new_version)
  end

  it "reuses an existing run version unchanged when its range exactly matches the current diff" do
    workflow = Workflow.create!(job: job, user: user, trigger_kind: "initial", agent_provider: "claude", state: "succeeded")
    step = Step.create!(workflow: workflow, kind: "implement", position: 1, state: "succeeded")
    full_range_run = Run.create!(job: job, step: step, trigger_kind: "initial", state: "succeeded",
                                 base_sha: "branch-base", head_sha: "branch-head")
    repair_run = Run.create!(job: job, step: step, trigger_kind: "initial", state: "succeeded",
                             base_sha: "initial-head", head_sha: "branch-head")
    full_range = DiffReviewVersions::Creator.call(
      job: job,
      workflow: workflow,
      run: full_range_run,
      base_sha: "branch-base",
      head_sha: "branch-head",
      base_ref: "main",
      head_ref: "syrus/issue-42",
      files: [
        { path: "app/services/step_dispatcher.rb", status: "modified", additions: 2, deletions: 0, patch: "@@ -1 +1,2 @@\n+backend" }
      ],
      reason: "initial"
    )
    repair_step = DiffReviewVersions::Creator.call(
      job: job,
      workflow: workflow,
      run: repair_run,
      base_sha: "initial-head",
      head_sha: "branch-head",
      base_ref: "main",
      head_ref: "syrus/issue-42",
      files: [
        { path: "db/migrate/repair.rb", status: "added", additions: 6, deletions: 0, patch: "@@ -0,0 +1,6 @@\n+class Repair" }
      ],
      reason: "initial"
    )
    expect(repair_step.version_index).to be > full_range.version_index

    stub_repository_history(repo, base: "main", head: "syrus/issue-42",
      commits: [ { sha: "branch-head", message: "Current branch", date: "2026-05-02T12:00:00Z" } ], merge_base_sha: "branch-base")
    stub_repository_diff(repo, base: "branch-base", head: "branch-head", files: [
        { path: "app/services/step_dispatcher.rb", status: "modified", additions: 2, deletions: 0, patch: "@@ -1 +1,2 @@\n+backend" },
        { path: "db/migrate/repair.rb", status: "added", additions: 6, deletions: 0, patch: "@@ -0,0 +1,6 @@\n+class Repair" }
      ], truncated: false)
    resolved_base = ensure_fake_ref(repo, "branch-base")
    resolved_head = ensure_fake_ref(repo, "branch-head")
    full_range.update_columns(base_sha: resolved_base, head_sha: resolved_head)
    full_range_run.update_columns(base_sha: resolved_base, head_sha: resolved_head)

    payload = described_class.build(job: job, user: user)
    reused = full_range.reload

    expect(payload.dig(:version, :id)).to eq(full_range.id)
    expect(reused.reason).to eq("initial")
    expect(reused.files_snapshot.map { |file| file["path"] }).to eq([ "app/services/step_dispatcher.rb" ])
  end

  it "creates a new All changes version instead of overwriting the existing one when the branch head changes" do
    claude_workflow = Workflow.create!(job: job, user: user, trigger_kind: "initial", agent_provider: "claude", state: "succeeded")
    claude_step = Step.create!(workflow: claude_workflow, kind: "implement", position: 1, state: "succeeded")
    claude_run = Run.create!(job: job, step: claude_step, trigger_kind: "initial", state: "succeeded",
                             base_sha: "base-sha", head_sha: "claude-head")

    codex_workflow = Workflow.create!(job: job, user: user, trigger_kind: "retry", agent_provider: "codex", state: "succeeded")
    codex_step = Step.create!(workflow: codex_workflow, kind: "implement", position: 1, state: "succeeded")
    codex_run = Run.create!(job: job, step: codex_step, trigger_kind: "retry", state: "succeeded",
                            base_sha: "base-sha", head_sha: "codex-head")

    stub_branch_history(base_ref: "main", head_ref: "syrus/issue-42",
      commits: [ { sha: "claude-head", message: "Claude implementation", date: "2026-05-01T12:00:00Z" } ], merge_base_sha: "base-sha")
    stub_repository_diff(repo, base: "base-sha", head: "claude-head", files: [
        { path: "app/models/widget.rb", status: "modified", additions: 1, deletions: 0, patch: "@@ -1 +1,2 @@\n+claude" }
      ], truncated: false)
    claude_base = ensure_fake_ref(repo, "base-sha")
    claude_head = ensure_fake_ref(repo, "claude-head")
    claude_run.update_columns(base_sha: claude_base, head_sha: claude_head)

    first_payload = described_class.build(job: job, user: user)

    # The branch advanced (a Codex retry pushed a new commit) between the
    # two payload builds.
    stub_branch_history(base_ref: "main", head_ref: "syrus/issue-42",
      commits: [ { sha: "codex-head", message: "Codex retry", date: "2026-05-02T12:00:00Z" } ], merge_base_sha: "base-sha")
    stub_repository_diff(repo, base: "base-sha", head: "codex-head", files: [
        { path: "app/models/widget.rb", status: "modified", additions: 2, deletions: 0, patch: "@@ -1 +1,2 @@\n+codex" }
      ], truncated: false)
    codex_base = ensure_fake_ref(repo, "base-sha")
    codex_head = ensure_fake_ref(repo, "codex-head")
    codex_run.update_columns(base_sha: codex_base, head_sha: codex_head)

    second_payload = described_class.build(job: job, user: user)

    all_changes_versions = job.diff_review_versions.where(reason: "source_diff").order(:version_index)
    expect(all_changes_versions.count).to eq(2)
    expect(second_payload.dig(:version, :id)).not_to eq(first_payload.dig(:version, :id))

    first_version, second_version = all_changes_versions.to_a
    expect(first_payload.dig(:version, :id)).to eq(first_version.id)
    expect(second_payload.dig(:version, :id)).to eq(second_version.id)

    # The Job's first "All changes" computation stays exactly as it was
    # persisted -- it is never rewritten by a later, unrelated request.
    expect(first_version.reload).to have_attributes(
      base_sha: claude_base,
      head_sha: claude_head,
      workflow_id: claude_workflow.id,
      run_id: claude_run.id,
      trigger_kind: "initial",
      label: "All changes"
    )
    expect(second_version).to have_attributes(
      base_sha: codex_base,
      head_sha: codex_head,
      workflow_id: codex_workflow.id,
      run_id: codex_run.id,
      trigger_kind: "retry",
      label: "All changes"
    )
    expect(second_payload[:version]).to include(base_sha: codex_base, head_sha: codex_head)
  end

  it "resolves the live payload to an exact current range row even when an older All changes row exists" do
    DiffReviewVersions::Creator.call(
      job: job,
      base_sha: "old-base",
      head_sha: "old-head",
      files: [
        { path: "app/models/stale.rb", status: "modified", additions: 1, deletions: 0, patch: "@@ -1 +1 @@\n+old" }
      ],
      truncated: false,
      base_ref: "main",
      head_ref: "syrus/issue-42",
      label: "All changes",
      reason: "source_diff",
      metadata: { "range_kind" => "all_changes" }
    )
    current_version = DiffReviewVersions::Creator.call(
      job: job,
      base_sha: "current-base",
      head_sha: "current-head",
      files: [
        { path: "app/services/current_rebase.rb", status: "modified", additions: 1, deletions: 0, patch: "@@ -1 +1 @@\n+current" }
      ],
      truncated: false,
      base_ref: "main",
      head_ref: "syrus/issue-42",
      label: "Rebase",
      reason: "rebase",
      metadata: {}
    )
    stub_branch_history(base_ref: "main", head_ref: "syrus/issue-42",
      commits: [ { sha: "current-head", message: "Current branch", date: "2026-05-02T12:00:00Z" } ], merge_base_sha: "current-base")
    stub_repository_diff(repo, base: "current-base", head: "current-head", files: [
      { path: "app/services/current_rebase.rb", status: "modified", additions: 1, deletions: 0, patch: "@@ -1 +1 @@\n+current" }
    ], truncated: false)
    current_version.update_columns(
      base_sha: ensure_fake_ref(repo, "current-base"),
      head_sha: ensure_fake_ref(repo, "current-head")
    )

    payload = described_class.build(job: job, user: user)

    expect(payload.dig(:version, :id)).to eq(current_version.id)
    expect(payload[:files]).to contain_exactly(include(path: "app/services/current_rebase.rb"))
    expect(job.diff_review_versions.count).to eq(2)
  end

  it "never mutates a persisted DiffReviewVersion row when recomputing the current diff across repeated reads" do
    stub_branch_history(base_ref: "main", head_ref: "syrus/issue-42",
      commits: [ { sha: "head-one", message: "First", date: "2026-05-01T12:00:00Z" } ], merge_base_sha: "base-sha")
    stub_repository_diff(repo, base: "base-sha", head: "head-one", files: [
        { path: "app/models/widget.rb", status: "modified", additions: 1, deletions: 0, patch: "@@ -1 +1,2 @@\n+one" }
      ], truncated: false)

    first_payload = described_class.build(job: job, user: user)
    second_payload = described_class.build(job: job, user: user)

    # Same base/head across two consecutive calls (no underlying branch
    # change) -- the same row is reused, untouched.
    expect(second_payload.dig(:version, :id)).to eq(first_payload.dig(:version, :id))
    first_version = job.diff_review_versions.find(first_payload.dig(:version, :id))
    first_base_sha = first_payload.fetch(:base_sha)
    first_head_sha = first_payload.fetch(:head_sha)
    expect(first_version).to have_attributes(base_sha: first_base_sha, head_sha: first_head_sha)
    expect(first_version.files_snapshot.map { |file| file["path"] }).to eq([ "app/models/widget.rb" ])
    original_updated_at = first_version.updated_at

    # The branch advances to a new head -- a fresh row is created for the
    # new current diff, and the earlier historical row is left untouched.
    stub_branch_history(base_ref: "main", head_ref: "syrus/issue-42",
      commits: [ { sha: "head-two", message: "Second", date: "2026-05-02T12:00:00Z" } ], merge_base_sha: "base-sha")
    stub_repository_diff(repo, base: "base-sha", head: "head-two", files: [
        { path: "app/models/widget.rb", status: "modified", additions: 2, deletions: 0, patch: "@@ -1 +1,2 @@\n+two" }
      ], truncated: false)

    third_payload = described_class.build(job: job, user: user)

    expect(third_payload.dig(:version, :id)).not_to eq(first_version.id)
    expect(first_version.reload).to have_attributes(base_sha: first_base_sha, head_sha: first_head_sha, updated_at: original_updated_at)
    expect(first_version.files_snapshot.map { |file| file["path"] }).to eq([ "app/models/widget.rb" ])

    new_version = job.diff_review_versions.find(third_payload.dig(:version, :id))
    expect(new_version).to have_attributes(base_sha: third_payload.fetch(:base_sha), head_sha: third_payload.fetch(:head_sha))
  end

  describe "preview diff fixture" do
    let(:fixture) do
      {
        "base_ref" => "main",
        "head_ref" => "deadbeef12345678",
        "merge_base_sha" => "aabbccdd1234567",
        "branch_commits" => [
          { "sha" => "deadbeef12345678", "short_sha" => "deadbee", "message" => "Seed fixture commit", "date" => "2026-05-01T12:00:00Z" }
        ],
        "files" => [
          { "path" => "app/models/user.rb", "status" => "modified", "additions" => 4, "deletions" => 1, "patch" => "@@ -1 +1 @@\n-old\n+new" }
        ]
      }
    end

    before { job.update!(branch_name: nil, diff_fixture: fixture) }

    it "returns fixture-backed file/patch data in development without touching GitHub" do
      allow(Rails.env).to receive(:development?).and_return(true)
      reads = FakeRepositoryContentProvider.calls.dup
      payload = described_class.build(job: job, user: user)

      expect(FakeRepositoryContentProvider.calls).to eq(reads)
      expect(WebMock).not_to have_requested(:any, %r{https://api.github.com/})

      expect(payload).to include(
        job_id: job.id,
        base_ref: "main",
        head_ref: "deadbeef12345678",
        merge_base_sha: "aabbccdd1234567",
        default_ref: "main",
        truncated: false,
        diff_error: nil
      )
      expect(payload[:branch_commits]).to contain_exactly(include(
        sha: "deadbeef12345678",
        short_sha: "deadbee",
        message: "Seed fixture commit",
        date: "2026-05-01T12:00:00Z"
      ))
      expect(payload[:files]).to contain_exactly(
        path: "app/models/user.rb",
        status: "modified",
        additions: 4,
        deletions: 1,
        patch_bytes: 21,
        is_image: false
      )
      expect(payload[:version]).to include(
        version_index: 1,
        base_sha: "aabbccdd1234567",
        head_sha: "deadbeef12345678",
        label: "Preview fixture",
        reason: "diff_fixture"
      )
      expect(job.diff_review_versions.last.files_snapshot).to contain_exactly(
        "path" => "app/models/user.rb",
        "status" => "modified",
        "additions" => 4,
        "deletions" => 1,
        "patch" => "@@ -1 +1 @@\n-old\n+new"
      )
    end

    it "localizes the fixture version label without changing its machine reason" do
      allow(Rails.env).to receive(:development?).and_return(true)

      payload = I18n.with_locale(:de) { described_class.build(job: job, user: user) }

      expect(payload[:version]).to include(label: "Vorschau-Testdaten", reason: "diff_fixture")
    end

    it "does not activate outside development even when the fixture column is populated" do
      allow(Rails.env).to receive(:development?).and_return(false)
      stub_repository_diff(repo, base: "main", head: "main", files: [], truncated: false)

      payload = described_class.build(job: job, user: user)

      expect(payload[:files]).to eq([])
      expect(payload[:diff_error]).to be_nil
      expect(payload[:base_ref]).to eq("main")
    end

    it "does not become a generic bypass for jobs without a fixture" do
      other_user = Factories.user
      other_repo = Factories.repository(user: other_user, owner: "acme", name: "no-token-repo", default_branch: "main")
      other_job = Factories.job_with_run(repository: other_repo, branch_name: nil)
      allow(Rails.env).to receive(:development?).and_return(true)

      payload = described_class.build(job: other_job, user: other_user)

      expect(payload[:diff_error]).to eq("GitHub token not configured. Add one in Settings to browse source.")
      expect(payload[:files]).to eq([])
    end
  end
end
