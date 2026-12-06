require "rails_helper"

RSpec.describe CognitiveReview::DebtRollup do
  it "summarizes PR-level review-note debt by note state" do
    job = Factories.job_with_run
    workflow = job.latest_workflow
    run = workflow.runs.first
    version = DiffReviewVersions::Creator.call(
      job: job,
      workflow: workflow,
      run: run,
      base_sha: "base",
      head_sha: "head",
      files: []
    )

    %w[open open acknowledged discussed dismissed].each_with_index do |state, index|
      CognitiveReview::Note.create!(
        job: job,
        workflow: workflow,
        run: run,
        diff_review_version: version,
        path: "app/models/job_#{index}.rb",
        side: "new",
        start_line: 4,
        end_line: 4,
        title: "Review note #{index}",
        explanation: "Operator attention requested.",
        state: state,
        source_metadata: {}
      )
    end

    expect(described_class.for(job: job, diff_review_version: version).as_json).to eq(
      total_flagged_ranges: 5,
      open_unhandled_count: 2,
      acknowledged_count: 1,
      discussed_count: 1,
      user_commented_count: 0,
      dismissed_count: 1,
      handled_count: 2,
      submitted: true,
      zero_note_state: false
    )
  end

  it "treats open notes covered by operator diff comments as handled" do
    job = Factories.job_with_run
    workflow = job.latest_workflow
    run = workflow.runs.first
    user = Factories.user
    version = DiffReviewVersions::Creator.call(
      job: job,
      workflow: workflow,
      run: run,
      base_sha: "base",
      head_sha: "head",
      files: []
    )
    covered = CognitiveReview::Note.create!(
      job: job,
      workflow: workflow,
      run: run,
      diff_review_version: version,
      path: "app/models/job.rb",
      side: "new",
      start_line: 4,
      end_line: 8,
      title: "Covered note",
      explanation: "Operator covered this with a regular diff comment.",
      state: "open",
      source_metadata: {}
    )
    CognitiveReview::Note.create!(
      job: job,
      workflow: workflow,
      run: run,
      diff_review_version: version,
      path: "app/models/job.rb",
      side: "new",
      start_line: 12,
      end_line: 12,
      title: "Unhandled note",
      explanation: "No operator comment covers this range.",
      state: "open",
      source_metadata: {}
    )
    job.diff_review_comments.create!(
      user: user,
      diff_review_version: version,
      surface: "job_diff",
      anchor_kind: "line",
      path: covered.path,
      side: "right",
      new_line: 6,
      body: "I left review feedback on the covered range.",
      state: "draft"
    )

    expect(described_class.for(job: job, diff_review_version: version).as_json).to include(
      total_flagged_ranges: 2,
      open_unhandled_count: 1,
      user_commented_count: 1,
      handled_count: 1
    )
  end

  it "treats selected aggregate-version comments as handling projected older-version notes" do
    job = Factories.job_with_run
    workflow = job.latest_workflow
    run = workflow.runs.first
    user = Factories.user
    run_version = DiffReviewVersions::Creator.call(
      job: job,
      workflow: workflow,
      run: run,
      base_sha: "run-base",
      head_sha: "run-head",
      files: []
    )
    all_changes = DiffReviewVersions::Creator.call(
      job: job,
      workflow: workflow,
      base_sha: "branch-base",
      head_sha: "branch-head",
      files: [],
      label: "All changes",
      reason: "source_diff",
      metadata: { "range_kind" => "all_changes" }
    )
    note = CognitiveReview::Note.create!(
      job: job,
      workflow: workflow,
      run: run,
      diff_review_version: run_version,
      path: "app/models/job.rb",
      side: "new",
      start_line: 4,
      end_line: 8,
      title: "Projected note",
      explanation: "The aggregate diff includes this older-version note.",
      state: "open",
      source_metadata: {}
    )
    job.diff_review_comments.create!(
      user: user,
      diff_review_version: all_changes,
      surface: "job_review_workspace",
      anchor_kind: "line",
      path: note.path,
      side: "right",
      new_line: 6,
      body: "I responded from the selected aggregate review.",
      state: "draft"
    )

    expect(described_class.for(job: job, diff_review_version: all_changes, notes: [ note ], comment_diff_review_versions: [ all_changes ]).as_json).to include(
      total_flagged_ranges: 1,
      open_unhandled_count: 0,
      user_commented_count: 1,
      handled_count: 1
    )
  end

  it "treats an empty submission as a zero-note no-debt state" do
    job = Factories.job_with_run
    workflow = job.latest_workflow
    run = workflow.runs.first
    version = DiffReviewVersions::Creator.call(
      job: job,
      workflow: workflow,
      run: run,
      base_sha: "base",
      head_sha: "head",
      files: []
    )
    CognitiveReview::Artifact.append!(run: run, notes: [], diff_review_version: version)

    expect(described_class.for(job: job, diff_review_version: version).as_json).to include(
      total_flagged_ranges: 0,
      open_unhandled_count: 0,
      handled_count: 0,
      user_commented_count: 0,
      dismissed_count: 0,
      submitted: true,
      zero_note_state: true
    )
  end

  it "does not call an empty note set zero debt without submission evidence" do
    job = Factories.job_with_run
    workflow = job.latest_workflow
    run = workflow.runs.first
    version = DiffReviewVersions::Creator.call(
      job: job,
      workflow: workflow,
      run: run,
      base_sha: "base",
      head_sha: "head",
      files: []
    )

    expect(described_class.for(job: job, diff_review_version: version).as_json).to include(
      total_flagged_ranges: 0,
      submitted: false,
      zero_note_state: false
    )
  end

  # NY57 (C): a user comment's line number belongs to its own diff version. It
  # clears a note on its own version, on an explicitly included aggregate
  # version, or on a later version where the commented line did not move;
  # never an earlier version's note, and never one where the line moved or
  # changed. Both counts (the sidebar's Note.open_for_pr_debt and the rollup)
  # use the same rule. formal/CognitiveReviewModel/ReviewDebt.lean.
  describe "comments on another diff version" do
    let(:job) { Factories.job_with_run }
    let(:workflow) { job.latest_workflow }
    let(:run) { workflow.runs.first }
    let(:user) { Factories.user }
    let(:path) { "app/models/job.rb" }

    def version_at(ref)
      revision = stub_repository_content(job.repository, ref: ref, files: { path => ref })
      DiffReviewVersions::Creator.call(job: job, workflow: workflow, run: run, base_sha: "base", head_sha: revision.id, files: [])
    end

    def note_on(version)
      CognitiveReview::Note.create!(
        job: job, workflow: workflow, run: run, diff_review_version: version, path: path, side: "new",
        start_line: 4, end_line: 8, title: "Note on #{version.version_index}",
        explanation: "Look here.", state: "open", source_metadata: {}
      )
    end

    def comment_on(version, line: 6)
      job.diff_review_comments.create!(
        user: user, diff_review_version: version, surface: "job_diff", anchor_kind: "line",
        path: path, side: "right", new_line: line, body: "Feedback.", state: "draft"
      )
    end

    def patch_between(from, to, patch)
      stub_repository_diff(job.repository, base: from, head: to, files: [ { path: path, status: "modified", patch: patch } ])
    end

    def debt(note)
      rollup = described_class.for(job: job, diff_review_version: note.diff_review_version, notes: [ note ])
      sidebar = CognitiveReview::Note.open_for_pr_debt([ note ])
      [ rollup.open_unhandled_count, sidebar.size ]
    end

    it "clears a later version's note when the commented line did not move" do
      v1 = version_at("v1")
      v2 = version_at("v2")
      patch_between("v1", "v2", "@@ -20 +20,2 @@\n-old\n+new\n+more\n")
      note = note_on(v2)
      comment_on(v1)

      expect(debt(note)).to eq([ 0, 0 ])
    end

    it "keeps a later version's note when lines were inserted above the commented line" do
      v1 = version_at("v1")
      v2 = version_at("v2")
      patch_between("v1", "v2", "@@ -1,0 +2 @@\n+inserted\n")
      note = note_on(v2)
      comment_on(v1)

      expect(debt(note)).to eq([ 1, 1 ])
    end

    it "keeps a later version's note when the commented line itself changed" do
      v1 = version_at("v1")
      v2 = version_at("v2")
      patch_between("v1", "v2", "@@ -6 +6 @@\n-before\n+after\n")
      note = note_on(v2)
      comment_on(v1)

      expect(debt(note)).to eq([ 1, 1 ])
    end

    it "never clears an earlier version's note" do
      v1 = version_at("v1")
      v2 = version_at("v2")
      patch_between("v1", "v2", "@@ -20 +20 @@\n-old\n+new\n")
      note = note_on(v1)
      comment_on(v2)

      expect(debt(note)).to eq([ 1, 1 ])
    end

    it "keeps the note when the versions cannot be compared" do
      v1 = version_at("v1")
      v2 = version_at("v2")
      stub_repository_content_failure(job.repository, RepositoryContent::Unavailable.new("mirror down"))
      note = note_on(v2)
      comment_on(v1)

      expect(debt(note)).to eq([ 1, 1 ])
    end

    it "counts the same in the sidebar and the rollup for notes on two versions" do
      v1 = version_at("v1")
      v2 = version_at("v2")
      patch_between("v1", "v2", "@@ -1,0 +2 @@\n+inserted\n")
      notes = [ note_on(v1), note_on(v2) ]
      comment_on(v1)

      rollup = described_class.for(job: job, diff_review_version: v2, notes: notes)
      expect(rollup.open_unhandled_count).to eq(1)
      expect(CognitiveReview::Note.open_for_pr_debt(notes).size).to eq(1)
    end
  end
end
